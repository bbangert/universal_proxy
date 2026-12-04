defmodule UniversalProxy.LedStream.ReceiversTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @moduletag :capture_log
  @moduletag :tmp_dir

  alias UniversalProxy.LedStream.{Ddp, E131, Hub, Receiver, Receivers, Store}
  alias UniversalProxy.LedStream.Receivers.Manager

  defmodule FakeHub do
    def frame(rgb, pid) do
      send(pid, {:hub_frame, rgb})
      :ok
    end

    def terminated(pid) do
      send(pid, :hub_terminated)
      :ok
    end
  end

  # Answers fetch_settings/1 with whatever the test set, telling the
  # test (`:test`) of every read; `notify/1` broadcasts a settings change
  # like the real Store.
  defmodule StubStore do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])
    def set(server, reply), do: GenServer.call(server, {:set, reply})

    @impl true
    def init(opts),
      do: {:ok, %{reply: Keyword.get(opts, :reply, {:ok, Store.defaults()}), test: opts[:test]}}

    @impl true
    def handle_call(:fetch_settings, _from, state) do
      if state.test, do: send(state.test, :fetched)
      {:reply, state.reply, state}
    end

    def handle_call({:set, reply}, _from, state), do: {:reply, :ok, %{state | reply: reply}}
  end

  # A back end for the real Hub: snapshots answer at once, sends are
  # accepted (never answered), and every call is reported to the test.
  defmodule Backend do
    @behaviour UniversalProxy.LedStream.Backend

    @snapshot %{bulbs: %{"AA" => %{1 => true}}, dests: %{broadcast: ["AA"]}}

    @impl true
    def check_available({pid, tag}, _c) do
      send(pid, {tag, true})
      :ok
    end

    @impl true
    def subscribe(_c), do: :ok
    @impl true
    def availability(_message, _c), do: :ignore
    @impl true
    def dests(_c), do: []

    @impl true
    def snapshot(dests, {pid, tag}, c) do
      send(pid, {tag, {:ok, @snapshot}})
      tell(c, {:snapshot, dests})
    end

    @impl true
    def send(dest, _dps, _window, _notify, c) do
      tell(c, {:send, dest})
      {:ok, make_ref()}
    end

    @impl true
    def send_response(_message, _request, _c), do: :no_reply
    @impl true
    def abandon(_request, _c), do: :ok

    @impl true
    def restore(_snapshot, _reply_to, c) do
      tell(c, :restore)
      {:ok, nil}
    end

    @impl true
    def cancel_restore(_reply_to, _c), do: :ok
    @impl true
    def keepalive(_c), do: :ok
    @impl true
    def streaming(_overlay, _c), do: :ok

    defp tell(c, message) do
      Kernel.send(c.test, {:backend, message})
      :ok
    end
  end

  @loopback {127, 0, 0, 1}
  @terminate 0x40

  setup %{tmp_dir: tmp_dir} do
    pubsub = :"led_rx_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub})

    store =
      start_supervised!(
        {Store,
         name: nil,
         table: :"led_rx_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "led.dets"),
         pubsub: pubsub}
      )

    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, 1_000_000)
    %{store: store, pubsub: pubsub, clock: clock}
  end

  # Timers reported to the test instead of armed: the test fires them.
  defp timers do
    test = self()

    fn _pid, message, ms ->
      send(test, {:timer, message, ms})
      make_ref()
    end
  end

  defp manager_opts(ctx, opts) do
    defaults = [
      name: nil,
      store: ctx.store,
      pubsub: ctx.pubsub,
      hub: {FakeHub, self()},
      clock: fn -> :atomics.get(ctx.clock, 1) end,
      send_after: timers(),
      receiver_opts: %{
        ddp: [port: 0, ip: @loopback],
        e131: [port: 0, ip: @loopback, interfaces: fn -> [] end]
      }
    ]

    Keyword.merge(defaults, opts)
  end

  defp start_receivers(ctx, opts \\ []) do
    sup = start_supervised!({Receivers, manager_opts(ctx, opts)})
    {sup, manager(sup)}
  end

  defp manager(sup) do
    Enum.find_value(Supervisor.which_children(sup), fn
      {Manager, pid, :worker, _} when is_pid(pid) -> pid
      _ -> nil
    end)
  end

  # The manager sees the change before it answers (PubSub delivers the
  # notice to its mailbox before put_settings/2 returns).
  defp settings(ctx, manager, changes) do
    :ok = Store.put_settings(changes, ctx.store)
    status!(manager)
  end

  defp status!(manager) do
    {:ok, status} = Manager.status(manager)
    status
  end

  defp pixels(n), do: %{mode: :map, pixels: for(i <- 1..n, do: {:node, "bulb #{i}"})}

  defp notify(ctx),
    do:
      Phoenix.PubSub.broadcast(ctx.pubsub, Store.topic(), {:led_stream_store, :settings_changed})

  defp port(pid) do
    {:ok, %{port: port}} = Receiver.status(pid)
    port
  end

  defp sender do
    {:ok, socket} = :gen_udp.open(0, [:binary, ip: @loopback])
    on_exit(fn -> :gen_udp.close(socket) end)
    socket
  end

  defp advance(ctx, ms), do: :atomics.add(ctx.clock, 1, ms)

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
  end

  test "off by default; protocols follow the settings", ctx do
    {_sup, manager} = start_receivers(ctx)
    assert %{enabled?: false, settings_error: nil, receivers: receivers} = status!(manager)
    assert receivers == %{}

    status = settings(ctx, manager, %{enabled?: true})
    assert %{receivers: %{ddp: {:ok, _}, e131: {:ok, %{universes: [1]}}}} = status
    %{ddp: ddp} = Manager.receivers(manager)

    settings(ctx, manager, %{protocols: [:ddp]})
    assert %{ddp: ^ddp} = receivers = Manager.receivers(manager)
    refute Map.has_key?(receivers, :e131)

    settings(ctx, manager, %{enabled?: false})
    assert Manager.receivers(manager) == %{}
    refute Process.alive?(ddp)
  end

  test "both receivers get the manager's one claim", ctx do
    {_sup, manager} = start_receivers(ctx)
    settings(ctx, manager, %{enabled?: true})
    %{ddp: ddp, e131: e131} = Manager.receivers(manager)
    %{claim: claim} = :sys.get_state(manager)
    assert %{claim: ^claim} = :sys.get_state(ddp)
    assert %{claim: ^claim} = :sys.get_state(e131)
  end

  test "pixel-map edits restart the E1.31 receiver once, after the debounce", ctx do
    {_sup, manager} = start_receivers(ctx, debounce_ms: 500)
    settings(ctx, manager, %{enabled?: true, protocols: [:e131]})
    %{e131: before} = Manager.receivers(manager)

    settings(ctx, manager, %{pixel_map: pixels(171)})
    assert_receive {:timer, {:reconcile, first}, 500}, 1_000
    settings(ctx, manager, %{pixel_map: pixels(172)})
    assert_receive {:timer, {:reconcile, last}, 500}, 1_000
    assert %{e131: ^before} = Manager.receivers(manager)

    # Only the last edit's timer counts.
    send(manager, {:reconcile, first})
    assert %{e131: ^before} = Manager.receivers(manager)
    send(manager, {:reconcile, last})
    %{e131: now} = Manager.receivers(manager)
    assert now != before
    assert {:ok, %{universes: [1, 2], counters: %{received: 0}}} = Receiver.status(now)
  end

  test "other settings changes can't put a restart off past max_debounce_ms", ctx do
    {_sup, manager} = start_receivers(ctx, debounce_ms: 500, max_debounce_ms: 1_200)
    settings(ctx, manager, %{enabled?: true, protocols: [:e131]})
    %{e131: before} = Manager.receivers(manager)

    settings(ctx, manager, %{pixel_map: pixels(171)})
    assert_receive {:timer, {:reconcile, _}, 500}, 1_000

    # Changes to settings the receivers don't use, while it waits.
    for {silence, delay} <- [{3_000, 500}, {3_500, 400}, {4_000, 0}] do
      advance(ctx, 400)
      settings(ctx, manager, %{silence_ms: silence})
      assert_receive {:timer, {:reconcile, _}, ^delay}, 1_000
    end

    send(manager, {:reconcile, :sys.get_state(manager).debounce})
    %{e131: now} = Manager.receivers(manager)
    assert now != before
  end

  test "an allowlist change restarts the receivers after the debounce", ctx do
    {_sup, manager} = start_receivers(ctx)
    settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
    %{ddp: before} = Manager.receivers(manager)

    settings(ctx, manager, %{allowed_sources: ["10.0.0.0/8"]})
    assert_receive {:timer, {:reconcile, ref}, 1_000}, 1_000
    assert %{ddp: ^before} = Manager.receivers(manager)

    send(manager, {:reconcile, ref})
    %{ddp: now} = Manager.receivers(manager)
    assert now != before
  end

  test "switching off ends the stream the receiver was feeding", ctx do
    {_sup, manager} = start_receivers(ctx)
    settings(ctx, manager, %{enabled?: true})
    %{e131: e131} = Manager.receivers(manager)

    :ok = :gen_udp.send(sender(), @loopback, port(e131), E131.build(<<1, 2, 3>>, seq: 1))
    assert_receive {:hub_frame, <<1, 2, 3>>}, 1_000

    settings(ctx, manager, %{protocols: [:ddp]})
    assert_receive :hub_terminated, 1_000
    settings(ctx, manager, %{enabled?: false})
    # The stop is synchronous (terminate_child returns after the
    # receiver's terminate/2): anything it sent is already here.
    refute_received :hub_terminated
  end

  test "a PubSub not running at start is subscribed to later", ctx do
    pubsub = :"led_rx_late_pubsub_#{System.unique_integer([:positive])}"
    {_sup, manager} = start_receivers(ctx, pubsub: pubsub)
    assert_receive {:timer, :resubscribe, 1_000}, 1_000

    send(manager, :resubscribe)
    assert_receive {:timer, :resubscribe, 1_000}, 1_000

    start_supervised!({Phoenix.PubSub, name: pubsub}, id: :late_pubsub)
    :ok = Store.put_settings(%{enabled?: true, protocols: [:ddp]}, ctx.store)
    # The change was broadcast on the other PubSub: only the re-read
    # after subscribing picks it up.
    send(manager, :resubscribe)
    assert %{ddp: _} = Manager.receivers(manager)
    refute_received {:timer, :resubscribe, _}

    # A stray retry once subscribed doesn't subscribe a second time.
    send(manager, :resubscribe)
    _ = Manager.receivers(manager)
    assert [_] = Registry.lookup(pubsub, Store.topic())

    Phoenix.PubSub.broadcast(pubsub, Store.topic(), {:led_stream_store, :settings_changed})
    :ok = Store.put_settings(%{enabled?: false}, ctx.store)
    Phoenix.PubSub.broadcast(pubsub, Store.topic(), {:led_stream_store, :settings_changed})
    assert Manager.receivers(manager) == %{}
  end

  # The subscription links the manager to the PubSub registry.
  test "a PubSub restart replaces the manager, which subscribes afresh", ctx do
    {sup, manager} = start_receivers(ctx)
    ref = Process.monitor(manager)
    registry = Process.whereis(ctx.pubsub)
    Process.exit(registry, :kill)
    assert_receive {:DOWN, ^ref, :process, ^manager, _}, 1_000

    # A manager started while the old registry was still going down goes
    # down with it too: the current one is looked up on every poll. One
    # started before the registry was back retries (the timers are the
    # test's: fired here until the subscription is in).
    manager2 =
      await(fn ->
        pid = manager(sup)

        if pid && pid != manager do
          send(pid, :resubscribe)
          _ = Manager.receivers(pid)
          subscribed?(ctx.pubsub, pid) && pid
        end
      end)

    assert Manager.receivers(manager2) == %{}

    :ok = Store.put_settings(%{enabled?: true, protocols: [:ddp]}, ctx.store)
    assert %{ddp: _} = Manager.receivers(manager2)
  end

  test "a busy manager's status says so, apart from a stopped one", ctx do
    {_sup, manager} = start_receivers(ctx)
    :ok = :sys.suspend(manager)
    assert Manager.status(manager, 50) == {:error, :timeout}
    :ok = :sys.resume(manager)
    assert {:ok, %{enabled?: false}} = Manager.status(manager)
    assert Manager.status(:no_such_manager) == {:error, :not_running}
  end

  # The WLED face asks this inside a 500 ms request deadline: only the
  # one receiver is asked, so a stalled E1.31 one can't hold DDP up.
  test "ready?/3 asks only the one receiver whether its socket is bound", ctx do
    {_sup, manager} = start_receivers(ctx)
    refute Receivers.ready?(:ddp, manager)

    settings(ctx, manager, %{enabled?: true})
    %{e131: e131} = Manager.receivers(manager)
    :ok = :sys.suspend(e131)

    {us, ready?} = :timer.tc(fn -> Receivers.ready?(:ddp, manager, 200) end)
    :ok = :sys.resume(e131)
    assert ready?
    assert us < 200_000

    assert Receivers.ready?(:e131, manager)

    :ok = :sys.suspend(manager)
    refute Receivers.ready?(:ddp, manager, 50)
    :ok = :sys.resume(manager)
    refute Receivers.ready?(:ddp, :no_such_manager)
  end

  test "unknown monitors and stale restarts change nothing", ctx do
    {_sup, manager} = start_receivers(ctx)
    settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
    %{ddp: ddp} = Manager.receivers(manager)

    send(manager, {:DOWN, make_ref(), :process, self(), :normal})
    send(manager, {:restart, :ddp, make_ref()})
    assert Manager.receivers(manager) == %{ddp: ddp}
    refute_received {:timer, {:restart, _, _}, _}
  end

  test "a manager whose supervisor runs no receivers' supervisor exits" do
    Process.flag(:trap_exit, true)
    {:ok, empty} = Supervisor.start_link([], strategy: :one_for_one)
    {:ok, pid} = Manager.start_link(supervisor: empty, name: nil, send_after: timers())
    assert_receive {:EXIT, ^pid, :no_dynamic_supervisor}, 1_000
  end

  describe "restarts" do
    test "a killed receiver's stream is ended, and the receiver restarted", ctx do
      {_sup, manager} = start_receivers(ctx)
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
      %{ddp: ddp} = Manager.receivers(manager)

      :ok = :gen_udp.send(sender(), @loopback, port(ddp), Ddp.build(<<9, 9, 9>>))
      assert_receive {:hub_frame, <<9, 9, 9>>}, 1_000

      kill(ddp)
      assert_receive :hub_terminated, 1_000
      assert_receive {:timer, {:restart, :ddp, ref}, 1_000}, 1_000
      assert Manager.receivers(manager) == %{}

      send(manager, {:restart, :ddp, ref})
      assert %{ddp: restarted} = Manager.receivers(manager)
      assert restarted != ddp

      :ok = :gen_udp.send(sender(), @loopback, port(restarted), Ddp.build(<<7, 7, 7>>))
      assert_receive {:hub_frame, <<7, 7, 7>>}, 1_000
    end

    test "the backoff doubles, and starts over once a receiver stayed up", ctx do
      {_sup, manager} = start_receivers(ctx, restart_ms: 10, max_restart_ms: 40, stable_ms: 5_000)
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})

      for delay <- [10, 20, 40, 40] do
        %{ddp: ddp} = Manager.receivers(manager)
        kill(ddp)
        assert_receive {:timer, {:restart, :ddp, ref}, ^delay}, 1_000
        send(manager, {:restart, :ddp, ref})
      end

      %{ddp: ddp} = Manager.receivers(manager)
      advance(ctx, 5_000)
      kill(ddp)
      assert_receive {:timer, {:restart, :ddp, _ref}, 10}, 1_000
    end

    test "a settings change doesn't cut a pending restart short", ctx do
      {_sup, manager} = start_receivers(ctx)
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
      %{ddp: ddp} = Manager.receivers(manager)
      kill(ddp)
      assert_receive {:timer, {:restart, :ddp, ref}, 1_000}, 1_000

      settings(ctx, manager, %{protocols: [:ddp, :e131]})
      assert %{e131: _} = receivers = Manager.receivers(manager)
      refute Map.has_key?(receivers, :ddp)
      assert %{restarts: %{ddp: %{ref: ^ref}}} = :sys.get_state(manager)

      send(manager, {:restart, :ddp, ref})
      assert %{ddp: _, e131: _} = Manager.receivers(manager)
    end

    test "a receiver that doesn't start is retried with the backoff", ctx do
      bad = %{ddp: [port: 0, ip: @loopback, arbiter: [rate: 0]]}
      {_sup, manager} = start_receivers(ctx, receiver_opts: bad, restart_ms: 10)
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
      assert_receive {:timer, {:restart, :ddp, ref}, 10}, 1_000
      assert Manager.receivers(manager) == %{}

      send(manager, {:restart, :ddp, ref})
      assert_receive {:timer, {:restart, :ddp, _ref}, 20}, 1_000
    end

    test "a protocol switched off forgets its pending restart", ctx do
      {_sup, manager} = start_receivers(ctx)
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
      %{ddp: ddp} = Manager.receivers(manager)
      kill(ddp)
      assert_receive {:timer, {:restart, :ddp, ref}, 1_000}, 1_000

      settings(ctx, manager, %{enabled?: false})
      settings(ctx, manager, %{enabled?: true})
      assert %{ddp: started} = Manager.receivers(manager)

      # The old timer, firing late, starts nothing more.
      send(manager, {:restart, :ddp, ref})
      assert Manager.receivers(manager) == %{ddp: started}
    end

    test "a manager crash loop that spends the budget is logged at error", ctx do
      sup = start_supervised!({Receivers, manager_opts(ctx, [])}, restart: :temporary)
      sup_ref = Process.monitor(sup)

      log =
        capture_log(fn ->
          for _ <- 1..6 do
            old = await(fn -> manager(sup) end)
            # No such call: the manager crashes in a callback.
            catch_exit(GenServer.call(old, :no_such_call))
            await(fn -> not Process.alive?(sup) or ((pid = manager(sup)) && pid != old) end)
          end

          assert_receive {:DOWN, ^sup_ref, :process, ^sup, :shutdown}, 5_000
        end)

      assert [_, _] = String.split(log, "the manager crashed 6 times within 60 s")
      assert log =~ "the receivers stay off until the Store or the Hub restarts"
    end

    test "a manager crash stops the receivers with it, then starts them again", ctx do
      {sup, manager} = start_receivers(ctx)
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
      %{ddp: ddp} = Manager.receivers(manager)
      :ok = :gen_udp.send(sender(), @loopback, port(ddp), Ddp.build(<<5, 5, 5>>))
      assert_receive {:hub_frame, <<5, 5, 5>>}, 1_000

      ref = Process.monitor(ddp)
      Process.exit(manager, :kill)
      assert_receive {:DOWN, ^ref, :process, ^ddp, _}, 1_000
      assert_receive :hub_terminated, 1_000

      manager2 = await(fn -> (pid = manager(sup)) && pid != manager && pid end)
      assert %{receivers: %{ddp: {:ok, _}}} = status!(manager2)
    end
  end

  describe "settings that can't be read" do
    setup do
      name = :"led_rx_stub_#{System.unique_integer([:positive])}"
      start_supervised!({StubStore, name: name, test: self()})
      %{stub: name}
    end

    test "nothing starts; the read is retried with a backoff until it works", ctx do
      StubStore.set(ctx.stub, {:error, :unavailable})

      {_sup, manager} =
        start_receivers(ctx, store: ctx.stub, settings_retry_ms: 10, max_settings_retry_ms: 40)

      for delay <- [10, 20, 40, 40] do
        assert_receive {:timer, {:read_settings, ref}, ^delay}, 1_000
        send(manager, {:read_settings, ref})
      end

      assert_receive {:timer, {:read_settings, ref}, 40}, 1_000
      assert %{settings_error: :unavailable, receivers: receivers} = status!(manager)
      assert receivers == %{}

      # The Store recovers without a broadcast: the retry brings them up.
      StubStore.set(ctx.stub, {:ok, %{Store.defaults() | enabled?: true}})
      send(manager, {:read_settings, ref})

      assert %{settings_error: nil, receivers: %{ddp: {:ok, _}, e131: {:ok, _}}} =
               status!(manager)
    end

    test "a good read cancels the pending retry", ctx do
      {_sup, manager} = start_receivers(ctx, store: ctx.stub)
      assert_receive :fetched, 1_000

      StubStore.set(ctx.stub, {:error, :timeout})
      notify(ctx)
      assert_receive {:timer, {:read_settings, ref}, 1_000}, 1_000
      assert_receive :fetched, 1_000

      StubStore.set(ctx.stub, {:ok, Store.defaults()})
      notify(ctx)
      assert_receive :fetched, 1_000

      # The retry armed before is no longer due.
      send(manager, {:read_settings, ref})
      _ = Manager.receivers(manager)
      refute_received :fetched
    end

    test "a late subscription doesn't read again while a read retry is pending", ctx do
      pubsub = :"led_rx_late_pubsub_#{System.unique_integer([:positive])}"
      StubStore.set(ctx.stub, {:error, :unavailable})
      {_sup, manager} = start_receivers(ctx, store: ctx.stub, pubsub: pubsub)
      assert_receive {:timer, :resubscribe, 1_000}, 1_000
      assert_receive {:timer, {:read_settings, _ref}, 1_000}, 1_000
      assert_receive :fetched, 1_000

      start_supervised!({Phoenix.PubSub, name: pubsub}, id: :late_pubsub)
      send(manager, :resubscribe)
      _ = Manager.receivers(manager)
      refute_received :fetched
      assert [_] = Registry.lookup(pubsub, Store.topic())
    end

    test "a pixel map that doesn't parse sizes the receivers for one pixel", ctx do
      StubStore.set(ctx.stub, {:ok, %{Store.defaults() | enabled?: true, pixel_map: :bogus}})
      {_sup, manager} = start_receivers(ctx, store: ctx.stub)
      %{ddp: ddp, e131: e131} = Manager.receivers(manager)
      assert %{max_bytes: 3} = :sys.get_state(ddp)
      assert {:ok, %{universes: [1]}} = Receiver.status(e131)
    end

    test "a failed read keeps the receivers that were running", ctx do
      StubStore.set(ctx.stub, {:ok, %{Store.defaults() | enabled?: true, protocols: [:ddp]}})
      {_sup, manager} = start_receivers(ctx, store: ctx.stub, settings_retry_ms: 10)
      %{ddp: ddp} = Manager.receivers(manager)

      StubStore.set(ctx.stub, {:error, :timeout})
      notify(ctx)
      assert_receive {:timer, {:read_settings, ref}, 10}, 1_000
      assert %{settings_error: :timeout, enabled?: true} = status!(manager)
      assert %{ddp: ^ddp} = Manager.receivers(manager)

      StubStore.set(ctx.stub, {:ok, %{Store.defaults() | enabled?: false}})
      send(manager, {:read_settings, ref})
      assert Manager.receivers(manager) == %{}
      refute Process.alive?(ddp)
    end

    # LedStream.Supervisor's shape: `:rest_for_one`, the Store before the
    # receivers.
    test "a manager crash loop takes only the receivers down, until the Store restarts", ctx do
      stub_name = :"#{ctx.stub}_root"
      opts = manager_opts(ctx, store: stub_name)

      root =
        start_supervised!(
          %{
            id: :root,
            type: :supervisor,
            start:
              {Supervisor, :start_link,
               [[{StubStore, name: stub_name}, {Receivers, opts}], [strategy: :rest_for_one]]}
          },
          id: :root
        )

      receivers = fn ->
        {Receivers, pid, _, _} = List.keyfind(Supervisor.which_children(root), Receivers, 0)
        pid
      end

      sup = receivers.()
      sup_ref = Process.monitor(sup)

      # Past 5 restarts in 60 s the receivers' supervisor gives up.
      for _ <- 1..6 do
        old = await(fn -> manager(sup) end)
        kill(old)
        await(fn -> not Process.alive?(sup) or ((pid = manager(sup)) && pid != old) end)
      end

      assert_receive {:DOWN, ^sup_ref, :process, ^sup, :shutdown}, 5_000
      # The root learns of it by its own EXIT: polled, not assumed.
      await(fn -> receivers.() == :undefined end)
      assert Process.alive?(root)
      stub = Process.whereis(stub_name)
      assert is_pid(stub)

      # A Store restart brings them back.
      kill(stub)
      sup2 = await(fn -> (pid = receivers.()) && is_pid(pid) && pid end)
      assert is_pid(await(fn -> manager(sup2) end))
    end
  end

  # The only test registering the default names (no LedStream subtree
  # runs on host).
  test "Receivers.status/2 serves the default-named manager", ctx do
    start_supervised!({Receivers, Keyword.delete(manager_opts(ctx, []), :name)})
    assert {:ok, %{enabled?: false, receivers: %{}}} = Receivers.status()
    assert is_pid(Process.whereis(Receivers))
    assert Receivers.status(:no_such_manager) == {:error, :not_running}
  end

  describe "with the real Hub" do
    setup ctx do
      # A stalled runner mustn't end the session between assertions.
      Store.put_settings(%{enabled?: false, silence_ms: 60_000}, ctx.store)

      # Frames go through the Hub's registered name (its intake table).
      hub = :"led_rx_hub_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Hub,
         name: hub,
         backend: {Backend, %{test: self()}},
         store: ctx.store,
         pubsub: ctx.pubsub,
         session_opts: [restore_grace_ms: 0]}
      )

      %{hub: hub}
    end

    test "frames stream to the bulbs; switching off restores them", ctx do
      {_sup, manager} = start_receivers(ctx, hub: {Hub, ctx.hub})
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
      %{ddp: ddp} = Manager.receivers(manager)

      :ok = :gen_udp.send(sender(), @loopback, port(ddp), Ddp.build(<<200, 0, 0>>))
      assert_receive {:backend, {:snapshot, [:broadcast]}}, 1_000
      assert_receive {:backend, {:send, :broadcast}}, 1_000
      assert %{phase: :streaming, stats: %{frames_in: 1}} = Hub.status(ctx.hub)

      settings(ctx, manager, %{enabled?: false})
      assert %{phase: :restoring} = Hub.status(ctx.hub)
      assert_receive {:backend, :restore}, 1_000
    end

    test "an E1.31 stream ends on its second terminate packet", ctx do
      {_sup, manager} = start_receivers(ctx, hub: {Hub, ctx.hub})
      settings(ctx, manager, %{enabled?: true, protocols: [:e131]})
      %{e131: e131} = Manager.receivers(manager)
      s = sender()
      put = fn packet -> :ok = :gen_udp.send(s, @loopback, port(e131), packet) end

      put.(E131.build(<<0, 0, 200>>, seq: 1))
      assert_receive {:backend, {:send, :broadcast}}, 1_000

      put.(E131.build(<<>>, seq: 2, options: @terminate))
      await(fn -> match?({:ok, %{counters: %{accepted: 2}}}, Receiver.status(e131)) end)
      assert {:ok, %{counters: %{terminated: 0}}} = Receiver.status(e131)
      assert %{phase: :streaming} = Hub.status(ctx.hub)

      put.(E131.build(<<>>, seq: 3, options: @terminate))
      await(fn -> match?({:ok, %{counters: %{terminated: 1}}}, Receiver.status(e131)) end)
      assert %{phase: :restoring} = Hub.status(ctx.hub)
      assert_receive {:backend, :restore}, 1_000
    end

    test "a killed receiver doesn't strand the session", ctx do
      {_sup, manager} = start_receivers(ctx, hub: {Hub, ctx.hub})
      settings(ctx, manager, %{enabled?: true, protocols: [:ddp]})
      %{ddp: ddp} = Manager.receivers(manager)

      :ok = :gen_udp.send(sender(), @loopback, port(ddp), Ddp.build(<<0, 200, 0>>))
      assert_receive {:backend, {:send, :broadcast}}, 1_000

      kill(ddp)
      # The manager had the same DOWN before this call.
      status!(manager)
      assert %{phase: :restoring} = Hub.status(ctx.hub)
      assert_receive {:backend, :restore}, 1_000
    end
  end

  # Polls `fun` (a supervisor restarting children on its own schedule)
  # until it returns a truthy value; 5 s at most, yielding between polls
  # so the restarts it waits on get the schedulers.
  defp await(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000

    case safe(fun) do
      value when value not in [nil, false] ->
        value

      _ ->
        if System.monotonic_time(:millisecond) > deadline, do: flunk("condition not met")

        receive do
        after
          5 -> :ok
        end

        await(fun, deadline)
    end
  end

  # Registry raises while it isn't (yet) running.
  defp subscribed?(pubsub, pid) do
    pubsub |> Registry.lookup(Store.topic()) |> Enum.any?(&match?({^pid, _}, &1))
  rescue
    ArgumentError -> false
  end

  defp safe(fun) do
    fun.()
  catch
    :exit, _ -> nil
  end
end
