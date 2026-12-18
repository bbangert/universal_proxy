defmodule UniversalProxy.Audio.HomeAssistantPairingTest do
  # async: false — the Store's DETS table name is a fixed atom.
  use ExUnit.Case, async: false

  alias UniversalProxy.Audio.{HomeAssistantPairing, Store}
  alias UniversalProxy.Audio.Input

  @table :ha_pairing_test_store
  @input_table :ha_pairing_test_input_store
  @pubsub :ha_pairing_test_pubsub
  @key {"bcm2835 Headphones", nil, nil}
  @usb_key {"USB Audio", 0x1D6B, 0x0104}

  defmodule AudioServerStub do
    @moduledoc false
    # Answers `Audio.Server.get_output/2` (or, as an input server,
    # `Audio.Input.Server.get_input/2`) from a map of present devices.
    use GenServer

    def start_link(devices), do: GenServer.start_link(__MODULE__, devices)
    def set(pid, devices), do: GenServer.call(pid, {:set, devices})

    @impl true
    def init(devices), do: {:ok, devices}

    @impl true
    def handle_call({tag, key}, _from, devices) when tag in [:get_output, :get_input],
      do: {:reply, Map.fetch(devices, key), devices}

    def handle_call({:set, devices}, _from, _devices), do: {:reply, :ok, devices}
  end

  setup do
    path =
      Path.join(System.tmp_dir!(), "ha_pairing_test_#{System.unique_integer([:positive])}.dets")

    on_exit(fn -> File.rm(path) end)

    start_supervised!({Phoenix.PubSub, name: @pubsub})
    store = start_supervised!({Store, name: nil, table: @table, dets_path: path})

    audio =
      start_supervised!(
        {AudioServerStub,
         %{
           @key => %{key: @key, enabled: true, sendspin_client_id: "hp-id"},
           @usb_key => %{key: @usb_key, enabled: true, sendspin_client_id: nil}
         }}
      )

    input_path = path <> ".inputs"
    on_exit(fn -> File.rm(input_path) end)

    input_store =
      start_supervised!(
        {Input.Store, name: nil, table: @input_table, dets_path: input_path},
        id: :input_store
      )

    # Same key as the USB output: one device that is both player and source.
    input =
      start_supervised!(
        {AudioServerStub, %{@usb_key => %{key: @usb_key, friendly_name: "Line in"}}},
        id: :input_server
      )

    Phoenix.PubSub.subscribe(@pubsub, HomeAssistantPairing.topic())

    {:ok,
     store: store,
     audio: audio,
     input: input,
     input_store: input_store,
     path: path,
     espex: register_espex!(:espex_test)}
  end

  # Records the Espex calls; `results` (an Agent) scripts their replies.
  defp start_pairing!(ctx, opts \\ []) do
    test = self()
    results = start_supervised!({Agent, fn -> %{} end}, id: :results)

    reply = fn call ->
      Agent.get_and_update(results, fn r ->
        case Map.get(r, call, []) do
          [next | rest] -> {next, Map.put(r, call, rest)}
          [] -> {:ok, r}
        end
      end)
    end

    defaults = [
      name: nil,
      store: ctx.store,
      audio_server: ctx.audio,
      input_server: ctx.input,
      input_store: ctx.input_store,
      pubsub: @pubsub,
      espex_server: :espex_test,
      adapter: UniversalProxy.ESPHome.Sendspin,
      retry_ms: 10,
      update_adapters: fn server, changes ->
        send(test, {:update_adapters, server, changes})
        result(reply.(:update_adapters))
      end,
      disconnect_clients: fn server ->
        send(test, {:disconnect_clients, server})
        result(reply.(:disconnect_clients))
      end
    ]

    {drain?, opts} = Keyword.pop(opts, :drain, true)
    pid = start_supervised!({HomeAssistantPairing, Keyword.merge(defaults, opts)})

    # Its startup reconcile has run; its calls are dropped unless the test
    # is about them.
    sync(pid)
    if drain?, do: drain()

    {pid, results}
  end

  defp restart_pairing!(ctx, opts) do
    :ok = stop_supervised(HomeAssistantPairing)
    :ok = stop_supervised(:results)
    start_pairing!(ctx, opts)
  end

  # Stands in for a registered `Espex.Server` the process can monitor.
  defp register_espex!(name) do
    pid = spawn(fn -> receive(do: (:stop -> :ok)) end)
    Process.register(pid, name)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # Like the real call: fails on a server that is gone.
  defp registered_update(test) do
    fn server, changes ->
      send(test, {:update_adapters, server, changes})
      if is_pid(server) and Process.alive?(server), do: :ok, else: exit(:noproc)
    end
  end

  defp kill_and_wait(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  defp result(:exit), do: exit(:noproc)
  defp result(:raise), do: raise(ArgumentError, "unknown registry")
  defp result(other), do: other

  defp script(results, call, replies), do: Agent.update(results, &Map.put(&1, call, replies))

  defp sync(pid), do: :sys.get_state(pid)

  # Drops the messages of a setup step.
  defp drain do
    receive do
      {tag, _} when tag in [:disconnect_clients, :home_assistant_pairing] -> drain()
      {:update_adapters, _, _} -> drain()
    after
      0 -> :ok
    end
  end

  test "nothing is selected by default, and the start applies that", ctx do
    {pid, _} = start_pairing!(ctx, drain: false)

    assert HomeAssistantPairing.selection(pid) == {:ok, nil}
    refute HomeAssistantPairing.selected?(pid)
    # The update goes to the server's pid, the reconnect through its name.
    espex = ctx.espex
    assert_received {:update_adapters, ^espex, [sendspin: nil]}
    assert_received {:disconnect_clients, :espex_test}
  end

  describe "a selection that can't be loaded" do
    test "a Store read error is retried like a Store that is down", ctx do
      :ok =
        Store.put_home_assistant_pairing(ctx.store, %{
          kind: :output,
          key: @key,
          client_id: "hp-id",
          name: nil
        })

      # Truncating the file under the open table makes DETS reads fail.
      File.write!(ctx.path, "")

      ExUnit.CaptureLog.capture_log(fn ->
        {pid, _} = start_pairing!(ctx, drain: false)

        assert HomeAssistantPairing.selection(pid) == {:error, :unavailable}
        assert {:error, :unavailable} = HomeAssistantPairing.clear(pid)
        assert %{pending: :load, timer: timer} = sync(pid)
        assert is_reference(timer)
        refute_receive {:update_adapters, _, _}, 50
        refute_received {:disconnect_clients, _}
        assert %{pending: :load, loaded?: false} = sync(pid)
      end)
    end

    test "is not taken as none: nothing is applied until the load works", ctx do
      :ok =
        Store.put_home_assistant_pairing(ctx.store, %{
          kind: :output,
          key: @key,
          client_id: "hp-id",
          name: nil
        })

      :ok = stop_supervised(Store)

      # A Store that isn't running yet, under the name the process uses.
      {pid, _} = start_pairing!(ctx, store: :ha_pairing_late_store, drain: false)

      assert HomeAssistantPairing.selection(pid) == {:error, :unavailable}
      refute HomeAssistantPairing.selected?(pid)
      assert {:error, :unavailable} = HomeAssistantPairing.select(pid, :output, @usb_key)
      assert {:error, :unavailable} = HomeAssistantPairing.clear(pid)
      refute_receive {:update_adapters, _, _}, 50
      refute_received {:disconnect_clients, _}

      start_supervised!(
        {Store, name: :ha_pairing_late_store, table: @table, dets_path: ctx.path},
        id: :late_store
      )

      espex = ctx.espex
      assert_receive {:home_assistant_pairing, %{kind: :output, key: @key, name: nil}}, 2_000

      assert_receive {:update_adapters, ^espex, [sendspin: UniversalProxy.ESPHome.Sendspin]},
                     1_000

      assert_receive {:disconnect_clients, :espex_test}, 2_000

      assert HomeAssistantPairing.selection(pid) ==
               {:ok, %{kind: :output, key: @key, client_id: "hp-id", name: nil}}

      assert :ok = HomeAssistantPairing.clear(pid)
    end
  end

  test "selected? is false while the process is down" do
    refute HomeAssistantPairing.selected?(:no_such_ha_pairing)
  end

  test "selecting an output persists it with its client id and reconnects HA", ctx do
    {pid, _} = start_pairing!(ctx)

    assert :ok = HomeAssistantPairing.select(pid, :output, @key)

    assert HomeAssistantPairing.selection(pid) ==
             {:ok, %{kind: :output, key: @key, client_id: "hp-id", name: nil}}

    assert Store.get_home_assistant_pairing(ctx.store) ==
             {:ok, %{kind: :output, key: @key, client_id: "hp-id", name: nil}}

    assert_received {:home_assistant_pairing, %{kind: :output, key: @key, name: nil}}

    assert_received {:update_adapters, _espex, [sendspin: UniversalProxy.ESPHome.Sendspin]}

    assert_received {:disconnect_clients, :espex_test}
  end

  test "reselecting the selected output changes nothing", ctx do
    {pid, _} = start_pairing!(ctx)
    :ok = HomeAssistantPairing.select(pid, :output, @key)
    assert_received {:disconnect_clients, _}
    drain()

    assert :ok = HomeAssistantPairing.select(pid, :output, @key)
    refute_received {:home_assistant_pairing, _}
    refute_received {:update_adapters, _, _}
    refute_received {:disconnect_clients, _}
  end

  test "selecting another output replaces the selection", ctx do
    {pid, _} = start_pairing!(ctx)
    :ok = HomeAssistantPairing.select(pid, :output, @key)

    assert :ok = HomeAssistantPairing.select(pid, :output, @usb_key)

    assert HomeAssistantPairing.selection(pid) ==
             {:ok, %{kind: :output, key: @usb_key, client_id: nil, name: nil}}

    assert_received {:home_assistant_pairing, %{kind: :output, key: @usb_key, name: nil}}
  end

  test "an output that isn't present can't be selected", ctx do
    {pid, _} = start_pairing!(ctx)

    assert {:error, :not_found} = HomeAssistantPairing.select(pid, :output, {"Gone", nil, nil})
    assert HomeAssistantPairing.selection(pid) == {:ok, nil}
    refute_received {:update_adapters, _, _}
  end

  test "selecting while the audio server is down is :unavailable", ctx do
    {pid, _} = start_pairing!(ctx)
    :ok = stop_supervised(AudioServerStub)

    assert {:error, :unavailable} = HomeAssistantPairing.select(pid, :output, @key)
  end

  test "clearing unwires the adapter and reconnects HA", ctx do
    {pid, _} = start_pairing!(ctx)
    :ok = HomeAssistantPairing.select(pid, :output, @key)
    assert_received {:disconnect_clients, _}
    drain()

    assert :ok = HomeAssistantPairing.clear(pid)

    assert HomeAssistantPairing.selection(pid) == {:ok, nil}
    assert Store.get_home_assistant_pairing(ctx.store) == {:ok, nil}
    assert_received {:home_assistant_pairing, nil}
    assert_received {:update_adapters, _espex, [sendspin: nil]}
    assert_received {:disconnect_clients, :espex_test}

    # Already clear.
    assert :ok = HomeAssistantPairing.clear(pid)
    refute_received {:update_adapters, _, _}
  end

  test "the selection survives a restart and is applied again, then HA reconnected", ctx do
    {pid, _} = start_pairing!(ctx)
    :ok = HomeAssistantPairing.select(pid, :output, @key)
    drain()

    {pid, _} = restart_pairing!(ctx, drain: false)

    assert HomeAssistantPairing.selection(pid) ==
             {:ok, %{kind: :output, key: @key, client_id: "hp-id", name: nil}}

    assert HomeAssistantPairing.selected?(pid)
    assert_received {:update_adapters, _espex, [sendspin: UniversalProxy.ESPHome.Sendspin]}
    assert_received {:disconnect_clients, :espex_test}
  end

  test "work a previous run left pending is done by the next one", ctx do
    {pid, results} = start_pairing!(ctx, retry_ms: 60_000)
    script(results, :update_adapters, [:exit])

    # The update fails and its retry is far off: the process dies with it pending.
    :ok = HomeAssistantPairing.select(pid, :output, @key)
    assert_received {:update_adapters, _, [sendspin: UniversalProxy.ESPHome.Sendspin]}
    refute_received {:disconnect_clients, _}
    assert %{pending: :update} = sync(pid)

    restart_pairing!(ctx, drain: false)
    assert_received {:update_adapters, _espex, [sendspin: UniversalProxy.ESPHome.Sendspin]}
    assert_received {:disconnect_clients, :espex_test}
  end

  test "a selection kept while its output is unplugged keeps its cached client id", ctx do
    :ok =
      Store.put_home_assistant_pairing(ctx.store, %{key: {"Gone", nil, nil}, client_id: "old"})

    {pid, _} = start_pairing!(ctx)

    assert HomeAssistantPairing.selection(pid) ==
             {:ok, %{kind: :output, key: {"Gone", nil, nil}, client_id: "old", name: nil}}

    assert {:ok, %{client_id: "old"}} = Store.get_home_assistant_pairing(ctx.store)
  end

  test "a client id that changed while it was down is caught up at start", ctx do
    :ok =
      Store.put_home_assistant_pairing(ctx.store, %{
        kind: :output,
        key: @key,
        client_id: nil,
        name: nil
      })

    {pid, _} = start_pairing!(ctx, drain: false)

    assert HomeAssistantPairing.selection(pid) ==
             {:ok, %{kind: :output, key: @key, client_id: "hp-id", name: nil}}

    assert Store.get_home_assistant_pairing(ctx.store) ==
             {:ok, %{kind: :output, key: @key, client_id: "hp-id", name: nil}}

    assert_received {:update_adapters, _espex, [sendspin: UniversalProxy.ESPHome.Sendspin]}
    assert_received {:disconnect_clients, :espex_test}
  end

  describe "an Espex.Server that is replaced" do
    @espex :ha_pairing_test_espex

    test "gets the current selection again, and HA is reconnected", ctx do
      first = register_espex!(@espex)

      {pid, _} =
        start_pairing!(ctx, espex_server: @espex, update_adapters: registered_update(self()))

      :ok = HomeAssistantPairing.select(pid, :output, @key)
      assert %{espex_mon: {^first, _ref}} = sync(pid)
      drain()

      # Restarted with its start-time adapters: re-applied once it is back.
      # Nothing is sent while no server is registered.
      kill_and_wait(first)
      refute_receive {:update_adapters, _, _}, 50

      # The one registered meanwhile is the one updated, and monitored...
      second = register_espex!(@espex)

      assert_receive {:update_adapters, ^second, [sendspin: UniversalProxy.ESPHome.Sendspin]},
                     1_000

      assert_receive {:disconnect_clients, @espex}, 500
      drain()
      assert %{espex_mon: {^second, _ref}, pending: nil} = sync(pid)

      # ...so its own restart is re-applied too.
      kill_and_wait(second)
      third = register_espex!(@espex)

      assert_receive {:update_adapters, ^third, [sendspin: UniversalProxy.ESPHome.Sendspin]},
                     1_000

      assert_receive {:disconnect_clients, @espex}, 500
      assert %{espex_mon: {^third, _ref}} = sync(pid)
    end

    test "after a clear, gets no adapter again", ctx do
      first = register_espex!(@espex)

      {pid, _} =
        start_pairing!(ctx, espex_server: @espex, update_adapters: registered_update(self()))

      :ok = HomeAssistantPairing.select(pid, :output, @key)
      :ok = HomeAssistantPairing.clear(pid)
      drain()

      kill_and_wait(first)
      register_espex!(@espex)
      assert_receive {:update_adapters, _server, [sendspin: nil]}, 2_000
      assert_receive {:disconnect_clients, @espex}, 500
    end
  end

  describe "the selected output's client id" do
    setup ctx do
      {pid, _} = start_pairing!(ctx)
      :ok = HomeAssistantPairing.select(pid, :output, @usb_key)
      assert_received {:disconnect_clients, _}
      drain()
      {:ok, pairing: pid}
    end

    test "a new one is persisted and reconnects HA", %{pairing: pid, store: store} do
      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:state",
        {:sendspin_state, @usb_key, %{sendspin_client_id: "usb-id"}}
      )

      sync(pid)

      assert HomeAssistantPairing.selection(pid) ==
               {:ok, %{kind: :output, key: @usb_key, client_id: "usb-id", name: nil}}

      assert Store.get_home_assistant_pairing(store) ==
               {:ok, %{kind: :output, key: @usb_key, client_id: "usb-id", name: nil}}

      assert_received {:disconnect_clients, :espex_test}
      refute_received {:update_adapters, _, _}

      # The binary's own listening event with the same id changes nothing.
      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:state",
        {:sendspin_state, @usb_key, %{event: "listening", port: 8928, client_id: "usb-id"}}
      )

      sync(pid)
      refute_received {:disconnect_clients, _}

      # A different one (a new keypair) does.
      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:state",
        {:sendspin_state, @usb_key, %{event: "listening", port: 8928, client_id: "new-id"}}
      )

      sync(pid)
      assert {:ok, %{client_id: "new-id"}} = HomeAssistantPairing.selection(pid)
      assert_received {:disconnect_clients, :espex_test}
    end

    test "another output's is ignored", %{pairing: pid} do
      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:state",
        {:sendspin_state, @key, %{sendspin_client_id: "other"}}
      )

      sync(pid)
      assert {:ok, %{client_id: nil}} = HomeAssistantPairing.selection(pid)
      refute_received {:disconnect_clients, _}
    end
  end

  describe "an Espex that is down" do
    test "the update and the reconnect are retried until they work", ctx do
      {pid, results} = start_pairing!(ctx)
      script(results, :update_adapters, [:exit, {:error, :busy}])
      script(results, :disconnect_clients, [:raise])

      assert :ok = HomeAssistantPairing.select(pid, :output, @key)

      # exit, {:error, _}, then :ok; the reconnect raises once, then works.
      for _ <- 1..3, do: assert_receive({:update_adapters, _espex, [sendspin: _]}, 500)
      for _ <- 1..2, do: assert_receive({:disconnect_clients, :espex_test}, 500)

      refute_receive {:update_adapters, _, _}, 100
      refute_received {:disconnect_clients, _}
      assert %{pending: nil} = sync(pid)
    end

    test "a change while a retry is pending applies the latest selection, once", ctx do
      {pid, results} = start_pairing!(ctx)
      script(results, :update_adapters, [:exit])

      :ok = HomeAssistantPairing.select(pid, :output, @key)
      :ok = HomeAssistantPairing.clear(pid)

      assert_receive {:update_adapters, _, [sendspin: UniversalProxy.ESPHome.Sendspin]}
      assert_receive {:update_adapters, _, [sendspin: nil]}, 500
      assert_receive {:disconnect_clients, _}, 500
      refute_receive {:update_adapters, _, _}, 100
    end
  end

  test "a row written before inputs could be selected loads as an output", ctx do
    table = :sys.get_state(ctx.store).table
    :ok = :dets.insert(table, {:home_assistant_pairing, %{key: @key, client_id: "hp-id"}})

    {pid, _} = start_pairing!(ctx, drain: false)

    assert HomeAssistantPairing.selection(pid) ==
             {:ok, %{kind: :output, key: @key, client_id: "hp-id", name: nil}}

    assert_received {:home_assistant_pairing, %{kind: :output, key: @key}}
    assert_received {:update_adapters, _espex, [sendspin: UniversalProxy.ESPHome.Sendspin]}
  end

  describe "an input" do
    defp input_client_id(ctx) do
      {:ok, {pub, _priv}} = Input.Store.ensure_client_keypair(ctx.input_store, @usb_key)
      Input.Store.client_id(pub)
    end

    defp input_added(name) do
      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_added",
        {:sendspin_input_added, %{key: @usb_key, friendly_name: name}}
      )
    end

    test "is selected with the client id of its keypair, made if missing", ctx do
      {pid, _} = start_pairing!(ctx)
      assert :error = Input.Store.get_config(ctx.input_store, @usb_key)

      assert :ok = HomeAssistantPairing.select(pid, :input, @usb_key)

      id = input_client_id(ctx)
      selection = %{kind: :input, key: @usb_key, client_id: id, name: "Line in"}
      assert HomeAssistantPairing.selection(pid) == {:ok, selection}
      assert Store.get_home_assistant_pairing(ctx.store) == {:ok, selection}
      assert_received {:home_assistant_pairing, %{kind: :input, key: @usb_key, name: "Line in"}}
      assert_received {:update_adapters, _espex, [sendspin: UniversalProxy.ESPHome.Sendspin]}
      assert_received {:disconnect_clients, :espex_test}
    end

    test "that isn't present can't be selected, nor one whose subsystem is down", ctx do
      {pid, _} = start_pairing!(ctx)

      assert {:error, :not_found} = HomeAssistantPairing.select(pid, :input, @key)
      assert :error = Input.Store.get_config(ctx.input_store, @key)

      :ok = stop_supervised(:input_server)
      assert {:error, :unavailable} = HomeAssistantPairing.select(pid, :input, @usb_key)
      assert HomeAssistantPairing.selection(pid) == {:ok, nil}
      refute_received {:update_adapters, _, _}
    end

    test "and the output with the same key are selected independently", ctx do
      {pid, _} = start_pairing!(ctx)

      :ok = HomeAssistantPairing.select(pid, :output, @usb_key)
      assert {:ok, %{kind: :output, client_id: nil}} = HomeAssistantPairing.selection(pid)
      drain()

      # The input replaces the output.
      assert :ok = HomeAssistantPairing.select(pid, :input, @usb_key)
      id = input_client_id(ctx)
      assert {:ok, %{kind: :input, client_id: ^id}} = HomeAssistantPairing.selection(pid)
      assert_received {:home_assistant_pairing, %{kind: :input, key: @usb_key}}
      assert_received {:disconnect_clients, _}
      drain()

      # Reselecting it changes nothing; the output's player is not its client.
      assert :ok = HomeAssistantPairing.select(pid, :input, @usb_key)

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:state",
        {:sendspin_state, @usb_key, %{sendspin_client_id: "player-id", friendly_name: "DAC"}}
      )

      sync(pid)

      assert {:ok, %{kind: :input, client_id: ^id, name: "Line in"}} =
               HomeAssistantPairing.selection(pid)

      refute_received {:home_assistant_pairing, _}
      refute_received {:disconnect_clients, _}

      # And the output replaces the input again.
      assert :ok = HomeAssistantPairing.select(pid, :output, @usb_key)
      assert {:ok, %{kind: :output, key: @usb_key}} = HomeAssistantPairing.selection(pid)
      assert_received {:home_assistant_pairing, %{kind: :output, key: @usb_key}}
    end

    test "stays selected while unplugged and applies again when it returns", ctx do
      {pid, _} = start_pairing!(ctx)
      :ok = HomeAssistantPairing.select(pid, :input, @usb_key)
      id = input_client_id(ctx)

      # Unplugged, and the device rebooted: the cached client id is kept.
      :ok = AudioServerStub.set(ctx.input, %{})
      {pid, _} = restart_pairing!(ctx, drain: false)

      assert HomeAssistantPairing.selection(pid) ==
               {:ok, %{kind: :input, key: @usb_key, client_id: id, name: "Line in"}}

      assert_received {:update_adapters, _espex, [sendspin: UniversalProxy.ESPHome.Sendspin]}
      assert_received {:disconnect_clients, :espex_test}
      drain()

      # Back, under its same identity (and a new name): HA isn't disconnected.
      :ok = AudioServerStub.set(ctx.input, %{@usb_key => %{key: @usb_key, friendly_name: "Mic"}})
      input_added("Mic")
      sync(pid)

      assert {:ok, %{client_id: ^id, name: "Mic"}} = HomeAssistantPairing.selection(pid)
      assert {:ok, %{name: "Mic"}} = Store.get_home_assistant_pairing(ctx.store)
      assert_received {:home_assistant_pairing, %{kind: :input, key: @usb_key, name: "Mic"}}
      refute_received {:disconnect_clients, _}

      # Back with a new identity: HA re-reads the new client id.
      :ok = Input.Store.delete_config(ctx.input_store, @usb_key)
      input_added("Mic")
      sync(pid)

      new_id = input_client_id(ctx)
      assert new_id != id
      assert {:ok, %{client_id: ^new_id}} = HomeAssistantPairing.selection(pid)
      assert_received {:disconnect_clients, :espex_test}
      refute_received {:update_adapters, _, _}
    end

    test "has its client id caught up at start", ctx do
      :ok =
        Store.put_home_assistant_pairing(ctx.store, %{
          kind: :input,
          key: @usb_key,
          client_id: nil,
          name: nil
        })

      {pid, _} = start_pairing!(ctx, drain: false)

      id = input_client_id(ctx)

      assert HomeAssistantPairing.selection(pid) ==
               {:ok, %{kind: :input, key: @usb_key, client_id: id, name: "Line in"}}

      assert_received {:home_assistant_pairing, %{kind: :input, name: "Line in"}}
      assert_received {:disconnect_clients, :espex_test}
    end

    test "another input's appearance is ignored", ctx do
      {pid, _} = start_pairing!(ctx)
      :ok = HomeAssistantPairing.select(pid, :output, @usb_key)
      drain()

      # The input with the selected output's key is not the selected client.
      input_added("Other")
      sync(pid)

      assert {:ok, %{kind: :output, client_id: nil, name: nil}} =
               HomeAssistantPairing.selection(pid)

      refute_received {:home_assistant_pairing, _}
      assert :error = Input.Store.get_config(ctx.input_store, @usb_key)
    end
  end
end
