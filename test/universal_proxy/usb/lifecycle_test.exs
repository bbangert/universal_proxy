defmodule UniversalProxy.USB.LifecycleTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.USB.{Inventory, Lifecycle, Store}
  @device %{model: {1, 2}, name: "Test", functions: [:output]}
  @scan {:complete, %{"1-1" => {1, 2}}, %{"1-1" => @device}}
  @empty {:complete, %{}, %{}}

  @tag :tmp_dir
  test "unplug while a failed attachment sync recovers does not block future scans", %{
    tmp_dir: dir
  } do
    sync = fn table ->
      if Process.put(:failed_once, true), do: :dets.sync(table), else: {:error, :enospc}
    end

    store =
      start_supervised!(
        {Store, name: nil, table: __MODULE__, path: Path.join(dir, "usb"), sync: sync}
      )

    pid = start_supervised!({Inventory, name: nil, store: store})
    send(pid, {:scan, 0, 10, @scan})
    assert {:ok, %{live: live}} = Inventory.snapshot(pid)
    assert live == %{}
    assert {:error, :unavailable} = Store.read(store)
    send(pid, {:branch_removed, "1-1", "1-1", {1, 2}, 15})
    assert :sys.get_state(pid).pending.durable.active == %{}

    timer = :sys.get_state(store).reopen
    Process.cancel_timer(timer)
    send(store, {:timeout, timer, :reopen})
    assert {:ok, %{active: %{"1-1" => %{id: 0x80000000}}}} = Store.read(store)
    send(pid, :retry)
    {:ok, state} = Inventory.snapshot(pid)
    assert {:ok, %{active: active, high: 0x80000000}} = Store.read(store)
    assert active == %{}
    send(pid, {:scan, state.generation, 20, @scan})
    assert {:ok, %{durable: %{active: %{"1-1" => %{id: 0x80000001}}}}} = Inventory.snapshot(pid)
  end

  @tag :tmp_dir
  test "unplug during first discovery wins in either delivery order", %{tmp_dir: dir} do
    store = start_supervised!({Store, name: nil, table: __MODULE__, path: Path.join(dir, "usb")})
    pid = start_supervised!({Inventory, name: nil, store: store, clock: fn -> 100 end})
    send(pid, {:branch_removed, "1-1", "1-1", {1, 2}, 15})
    send(pid, {:scan, 0, 10, @scan})
    {:ok, first} = Inventory.snapshot(pid)
    assert first.durable.high == 0
    assert first.live == %{}

    send(pid, {:scan, first.generation, 20, @scan})
    send(pid, {:branch_removed, "1-1", "1-1", {1, 2}, 25})
    {:ok, second} = Inventory.snapshot(pid)
    assert second.durable.high == 0x80000000
    assert second.durable.active == %{}
    assert second.live == %{}
  end

  @tag :tmp_dir
  test "a removal is durable before the next scan and invalidates old results", %{tmp_dir: dir} do
    store =
      start_supervised!({Store, name: nil, table: __MODULE__, path: Path.join(dir, "store")})

    pid =
      start_supervised!({Inventory, name: nil, store: store, clock: fn -> 10 end, startup_ms: 50})

    send(pid, {:scan, 0, 10, @scan})
    {:ok, s} = Inventory.snapshot(pid)
    assert s.live["1-1"].revision == 0x80000000
    send(pid, {:remove, "1-1", {1, 2}, 11})
    send(pid, {:scan, 1, 10, @scan})
    assert {:ok, %{live: live}} = Inventory.snapshot(pid)
    assert live == %{}
    assert {:ok, %{active: active}} = Store.read(store)
    assert active == %{}
    send(pid, {:scan, 2, 10, @scan})
    {:ok, s} = Inventory.snapshot(pid)
    assert s.live["1-1"].revision == 0x80000001
  end

  @tag :tmp_dir
  test "default startup grace retains a late DAC until absence is confirmed", %{tmp_dir: dir} do
    store =
      start_supervised!({Store, name: nil, table: __MODULE__, path: Path.join(dir, "store")})

    {:ok, empty} = Store.read(store)
    {:ok, first} = Lifecycle.reconcile(Lifecycle.new(empty, 0), 0, @scan, 0)
    assert :ok = Store.commit(empty, first.durable, store)
    clock = start_supervised!({Agent, fn -> -30_000 end})

    pid =
      start_supervised!(
        {Inventory, name: nil, store: store, clock: fn -> Agent.get(clock, & &1) end}
      )

    scan = fn elapsed, result ->
      Agent.update(clock, fn _ -> elapsed - 30_000 end)
      {:ok, before} = Inventory.snapshot(pid)
      send(pid, {:scan, before.generation, elapsed - 30_000, result})
      {:ok, after_scan} = Inventory.snapshot(pid)
      after_scan.durable
    end

    assert scan.(0, @empty) == first.durable
    assert scan.(19_999, @empty) == first.durable
    assert scan.(20_000, {:error, :eio}) == first.durable
    assert scan.(20_001, @empty).active == %{}
    assert scan.(20_002, @scan).high == first.durable.high + 1
  end

  test "boot waits for complete observations and presence outlives drivers" do
    s = Lifecycle.new(%{active: %{}, high: 0}, 10)
    {:ok, s} = Lifecycle.reconcile(s, 0, @scan, 1)
    boot = Lifecycle.new(s.durable, 10)
    {:ok, s} = Lifecycle.reconcile(boot, 0, @empty, 9)
    {:ok, s} = Lifecycle.reconcile(s, 1, {:partial, %{}, %{}}, 10)
    assert s.durable == boot.durable
    {:ok, gone} = Lifecycle.reconcile(s, 2, @empty, 11)
    assert gone.durable.active == %{}
    {:ok, present} = Lifecycle.reconcile(s, 2, {:complete, %{"1-1" => {1, 2}}, %{}}, 11)
    assert present.durable == boot.durable
    assert present.live == %{}
  end

  defp initial do
    {:ok, s} = Lifecycle.reconcile(Lifecycle.new(%{active: %{}, high: 0}, 10), 0, @scan, 1)
    s
  end

  test "a missed identical swap keeps the ID, a recorded swap does not" do
    s = initial()
    changed = Map.merge(@device, %{serial: "duplicate", devnum: 99})
    scan = {:complete, %{"1-1" => {1, 2}}, %{"1-1" => changed}}
    {:ok, same} = Lifecycle.reconcile(s, s.generation, scan, 2)
    assert same.durable == s.durable
    gone = Lifecycle.remove(same, "1-1", {1, 2}, 3)
    {:ok, next} = Lifecycle.reconcile(gone, gone.generation, scan, 4)
    assert next.durable.high == s.durable.high + 1
    assert Lifecycle.remove(next, "1-1", {1, 2}, 3) == next
    {:ok, failed} = Lifecycle.reconcile(next, next.generation, {:error, :eio}, 5)
    assert failed.durable == next.durable
    assert failed.live == %{}
  end

  test "known reset denies writes, rejects stale tokens and expires at the boundary" do
    s = initial()
    reset = Lifecycle.begin_reset(s, "1-1", :token, 10) |> Lifecycle.remove("1-1", {1, 2}, 3)
    assert reset.live == %{}
    assert Lifecycle.finish_reset(reset, "1-1", :other, :ok, 9) == reset
    done = Lifecycle.finish_reset(reset, "1-1", :token, :ok, 9)
    {:ok, back} = Lifecycle.reconcile(done, done.generation, @scan, 10)
    assert back.durable == s.durable
    assert Lifecycle.finish_reset(reset, "1-1", :token, :ok, 10).durable.active == %{}
    other = {:complete, %{"1-1" => {3, 4}}, %{"1-1" => %{@device | model: {3, 4}}}}
    {:ok, next} = Lifecycle.reconcile(reset, reset.generation, other, 5)
    assert next.durable.high == s.durable.high + 1
    assert next.recovery == %{}
  end

  test "only the removed path loses its descendants" do
    hub = %{
      model: {2, 2},
      name: "Hub",
      hub: true,
      paths: ["1-1", "2-1"],
      models: %{"1-1" => {1, 1}, "2-1" => {2, 2}}
    }

    rows = %{"1-1" => hub, "1-1.1" => Map.put(@device, :paths, ["2-1.1"])}
    scan = {:complete, %{"1-1" => hub.model, "1-1.1" => @device.model}, rows}
    {:ok, s} = Lifecycle.reconcile(Lifecycle.new(%{active: %{}, high: 0}, 0), 0, scan, 1)
    next = Lifecycle.remove_branch(s, "1-1", "2-1", {2, 2}, 2)
    assert Map.keys(next.durable.active) == ["1-1"]
    other = %{hub | model: {1, 1}, paths: ["1-1"], models: %{"1-1" => {1, 1}}}

    {:ok, remaining} =
      Lifecycle.reconcile(
        next,
        next.generation,
        {:complete, %{"1-1" => other.model}, %{"1-1" => other}},
        3
      )

    assert remaining.durable == next.durable
    assert Lifecycle.remove_branch(remaining, "1-1", "1-1", {1, 1}, 4).durable.active == %{}
  end

  test "listener loss schedules reconciliation and only device events detach" do
    alias UniversalProxy.USB.Watcher
    ref = make_ref()
    state = %{refs: %{ref => self()}, timer: nil, inventory: self(), slots: nil}

    assert {:noreply, %{refs: refs, timer: timer} = next} =
             Watcher.handle_info({:DOWN, ref, :process, self(), :normal}, state)

    assert refs == %{}
    assert is_reference(timer)

    event = %PropertyTable.Event{
      property: ["devices", "usb1", "1-1"],
      timestamp: System.monotonic_time(),
      previous_value: %{"subsystem" => "usb", "devtype" => "usb_device", "product" => "1/2/00"}
    }

    Watcher.handle_info(%{event | value: event.previous_value}, next)

    Watcher.handle_info(
      %{event | previous_value: Map.delete(event.previous_value, "subsystem")},
      next
    )

    Watcher.handle_info(%{event | property: event.property ++ ["1-1:1.0"]}, next)
    refute_received {:branch_removed, _, _, _, _}
    Watcher.handle_info(event, next)
    assert_received {:branch_removed, "1-1", "1-1", {1, 2}, _}
  end

  @tag :tmp_dir
  test "polling never persists readings, and driver loss invalidates queued writes", %{
    tmp_dir: dir
  } do
    parent = self()

    sync = fn table ->
      send(parent, :synced)
      :dets.sync(table)
    end

    store =
      start_supervised!(
        {Store, name: nil, table: __MODULE__, path: Path.join(dir, "usb"), sync: sync}
      )

    pid = start_supervised!({Inventory, name: nil, store: store})
    send(pid, {:scan, 0, 10, @scan})
    {:ok, s} = Inventory.snapshot(pid)
    assert_received :synced
    for gen <- 1..20, do: send(pid, {:scan, gen, 10, @scan})
    assert {:ok, %{generation: 21}} = Inventory.snapshot(pid)
    send(pid, {:scan, 21, 10, {:error, :io}})
    send(pid, {:scan, 22, 10, @scan})
    {:ok, after_gap} = Inventory.snapshot(pid)
    assert after_gap.durable == s.durable
    refute after_gap.live["1-1"].revision == s.live["1-1"].revision
    refute_received :synced
  end
end
