defmodule UniversalProxy.USB.Store do
  @moduledoc """
  Single writer for USB attachment metadata. A single synced record contains
  the allocation watermark and active bindings. Retired IDs below the
  watermark are implicit, so repeated hotplug cannot grow a tombstone list.
  A missing record in an existing file is never interpreted as a new store.
  """
  use GenServer
  require Logger

  @empty %{version: 1, high: 0, active: %{}}
  @root if Mix.target() == :host, do: "_build", else: "/data"

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def read(server \\ __MODULE__), do: GenServer.call(server, :read)

  def commit(previous, next, server \\ __MODULE__),
    do: GenServer.call(server, {:commit, previous, next})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      table: Keyword.get(opts, :table, __MODULE__),
      path: Keyword.get(opts, :path) || Path.join(@root, "usb.dets"),
      sync: Keyword.get(opts, :sync, &:dets.sync/1),
      reopen: nil,
      snapshot: nil
    }

    {:ok, open(state)}
  end

  defp open(state) do
    fresh = File.stat(state.path) == {:error, :enoent}

    case :dets.open_file(state.table, file: String.to_charlist(state.path), repair: false) do
      {:ok, table} ->
        case load(table, fresh) do
          {:ok, snapshot} ->
            %{state | snapshot: snapshot}

          error ->
            :dets.close(table)
            unavailable(state, error)
        end

      error ->
        unavailable(state, error)
    end
  end

  defp unavailable(state, error) do
    Logger.error("USB inventory unavailable: #{inspect(error)}")
    %{state | reopen: :erlang.start_timer(5000, self(), :reopen)}
  end

  defp load(table, true) do
    with :ok <- :dets.insert(table, {:inventory, @empty}),
         :ok <- :dets.sync(table),
         do: {:ok, @empty}
  end

  defp load(table, false) do
    case :dets.lookup(table, :inventory) do
      [{:inventory, snapshot}] -> if valid?(snapshot, @empty), do: {:ok, snapshot}, else: :invalid
      _ -> :invalid
    end
  end

  @impl true
  def handle_info({:timeout, ref, :reopen}, %{reopen: ref, snapshot: nil} = state)
      when is_reference(ref),
      do: {:noreply, open(%{state | reopen: nil})}

  def handle_info({:timeout, _, :reopen}, state), do: {:noreply, state}

  # Preserve normal link semantics for non-parent exits. GenServer handles
  # supervisor shutdown separately and runs terminate/2 to close DETS.
  def handle_info({:EXIT, _, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _, reason}, state), do: {:stop, reason, state}

  @impl true
  def handle_call(_, _, %{snapshot: nil} = state), do: {:reply, {:error, :unavailable}, state}
  def handle_call(:read, _, state), do: {:reply, {:ok, state.snapshot}, state}

  def handle_call({:commit, previous, next}, _, state) do
    cond do
      previous != state.snapshot ->
        {:reply, {:error, :stale}, state}

      not valid?(next, previous) ->
        {:reply, {:error, :invalid}, state}

      next == previous ->
        {:reply, :ok, state}

      true ->
        with :ok <- :dets.insert(state.table, {:inventory, next}),
             :ok <- state.sync.(state.table) do
          {:reply, :ok, %{state | snapshot: next}}
        else
          error ->
            :dets.close(state.table)
            {:reply, error, unavailable(%{state | snapshot: nil}, error)}
        end
    end
  end

  defp valid?(%{version: 1, high: high, active: active} = record, previous)
       when map_size(record) == 3 and is_map(active) and is_integer(high) and
              (high == 0 or high in 0x80000000..0xFFFFFFFF) do
    high >= previous.high and
      Enum.all?(active, fn {slot, row} -> valid_row?(slot, row, previous, high) end) and
      active |> Map.values() |> Enum.uniq_by(& &1.id) |> length() == map_size(active)
  end

  defp valid?(_, _), do: false

  defp valid_row?(
         slot,
         %{model: {v, p}, id: id, label: label, entities: entities} = row,
         previous,
         high
       )
       when map_size(row) == 4 and is_binary(slot) and v in 0..65_535 and p in 0..65_535 and
              id in 0x80000000..0xFFFFFFFF and id <= high and is_binary(label) and
              is_list(entities) do
    old = previous.active[slot]

    (id > previous.high or match?(%{id: ^id, model: {^v, ^p}}, old)) and
      valid_entities?(entities)
  end

  defp valid_row?(_, _, _, _), do: false

  defp valid_entities?(entities) do
    Enum.all?(entities, fn
      %{object_id: name, type: type, name: title} = entity
      when map_size(entity) == 3 and is_binary(name) and is_binary(title) and
             type in [:binary_sensor, :sensor, :text_sensor, :number, :switch] ->
        true

      _ ->
        false
    end)
  end

  @impl true
  def terminate(_, %{snapshot: nil}), do: :ok
  def terminate(_, state), do: :dets.close(state.table)
end
