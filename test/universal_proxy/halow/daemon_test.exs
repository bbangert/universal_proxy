defmodule UniversalProxy.HaLow.DaemonTest do
  use ExUnit.Case, async: true

  import Bitwise
  import ExUnit.CaptureLog

  alias UniversalProxy.HaLow.{Daemon, Hostapd, Supplicant}

  @moduletag :tmp_dir
  @pass "correct horse battery"

  setup %{tmp_dir: tmp_dir} do
    bin = Path.join(tmp_dir, "bin")
    tools = Path.join(tmp_dir, "tools")
    File.mkdir_p!(bin)
    File.mkdir_p!(tools)

    for name <- ["hostapd_s1g", "wpa_supplicant_s1g"], do: File.touch!(Path.join(bin, name))
    File.touch!(Path.join(tools, "morse_cli"))

    opts = [
      run_dir: Path.join(tmp_dir, "run/halow"),
      bin_dirs: [bin, tools],
      search_path?: false
    ]

    {:ok, opts: opts, bin: bin, tools: tools}
  end

  defp mode(path), do: File.stat!(path).mode &&& 0o777

  defp ap do
    %{ssid: "mesh", passphrase: @pass, country: "US", interface: "wlan1"}
  end

  describe "Hostapd" do
    test "prepare_runtime/2 writes a 0600 config with 0700 dirs", %{opts: opts} do
      assert {:ok, conf} = Hostapd.prepare_runtime(ap(), opts)
      assert conf == Path.join(opts[:run_dir], "hostapd.conf")
      assert mode(conf) == 0o600
      assert mode(opts[:run_dir]) == 0o700
      assert mode(Hostapd.ctrl_dir(opts)) == 0o700

      content = File.read!(conf)
      assert content =~ "interface=wlan1\n"
      assert content =~ "ctrl_interface=#{Hostapd.ctrl_dir(opts)}\n"
      assert content =~ "ssid2=#{Base.encode16("mesh", case: :lower)}\n"
      assert content =~ "channel=28\n"
      refute content =~ "bridge="
    end

    test "an existing world-readable file is tightened before rewriting", %{opts: opts} do
      File.mkdir_p!(opts[:run_dir])
      conf = Hostapd.conf_path(opts)
      File.write!(conf, "old")
      File.chmod!(conf, 0o644)
      assert {:ok, ^conf} = Hostapd.prepare_runtime(ap(), opts)
      assert mode(conf) == 0o600
    end

    test "an invalid config writes nothing", %{opts: opts} do
      assert {:error, {:invalid_config, {:passphrase, :bad_length}}} =
               Hostapd.prepare_runtime(%{ap() | passphrase: "x"}, opts)

      refute File.exists?(Hostapd.conf_path(opts))
    end

    test "child_spec/1: argv, temporary restart, PATH with morse_cli first", %{
      opts: opts,
      bin: bin,
      tools: tools
    } do
      spec = Hostapd.child_spec(opts)
      assert spec.restart == :temporary
      assert spec.id == :halow_hostapd

      {MuonTrap.Daemon, :start_link, [binary, args, daemon_opts]} = spec.start
      assert binary == Path.join(bin, "hostapd_s1g")
      assert args == [Hostapd.conf_path(opts)]
      assert daemon_opts[:env] == [{"PATH", "#{tools}:#{bin}"}]
      assert daemon_opts[:log_output] == :info
      assert daemon_opts[:log_prefix] == "hostapd_s1g: "
      assert is_function(daemon_opts[:logger_fun], 1)
      refute Enum.any?(args, &String.starts_with?(&1, "-d"))
    end

    test "available?/1 reflects discovery", %{opts: opts, bin: bin} do
      assert Hostapd.available?(opts)
      File.rm!(Path.join(bin, "hostapd_s1g"))
      refute Hostapd.available?(opts)
    end
  end

  describe "Supplicant" do
    test "prepare_runtime/2 and child_spec/1", %{opts: opts, bin: bin} do
      client = %{ssid: "mesh", passphrase: @pass, country: "US"}
      assert {:ok, conf} = Supplicant.prepare_runtime(client, opts)
      assert mode(conf) == 0o600
      assert mode(Supplicant.ctrl_dir(opts)) == 0o700
      assert File.read!(conf) =~ "ctrl_interface=#{Supplicant.ctrl_dir(opts)}\n"

      spec = Supplicant.child_spec([ifname: "wlan1"] ++ opts)
      assert spec.restart == :temporary
      {MuonTrap.Daemon, :start_link, [binary, args, _]} = spec.start
      assert binary == Path.join(bin, "wpa_supplicant_s1g")
      assert args == ["-i", "wlan1", "-D", "nl80211", "-c", conf]
    end

    test "child_spec/1 refuses a bad interface name", %{opts: opts} do
      assert_raise ArgumentError, fn -> Supplicant.child_spec([ifname: "wlan1; rm"] ++ opts) end
    end
  end

  describe "logging" do
    test "a real daemon runs with the PATH env", %{tmp_dir: tmp_dir} do
      script = Path.join(tmp_dir, "echo_path")
      File.write!(script, "#!/bin/sh\necho \"PATH=$PATH\"\nexec /bin/sleep 60\n")
      File.chmod!(script, 0o755)
      test = self()

      spec =
        Daemon.child_spec(:t, script, [], "t: ",
          bin_dirs: ["/x", "/y"],
          search_path?: false,
          log_fun: &send(test, {:line, &1})
        )

      capture_log(fn ->
        pid = start_supervised!(spec)
        # Generous: a real subprocess under a loaded async run. MuonTrap
        # kills the sleep on stop.
        assert_receive {:line, "PATH=/x:/y"}, 10_000
        :ok = stop_supervised(:t)
        refute Process.alive?(pid)
      end)
    end
  end

  describe "Server.default_daemon/3" do
    alias UniversalProxy.HaLow.Server

    test "renders the config and returns the daemon spec", %{opts: opts} do
      assert {:ok, spec} = Server.default_daemon(:ap, ap(), opts)
      assert spec.id == :halow_hostapd
      assert File.exists?(Hostapd.conf_path(opts))

      client = %{ssid: "mesh", passphrase: @pass, country: "US"}
      assert {:ok, spec} = Server.default_daemon(:client, client, [ifname: "wlan1"] ++ opts)
      assert spec.id == :halow_supplicant
    end

    test "a missing binary is an error, nothing written", %{opts: opts, bin: bin, tools: tools} do
      File.rm!(Path.join(tools, "morse_cli"))
      assert {:error, {:missing_binary, "morse_cli"}} = Server.default_daemon(:ap, ap(), opts)
      File.rm!(Path.join(bin, "hostapd_s1g"))
      assert {:error, {:missing_binary, "hostapd_s1g"}} = Server.default_daemon(:ap, ap(), opts)
      refute File.exists?(Hostapd.conf_path(opts))
    end
  end
end
