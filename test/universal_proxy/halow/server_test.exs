defmodule UniversalProxy.HaLow.ServerTest do
  # async: false — the fake runner is reached through one named Agent
  # (Kmod hands a runner nothing but argv and a timeout).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias UniversalProxy.HaLow.{Server, Settings}

  @moduletag :tmp_dir
  @pass "correct horse battery"
  @slot "1-1.3"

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

      case Agent.get_and_update(__MODULE__, fn s -> {s.block, %{s | block: nil}} end) do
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
          File.write!(Path.join(sys, "module/morse/parameters/country"), country <> "\n")
          put(:regdom, get(:regdom_on_load))
          if get(:netdev_on_load), do: UniversalProxy.HaLow.ServerTest.add_netdev(sys)
          {"", 0}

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

    {:ok,
     sys: sys, settings: settings, pubsub: pubsub, daemon_sup: daemon_sup, task_sup: task_sup}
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
  defp await_state(fun, timeout \\ 1_000) do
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
    assert_receive {:daemon_pid, :ap, pid}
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

    assert_receive {:cmd, "modprobe", ["morse", "country=US"]}
    assert_receive {:cmd, "dmesg", []}
    assert_receive {:daemon_spec, :ap, config, dopts}
    assert config.interface == "wlan1"
    assert config.country == "US"
    refute Map.has_key?(config, :bridge)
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
             network: :none,
             client: nil,
             ap: %{
               ssid: "mesh",
               channel: 28,
               op_class: 71,
               width_mhz: 8,
               freq_mhz: 916.0,
               stations: []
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

    assert_receive {:cmd, "modprobe", ["morse", "country=US"]}
    assert_receive {:daemon_spec, :client, config, dopts}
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
    assert_receive {:daemon_pid, :ap, _}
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

    assert_receive {:daemon_pid, :client, _}
    await_state(&(&1.mode == :client and &1.daemon == :running))

    assert Fake.events() == [
             {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
             {:daemon_stopped, :ap},
             {:daemon_started, :client}
           ]
  end

  test "a settings change restarts the daemon; an unrelated pass does not", ctx do
    {server, _pid} = running_ap(ctx)
    :ok = Server.check_now(server)
    refute_receive {:halow_state, _}, 50
    refute_received {:daemon_pid, _, _}

    ap_mode(ctx, "renamed")
    assert_receive {:daemon_pid, :ap, _}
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
    assert_receive {:daemon_pid, :ap, _}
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
        assert_receive {:daemon_pid, :ap, pid2}
        Process.exit(pid2, :kill)
        assert_receive {:daemon_pid, :ap, pid3}
        Process.exit(pid3, :kill)

        state = await_state(&(&1.daemon == {:error, :crashloop}))
        assert state.last_log == ["ap starting"]
        refute_receive {:daemon_pid, _, _}, 150
      end)

    assert log =~ "giving up"

    ap_mode(ctx, "fixed")
    assert_receive {:daemon_pid, :ap, _}
    await_state(&(&1.daemon == :running))
  end

  test "netdev never appears: bounded retries then :no_netdev", ctx do
    Fake.put(:netdev_on_load, false)
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)
    :ok = Server.check_now(server)

    assert_receive {:cmd, "modprobe", _}
    await_state(&(&1.daemon == :starting))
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
    assert_receive {:blocked, task}

    # A settings change while modprobe is in flight bumps the generation.
    ap_mode(ctx, "newer")
    _ = Server.get_state(server)

    capture_log(fn ->
      send(task, {:release, {"FATAL: boom\n", 1}})
      # The failure belonged to the older generation: dropped, and the
      # pass that follows loads the module again.
      assert_receive {:cmd, "modprobe", ["morse", "country=US"]}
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
    assert_receive {:blocked, task}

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
        assert_receive {:daemon_pid, :ap, _}
        await_state(&(&1.daemon == :running))
      end)

    assert log =~ ~s(regulatory domain is "00", not US; reloading morse)

    assert Fake.events() == [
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
    assert_receive {:cmd, "iw", ["phy", "phy0", "reg", "get"]}
    refute_receive {:daemon_pid, _, _}, 50
    assert Process.alive?(pid)

    Fake.put(:regdom, "00")

    capture_log(fn ->
      send(server, :poll)
      assert_receive {:daemon_pid, :ap, pid2}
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

  test "an unreadable regulatory domain does not hold the daemon", ctx do
    Fake.put(:regdom, nil)
    Fake.put(:regdom_on_load, nil)
    add_adapter(ctx.sys)
    ap_mode(ctx)
    server = start_server(ctx)

    log =
      capture_log(fn ->
        :ok = Server.check_now(server)
        assert_receive {:daemon_pid, :ap, _}
        await_state(&(&1.daemon == :running))
      end)

    assert log =~ "cannot read"
  end
end
