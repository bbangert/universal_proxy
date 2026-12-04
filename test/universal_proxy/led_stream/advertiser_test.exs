defmodule UniversalProxy.LedStream.AdvertiserTest do
  # FakeMdns reports through the application env, so one test at a time.
  use ExUnit.Case, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  alias UniversalProxy.LedStream.{Advertiser, ReceiversStub, Store}

  # Reports every call to the test (`:test_pid`); the add answers
  # `:add_result` (default `:ok`), running `:on_add` (a fun) first; with
  # `:block_goodbye` set the goodbye never returns (a wedged MdnsLite).
  defmodule FakeMdns do
    def add_mdns_service(service) do
      if on_add = env(:on_add, nil), do: on_add.()
      record(:add, service, env(:add_result, :ok))
    end

    def remove_mdns_service(id), do: record(:remove, id, :ok)
    def announce_all, do: record(:announce_all, nil, :ok)

    def goodbye_service(id) do
      record(:goodbye, id, :ok)

      if env(:block_goodbye, false) do
        receive do
          :never -> :ok
        end
      end

      :ok
    end

    defp record(call, arg, result) do
      send(env(:test_pid, nil), {:mdns, call, arg})
      result
    end

    defp env(key, default), do: Application.get_env(:led_adv_fake_mdns, key, default)
  end

  # Answers fetch_settings/2 with whatever the test set, telling the test
  # of every read.
  defmodule StubStore do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def set(server, reply), do: GenServer.call(server, {:set, reply})

    @impl true
    def init(opts), do: {:ok, %{reply: Keyword.fetch!(opts, :reply), test: opts[:test]}}

    @impl true
    def handle_call(:fetch_settings, _from, state) do
      send(state.test, :fetched)
      {:reply, state.reply, state}
    end

    def handle_call({:set, reply}, _from, state), do: {:reply, :ok, %{state | reply: reply}}
  end

  @config %{name: "universal-proxy-07507f", mac: "b8:27:eb:07:50:7f"}
  @service %{
    id: :led_stream_wled,
    instance_name: "universal-proxy-07507f",
    protocol: "wled",
    transport: "tcp",
    port: 80,
    txt_payload: ["mac=b827eb07507f"]
  }
  @register [{:remove, :led_stream_wled}, {:add, @service}, {:announce_all, nil}]
  @withdraw [{:goodbye, :led_stream_wled}, {:remove, :led_stream_wled}]
  @on %{enabled?: true, protocols: [:ddp]}

  setup %{tmp_dir: tmp_dir} do
    Application.put_env(:led_adv_fake_mdns, :test_pid, self())

    on_exit(fn ->
      for key <- [:test_pid, :add_result, :block_goodbye, :on_add],
          do: Application.delete_env(:led_adv_fake_mdns, key)
    end)

    pubsub = :"led_adv_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub}, id: :pubsub)

    store =
      start_supervised!(
        {Store,
         name: nil,
         table: :"led_adv_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "led.dets"),
         pubsub: pubsub},
        id: :store
      )

    receivers = start_supervised!(ReceiversStub, id: :receivers)
    %{store: store, pubsub: pubsub, table: spawn_table(), receivers: receivers}
  end

  # Timers reported to the test instead of armed: the test fires them.
  defp timers do
    test = self()

    fn _pid, message, ms ->
      send(test, {:timer, message, ms})
      make_ref()
    end
  end

  defp start_advertiser!(ctx, opts \\ []) do
    table = ctx.table

    defaults = [
      name: nil,
      store: ctx.store,
      receivers: ctx.receivers,
      pubsub: ctx.pubsub,
      mdns_module: FakeMdns,
      config_fun: fn -> @config end,
      table_fun: fn -> table end,
      send_after: timers()
    ]

    {id, opts} = Keyword.pop(opts, :id, {:adv, System.unique_integer()})
    start_supervised!({Advertiser, Keyword.merge(defaults, opts)}, id: id)
  end

  # Starts the advertiser and consumes the silent cleanup its first read
  # makes when the face is off.
  defp start_off!(ctx, opts \\ []) do
    adv = start_advertiser!(ctx, opts)
    assert calls(2) == @withdraw
    adv
  end

  defp stub_store!(reply) do
    {:ok, stub} = StubStore.start_link(reply: reply, test: self())
    stub
  end

  defp fail_adds, do: Application.put_env(:led_adv_fake_mdns, :add_result, {:error, :not_up})
  defp put(ctx, changes), do: :ok = Store.put_settings(changes, ctx.store)

  # The next `n` recorded MdnsLite calls, in the order they were made.
  defp calls(n) do
    for _ <- 1..n do
      receive do
        {:mdns, call, arg} -> {call, arg}
      after
        1_000 -> flunk("expected #{n} mDNS calls, mailbox ran dry")
      end
    end
  end

  defp sync(pid), do: :sys.get_state(pid)

  defp spawn_table do
    pid = spawn(fn -> receive(do: (:never -> :ok)) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  describe "following the settings" do
    test "off at start: one silent cleanup of a killed predecessor's entry, then nothing",
         ctx do
      adv = start_advertiser!(ctx)
      assert calls(2) == @withdraw

      put(ctx, %{delay_ms: 100})
      sync(adv)
      refute_received {:mdns, _, _}
    end

    test "on at start: registered with the node name, port 80 and TXT mac", ctx do
      put(ctx, @on)
      start_advertiser!(ctx)
      assert calls(3) == @register
    end

    test "toggling enabled? registers and withdraws (goodbye before remove)", ctx do
      adv = start_off!(ctx)

      put(ctx, @on)
      assert calls(3) == @register

      # Other changes leave the advertisement alone.
      put(ctx, %{delay_ms: 100})
      sync(adv)
      refute_received {:mdns, _, _}

      put(ctx, %{enabled?: false})
      assert calls(2) == @withdraw

      put(ctx, %{enabled?: true})
      assert calls(3) == @register
    end

    # LedFx and xLights would stream DDP to a port nothing listens on.
    test "E1.31 alone is not advertised; adding or dropping DDP toggles it", ctx do
      put(ctx, %{enabled?: true, protocols: [:e131]})
      adv = start_off!(ctx)

      put(ctx, %{protocols: [:e131, :ddp]})
      assert calls(3) == @register

      put(ctx, %{protocols: [:e131]})
      assert calls(2) == @withdraw
      sync(adv)
      refute_received {:mdns, _, _}
    end

    test "the :port option" do
      assert %{port: 8080} = Advertiser.service(@config, 8080)
    end

    test "no MAC: no TXT entry; no name: MdnsLite's own" do
      assert %{txt_payload: []} = Advertiser.service(%{name: "x", mac: nil}, 80)
      assert %{instance_name: :unspecified} = Advertiser.service(%{name: nil, mac: nil}, 80)
    end

    test "the port reaches the service", ctx do
      put(ctx, @on)
      start_advertiser!(ctx, port: 8080)
      assert [{:remove, _}, {:add, %{port: 8080}}, {:announce_all, nil}] = calls(3)
    end
  end

  describe "the face's state: settings and the DDP receiver, rechecked" do
    test "an unreadable Store is down: cleanup, then a recheck every :recheck_ms", ctx do
      store = :"led_adv_missing_#{System.unique_integer([:positive])}"
      adv = start_off!(ctx, store: store, recheck_ms: 50)
      assert_receive {:timer, {:recheck, _} = r1, 50}, 1_000
      send(adv, r1)
      assert_receive {:timer, {:recheck, _}, 50}, 1_000
      sync(adv)
      refute_received {:mdns, _, _}

      # The Store comes up under that name: its change notice checks again.
      true = Process.register(ctx.store, store)
      put(ctx, @on)
      assert calls(3) == @register
    end

    # The controller answers 404 for unreadable settings: so is the
    # advertisement withdrawn, and back with the next good read.
    test "registered, then the settings unreadable: withdrawn at once, back on a good read",
         ctx do
      stub = stub_store!({:ok, Map.merge(Store.defaults(), @on)})
      adv = start_advertiser!(ctx, store: stub)
      assert calls(3) == @register

      :ok = StubStore.set(stub, {:error, :timeout})
      send(adv, {:led_stream_store, :settings_changed})
      assert calls(2) == @withdraw

      :ok = StubStore.set(stub, {:ok, Map.merge(Store.defaults(), @on)})
      send(adv, {:led_stream_store, :settings_changed})
      assert calls(3) == @register
    end

    # The receivers' supervisor gave up (settings still on), or the
    # socket isn't bound: found on the next recheck, either way.
    test "the DDP receiver gone or unbound: withdrawn on the recheck, back when it is", ctx do
      put(ctx, @on)
      adv = start_advertiser!(ctx)
      assert calls(3) == @register
      assert_receive {:timer, {:recheck, _} = r1, 5_000}, 1_000

      :ok = ReceiversStub.set_port(ctx.receivers, nil)
      send(adv, r1)
      assert calls(2) == @withdraw
      assert_receive {:timer, {:recheck, _} = r2, 5_000}, 1_000

      :ok = ReceiversStub.set_port(ctx.receivers, :none)
      send(adv, r2)
      assert_receive {:timer, {:recheck, _} = r3, 5_000}, 1_000
      sync(adv)
      refute_received {:mdns, _, _}

      :ok = ReceiversStub.set_port(ctx.receivers, 4048)
      send(adv, r3)
      assert calls(3) == @register
    end

    test "no receivers manager running: down", ctx do
      put(ctx, @on)
      start_off!(ctx, receivers: :no_such_manager)
    end

    test "a notice checks without arming another recheck; a stale recheck does nothing",
         ctx do
      stub = stub_store!({:ok, Store.defaults()})
      adv = start_off!(ctx, store: stub)
      assert_receive :fetched, 1_000
      assert_receive {:timer, {:recheck, _} = r1, 5_000}, 1_000

      send(adv, {:led_stream_store, :settings_changed})
      assert_receive :fetched, 1_000
      sync(adv)
      refute_received {:timer, _, _}

      send(adv, r1)
      assert_receive :fetched, 1_000
      assert_receive {:timer, {:recheck, _}, 5_000}, 1_000

      # r1 is spent: sent again it reads nothing.
      send(adv, r1)
      sync(adv)
      refute_received :fetched
      refute_received {:mdns, _, _}
    end
  end

  describe "registration" do
    test "a failed registration backs off, doubling to the cap, then succeeds", ctx do
      put(ctx, @on)
      fail_adds()
      adv = start_advertiser!(ctx, retry_ms: 100, max_retry_ms: 300)

      for delay <- [100, 200, 300, 300] do
        assert [{:remove, _}, {:add, _}] = calls(2)
        assert_receive {:timer, {:retry, _} = retry, ^delay}, 1_000
        send(adv, retry)
      end

      assert [{:remove, _}, {:add, _}] = calls(2)
      assert_receive {:timer, {:retry, _} = retry, 300}, 1_000

      Application.delete_env(:led_adv_fake_mdns, :add_result)
      send(adv, retry)
      assert calls(3) == @register
    end

    test "switched off with a retry pending: goodbye and remove (the add may have landed)",
         ctx do
      put(ctx, @on)
      fail_adds()
      start_advertiser!(ctx)
      assert [{:remove, _}, {:add, _}] = calls(2)
      assert_receive {:timer, {:retry, _}, 5_000}, 1_000

      put(ctx, %{enabled?: false})
      assert calls(2) == @withdraw
    end

    test "a stale retry after a withdraw registers nothing", ctx do
      put(ctx, @on)
      fail_adds()
      adv = start_advertiser!(ctx)
      assert [{:remove, _}, {:add, _}] = calls(2)
      assert_receive {:timer, {:retry, _} = retry, _}, 1_000

      put(ctx, %{enabled?: false})
      assert calls(2) == @withdraw

      send(adv, retry)
      sync(adv)
      refute_received {:mdns, _, _}
    end

    test "a raising or exiting config_fun backs off instead of crashing", ctx do
      put(ctx, @on)

      for bad <- [fn -> raise "no config" end, fn -> exit(:noproc) end] do
        adv = start_advertiser!(ctx, config_fun: bad)
        assert [{:remove, _}] = calls(1)
        assert_receive {:timer, {:retry, _}, 5_000}, 1_000
        assert Process.alive?(adv)
      end
    end
  end

  describe "the MdnsLite table owner" do
    defp table_agent(pid) do
      agent = start_supervised!({Agent, fn -> pid end}, id: :table_agent)
      {agent, fn -> Agent.get(agent, & &1) end}
    end

    test "restarted: the service is registered again at once", ctx do
      {agent, table_fun} = table_agent(ctx.table)
      put(ctx, @on)
      start_advertiser!(ctx, table_fun: table_fun)
      assert calls(3) == @register

      table2 = spawn_table()
      Agent.update(agent, fn _ -> table2 end)
      Process.exit(ctx.table, :kill)
      assert calls(3) == @register
    end

    for {label, replacement} <- [
          {"no replacement yet", :none},
          {"the lookup still names the dead owner", :dead},
          {"the replacement is dead already", :gone}
        ] do
      test "#{label}: backoff, then registered on the retry", ctx do
        {agent, table_fun} = table_agent(ctx.table)
        put(ctx, @on)
        adv = start_advertiser!(ctx, table_fun: table_fun)
        assert calls(3) == @register

        next =
          case unquote(replacement) do
            :none -> nil
            :dead -> ctx.table
            :gone -> dead_pid()
          end

        Agent.update(agent, fn _ -> next end)
        Process.exit(ctx.table, :kill)
        assert_receive {:timer, {:retry, _} = retry, 5_000}, 1_000
        sync(adv)
        refute_received {:mdns, _, _}

        table3 = spawn_table()
        Agent.update(agent, fn _ -> table3 end)
        send(adv, retry)
        assert calls(3) == @register
      end
    end

    test "gone right after the add: retried rather than lost", ctx do
      {agent, table_fun} = table_agent(nil)
      put(ctx, @on)
      adv = start_advertiser!(ctx, table_fun: table_fun)
      assert calls(3) == @register
      assert_receive {:timer, {:retry, _} = retry, 5_000}, 1_000

      Agent.update(agent, fn _ -> ctx.table end)
      send(adv, retry)
      assert calls(3) == @register
      sync(adv)
      refute_received {:timer, {:retry, _}, _}
    end

    # The owner replaced between the add and the lookup: the replacement
    # holds no registration, so it must not be the one watched.
    test "replaced during the add: retried against the replacement", ctx do
      {agent, table_fun} = table_agent(ctx.table)
      table2 = spawn_table()
      old = ctx.table

      Application.put_env(:led_adv_fake_mdns, :on_add, fn ->
        Application.delete_env(:led_adv_fake_mdns, :on_add)
        Agent.update(agent, fn _ -> table2 end)
        Process.exit(old, :kill)
      end)

      put(ctx, @on)
      adv = start_advertiser!(ctx, table_fun: table_fun)
      assert calls(3) == @register
      assert_receive {:timer, {:retry, _} = retry, 5_000}, 1_000

      send(adv, retry)
      assert calls(3) == @register
      sync(adv)
      refute_received {:timer, {:retry, _}, _}

      # Now watching the replacement: its restart re-registers.
      table3 = spawn_table()
      Agent.update(agent, fn _ -> table3 end)
      Process.exit(table2, :kill)
      assert calls(3) == @register
    end

    test "replaced during the add, the old owner still alive: retried too", ctx do
      {agent, table_fun} = table_agent(ctx.table)
      table2 = spawn_table()

      Application.put_env(:led_adv_fake_mdns, :on_add, fn ->
        Application.delete_env(:led_adv_fake_mdns, :on_add)
        Agent.update(agent, fn _ -> table2 end)
      end)

      put(ctx, @on)
      adv = start_advertiser!(ctx, table_fun: table_fun)
      assert calls(3) == @register
      assert_receive {:timer, {:retry, _} = retry, 5_000}, 1_000
      send(adv, retry)
      assert calls(3) == @register
    end

    test "a raising table_fun is no table", ctx do
      put(ctx, @on)
      adv = start_advertiser!(ctx, table_fun: fn -> raise "no table" end)
      assert calls(3) == @register
      assert_receive {:timer, {:retry, _}, 5_000}, 1_000
      assert Process.alive?(adv)
    end
  end

  describe "terminate" do
    test "registered: goodbye then remove", ctx do
      put(ctx, @on)
      start_advertiser!(ctx, id: :advertiser)
      assert calls(3) == @register

      :ok = stop_supervised(:advertiser)
      assert calls(2) == @withdraw
    end

    test "only a registration retry pending: goodbye then remove", ctx do
      put(ctx, @on)
      fail_adds()
      start_advertiser!(ctx, id: :advertiser)
      assert [{:remove, _}, {:add, _}] = calls(2)
      assert_receive {:timer, {:retry, _}, _}, 1_000

      :ok = stop_supervised(:advertiser)
      assert calls(2) == @withdraw
    end

    test "never registered: nothing to withdraw", ctx do
      start_off!(ctx, id: :advertiser)

      :ok = stop_supervised(:advertiser)
      refute_received {:mdns, _, _}
    end

    test "a wedged MdnsLite can't hold the shutdown past the withdraw budget", ctx do
      put(ctx, @on)
      adv = start_advertiser!(ctx, id: :advertiser, withdraw_timeout_ms: 50)
      assert calls(3) == @register
      Application.put_env(:led_adv_fake_mdns, :block_goodbye, true)

      ref = Process.monitor(adv)
      :ok = stop_supervised(:advertiser)
      # Its own terminate/2 ran to the end: not killed by the supervisor.
      assert_receive {:DOWN, ^ref, :process, ^adv, :shutdown}, 1_000
      assert [{:goodbye, _}] = calls(1)
    end
  end

  describe "the PubSub subscription" do
    test "a :resubscribe while subscribed does nothing", ctx do
      stub = stub_store!({:ok, Store.defaults()})
      adv = start_off!(ctx, store: stub, pubsub: ctx.pubsub)
      assert_receive :fetched, 1_000

      assert_receive {:timer, {:recheck, _}, _}, 1_000

      send(adv, :resubscribe)
      sync(adv)
      refute_received :fetched
      refute_received {:timer, _, _}
      assert [_] = Registry.lookup(ctx.pubsub, Store.topic())
    end

    test "a PubSub not running at start: one retry chain, then subscribed and re-read", ctx do
      pubsub = :"led_adv_late_#{System.unique_integer([:positive])}"
      stub = stub_store!({:ok, Store.defaults()})
      adv = start_off!(ctx, store: stub, pubsub: pubsub)
      assert_receive :fetched, 1_000
      assert_receive {:timer, :resubscribe, 1_000}, 1_000

      # An exit seen while that retry is pending arms no second one.
      send(adv, {:EXIT, self(), :killed})
      sync(adv)
      refute_received {:timer, :resubscribe, _}

      start_supervised!({Phoenix.PubSub, name: pubsub}, id: :late_pubsub)
      send(adv, :resubscribe)
      assert_receive :fetched, 1_000
      assert [_] = Registry.lookup(pubsub, Store.topic())
    end

    test "a PubSub restart is survived: resubscribed, the service kept", ctx do
      put(ctx, @on)
      adv = start_advertiser!(ctx)
      assert calls(3) == @register

      registry = Process.whereis(ctx.pubsub)
      ref = Process.monitor(registry)
      Process.exit(registry, :kill)
      assert_receive {:DOWN, ^ref, :process, ^registry, _}, 1_000
      assert_receive {:timer, :resubscribe, 1_000}, 1_000
      assert Process.alive?(adv)
      refute_received {:mdns, _, _}

      # Phoenix.PubSub's own supervisor restarts the registry, maybe more
      # than once (a new one can die starting while the old partitions are
      # still going down). Each retry the advertiser asked for is fired
      # until its subscription is in a registry that answers.
      await_subscribed(adv, ctx.pubsub)

      put(ctx, %{enabled?: false})
      assert calls(2) == @withdraw
    end
  end

  defp dead_pid do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    pid
  end

  # Fires the advertiser's retries (its timers are the test's) until it
  # is subscribed in the running registry: polled 5 ms apart, 5 s at most,
  # as no message signals the registry being back. While the registry is
  # down or restarting, a lookup raises ArgumentError: not yet.
  defp await_subscribed(adv, pubsub, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    send(adv, :resubscribe)
    sync(adv)

    cond do
      subscribed?(pubsub, adv) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the advertiser never resubscribed")

      true ->
        receive do
        after
          5 -> await_subscribed(adv, pubsub, deadline)
        end
    end
  end

  # The registry's supervisor answers only once all its partitions have
  # started (one dying mid-start never does), so a subscription then
  # found is in a registry that stays.
  defp subscribed?(pubsub, pid) do
    _ = Supervisor.count_children(pubsub)
    pubsub |> Registry.lookup(Store.topic()) |> Enum.any?(&match?({^pid, _}, &1))
  rescue
    ArgumentError -> false
  catch
    :exit, _ -> false
  end
end
