defmodule UniversalProxy.HaLow.ServerTest do
  # async: false — the fake runner is reached through one named Agent
  # (Kmod hands a runner nothing but argv and a timeout).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias UniversalProxy.HaLow.{BridgeTechnology, FakeNet, Server, Settings, StationTechnology}
  alias UniversalProxy.WifiPolicy

  @moduletag :tmp_dir
  @pass "correct horse battery"
  # Job chains (task → result → pass → next task) under a loaded run.
  @wait 2_000
  @slot "1-1.3"
  @eth_mac "b8:27:eb:01:02:03"
  @disabled_eth %{type: VintageNetEthernet, ipv4: %{method: :disabled}}
  @station_off %{type: StationTechnology, ipv4: %{method: :disabled}}
  @station_dhcp %{type: StationTechnology, ipv4: %{method: :dhcp}}
  @br0 %{
    type: BridgeTechnology,
    ipv4: %{method: :dhcp},
    halow_bridge: %{interfaces: ["eth0"], mac_address: @eth_mac}
  }

  defmodule Fake do
    @moduledoc false
    # Shared fake world: records every runner command and daemon event in
    # order, and plays the kernel's part on the sysfs fixture.
    use Agent

    @behaviour UniversalProxy.HaLow.Runner

    def start_link(%{} = init), do: Agent.start_link(fn -> init end, name: __MODULE__)

    def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))
    def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
    def log(event), do: Agent.update(__MODULE__, &Map.update!(&1, :log, fn l -> l ++ [event] end))
    def events, do: get(:log)

    @impl true
    def cmd(binary, args, _opts) do
      log({:cmd, binary, args})
      send(get(:test), {:cmd, binary, args})

      # `:block` holds the next command of that binary (others pass through).
      case Agent.get_and_update(__MODULE__, fn
             %{block: ^binary} = s -> {binary, %{s | block: nil}}
             s -> {nil, s}
           end) do
        ^binary ->
          send(get(:test), {:blocked, self()})

          receive do
            {:release, reply} -> reply
          end

        _ ->
          reply(binary, args)
      end
    end

    defp reply("modprobe", ["morse", "country=" <> country]) do
      case get(:modprobe_reply) do
        nil ->
          sys = get(:sys)
          File.mkdir_p!(Path.join(sys, "module/morse/parameters"))
          loaded = get(:loaded_country) || country
          File.write!(Path.join(sys, "module/morse/parameters/country"), loaded <> "\n")
          put(:regdom, get(:regdom_on_load))
          if get(:netdev_on_load), do: UniversalProxy.HaLow.ServerTest.add_netdev(sys)
          {"", 0}

        :raise ->
          raise "modprobe fake crashed"

        reply ->
          reply
      end
    end

    defp reply("rmmod", ["morse"]) do
      sys = get(:sys)
      File.rm_rf!(Path.join(sys, "module/morse"))
      File.rm_rf!(Path.join(sys, "class/net/wlan1"))
      {"", 0}
    end

    defp reply("dmesg", []), do: {get(:dmesg), 0}

    # `:power_save_reply`: `:hang` never answers (the job deadline ends it).
    defp reply("iw", ["dev", _if, "set", "power_save", "off"]) do
      case get(:power_save_reply) do
        nil ->
          {"", 0}

        :hang ->
          receive do
            :never -> {"", 0}
          end

        reply ->
          reply
      end
    end

    defp reply("iw", ["dev", _if, "get", "power_save"]), do: {"Power save: off\n", 0}

    defp reply("iw", ["phy", "phy0", "reg", "get"]) do
      case get(:regdom) do
        nil -> {"command failed: No such file or directory (-2)\n", 237}
        cc -> {"phy#0\ncountry #{cc}: DFS-invalid\n\n", 0}
      end
    end
  end

  defmodule FakeDaemon do
    @moduledoc false
    use GenServer

    def start_link(test, mode, log_fun),
      do: GenServer.start_link(__MODULE__, {test, mode, log_fun})

    @impl true
    def init({test, mode, log_fun}) do
      Process.flag(:trap_exit, true)
      log_fun.("#{mode} starting")
      Fake.log({:daemon_started, mode})
      send(test, {:daemon_pid, mode, self()})
      {:ok, {test, mode}}
    end

    @impl true
    def terminate(_reason, {_test, mode}), do: Fake.log({:daemon_stopped, mode})
  end

  # -- fixture --

  def add_adapter(sys) do
    dir = Path.join(sys, "bus/usb/devices/#{@slot}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "idVendor"), "325b\n")
    File.write!(Path.join(dir, "idProduct"), "8100\n")
  end

  def add_netdev(sys) do
    driver = Path.join(sys, "drivers/morse_usb")
    dev = Path.join(sys, "class/net/wlan1/device")
    File.mkdir_p!(driver)
    File.mkdir_p!(dev)
    File.rm(Path.join(dev, "driver"))
    File.ln_s!(driver, Path.join(dev, "driver"))
    File.write!(Path.join(sys, "class/net/wlan1/address"), "0c:bf:74:00:00:01\n")
    File.mkdir_p!(Path.join(sys, "class/net/wlan1/phy80211"))
    File.write!(Path.join(sys, "class/net/wlan1/phy80211/name"), "phy0\n")
  end

  defp remove_adapter(sys) do
    File.rm_rf!(Path.join(sys, "bus/usb/devices/#{@slot}"))
    File.rm_rf!(Path.join(sys, "class/net/wlan1"))
  end

  setup %{tmp_dir: tmp_dir} do
    sys = Path.join(tmp_dir, "sys")
    File.mkdir_p!(sys)

    start_supervised!(
      {Fake,
       %{
         test: self(),
         sys: sys,
         log: [],
         block: nil,
         modprobe_reply: nil,
         netdev_on_load: true,
         regdom: "US",
         regdom_on_load: "US",
         dmesg: "[    1.0] morse_usb: firmware loaded\n"
       }}
    )

    pubsub = :"halow_test_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub})

    settings =
      start_supervised!(
        {Settings,
         name: nil,
         table: :"halow_server_test_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "settings.dets"),
         pubsub: pubsub},
        id: :settings
      )

    daemon_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :dsup)
    task_sup = start_supervised!({Task.Supervisor, []}, id: :tsup)
    :ok = Phoenix.PubSub.subscribe(pubsub, Server.topic())

    # VintageNet: eth0 up with carrier; configure/deconfigure calls land in
    # Fake's shared event log so their order against the daemon is visible.
    net =
      start_supervised!(
        {FakeNet,
         props: FakeNet.ethernet("eth0", @eth_mac),
         notify: fn
           {:subscribe, _} -> :ok
           call -> Fake.log({:net, call})
         end},
        id: :net
      )

    {:ok,
     sys: sys,
     settings: settings,
     pubsub: pubsub,
     daemon_sup: daemon_sup,
     task_sup: task_sup,
     net: net}
  end

  defp start_server(ctx, opts \\ []) do
    test = self()

    daemon_fun = fn mode, config, dopts ->
      send(test, {:daemon_spec, mode, config, dopts})

      {:ok,
       %{
         id: :fake_daemon,
         start: {FakeDaemon, :start_link, [test, mode, dopts[:log_fun]]},
         restart: :temporary
       }}
    end

    defaults = [
      name: nil,
      settings: ctx.settings,
      pubsub: ctx.pubsub,
      probe_opts: [sys_root: ctx.sys],
      runner: Fake,
      daemon_fun: daemon_fun,
      daemon_supervisor: ctx.daemon_sup,
      task_supervisor: ctx.task_sup,
      network_opts: FakeNet.opts(ctx.net),
      policy_mode_fun: fn -> :wired end,
      start_timer: false,
      subscribe_uevents?: false,
      netdev_retries: 3,
      netdev_retry_ms: 10,
      retry_interval: 0,
      backoff_base_ms: 10,
      backoff_max_ms: 40,
      max_fast_failures: 3
    ]

    start_supervised!({Server, Keyword.merge(defaults, opts)}, id: :server)
  end

  defp ap_mode(ctx, ssid \\ "mesh") do
    :ok = Settings.put(ctx.settings, %{mode: :ap, ap: %{ssid: ssid, passphrase: @pass}})
  end

  defp client_mode(ctx) do
    :ok =
      Settings.put(ctx.settings, %{mode: :client, client: %{ssid: "up", passphrase: @pass}})
  end

  # Wait for a broadcast payload matching `fun`, collecting every payload
  # seen on the way into the process dictionary (for secret checks).
  defp await_state(fun, timeout \\ @wait) do
    receive do
      {:halow_state, payload} ->
        Process.put(:payloads, [payload | Process.get(:payloads, [])])
        if fun.(payload), do: payload, else: await_state(fun, timeout)
    after
      timeout -> flunk("no matching :halow_state; last: #{inspect(Process.get(:payloads))}")
    end
  end

  defp running_ap(ctx) do
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)
    assert_receive {:daemon_pid, :ap, pid}, @wait
    await_state(&(&1.daemon == :running))
    {server, pid}
  end

  test "adapter absent: present? false and no commands run", ctx do
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)

    state = Server.get_state(server)
    assert %{present?: false, slot_sub: nil, daemon: :stopped, module: :unloaded} = state
    assert state.supported?
    refute_received {:cmd, _, _}
    refute_received {:daemon_spec, _, _, _}
  end

  test "mode :off: adapter reported, module not loaded", ctx do
    add_adapter(ctx.sys)
    server = start_server(ctx)
    :ok = Server.check_now(server)

    assert %{present?: true, slot_sub: @slot, mode: :off, daemon: :stopped, ap: nil} =
             await_state(& &1.present?)

    refute_received {:cmd, _, _}
  end

  test "AP happy path: modprobe, netdev, failsafe check, hostapd running", ctx do
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)

    assert_receive {:cmd, "modprobe", ["morse", "country=US"]}, @wait
    assert_receive {:cmd, "dmesg", []}, @wait
    assert_receive {:daemon_spec, :ap, config, dopts}, @wait
    assert config.interface == "wlan1"
    assert config.country == "US"
    assert config.bridge == "br0"
    refute Map.has_key?(config, :topology)
    assert dopts[:ifname] == "wlan1"
    assert @pass in dopts[:redact]

    state = await_state(&(&1.daemon == :running))

    assert %{
             present?: true,
             slot_sub: @slot,
             ifname: "wlan1",
             mac: "0c:bf:74:00:00:01",
             module: {:loaded, "US"},
             failsafe?: false,
             mode: :ap,
             network: :bridged,
             client: nil,
             ap: %{
               ssid: "mesh",
               channel: 28,
               op_class: 71,
               width_mhz: 8,
               freq_mhz: 916.0,
               stations: nil
             }
           } = state

    for payload <- [Server.get_state(server) | Process.get(:payloads)] do
      refute inspect(payload) =~ @pass
    end

    refute inspect(:sys.get_state(server)) =~ @pass
  end

  test "client happy path: wpa_supplicant running", ctx do
    add_adapter(ctx.sys)
    client_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)

    assert_receive {:cmd, "modprobe", ["morse", "country=US"]}, @wait
    assert_receive {:daemon_spec, :client, config, dopts}, @wait
    assert config == %{ssid: "up", passphrase: @pass, country: "US"}
    assert dopts[:ifname] == "wlan1"

    assert %{mode: :client, ap: nil, client: client} = await_state(&(&1.daemon == :running))
    assert client == %{ssid: "up", state: nil, bssid: nil, rssi: nil, ip: nil}
  end

  test "a module already loaded with the right country is not reloaded", ctx do
    add_adapter(ctx.sys)
    add_netdev(ctx.sys)
    File.mkdir_p!(Path.join(ctx.sys, "module/morse/parameters"))
    File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "US\n")
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)

    await_state(&(&1.daemon == :running))
    refute_received {:cmd, "modprobe", _}
    assert_received {:cmd, "dmesg", []}
  end

  test "country change: stop daemon, rmmod, modprobe, restart — in that order", ctx do
    {server, _pid} = running_ap(ctx)
    Fake.put(:log, [])

    # The kernel now reports another country (only US is supported, so the
    # change is made on the module's side).
    File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "JP\n")
    :ok = Server.check_now(server)
    assert_receive {:daemon_pid, :ap, _}, @wait
    await_state(&(&1.daemon == :running))

    assert Fake.events() == [
             {:daemon_stopped, :ap},
             {:cmd, "rmmod", ["morse"]},
             {:cmd, "modprobe", ["morse", "country=US"]},
             {:cmd, "dmesg", []},
             {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
             {:daemon_started, :ap}
           ]
  end

  test "mode switch AP -> client restarts the right daemon", ctx do
    {_server, _pid} = running_ap(ctx)
    Fake.put(:log, [])
    client_mode(ctx)

    assert_receive {:daemon_pid, :client, _}, @wait
    await_state(&(&1.mode == :client and &1.daemon == :running))

    # hostapd stops before the bridge goes; the uplink gets its saved config
    # back; the station is addressed once wpa_supplicant runs.
    assert await_events(8) == [
             {:daemon_stopped, :ap},
             {:net, {:deconfigure, "br0", [persist: false]}},
             {:net,
              {:configure, "eth0", FakeNet.get(ctx.net, ["interface", "eth0", "config"]),
               [persist: false]}},
             {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
             {:cmd, "iw", ["dev", "wlan1", "set", "power_save", "off"]},
             {:cmd, "iw", ["dev", "wlan1", "get", "power_save"]},
             {:daemon_started, :client},
             {:net, {:configure, "wlan1", @station_off, [persist: false]}}
           ]

    assert FakeNet.get(ctx.net, ["interface", "eth0", "config"]) ==
             %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}
  end

  test "a settings change restarts the daemon; an unrelated pass does not", ctx do
    {server, _pid} = running_ap(ctx)
    :ok = Server.check_now(server)
    refute_receive {:halow_state, _}, 50
    refute_received {:daemon_pid, _, _}

    ap_mode(ctx, "renamed")
    assert_receive {:daemon_pid, :ap, _}, @wait
    await_state(&(&1.ap.ssid == "renamed"))
  end

  test "unplug: stopped and absent, no restart loop; replug brings it back", ctx do
    {server, pid} = running_ap(ctx)
    remove_adapter(ctx.sys)

    capture_log(fn ->
      Process.exit(pid, :kill)

      assert %{present?: false, daemon: :stopped, slot_sub: nil} =
               await_state(&(not &1.present?))
    end)

    refute_receive {:daemon_pid, _, _}, 100

    Fake.put(:log, [])
    add_adapter(ctx.sys)
    add_netdev(ctx.sys)
    :ok = Server.check_now(server)
    assert_receive {:daemon_pid, :ap, _}, @wait
    await_state(&(&1.present? and &1.daemon == :running))
    # The module stayed loaded across the unplug.
    refute Enum.any?(Fake.events(), &match?({:cmd, "modprobe", _}, &1))
  end

  test "daemon crash: backoff restarts, then crashloop, recovered by a settings change", ctx do
    {_server, pid} = running_ap(ctx)

    log =
      capture_log(fn ->
        Process.exit(pid, :kill)
        await_state(&match?({:error, {:exited, :killed}}, &1.daemon))
        assert_receive {:daemon_pid, :ap, pid2}, @wait
        Process.exit(pid2, :kill)
        assert_receive {:daemon_pid, :ap, pid3}, @wait
        Process.exit(pid3, :kill)

        state = await_state(&(&1.daemon == {:error, :crashloop}))
        assert state.last_log == ["ap starting"]
        refute_receive {:daemon_pid, _, _}, 150
      end)

    assert log =~ "giving up"

    ap_mode(ctx, "fixed")
    assert_receive {:daemon_pid, :ap, _}, @wait
    await_state(&(&1.daemon == :running))
  end

  test "a crashloop is recovered by a same-port replug inside the debounce", ctx do
    {server, pid} = running_ap(ctx)
    adapter_node = ["devices", "platform", "usb1", "1-1", @slot]

    capture_log(fn ->
      Process.exit(pid, :kill)
      assert_receive {:daemon_pid, :ap, pid2}, @wait
      Process.exit(pid2, :kill)
      assert_receive {:daemon_pid, :ap, pid3}, @wait
      Process.exit(pid3, :kill)
      await_state(&(&1.daemon == {:error, :crashloop}))
    end)

    # A netdev going away (module loads cause those) is not a replug.
    send(server, %PropertyTable.Event{
      property: ["devices", "virtual", "net", "wlan1"],
      value: nil
    })

    send(server, :check_hotplug)
    refute_receive {:daemon_pid, _, _}, 100

    # The adapter's own node removed and re-added before the debounced pass:
    # the scan sees the same slot, but it is a replug.
    send(server, %PropertyTable.Event{property: adapter_node, value: nil})
    send(server, %PropertyTable.Event{property: adapter_node, value: %{}})
    send(server, :check_hotplug)
    assert_receive {:daemon_pid, :ap, _}, @wait
    await_state(&(&1.daemon == :running))
  end

  test "netdev never appears: bounded retries then :no_netdev", ctx do
    Fake.put(:netdev_on_load, false)
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)

    assert_receive {:cmd, "modprobe", _}, @wait
    # The wait for the netdev reads as stopped, not starting.
    await_state(&(&1.module == {:loaded, "US"} and &1.daemon == :stopped))
    assert %{module: {:loaded, "US"}} = await_state(&(&1.daemon == {:error, :no_netdev}))
    refute_received {:daemon_spec, _, _, _}
  end

  test "failsafe is detected and the daemon still starts", ctx do
    Fake.put(:dmesg, "[ 2.1] morse_usb 1-1.3:1.0: Chip started in failsafe mode\n")
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)

    capture_log(fn ->
      :ok = Server.check_now(server)
      assert %{failsafe?: true} = await_state(&(&1.daemon == :running))
    end)
  end

  test "a modprobe failure is reported as a module error", ctx do
    Fake.put(:modprobe_reply, {"FATAL: no such device\n", 1})
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)

    capture_log(fn ->
      :ok = Server.check_now(server)

      assert %{module: :unloaded} =
               await_state(&(&1.daemon == {:error, {:module, {1, "FATAL: no such device"}}}))
    end)
  end

  test "a stale async result is ignored after a newer convergence", ctx do
    Fake.put(:block, "modprobe")
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)
    assert_receive {:blocked, task}, @wait
    assert_received {:cmd, "modprobe", ["morse", "country=US"]}

    # A settings change while modprobe is in flight bumps the generation.
    ap_mode(ctx, "newer")
    _ = Server.get_state(server)

    capture_log(fn ->
      send(task, {:release, {"FATAL: boom\n", 1}})
      # The failure belonged to the older generation: dropped, and the
      # pass that follows loads the module again.
      assert_receive {:cmd, "modprobe", ["morse", "country=US"]}, @wait
      await_state(&(&1.daemon == :running))
    end)

    refute Enum.any?(Process.get(:payloads), &match?({:error, {:module, _}}, &1.daemon))
  end

  test "get_state/1 answers while a module load is in flight", ctx do
    Fake.put(:block, "modprobe")
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)
    assert_receive {:blocked, task}, @wait

    assert %{daemon: :starting, present?: true} = Server.get_state(server)

    capture_log(fn ->
      send(task, {:release, {"", 1}})
      await_state(&match?({:error, {:module, _}}, &1.daemon))
    end)
  end

  test "usb/net uevents trigger one debounced pass; others are ignored", ctx do
    server = start_server(ctx, debounce_ms: 10)
    :ok = Server.check_now(server)
    add_adapter(ctx.sys)

    send(server, %PropertyTable.Event{property: ["devices", "platform", "sound", "card0"]})
    refute_receive {:halow_state, _}, 50

    for _ <- 1..3 do
      send(server, %PropertyTable.Event{property: ["devices", "platform", "usb1", "1-1.3"]})
    end

    assert %{present?: true} = await_state(& &1.present?)
    refute_receive {:halow_state, _}, 50
  end

  test "a drifted regulatory domain reloads the module before the daemon starts", ctx do
    add_adapter(ctx.sys)
    add_netdev(ctx.sys)
    File.mkdir_p!(Path.join(ctx.sys, "module/morse/parameters"))
    File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "US\n")
    Fake.put(:regdom, "00")
    ap_mode(ctx)
    server = start_server(ctx)

    log =
      capture_log(fn ->
        :ok = Server.check_now(server)
        assert_receive {:daemon_pid, :ap, _}, @wait
        await_state(&(&1.daemon == :running))
      end)

    assert log =~ ~s(regulatory domain is "00", not US; reloading morse)

    assert Enum.reject(Fake.events(), &match?({:net, _}, &1)) == [
             {:cmd, "dmesg", []},
             {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
             {:cmd, "rmmod", ["morse"]},
             {:cmd, "modprobe", ["morse", "country=US"]},
             {:cmd, "dmesg", []},
             {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
             {:daemon_started, :ap}
           ]
  end

  test "a poll that finds drift under a running daemon restarts it on a reloaded module", ctx do
    {server, pid} = running_ap(ctx)
    Fake.put(:log, [])

    send(server, :poll)
    _ = Server.get_state(server)
    assert_receive {:cmd, "iw", ["phy", "phy0", "reg", "get"]}, @wait
    refute_receive {:daemon_pid, _, _}, 50
    assert Process.alive?(pid)

    Fake.put(:regdom, "00")

    capture_log(fn ->
      send(server, :poll)
      assert_receive {:daemon_pid, :ap, pid2}, @wait
      assert pid2 != pid
    end)

    assert %{daemon: :running} = Server.get_state(server)
    assert {:cmd, "rmmod", ["morse"]} in Fake.events()
  end

  test "a radio still drifted after one reload is a module error", ctx do
    Fake.put(:regdom_on_load, "00")
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)

    capture_log(fn ->
      :ok = Server.check_now(server)
      await_state(&match?({:error, {:module, {:regdom_mismatch, "00"}}}, &1.daemon))
    end)

    refute_received {:daemon_spec, _, _, _}
    assert Enum.count(Fake.events(), &match?({:cmd, "modprobe", _}, &1)) == 2
  end

  test "a replug after a regdom mismatch gets a fresh corrective reload", ctx do
    Fake.put(:regdom_on_load, "00")
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)

    capture_log(fn ->
      :ok = Server.check_now(server)
      await_state(&match?({:error, {:module, {:regdom_mismatch, "00"}}}, &1.daemon))

      remove_adapter(ctx.sys)
      :ok = Server.check_now(server)
      await_state(&(not &1.present?))

      # The replugged radio still reads "00" until morse is reloaded.
      Fake.put(:regdom_on_load, "US")
      Fake.put(:log, [])
      add_adapter(ctx.sys)
      add_netdev(ctx.sys)
      :ok = Server.check_now(server)
      assert_receive {:daemon_pid, :ap, _}, @wait
    end)

    assert {:cmd, "rmmod", ["morse"]} in Fake.events()
    assert %{daemon: :running} = Server.get_state(server)
  end

  test "a failed corrective reload does not use up the retry", ctx do
    add_adapter(ctx.sys)
    add_netdev(ctx.sys)
    File.mkdir_p!(Path.join(ctx.sys, "module/morse/parameters"))
    File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "US\n")
    Fake.put(:regdom, "00")
    Fake.put(:block, "rmmod")
    ap_mode(ctx)
    server = start_server(ctx, retry_interval: 50)

    capture_log(fn ->
      :ok = Server.check_now(server)
      assert_receive {:blocked, task}, @wait
      send(task, {:release, {"rmmod: busy\n", 1}})
      await_state(&match?({:error, {:module, {1, "rmmod: busy"}}}, &1.daemon))

      # The retry reads the domain again and reloads, this time for real.
      assert_receive {:daemon_pid, :ap, _}, @wait
    end)

    assert Enum.count(Fake.events(), &(&1 == {:cmd, "rmmod", ["morse"]})) == 2
    assert %{daemon: :running} = Server.get_state(server)
  end

  test "an unreadable regulatory domain does not hold the daemon", ctx do
    Fake.put(:regdom, nil)
    Fake.put(:regdom_on_load, nil)
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)

    log =
      capture_log(fn ->
        :ok = Server.check_now(server)
        assert_receive {:daemon_pid, :ap, _}, @wait
        await_state(&(&1.daemon == :running))
      end)

    assert log =~ "cannot read"
  end

  describe "bridged AP network shape" do
    defp net_events, do: for({:net, call} <- Fake.events(), do: call)

    # The network job's calls land after the payload that announced it.
    defp await_events(count, tries \\ 50) do
      events = Fake.events()

      cond do
        length(events) >= count -> events
        tries == 0 -> flunk("events: #{inspect(events)}")
        true -> Process.sleep(10) && await_events(count, tries - 1)
      end
    end

    defp present(ctx, server) do
      FakeNet.put(ctx.net, ["interface", "br0", "present"], true)
      FakeNet.put(ctx.net, ["interface", "br0", "connection"], :internet)

      FakeNet.put(ctx.net, ["interface", "br0", "addresses"], [
        FakeNet.inet(FakeNet.lease_address())
      ])

      send(server, {VintageNet, ["interface", "br0", "present"], nil, true, %{}})
    end

    test ":wired: uplink disabled, br0 configured, hostapd only once br0 is present", ctx do
      FakeNet.auto_present(ctx.net, false)
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx)
      :ok = Server.check_now(server)

      await_state(&(&1.network == :waiting_bridge and &1.daemon == :starting))
      refute_received {:daemon_spec, _, _, _}

      assert net_events() == [
               {:configure, "eth0", @disabled_eth, [persist: false]},
               {:configure, "br0", @br0, [persist: false]}
             ]

      present(ctx, server)
      assert_receive {:daemon_spec, :ap, config, _}, @wait
      assert config.bridge == "br0"

      rendered =
        config
        |> Map.put(:ctrl_interface, "/run/halow/hostapd")
        |> UniversalProxy.HaLow.Config.hostapd()
        |> IO.iodata_to_binary()

      assert rendered =~ ~r/^bridge=br0$/m
      assert rendered =~ ~r/^interface=wlan1$/m

      assert %{network: :bridged} = await_state(&(&1.daemon == :running))
      refute Map.has_key?(Agent.get(ctx.net, & &1.props), {:persisted, "br0"})
      refute Map.has_key?(Agent.get(ctx.net, & &1.props), {:persisted, "eth0"})
    end

    test "policy not :wired: blocked, no network calls, no daemon", ctx do
      for mode <- [:wireless, :deciding] do
        add_adapter(ctx.sys)
        ap_mode(ctx)
        server = start_server(ctx, policy_mode_fun: fn -> mode end)
        :ok = Server.check_now(server)

        await_state(&(&1.network == {:blocked, :needs_ethernet} and &1.daemon == :stopped))
        :ok = Server.check_now(server)
        assert Server.get_state(server).network == {:blocked, :needs_ethernet}
        assert net_events() == []
        refute_received {:daemon_spec, _, _, _}
        stop_supervised!(:server)
      end
    end

    test "a WifiPolicy broadcast :wireless -> :wired bridges and starts hostapd", ctx do
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, policy_mode_fun: fn -> :wireless end)
      :ok = Server.check_now(server)
      await_state(&(&1.network == {:blocked, :needs_ethernet}))

      Phoenix.PubSub.broadcast(ctx.pubsub, WifiPolicy.topic(), {:wifi_policy_mode, :wired})

      assert_receive {:daemon_spec, :ap, %{bridge: "br0"}, _}, @wait
      await_state(&(&1.network == :bridged and &1.daemon == :running))
      assert [{:configure, "eth0", _, _}, {:configure, "br0", _, _}] = net_events()
    end

    test "dongle absent: the bridge is still applied, no daemon", ctx do
      ap_mode(ctx)
      server = start_server(ctx)
      :ok = Server.check_now(server)

      assert %{present?: false, daemon: :stopped} = await_state(&(&1.network == :bridged))
      assert [{:configure, "eth0", _, _}, {:configure, "br0", _, _}] = net_events()
      refute_received {:daemon_spec, _, _, _}
    end

    test "unplug and replug never touch the network config", ctx do
      {server, pid} = running_ap(ctx)
      Fake.put(:log, [])
      remove_adapter(ctx.sys)

      capture_log(fn ->
        Process.exit(pid, :kill)
        assert %{network: :bridged} = await_state(&(not &1.present?))
      end)

      add_adapter(ctx.sys)
      add_netdev(ctx.sys)
      :ok = Server.check_now(server)
      assert_receive {:daemon_pid, :ap, _}, @wait
      await_state(&(&1.present? and &1.daemon == :running))
      assert net_events() == []
    end

    test "mode :off: hostapd stopped, then br0 removed and the uplink restored", ctx do
      {_server, _pid} = running_ap(ctx)
      Fake.put(:log, [])
      :ok = Settings.put(ctx.settings, %{mode: :off})

      await_state(&(&1.mode == :off and &1.network == :none))

      assert await_events(3) == [
               {:daemon_stopped, :ap},
               {:net, {:deconfigure, "br0", [persist: false]}},
               {:net,
                {:configure, "eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}},
                 [persist: false]}}
             ]
    end

    test "AP <-> off against the modelled VintageNet never crashes an interface", ctx do
      net =
        start_supervised!(
          {FakeNet, model: true, props: FakeNet.ethernet("eth0", @eth_mac)},
          id: :model_net
        )

      ctx = %{ctx | net: net}
      {_server, _pid} = running_ap(ctx)

      for _ <- 1..3 do
        FakeNet.settle(net)
        :ok = Settings.put(ctx.settings, %{mode: :off})
        await_state(&(&1.mode == :off and &1.network == :none))
        ap_mode(ctx)
        assert_receive {:daemon_pid, :ap, _}, @wait
        await_state(&(&1.mode == :ap and &1.daemon == :running))
      end

      :ok = Settings.put(ctx.settings, %{mode: :off})
      await_state(&(&1.mode == :off and &1.network == :none))
      # `network: :none` is announced when the removal starts.
      await_uplink_restored(net)
      FakeNet.settle(net)

      assert FakeNet.crashes(net) == []
      assert FakeNet.get(net, ["interface", "eth0", "state"]) == :configured
    end

    defp await_uplink_restored(net, tries \\ 100) do
      cond do
        FakeNet.get(net, ["interface", "eth0", "config"]).ipv4 == %{method: :dhcp} ->
          :ok

        tries == 0 ->
          flunk("eth0 never restored")

        true ->
          Process.sleep(10)
          await_uplink_restored(net, tries - 1)
      end
    end

    test "topology :routed is blocked: no bridge, no daemon", ctx do
      add_adapter(ctx.sys)

      :ok =
        Settings.put(ctx.settings, %{
          mode: :ap,
          ap: %{ssid: "mesh", passphrase: @pass, topology: :routed}
        })

      server = start_server(ctx)
      :ok = Server.check_now(server)

      assert %{daemon: :stopped} =
               await_state(&(&1.network == {:blocked, :unsupported_topology}))

      refute_received {:daemon_spec, _, _, _}
      assert net_events() == []
    end

    test "bridged -> routed tears the bridge down after hostapd", ctx do
      {_server, _pid} = running_ap(ctx)
      Fake.put(:log, [])
      :ok = Settings.put(ctx.settings, %{ap: %{topology: :routed}})

      await_state(&(&1.network == {:blocked, :unsupported_topology}))

      assert [{:daemon_stopped, :ap}, {:net, {:deconfigure, "br0", _}}, {:net, _}] =
               await_events(3)
    end

    test "a Server restart re-converges without configuring again", ctx do
      {_server, _pid} = running_ap(ctx)
      stop_supervised!(:server)
      Fake.put(:log, [])

      # Policy unreachable during the restart: the existing bridge is held.
      server = start_server(ctx, policy_mode_fun: fn -> :deciding end)
      :ok = Server.check_now(server)
      assert_receive {:daemon_pid, :ap, _}, @wait
      await_state(&(&1.network == :bridged and &1.daemon == :running))
      assert net_events() == []
    end

    test "br0 never appears: rolled back, uplink restored, not retried until a change", ctx do
      FakeNet.auto_present(ctx.net, false)
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, bridge_wait_ms: 30, retry_interval: 20)

      capture_log(fn ->
        :ok = Server.check_now(server)

        assert %{daemon: :stopped} =
                 await_state(&(&1.network == {:error, :bridge_missing}))

        assert await_net_events(4) == [
                 {:configure, "eth0", @disabled_eth, [persist: false]},
                 {:configure, "br0", @br0, [persist: false]},
                 {:deconfigure, "br0", [persist: false]},
                 {:configure, "eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}},
                  [persist: false]}
               ]

        # No automatic retry: passes, retry intervals and br0 appearing
        # late change nothing.
        Process.sleep(60)
        present(ctx, server)
        :ok = Server.check_now(server)
        assert length(net_events()) == 4
        assert %{network: {:error, :bridge_missing}, daemon: :stopped} = Server.get_state(server)
      end)

      refute_received {:daemon_spec, _, _, _}

      # A settings change is a new attempt.
      FakeNet.auto_present(ctx.net, true)
      ap_mode(ctx, "again")
      assert_receive {:daemon_spec, :ap, _, _}, @wait
      await_state(&(&1.network == :bridged and &1.daemon == :running))
    end

    test "a WifiPolicy change is also a new attempt after a rollback", ctx do
      FakeNet.auto_present(ctx.net, false)
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, bridge_wait_ms: 30)

      capture_log(fn ->
        :ok = Server.check_now(server)
        await_state(&(&1.network == {:error, :bridge_missing}))
      end)

      FakeNet.auto_present(ctx.net, true)
      Phoenix.PubSub.broadcast(ctx.pubsub, WifiPolicy.topic(), {:wifi_policy_mode, :wired})
      assert_receive {:daemon_spec, :ap, _, _}, @wait
    end

    test "br0 present but never connected: rolled back with :bridge_no_address", ctx do
      FakeNet.auto_connect(ctx.net, false)
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, bridge_address_ms: 30)

      capture_log(fn ->
        :ok = Server.check_now(server)
        await_state(&(&1.network == {:error, :bridge_no_address}))
      end)

      assert [_, _, {:deconfigure, "br0", _}, {:configure, "eth0", %{ipv4: %{method: :dhcp}}, _}] =
               await_net_events(4)

      refute_received {:daemon_spec, _, _, _}
    end

    test "a healthy bridge that later loses its connection is kept", ctx do
      {server, pid} = running_ap(ctx)
      FakeNet.put(ctx.net, ["interface", "br0", "connection"], :disconnected)

      send(
        server,
        {VintageNet, ["interface", "br0", "connection"], :internet, :disconnected, %{}}
      )

      :ok = Server.check_now(server)
      assert %{network: :bridged, daemon: :running} = Server.get_state(server)
      assert Process.alive?(pid)
    end

    test "uplink disabled then br0 fails: uplink restored, error, no retry", ctx do
      add_adapter(ctx.sys)
      ap_mode(ctx)
      base = FakeNet.opts(ctx.net)[:configure_fn]

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :configure_fn, fn
          "br0", _, _ -> {:error, :boom}
          ifname, config, o -> base.(ifname, config, o)
        end)

      server = start_server(ctx, network_opts: opts, retry_interval: 20)

      capture_log(fn ->
        :ok = Server.check_now(server)
        assert %{daemon: :stopped} = await_state(&(&1.network == {:error, :boom}))
        Process.sleep(60)
        :ok = Server.check_now(server)
      end)

      assert [
               {:configure, "eth0", @disabled_eth, _},
               {:configure, "eth0", %{ipv4: %{method: :dhcp}}, _}
             ] = net_events()

      assert FakeNet.get(ctx.net, ["interface", "eth0", "config"]).ipv4 == %{method: :dhcp}
      refute_received {:daemon_spec, _, _, _}
    end

    test "a wedged network job is killed at its deadline and rolled back", ctx do
      add_adapter(ctx.sys)
      ap_mode(ctx)
      test = self()
      base = FakeNet.opts(ctx.net)[:configure_fn]

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :configure_fn, fn
          "br0", _, _ ->
            send(test, {:wedged, self()})
            Process.sleep(:infinity)

          ifname, config, o ->
            base.(ifname, config, o)
        end)

      server = start_server(ctx, network_opts: opts, job_timeout_ms: 50)

      capture_log(fn ->
        :ok = Server.check_now(server)
        assert_receive {:wedged, task}, @wait
        assert %{daemon: :stopped} = await_state(&(&1.network == {:error, :timeout}))
        refute Process.alive?(task)
      end)

      # The rollback restored the uplink the wedged job had disabled.
      assert FakeNet.get(ctx.net, ["interface", "eth0", "config"]).ipv4 == %{method: :dhcp}
    end

    test "a bridge that came up while a module job ran is not rolled back", ctx do
      FakeNet.auto_present(ctx.net, false)
      Fake.put(:block, "modprobe")
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, bridge_wait_ms: 30)
      :ok = Server.check_now(server)
      assert_receive {:blocked, task}, @wait

      # The bridge appears, but the pass it triggers is skipped (job in
      # flight) and the wait deadline passes before the job ends.
      present(ctx, server)
      Process.sleep(60)
      assert %{network: :waiting_bridge} = Server.get_state(server)

      send(task, {:release, {"", 0}})
      File.mkdir_p!(Path.join(ctx.sys, "module/morse/parameters"))
      File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "US\n")
      add_netdev(ctx.sys)
      assert_receive {:daemon_spec, :ap, _, _}, @wait
      assert %{network: :bridged} = Server.get_state(server)
    end

    test "a superseded bridge enable has to prove itself healthy again", ctx do
      test = self()
      {:ok, gate} = Agent.start_link(fn -> false end)
      base = FakeNet.opts(ctx.net)[:configure_fn]

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :configure_fn, fn
          "br0", config, o ->
            if Agent.get(gate, & &1) do
              send(test, {:br0_blocked, self()})
              receive do: (:release -> :ok)
            end

            base.("br0", config, o)

          ifname, config, o ->
            base.(ifname, config, o)
        end)

      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, network_opts: opts, bridge_address_ms: 30)
      :ok = Server.check_now(server)
      await_state(&(&1.network == :bridged and &1.daemon == :running))

      :ok = Settings.put(ctx.settings, %{mode: :off})
      await_state(&(&1.network == :none and &1.daemon == :stopped))

      # The next bridge comes up but never gets an address, and its enable
      # is superseded by another settings change while in flight.
      FakeNet.auto_connect(ctx.net, false)
      Agent.update(gate, fn _ -> true end)
      ap_mode(ctx, "first")
      assert_receive {:br0_blocked, job}, @wait
      Agent.update(gate, fn _ -> false end)
      ap_mode(ctx, "second")
      _ = Server.get_state(server)
      send(job, :release)

      capture_log(fn ->
        await_state(&(&1.network == {:error, :bridge_no_address}))
      end)
    end

    test "settings that could not be read after a change are read again", ctx do
      {server, _pid} = running_ap(ctx)
      :ok = :sys.suspend(server)
      :ok = Settings.put(ctx.settings, %{mode: :off})
      :ok = :sys.suspend(ctx.settings)

      try do
        capture_log(fn ->
          :sys.resume(server)
          # The change notification's read times out: still the AP.
          assert %{mode: :ap, daemon: :running} = Server.get_state(server)
        end)
      after
        :sys.resume(ctx.settings)
      end

      :ok = Server.check_now(server)
      assert %{mode: :off, daemon: :stopped} = Server.get_state(server)
    end

    test "a busy settings store does not hold a pass or get_state", ctx do
      {server, _pid} = running_ap(ctx)
      :ok = :sys.suspend(ctx.settings)

      try do
        :ok = Server.check_now(server)
        assert %{daemon: :running} = Server.get_state(server)
      after
        :sys.resume(ctx.settings)
      end
    end

    test "the policy is read once; while :deciding it is re-read on a timer", ctx do
      {:ok, policy} = Agent.start_link(fn -> {:deciding, 0} end)

      fun = fn ->
        Agent.get_and_update(policy, fn {mode, n} -> {mode, {mode, n + 1}} end)
      end

      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, policy_mode_fun: fun, policy_refresh_ms: 20)
      :ok = Server.check_now(server)
      await_state(&(&1.network == {:blocked, :needs_ethernet}))

      Agent.update(policy, fn {_, n} -> {:wired, n} end)
      assert_receive {:daemon_spec, :ap, _, _}, @wait

      {_, reads} = Agent.get(policy, & &1)

      for _ <- 1..3, do: :ok = Server.check_now(server)
      Process.sleep(60)
      assert Agent.get(policy, &elem(&1, 1)) == reads
    end

    test "a failed bridge removal is retried after :retry_interval", ctx do
      {:ok, fail?} = Agent.start_link(fn -> true end)
      base = FakeNet.opts(ctx.net)[:deconfigure_fn]

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :deconfigure_fn, fn ifname, o ->
          if ifname == "br0" and Agent.get(fail?, & &1),
            do: {:error, :busy},
            else: base.(ifname, o)
        end)

      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, network_opts: opts, retry_interval: 50)
      :ok = Server.check_now(server)
      await_state(&(&1.daemon == :running))

      capture_log(fn ->
        :ok = Settings.put(ctx.settings, %{mode: :off})
        await_state(&(&1.network == {:error, :busy}))
        Agent.update(fail?, fn _ -> false end)
        await_state(&(&1.network == :none))
      end)

      await_uplink_restored(ctx.net)
    end

    test "a superseded bridge enable is still recorded, then undone", ctx do
      test = self()
      base = FakeNet.opts(ctx.net)[:configure_fn]

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :configure_fn, fn
          "br0", config, o ->
            send(test, {:held, self()})

            receive do
              :go -> base.("br0", config, o)
            end

          ifname, config, o ->
            base.(ifname, config, o)
        end)

      ap_mode(ctx)
      server = start_server(ctx, network_opts: opts)
      :ok = Server.check_now(server)
      assert_receive {:held, task}, @wait

      :ok = Settings.put(ctx.settings, %{mode: :off})
      _ = Server.get_state(server)
      send(task, :go)

      await_state(&(&1.mode == :off and &1.network == :none))
      assert {:deconfigure, "br0", [persist: false]} in await_net_events(4)
      assert FakeNet.get(ctx.net, ["interface", "eth0", "config"]).ipv4 == %{method: :dhcp}
    end

    test "a failed network change is an error with no daemon", ctx do
      add_adapter(ctx.sys)
      ap_mode(ctx)

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :configure_fn, fn _, _, _ -> {:error, :boom} end)

      server = start_server(ctx, network_opts: opts)

      capture_log(fn ->
        :ok = Server.check_now(server)
        assert %{daemon: :stopped} = await_state(&(&1.network == {:error, :boom}))
      end)

      refute_received {:daemon_spec, _, _, _}
    end
  end

  describe "client power save" do
    defp power_save_cmds(events),
      do: for({:cmd, "iw", ["dev", _, _, "power_save" | _]} = e <- events, do: e)

    test "switched off on the netdev before the supplicant starts", ctx do
      {_server, _pid} = running_client(ctx)

      assert [
               {:cmd, "iw", ["dev", "wlan1", "set", "power_save", "off"]},
               {:cmd, "iw", ["dev", "wlan1", "get", "power_save"]},
               {:daemon_started, :client}
             ] =
               Enum.filter(
                 Fake.events(),
                 &(match?({:cmd, "iw", ["dev" | _]}, &1) or &1 == {:daemon_started, :client})
               )
    end

    test "never run for an AP", ctx do
      {_server, _pid} = running_ap(ctx)
      assert power_save_cmds(Fake.events()) == []
    end

    test "a failed command does not hold the supplicant, nor warn yet", ctx do
      Fake.put(:power_save_reply, {"command failed: Operation not supported (-95)\n", 161})

      log =
        capture_log(fn ->
          {_server, _pid} = running_client(ctx)
          await_state(&(&1.daemon == :running))
        end)

      # Retried once the supplicant runs (see ServerStatusTest); only that
      # failing too warns.
      refute log =~ "not confirmed off"
      # A set that failed is not read back.
      assert [{:cmd, "iw", ["dev", "wlan1", "set", "power_save", "off"]}] =
               power_save_cmds(Fake.events())
    end

    test "a command that never answers is cut off by the job deadline", ctx do
      Fake.put(:power_save_reply, :hang)

      log =
        capture_log(fn ->
          {_server, _pid} = running_client(ctx, job_timeout_ms: 200)
          assert %{daemon: :running} = await_state(&(&1.daemon == :running))
        end)

      assert log =~ "HaLow: :power_save job timed out"
    end

    test "re-issued before every supplicant restart", ctx do
      {_server, pid} = running_client(ctx)
      Fake.put(:log, [])

      capture_log(fn ->
        Process.exit(pid, :kill)
        assert_receive {:daemon_pid, :client, _}, @wait
      end)

      assert [
               {:cmd, "iw", ["dev", "wlan1", "set", "power_save", "off"]},
               {:cmd, "iw", ["dev", "wlan1", "get", "power_save"]}
             ] = power_save_cmds(Fake.events())

      assert Enum.find_index(Fake.events(), &match?({:cmd, "iw", ["dev" | _]}, &1)) <
               Enum.find_index(Fake.events(), &(&1 == {:daemon_started, :client}))
    end
  end

  describe "client addressing" do
    defp running_client(ctx, opts \\ []) do
      add_adapter(ctx.sys)
      client_mode(ctx)
      server = start_server(ctx, opts)
      :ok = Server.check_now(server)
      assert_receive {:daemon_pid, :client, pid}, @wait
      {server, pid}
    end

    defp addresses(ctx, server, ip) do
      addrs = [%{family: :inet, scope: :universe, address: ip, prefix_length: 24}]
      FakeNet.put(ctx.net, ["interface", "wlan1", "addresses"], addrs)
      send(server, {VintageNet, ["interface", "wlan1", "addresses"], nil, addrs, %{}})
    end

    test ":wired: supplicant first, then the station with IPv4 disabled", ctx do
      {_server, _pid} = running_client(ctx)

      assert %{client: %{ip: nil}} =
               await_state(&(&1.network == {:link_only, :ethernet_preferred}))

      assert [
               {:daemon_started, :client},
               {:net, {:configure, "wlan1", @station_off, [persist: false]}}
             ] = Enum.filter(Fake.events(), &match?({k, _} when k in [:net, :daemon_started], &1))

      refute Map.has_key?(Agent.get(ctx.net, & &1.props), {:persisted, "wlan1"})
    end

    test ":wireless: DHCP, and client.ip follows VintageNet's addresses", ctx do
      {server, _pid} = running_client(ctx, policy_mode_fun: fn -> :wireless end)
      await_state(&(&1.network == :dhcp and &1.daemon == :running))
      assert [{:configure, "wlan1", @station_dhcp, [persist: false]}] = net_events()

      addresses(ctx, server, {192, 168, 2, 77})
      assert %{client: %{ip: "192.168.2.77"}} = await_state(&(&1.client.ip != nil))
      assert Server.get_state(server).client.ip == "192.168.2.77"

      # A pass re-reads it; another interface's addresses are ignored.
      send(server, {VintageNet, ["interface", "eth0", "addresses"], nil, [], %{}})
      :ok = Server.check_now(server)
      assert Server.get_state(server).client.ip == "192.168.2.77"
    end

    test ":deciding: link only until the policy locks :wireless", ctx do
      {_server, _pid} = running_client(ctx, policy_mode_fun: fn -> :deciding end)
      await_state(&(&1.network == {:link_only, :policy_deciding}))

      Phoenix.PubSub.broadcast(ctx.pubsub, WifiPolicy.topic(), {:wifi_policy_mode, :wireless})
      await_state(&(&1.network == :dhcp))

      assert [
               {:configure, "wlan1", @station_off, _},
               {:configure, "wlan1", @station_dhcp, _}
             ] = net_events()
    end

    test "a policy change :wireless -> :wired re-addresses without restarting", ctx do
      {server, pid} = running_client(ctx, policy_mode_fun: fn -> :wireless end)
      await_state(&(&1.network == :dhcp))
      addresses(ctx, server, {192, 168, 2, 77})
      await_state(&(&1.client.ip != nil))

      Phoenix.PubSub.broadcast(ctx.pubsub, WifiPolicy.topic(), {:wifi_policy_mode, :wired})

      assert %{client: %{ip: nil}} =
               await_state(&(&1.network == {:link_only, :ethernet_preferred}))

      assert [_, {:configure, "wlan1", @station_off, [persist: false]}] = net_events()
      assert Process.alive?(pid)
      refute_received {:daemon_pid, _, _}
    end

    test "leaving client mode deconfigures the station before the supplicant stops", ctx do
      {_server, _pid} = running_client(ctx)
      await_state(&match?({:link_only, _}, &1.network))
      Fake.put(:log, [])

      :ok = Settings.put(ctx.settings, %{mode: :off})
      await_state(&(&1.mode == :off and &1.daemon == :stopped))

      assert await_events(2) == [
               {:net, {:deconfigure, "wlan1", [persist: false]}},
               {:daemon_stopped, :client}
             ]
    end

    test "a module reload deconfigures the station first", ctx do
      {server, _pid} = running_client(ctx)
      await_state(&match?({:link_only, _}, &1.network))
      Fake.put(:log, [])

      File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "JP\n")
      :ok = Server.check_now(server)
      assert_receive {:daemon_pid, :client, _}, @wait

      assert await_events(10) == [
               {:net, {:deconfigure, "wlan1", [persist: false]}},
               {:daemon_stopped, :client},
               {:cmd, "rmmod", ["morse"]},
               {:cmd, "modprobe", ["morse", "country=US"]},
               {:cmd, "dmesg", []},
               {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
               # Power save is switched off on the new netdev before the start.
               {:cmd, "iw", ["dev", "wlan1", "set", "power_save", "off"]},
               {:cmd, "iw", ["dev", "wlan1", "get", "power_save"]},
               {:daemon_started, :client},
               {:net, {:configure, "wlan1", @station_off, [persist: false]}}
             ]
    end

    test "a regulatory-domain reload deconfigures the station first", ctx do
      {server, _pid} = running_client(ctx)
      await_state(&match?({:link_only, _}, &1.network))
      Fake.put(:log, [])
      Fake.put(:regdom, "00")

      capture_log(fn ->
        send(server, :poll)
        assert_receive {:daemon_pid, :client, _}, @wait
      end)

      assert [
               {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
               {:net, {:deconfigure, "wlan1", [persist: false]}},
               {:daemon_stopped, :client},
               {:cmd, "rmmod", ["morse"]},
               {:cmd, "modprobe", ["morse", "country=US"]} | _
             ] = await_events(8)
    end

    test "a regulatory poll keeps reporting the station's status", ctx do
      {server, _pid} = running_client(ctx, policy_mode_fun: fn -> :wireless end)
      await_state(&(&1.network == :dhcp and &1.daemon == :running))
      Fake.put(:block, "iw")

      send(server, :poll)
      assert_receive {:blocked, task}, @wait
      assert Server.get_state(server).network == :dhcp

      send(task, {:release, {"phy#0\ncountry US: DFS-invalid\n\n", 0}})
      :ok = Server.check_now(server)
      assert Server.get_state(server).network == :dhcp
      assert [{:configure, "wlan1", @station_dhcp, _}] = net_events()
    end

    test "adapter removal deconfigures the station", ctx do
      {_server, pid} = running_client(ctx)
      await_state(&match?({:link_only, _}, &1.network))
      Fake.put(:log, [])
      remove_adapter(ctx.sys)

      capture_log(fn ->
        Process.exit(pid, :kill)
        await_state(&(not &1.present?))
      end)

      assert {:deconfigure, "wlan1", [persist: false]} in await_net_events(1)
      assert FakeNet.get(ctx.net, ["interface", "wlan1", "type"]) == VintageNet.Technology.Null
    end

    test "a station left by an earlier run is swept at start", ctx do
      FakeNet.put(ctx.net, ["interface", "wlan1", "type"], StationTechnology)
      FakeNet.put(ctx.net, ["interface", "wlan1", "config"], @station_dhcp)
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx)
      :ok = Server.check_now(server)
      await_state(&(&1.daemon == :running))

      assert [{:deconfigure, "wlan1", [persist: false]} | _] = net_events()
    end

    test "a restart straight into client mode sweeps stations on other netdevs", ctx do
      FakeNet.put(ctx.net, ["interface", "wlan9", "type"], StationTechnology)
      FakeNet.put(ctx.net, ["interface", "wlan9", "config"], @station_dhcp)
      add_adapter(ctx.sys)
      add_netdev(ctx.sys)
      File.mkdir_p!(Path.join(ctx.sys, "module/morse/parameters"))
      File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "US\n")
      client_mode(ctx)
      server = start_server(ctx)
      :ok = Server.check_now(server)
      assert_receive {:daemon_pid, :client, _}, @wait
      await_state(&(&1.network == {:link_only, :ethernet_preferred}))

      events = net_events()
      assert {:deconfigure, "wlan9", [persist: false]} in events
      refute Enum.any?(events, &match?({:deconfigure, "wlan1", _}, &1))
      assert {:configure, "wlan1", @station_off, [persist: false]} in events
      assert FakeNet.get(ctx.net, ["interface", "wlan9", "type"]) == VintageNet.Technology.Null
    end

    test "a settings change during the start-up sweep still cleans up the kept station",
         ctx do
      FakeNet.put(ctx.net, ["interface", "wlan1", "type"], StationTechnology)
      FakeNet.put(ctx.net, ["interface", "wlan1", "config"], @station_dhcp)
      add_adapter(ctx.sys)
      add_netdev(ctx.sys)
      File.mkdir_p!(Path.join(ctx.sys, "module/morse/parameters"))
      File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "US\n")
      client_mode(ctx)

      test = self()
      {:ok, gate} = Agent.start_link(fn -> true end)
      base = FakeNet.opts(ctx.net)[:match_fn]

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :match_fn, fn
          ["interface", :_, "config"] = pattern ->
            if Agent.get_and_update(gate, &{&1, false}) do
              send(test, {:sweep_blocked, self()})
              receive do: (:release -> :ok)
            end

            base.(pattern)

          pattern ->
            base.(pattern)
        end)

      server = start_server(ctx, network_opts: opts)
      :ok = Server.check_now(server)
      assert_receive {:sweep_blocked, job}, @wait

      :ok = Settings.put(ctx.settings, %{mode: :off})
      _ = Server.get_state(server)
      send(job, :release)

      assert {:deconfigure, "wlan1", [persist: false]} in await_net_events(1)
      assert FakeNet.get(ctx.net, ["interface", "wlan1", "type"]) == VintageNet.Technology.Null
    end

    test "a failed start-up sweep does not hold the AP", ctx do
      FakeNet.put(ctx.net, ["interface", "wlan9", "type"], StationTechnology)
      FakeNet.put(ctx.net, ["interface", "wlan9", "config"], @station_dhcp)
      add_adapter(ctx.sys)
      ap_mode(ctx)

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :deconfigure_fn, fn _, _ -> {:error, :busy} end)

      server = start_server(ctx, network_opts: opts)

      capture_log(fn ->
        :ok = Server.check_now(server)
        assert_receive {:daemon_pid, :ap, _}, @wait
        assert %{network: :bridged} = await_state(&(&1.daemon == :running))
      end)
    end

    test "a failed station_up keeps the supplicant and retries the addressing", ctx do
      {:ok, fail?} = Agent.start_link(fn -> true end)
      base = FakeNet.opts(ctx.net)[:configure_fn]

      opts =
        Keyword.put(FakeNet.opts(ctx.net), :configure_fn, fn
          "wlan1", config, o ->
            if Agent.get(fail?, & &1), do: {:error, :boom}, else: base.("wlan1", config, o)

          ifname, config, o ->
            base.(ifname, config, o)
        end)

      capture_log(fn ->
        {server, pid} = running_client(ctx, network_opts: opts, retry_interval: 50)

        assert %{daemon: :running} = await_state(&(&1.network == {:error, :boom}))
        assert Process.alive?(pid)
        refute {:daemon_stopped, :client} in Fake.events()

        Agent.update(fail?, fn _ -> false end)
        await_state(&(&1.network == {:link_only, :ethernet_preferred}))
        assert Process.alive?(pid)
        assert %{daemon: :running} = Server.get_state(server)
      end)
    end

    test "nothing is swept or configured when there is no station", ctx do
      server = start_server(ctx)
      :ok = Server.check_now(server)
      _ = Server.get_state(server)
      :ok = Server.check_now(server)
      assert net_events() == []
    end
  end

  defp await_net_events(count, tries \\ 50) do
    events = net_events()

    cond do
      length(events) >= count -> events
      tries == 0 -> flunk("net events: #{inspect(events)}")
      true -> Process.sleep(10) && await_net_events(count, tries - 1)
    end
  end

  describe "retries, guards and job results" do
    test "a module error is retried after :retry_interval", ctx do
      Fake.put(:modprobe_reply, {"FATAL: busy\n", 1})
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, retry_interval: 50)

      capture_log(fn ->
        :ok = Server.check_now(server)
        await_state(&match?({:error, {:module, _}}, &1.daemon))
        assert_received {:cmd, "modprobe", _}

        # Not retried before the interval, then retried and recovered.
        Fake.put(:modprobe_reply, nil)
        refute_receive {:cmd, "modprobe", _}, 20
        assert_receive {:cmd, "modprobe", ["morse", "country=US"]}, @wait
        await_state(&(&1.daemon == :running))
      end)
    end

    test "a module that keeps reporting another country is one load, then an error", ctx do
      # The module accepts country=US but reports JP: loading again would loop.
      Fake.put(:loaded_country, "JP")
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, debounce_ms: 1)

      log =
        capture_log(fn ->
          :ok = Server.check_now(server)
          await_state(&match?({:error, {:module, {:country_mismatch, "JP"}}}, &1.daemon))

          # The load's own uevents must not reset the guard.
          send(server, %PropertyTable.Event{property: ["devices", "virtual", "net", "wlan1"]})
          Process.sleep(20)
          :ok = Server.check_now(server)
        end)

      assert log =~ "reports JP"
      assert Enum.count(Fake.events(), &match?({:cmd, "modprobe", _}, &1)) == 1
      refute Enum.any?(Fake.events(), &match?({:cmd, "rmmod", _}, &1))
      assert %{daemon: {:error, {:module, {:country_mismatch, "JP"}}}} = Server.get_state(server)
    end

    test "a hotplug event during a module load keeps the load's result", ctx do
      Fake.put(:block, "modprobe")
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, debounce_ms: 1)
      :ok = Server.check_now(server)
      assert_receive {:blocked, task}, @wait

      send(server, %PropertyTable.Event{property: ["devices", "virtual", "net", "wlan1"]})
      Process.sleep(20)
      _ = Server.get_state(server)

      log =
        capture_log(fn ->
          send(task, {:release, {"FATAL: boom\n", 1}})
          await_state(&match?({:error, {:module, {1, "FATAL: boom"}}}, &1.daemon))
        end)

      # Reported, and not retried at once (retry_interval: 0 disables it).
      assert log =~ "failed"
      :ok = Server.check_now(server)
      assert Enum.count(Fake.events(), &match?({:cmd, "modprobe", _}, &1)) == 1
    end

    test "a superseded successful load still counts as loaded", ctx do
      Fake.put(:block, "modprobe")
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx)
      :ok = Server.check_now(server)
      assert_receive {:blocked, task}, @wait

      ap_mode(ctx, "newer")
      _ = Server.get_state(server)

      log =
        capture_log(fn ->
          # What the blocked modprobe did, before it reports back.
          File.mkdir_p!(Path.join(ctx.sys, "module/morse/parameters"))
          File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "US\n")
          add_netdev(ctx.sys)
          send(task, {:release, {"", 0}})
          await_state(&(&1.daemon == :running and &1.ap.ssid == "newer"))
        end)

      refute log =~ "failed"
      assert Enum.count(Fake.events(), &match?({:cmd, "modprobe", _}, &1)) == 1
      assert {:cmd, "dmesg", []} in Fake.events()
    end

    test "a crashed job is an error, not a wedge", ctx do
      Fake.put(:modprobe_reply, :raise)
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx)

      capture_log(fn ->
        :ok = Server.check_now(server)
        await_state(&match?({:error, {:module, {:crashed, _}}}, &1.daemon))
      end)

      assert %{daemon: {:error, {:module, {:crashed, _}}}} = Server.get_state(server)
    end

    test "a daemon_fun error backs off and retries", ctx do
      test = self()
      Agent.start_link(fn -> 0 end, name: :halow_daemon_fun_calls)

      daemon_fun = fn mode, _config, dopts ->
        case Agent.get_and_update(:halow_daemon_fun_calls, &{&1, &1 + 1}) do
          0 ->
            {:error, :render_failed}

          _ ->
            {:ok,
             %{
               id: :fake_daemon,
               start: {FakeDaemon, :start_link, [test, mode, dopts[:log_fun]]},
               restart: :temporary
             }}
        end
      end

      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, daemon_fun: daemon_fun)

      capture_log(fn ->
        :ok = Server.check_now(server)
        await_state(&(&1.daemon == {:error, :render_failed}))
        assert_receive {:daemon_pid, :ap, _}, @wait
        await_state(&(&1.daemon == :running))
      end)
    end

    test "a daemon that ran past :fast_failure_ms resets the crash count", ctx do
      clock = start_supervised!({Agent, fn -> 0 end}, id: :clock)
      now_fun = fn -> Agent.get(clock, & &1) end
      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, now_fun: now_fun, fast_failure_ms: 1_000, max_fast_failures: 2)
      :ok = Server.check_now(server)
      assert_receive {:daemon_pid, :ap, pid}, @wait
      _ = Server.get_state(server)

      capture_log(fn ->
        # Crashes far apart are never a crashloop.
        pid =
          Enum.reduce(1..3, pid, fn _, pid ->
            Agent.update(clock, &(&1 + 5_000))
            Process.exit(pid, :kill)
            assert_receive {:daemon_pid, :ap, next}, @wait
            # The server reads the clock right after the child starts.
            _ = Server.get_state(server)
            next
          end)

        # A quick one right after a slow one makes two in a row.
        Process.exit(pid, :kill)
        await_state(&(&1.daemon == {:error, :crashloop}))
      end)
    end

    test "log lines from a stopped daemon are not kept", ctx do
      {server, _pid} = running_ap(ctx)
      assert_received {:daemon_spec, :ap, _, dopts}
      :ok = Settings.put(ctx.settings, %{mode: :off})
      await_state(&(&1.daemon == :stopped))

      dopts[:log_fun].("late line")
      _ = Server.get_state(server)
      refute "late line" in :sys.get_state(server).log.tail
    end

    test "rendered configs are removed at start and when the daemon stops", ctx do
      run_dir = Path.join(ctx.sys, "run")
      File.mkdir_p!(run_dir)
      stale = Path.join(run_dir, "wpa_supplicant.conf")
      File.write!(stale, "sae_password=old")
      test = self()

      daemon_fun = fn mode, _config, dopts ->
        File.write!(Path.join(run_dir, "hostapd.conf"), "sae_password=x")

        {:ok,
         %{
           id: :fake_daemon,
           start: {FakeDaemon, :start_link, [test, mode, dopts[:log_fun]]},
           restart: :temporary
         }}
      end

      add_adapter(ctx.sys)
      ap_mode(ctx)
      server = start_server(ctx, daemon_fun: daemon_fun, daemon_opts: [run_dir: run_dir])
      refute File.exists?(stale)

      :ok = Server.check_now(server)
      await_state(&(&1.daemon == :running))
      assert File.exists?(Path.join(run_dir, "hostapd.conf"))

      :ok = Settings.put(ctx.settings, %{mode: :off})
      await_state(&(&1.daemon == :stopped))
      refute File.exists?(Path.join(run_dir, "hostapd.conf"))
    end

    test "an idle pass makes no daemon-supervisor calls after the first sweep", ctx do
      server = start_server(ctx, daemon_supervisor: :halow_no_such_supervisor)

      # The first passes may run a station sweep job before the daemon step.
      first =
        capture_log(fn ->
          for _ <- 1..5 do
            :ok = Server.check_now(server)
            Process.sleep(10)
          end
        end)

      assert first =~ "which exited"

      again = capture_log(fn -> :ok = Server.check_now(server) end)
      refute again =~ "exited"
    end

    test "a radio that keeps drifting is reported as flapping and reloads back off", ctx do
      clock = start_supervised!({Agent, fn -> 0 end}, id: :clock)
      now_fun = fn -> Agent.get(clock, & &1) end

      {server, _pid} =
        (fn ->
           add_adapter(ctx.sys)
           ap_mode(ctx)

           server =
             start_server(ctx,
               now_fun: now_fun,
               regdom_flap_max: 1,
               regdom_flap_backoff_ms: 10_000
             )

           :ok = Server.check_now(server)
           assert_receive {:daemon_pid, :ap, pid}, @wait
           await_state(&(&1.daemon == :running))
           {server, pid}
         end).()

      drift = fn ->
        Agent.update(clock, &(&1 + 1_000))
        Fake.put(:regdom, "00")
        send(server, :poll)
      end

      capture_log(fn ->
        # Two drift reloads within the window: flapping.
        for _ <- 1..2 do
          drift.()
          assert_receive {:daemon_pid, :ap, _}, @wait
        end

        assert %{regdom_flapping?: true} = await_state(& &1.regdom_flapping?)

        # A third drift inside the backoff is served through, no reload.
        Fake.put(:log, [])
        drift.()
        assert_receive {:cmd, "iw", _}, @wait
        _ = Server.get_state(server)
        refute_receive {:daemon_pid, :ap, _}, 50
        refute {:cmd, "rmmod", ["morse"]} in Fake.events()
        assert %{daemon: :running} = Server.get_state(server)

        # Once the backoff has passed, it reloads again.
        Agent.update(clock, &(&1 + 10_000))
        drift.()
        assert_receive {:daemon_pid, :ap, _}, @wait
      end)
    end
  end
end
