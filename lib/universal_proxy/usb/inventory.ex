defmodule UniversalProxy.USB.Inventory do
  @moduledoc "Serializes USB observations and publishes only durable generations."
  use GenServer
  alias UniversalProxy.UART.Server, as: UARTServer
  alias UniversalProxy.USB.{Lifecycle, Store}

  # Pi 3 B+ software restarts showed both DAC and storage ready by 12.74 s.
  # Allow another full 5 s polling interval plus margin. Failed scans never
  # confirm absence, and the reducer requires two complete observations.
  @startup_ms 20_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def snapshot(server \\ __MODULE__), do: GenServer.call(server, :snapshot)

  def during_reset(slot, ms, fun) do
    token = make_ref()
    server = Process.whereis(__MODULE__)
    if server, do: GenServer.call(server, {:reset, slot, token, ms})
    result = fun.()
    status = if match?({:ok, _}, result), do: :ok, else: :error
    if server, do: send(server, {:finish, slot, token, status})
    result
  end

  @impl true
  def init(opts) do
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    grace = Keyword.get(opts, :startup_ms, @startup_ms)

    state = %{
      store: Keyword.get(opts, :store, Store),
      clock: clock,
      deadline: clock.() + grace,
      publish: nil,
      current: nil,
      pending: nil
    }

    {:ok, load(state)}
  end

  defp load(state) do
    case read(state.store) do
      {:ok, data} -> %{state | current: Lifecycle.new(data, state.deadline)}
      _ -> retry(state)
    end
  end

  defp read(store) do
    Store.read(store)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def handle_call({:reset, slot, token, ms}, _, state) do
    if state.current && is_nil(state.pending) do
      next = Lifecycle.begin_reset(state.current, slot, token, state.clock.() + ms)
      Process.send_after(self(), {:finish, slot, token, :timeout}, ms)
      {:reply, :ok, %{state | current: next}}
    else
      {:reply, :unavailable, state}
    end
  end

  def handle_call(:snapshot, _, %{current: nil} = state), do: {:reply, :unknown, state}

  def handle_call(:snapshot, _, %{pending: nil} = state),
    do: {:reply, {:ok, state.current}, state}

  def handle_call(:snapshot, _, state), do: {:reply, {:ok, %{state.current | live: %{}}}, state}

  @impl true
  def handle_info({:publish, token}, %{publish: token} = state) do
    notify()
    {:noreply, %{state | publish: nil}}
  end

  def handle_info(:retry, %{current: nil} = state), do: {:noreply, load(state)}
  def handle_info(:retry, state), do: {:noreply, persist(state, state.pending)}
  def handle_info(_, %{current: nil} = state), do: {:noreply, state}

  def handle_info({:finish, slot, token, status}, state) do
    next =
      Lifecycle.finish_reset(state.pending || state.current, slot, token, status, state.clock.())

    {:noreply, persist(state, next)}
  end

  def handle_info({:branch_removed, slot, bus, model, at}, state) do
    current = state.pending || state.current
    next = Lifecycle.remove_branch(current, slot, bus, model, at)
    # A device can disappear before its first scan has been committed.
    # Invalidate that scan even if there was no saved row to retire.
    next = %{next | generation: max(current.generation + 1, next.generation)}
    {:noreply, persist(state, next)}
  end

  def handle_info({:remove, slot, model, at}, state) do
    next = Lifecycle.remove(state.pending || state.current, slot, model, at)
    {:noreply, persist(state, next)}
  end

  def handle_info({:scan, generation, started, result}, %{pending: nil} = state) do
    case Lifecycle.reconcile(state.current, generation, result, started) do
      {:ok, next} -> {:noreply, persist(state, next)}
      {:error, reason} -> {:stop, reason, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp persist(state, nil), do: state

  defp persist(state, next) do
    if state.current.durable == next.durable or commit(state, next) == :ok do
      state = publication(state, next)
      %{state | current: next, pending: nil}
    else
      retry(%{state | pending: next})
    end
  end

  # Give UART's existing hotplug restart first chance to publish serial
  # changes. A restarted provider reads the new inventory on init, making
  # the trailing notification a no-op.
  defp publication(state, next) do
    cond do
      state.current.durable != next.durable ->
        serial = serial_slots(state.current) != serial_slots(next)
        delay = if serial, do: UARTServer.hotplug_interval() + 250, else: 200
        token = make_ref()
        Process.send_after(self(), {:publish, token}, delay)
        %{state | publish: token}

      state.publish == nil and state.current.live != next.live ->
        notify()
        state

      true ->
        state
    end
  end

  defp serial_slots(state) do
    for {slot, row} <- state.durable.active,
        Enum.any?(row.entities, &String.contains?(&1.object_id, "_uart")),
        into: %{},
        do: {slot, row.id}
  end

  defp notify do
    if pid = Process.whereis(UniversalProxy.ESPHome.EntityProvider), do: send(pid, :usb_changed)
  end

  defp commit(state, next) do
    with {:ok, data} <- read(state.store) do
      # A failed sync may still have written the previous pending attachment.
      # This inventory is the sole writer. Compare against the reopened store.
      if data == next.durable,
        do: :ok,
        else: Store.commit(data, next.durable, state.store)
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp retry(state) do
    Process.send_after(self(), :retry, 1000)
    state
  end
end
