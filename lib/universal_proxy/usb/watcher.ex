defmodule UniversalProxy.USB.Watcher do
  @moduledoc "Subscribe before discovery, record physical deletions before batching scans."
  use GenServer
  alias UniversalProxy.Hardware
  alias UniversalProxy.Hardware.USB
  alias UniversalProxy.USB.{Discovery, Inventory}

  def start_link(opts \\ []),
    do:
      if(Keyword.get(opts, :enabled, true),
        do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__)),
        else: :ignore
      )

  @impl true
  def init(opts) do
    state = %{
      refs: %{},
      timer: nil,
      task: nil,
      owner: nil,
      dirty: false,
      inventory: Keyword.get(opts, :inventory, Inventory),
      scan: Keyword.get(opts, :scan, &Discovery.scan/0),
      slots: Keyword.get(opts, :slots, Hardware.physical_slots())
    }

    send(self(), :poll)
    {:ok, state}
  end

  @impl true
  def handle_info(:refresh, state), do: {:noreply, schedule(state, 0)}

  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, 5000)
    {:noreply, state |> subscribe() |> schedule(0)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{refs: refs} = state) when is_map_key(refs, ref) do
    {:noreply, schedule(%{state | refs: Map.delete(refs, ref)}, 100)}
  end

  def handle_info(%PropertyTable.Event{property: path} = event, state) do
    if Enum.any?(path, &Regex.match?(~r/^usb\d+$/, &1)) do
      remove(event, state)
      {:noreply, schedule(state, 100)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:run, token}, %{timer: token, task: nil} = state) do
    {:noreply, start_scan(%{state | timer: nil})}
  end

  def handle_info({:run, token}, %{timer: token} = state),
    do: {:noreply, %{state | dirty: true, timer: nil}}

  def handle_info({ref, result}, %{task: {ref, generation, started}} = state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    deliver(state.owner, {:scan, generation, started, result})
    {:noreply, finished(state)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{task: {ref, generation, started}} = state) do
    deliver(state.owner, {:scan, generation, started, {:error, :scan_failed}})
    {:noreply, finished(state)}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp finished(state) do
    next = %{state | task: nil, dirty: false}
    if state.dirty, do: schedule(next, 0), else: next
  end

  defp start_scan(state) do
    owner = GenServer.whereis(state.inventory)

    case owner && Inventory.snapshot(owner) do
      {:ok, %{generation: g}} ->
        scan = state.scan
        # An unplug during enumeration can be delivered after the result.
        started = System.monotonic_time(:millisecond)
        task = Task.Supervisor.async_nolink(UniversalProxy.TaskSupervisor, scan)
        %{state | task: {task.ref, g, started}, owner: owner}

      _ ->
        state
    end
  catch
    :exit, _ -> state
  end

  defp schedule(state, delay) do
    if state.timer do
      state
    else
      token = make_ref()
      Process.send_after(self(), {:run, token}, delay)
      %{state | timer: token}
    end
  end

  defp subscribe(state) do
    Enum.reduce([NervesUEvent, NervesUEvent.UEvent], state, fn name, acc ->
      pid = Process.whereis(name)

      if pid && pid not in Map.values(acc.refs) do
        if name == NervesUEvent, do: NervesUEvent.subscribe(["devices"])
        put_in(acc, [:refs, Process.monitor(pid)], pid)
      else
        acc
      end
    end)
  rescue
    ArgumentError -> state
  catch
    :exit, _ -> state
  end

  defp remove(
         %{
           value: nil,
           previous_value: %{
             "subsystem" => "usb",
             "devtype" => "usb_device",
             "product" => product
           },
           property: path,
           timestamp: ts
         },
         state
       ) do
    bus = List.last(path)

    with true <- Regex.match?(~r/^\d+-\d+(?:\.\d+)*$/, bus),
         [v, p | _] <- String.split(product, "/"),
         {vid, ""} <- Integer.parse(v, 16),
         {pid, ""} <- Integer.parse(p, 16),
         slot when is_binary(slot) <- USB.canonical(bus, state.slots) do
      deliver(
        state.inventory,
        {:branch_removed, slot, bus, {vid, pid},
         System.convert_time_unit(ts, :native, :millisecond)}
      )
    end
  end

  defp remove(_, _), do: :ignore

  defp deliver(server, message) do
    if pid = GenServer.whereis(server), do: send(pid, message)
  end
end
