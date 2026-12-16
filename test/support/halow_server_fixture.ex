defmodule UniversalProxy.HaLow.ServerFixture do
  @moduledoc false
  # A compact fake world for `UniversalProxy.HaLow.Server` tests that only
  # need a daemon running: a sysfs tree under a tmp dir, a named-Agent
  # runner that plays modprobe/rmmod/dmesg/iw and the control-socket CLIs,
  # and a GenServer standing in for the daemon. Users are `async: false`
  # (the runner is reached by name).

  import ExUnit.Assertions

  alias UniversalProxy.HaLow.{FakeNet, Server, Settings}

  @slot "1-1.3"
  @pass "correct horse battery"

  def slot, do: @slot
  def pass, do: @pass

  defmodule Fake do
    @moduledoc false
    use Agent

    @behaviour UniversalProxy.HaLow.Runner

    def start_link(%{} = init), do: Agent.start_link(fn -> init end, name: __MODULE__)

    def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))
    def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
    def log(event), do: Agent.update(__MODULE__, &Map.update!(&1, :log, fn l -> l ++ [event] end))
    def events, do: get(:log)

    @doc "Reply to `<binary> ... <last arg>` with `reply` (`{out, status}` or a fun)."
    def reply_to(binary, last_arg, reply), do: put({:reply, binary, last_arg}, reply)

    @impl true
    def cmd(binary, args, _opts) do
      name = Path.basename(binary)
      log({:cmd, name, args})
      send(get(:test), {:cmd, name, args})

      case get({:reply, name, List.last(args)}) do
        nil -> reply(name, args)
        fun when is_function(fun, 0) -> fun.()
        reply -> reply
      end
    end

    defp reply("modprobe", ["morse", "country=" <> country]) do
      sys = get(:sys)
      File.mkdir_p!(Path.join(sys, "module/morse/parameters"))
      File.write!(Path.join(sys, "module/morse/parameters/country"), country <> "\n")

      if get(:netdev_on_load) != false and File.dir?(Path.join(sys, "bus/usb/devices/1-1.3")),
        do: UniversalProxy.HaLow.ServerFixture.add_netdev(sys)

      {"", 0}
    end

    defp reply("rmmod", ["morse"]) do
      sys = get(:sys)
      File.rm_rf!(Path.join(sys, "module/morse"))
      File.rm_rf!(Path.join(sys, "class/net/wlan1"))
      {"", 0}
    end

    defp reply("dmesg", []), do: {get(:dmesg) || "", 0}
    defp reply("iw", ["phy", _phy, "reg", "get"]), do: {"phy#0\ncountry US: DFS-invalid\n\n", 0}
    defp reply("iw", ["dev", _if, "set", "power_save", "off"]), do: {"", 0}
    defp reply("iw", ["dev", _if, "get", "power_save"]), do: {"Power save: off\n", 0}
    defp reply(_name, _args), do: {"Failed to connect to daemon\n", 255}
  end

  defmodule FakeDaemon do
    @moduledoc false
    use GenServer

    def start_link(test, mode), do: GenServer.start_link(__MODULE__, {test, mode})

    @impl true
    def init({test, mode}) do
      Process.flag(:trap_exit, true)
      Fake.log({:daemon_started, mode})
      send(test, {:daemon_pid, mode, self()})
      {:ok, mode}
    end

    @impl true
    def terminate(_reason, mode), do: Fake.log({:daemon_stopped, mode})
  end

  def add_adapter(sys) do
    dir = Path.join(sys, "bus/usb/devices/#{@slot}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "idVendor"), "325b\n")
    File.write!(Path.join(dir, "idProduct"), "8100\n")
  end

  def remove_adapter(sys) do
    File.rm_rf!(Path.join(sys, "bus/usb/devices/#{@slot}"))
    File.rm_rf!(Path.join(sys, "class/net/wlan1"))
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

  @doc "Start the fake world under the test supervisor; returns the context additions."
  def setup_world(%{tmp_dir: tmp_dir}) do
    sys = Path.join(tmp_dir, "sys")
    File.mkdir_p!(sys)

    ExUnit.Callbacks.start_supervised!(
      {Fake, %{test: self(), sys: sys, log: [], dmesg: "[    1.000000] morse_usb: loaded\n"}}
    )

    pubsub = :"halow_fixture_pubsub_#{System.unique_integer([:positive])}"
    ExUnit.Callbacks.start_supervised!({Phoenix.PubSub, name: pubsub})

    settings =
      ExUnit.Callbacks.start_supervised!(
        {Settings,
         name: nil,
         table: :"halow_fixture_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "settings.dets"),
         pubsub: pubsub},
        id: :settings
      )

    daemon_sup =
      ExUnit.Callbacks.start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :dsup)

    task_sup = ExUnit.Callbacks.start_supervised!({Task.Supervisor, []}, id: :tsup)
    :ok = Phoenix.PubSub.subscribe(pubsub, Server.topic())

    net =
      ExUnit.Callbacks.start_supervised!(
        {FakeNet,
         props: FakeNet.ethernet("eth0", "b8:27:eb:01:02:03"),
         notify: fn
           {:subscribe, _} -> :ok
           call -> Fake.log({:net, call})
         end},
        id: :net
      )

    %{
      sys: sys,
      settings: settings,
      pubsub: pubsub,
      daemon_sup: daemon_sup,
      task_sup: task_sup,
      net: net
    }
  end

  def start_server(ctx, opts \\ []) do
    test = self()

    daemon_fun = fn mode, _config, _dopts ->
      {:ok,
       %{
         id: :fake_daemon,
         start: {FakeDaemon, :start_link, [test, mode]},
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
      daemon_opts: [run_dir: run_dir(ctx), bin_dirs: [], search_path?: false],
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

    ExUnit.Callbacks.start_supervised!({Server, Keyword.merge(defaults, opts)}, id: :server)
  end

  @doc "The daemons' runtime directory (control sockets under it)."
  def run_dir(ctx), do: Path.join(ctx.tmp_dir, "run")

  def ap_mode(ctx, ssid \\ "mesh"),
    do: :ok = Settings.put(ctx.settings, %{mode: :ap, ap: %{ssid: ssid, passphrase: @pass}})

  def client_mode(ctx),
    do:
      :ok =
        Settings.put(ctx.settings, %{mode: :client, client: %{ssid: "up", passphrase: @pass}})

  def off_mode(ctx), do: :ok = Settings.put(ctx.settings, %{mode: :off})

  @doc "Wait for a broadcast payload matching `fun`."
  def await_state(fun, timeout \\ 2_000) do
    receive do
      {:halow_state, payload} ->
        Process.put(:payloads, [payload | Process.get(:payloads, [])])
        if fun.(payload), do: payload, else: await_state(fun, timeout)
    after
      timeout -> flunk("no matching :halow_state; last: #{inspect(Process.get(:payloads))}")
    end
  end

  @doc "Adapter in, `mode` set, server started and its daemon running."
  def running(ctx, mode, opts \\ []) do
    add_adapter(ctx.sys)
    if mode == :ap, do: ap_mode(ctx), else: client_mode(ctx)
    server = start_server(ctx, opts)
    :ok = Server.check_now(server)
    assert_receive {:daemon_pid, ^mode, pid}, 2_000
    await_state(&(&1.daemon == :running and &1.mode == mode))
    {server, pid}
  end
end
