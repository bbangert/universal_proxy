defmodule UniversalProxy.LedStream.SupervisorTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  alias UniversalProxy.LedStream.{Guard, Hub, Receivers, Store}
  alias UniversalProxy.LedStream.Supervisor, as: LedSupervisor

  test "off Bluetooth targets the subtree is not started" do
    assert LedSupervisor.start_link(enabled: false) == :ignore
  end

  test "Store, Hub and Receivers start rest_for_one: a restart takes what follows, only",
       %{tmp_dir: tmp_dir} do
    sup =
      start_supervised!(
        {LedSupervisor,
         enabled: true, store: [table: :led_sup_test, dets_path: Path.join(tmp_dir, "led.dets")]}
      )

    assert [
             {Receivers, _receivers, :supervisor, _},
             {Hub, hub, :worker, _},
             {Store, store, :worker, _}
           ] = Supervisor.which_children(sup)

    assert %{phase: :idle, mesh_up?: false} = Hub.status()

    ref = Process.monitor(hub)
    Process.exit(store, :kill)
    assert_receive {:DOWN, ^ref, :process, ^hub, _}, 1_000

    # The supervisor restarts Store, Hub and Receivers before it answers.
    assert [{Receivers, receivers2, _, _}, {Hub, hub2, _, _}, {Store, store2, _, _}] =
             Supervisor.which_children(sup)

    assert hub2 != hub
    assert %{phase: :idle} = Hub.status()

    # The Hub's restart leaves the Store alone (not :one_for_all) ...
    restart(sup, hub2)

    assert [{Receivers, receivers3, _, _}, {Hub, hub3, _, _}, {Store, ^store2, _, _}] =
             Supervisor.which_children(sup)

    assert hub3 != hub2
    assert receivers3 != receivers2

    # ... and the receivers' leaves the Hub alone.
    restart(sup, receivers3)

    assert [{Receivers, receivers4, _, _}, {Hub, ^hub3, _, _}, {Store, ^store2, _, _}] =
             Supervisor.which_children(sup)

    assert receivers4 != receivers3
  end

  # Kills a child and waits for its supervisor to have restarted it.
  defp restart(sup, pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    sync_sup(sup)
  end

  defp start_tree(tmp_dir) do
    start_supervised!(
      {LedSupervisor,
       enabled: true, store: [table: :led_sup_test, dets_path: Path.join(tmp_dir, "led.dets")]}
    )
  end

  test "the receivers supervisor can start unregistered" do
    {:ok, pid} = Receivers.start_link(name: nil)
    assert Process.whereis(Receivers) == nil
    Supervisor.stop(pid)
  end

  test "the subtree is a temporary child: it never draws on its parent's budget" do
    assert %{restart: :temporary, type: :supervisor} = LedSupervisor.child_spec([])
  end

  test "a restarted Hub restores the snapshot left in the Store", %{tmp_dir: tmp_dir} do
    start_tree(tmp_dir)

    snapshot = %{
      bulbs: %{"DC23530FB34A" => %{1 => true}},
      dests: %{:broadcast => ["DC23530FB34A"]}
    }

    :ok = Store.put_snapshot(snapshot, Store)

    hub = Process.whereis(Hub)
    ref = Process.monitor(hub)
    Process.exit(hub, :kill)
    assert_receive {:DOWN, ^ref, :process, ^hub, _}, 1_000

    assert_eventually(fn -> match?(%{phase: :restoring, recovered?: true}, Hub.status()) end)
  end

  test "a crash loop stops only the LED stream subtree", %{tmp_dir: tmp_dir} do
    sup = start_tree(tmp_dir)
    ref = Process.monitor(sup)
    crash_loop(sup)
    assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 1_000
    assert Process.whereis(Hub) == nil
  end

  # The application's shape: the subtree a temporary child of a root
  # supervisor, the Guard started after it.
  test "a subtree that gave up is started again by the Guard under its root", %{
    tmp_dir: tmp_dir
  } do
    opts = [
      enabled: true,
      store: [table: :led_sup_test, dets_path: Path.join(tmp_dir, "led.dets")]
    ]

    root =
      start_supervised!(%{
        id: :root,
        start:
          {Supervisor, :start_link, [[LedSupervisor.child_spec(opts)], [strategy: :one_for_one]]},
        type: :supervisor
      })

    start_supervised!(
      {Guard,
       name: nil, supervisor: root, child_spec: LedSupervisor.child_spec(opts), min_backoff_ms: 50}
    )

    sup = Process.whereis(LedSupervisor)
    ref = Process.monitor(sup)
    crash_loop(sup)
    assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 1_000
    assert Process.alive?(root)

    assert_eventually(fn ->
      match?(
        [{LedSupervisor, pid, :supervisor, _}] when pid != sup,
        Supervisor.which_children(root)
      )
    end)

    assert_eventually(fn -> match?(%{phase: :idle}, Hub.status()) end)
  end

  # Kills the Hub until the subtree's restart budget is spent.
  defp crash_loop(sup) do
    Enum.reduce_while(1..20, nil, fn _, _ ->
      case Process.whereis(Hub) do
        nil ->
          {:halt, nil}

        hub ->
          hub_ref = Process.monitor(hub)
          Process.exit(hub, :kill)
          assert_receive {:DOWN, ^hub_ref, :process, ^hub, _}, 1_000
          # Let the supervisor restart it (or give up) before the next kill.
          sync_sup(sup)
          {:cont, nil}
      end
    end)
  end

  defp sync_sup(sup) do
    :sys.get_state(sup)
  catch
    :exit, _ -> :ok
  end

  defp assert_eventually(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("condition never held")
      true -> Process.sleep(10) && assert_eventually(fun, deadline)
    end
  end
end
