defmodule UniversalProxy.HaLow.ServerStallTest do
  # async: false — the fake runner is one named Agent.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import UniversalProxy.HaLow.ServerFixture

  alias UniversalProxy.HaLow.Server
  alias UniversalProxy.HaLow.ServerFixture.Fake

  @moduletag :tmp_dir

  # The adapter is at 1-1.3: port 3 of hub 1-1.
  @disable "bus/usb/devices/1-1:1.0/1-1-port3/disable"
  @wedge [
    "morse_usb 1-1.3:1.0: morse_usb_cmd: timed out waiting for urb",
    "morse_usb 1-1.3:1.0: morse_usb_cmd error -110",
    "morse_usb 1-1.3:1.0: morse_usb_dm_read failed (errno=-110)"
  ]
  @teardown [
    "morse_usb 1-1.3:1.0: morse_skbq_tx fail: -19",
    "Command morse_cmd_set_channel failed with rc -19 (0x13)",
    "morse_mac_ops_start: failed (ret:-19)"
  ]

  setup ctx do
    world = setup_world(ctx)
    File.mkdir_p!(Path.dirname(Path.join(world.sys, @disable)))
    File.write!(Path.join(world.sys, @disable), "0")
    Fake.put(:ts, 100)
    # The port reset runs outside the server's subtree, as in production.
    recovery_sup = start_supervised!({Task.Supervisor, []}, id: :recovery_sup)
    Map.put(world, :recovery_sup, recovery_sup)
  end

  # Append kernel-log lines, each a second after the last.
  defp kmsg(lines) do
    for line <- lines do
      ts = Fake.get(:ts) + 1
      Fake.put(:ts, ts)
      Fake.put(:dmesg, Fake.get(:dmesg) <> "[#{String.pad_leading("#{ts}", 5)}.000000] #{line}\n")
    end

    :ok
  end

  @probe_failed [
    "morse_usb 1-1.3:1.0: morse_usb_cmd: timed out waiting for urb",
    "morse_usb 1-1.3:1.0: morse_chip_cfg_set_and_validate: Failed to access HW (errno:-110)",
    "morse_usb 1-1.3:1.0: probe with driver morse_usb failed with error -110"
  ]

  # `modprobe` loads the module, but for the next `n` loads the chip does
  # not answer its probe: the kernel prints the timeouts and no netdev
  # appears. `extra` lines are printed by every load.
  defp failing_probes(n, extra \\ []) do
    Fake.put(:probe_failures, n)

    Fake.reply_to("modprobe", "country=US", fn ->
      sys = Fake.get(:sys)
      File.mkdir_p!(Path.join(sys, "module/morse/parameters"))
      File.write!(Path.join(sys, "module/morse/parameters/country"), "US\n")
      kmsg(["morse micro driver registration. Version 0-rel" | extra])

      case Fake.get(:probe_failures) do
        0 ->
          if File.dir?(Path.join(sys, "bus/usb/devices/1-1.3")), do: add_netdev(sys)

        left ->
          Fake.put(:probe_failures, left - 1)
          kmsg(@probe_failed)
      end

      {"", 0}
    end)
  end

  defp reload(ctx, server) do
    File.write!(Path.join(ctx.sys, "module/morse/parameters/country"), "JP\n")
    :ok = Server.check_now(server)
  end

  defp disable(ctx), do: File.read!(Path.join(ctx.sys, @disable))
  defp marker(ctx), do: Path.join(run_dir(ctx), "usb_port_reset")

  # The hub port, played through UsbPort's sleeps: switched off ("1") the
  # adapter leaves the bus (`:hold` keeps the reset there until released);
  # switched on ("0") it re-enumerates, unless `:enable` is `:dead`, or
  # `:ignore_first` (the kernel takes the first switch-on without the
  # device coming back, as seen on a Pi 4).
  defp usb_opts(ctx) do
    test = self()
    [poll_ms: 100, reappear_ms: 500, retry_ms: 500, sleep_fun: &port_tick(ctx, test, &1)]
  end

  defp port_tick(ctx, test, ms) do
    case disable(ctx) do
      "1" ->
        remove_adapter(ctx.sys)
        send(test, {:port_off, ms, self()})

        if Fake.get(:hold) do
          send(test, {:held, self()})

          receive do
            :release -> :ok
          end
        end

      "0" ->
        port_on(ctx)

      _ignored ->
        :ok
    end
  end

  defp port_on(ctx) do
    case Fake.get(:enable) do
      :dead ->
        :ok

      :ignore_first ->
        File.write!(Path.join(ctx.sys, @disable), "ignored")
        Fake.put(:enable, nil)

      _ ->
        add_adapter(ctx.sys)
        # A module still loaded binds the device again as it re-enumerates.
        if File.dir?(Path.join(ctx.sys, "module/morse")), do: add_netdev(ctx.sys)
    end
  end

  defp start_running(ctx, mode, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:usb_port_opts, usb_opts(ctx))
      |> Keyword.put_new(:recovery_supervisor, ctx.recovery_sup)

    {server, pid} = running(ctx, mode, opts)
    # The first read after a start is the baseline.
    :ok = Server.poll_status(server)
    {server, pid}
  end

  # A wedge: URB timeouts, then every command failing, across two reads.
  defp stall(server) do
    kmsg(@wedge)
    :ok = Server.poll_status(server)
    kmsg(@teardown)
    :ok = Server.poll_status(server)
  end

  defp boot_events do
    Enum.reject(Fake.events(), &match?({:cmd, "hostapd_cli_s1g", _}, &1))
  end

  # The recovery outcome is logged at :info, below the test config's level.
  defp log_info do
    Logger.put_module_level(Server, :info)
    on_exit(fn -> Logger.delete_module_level(Server) end)
  end

  defp held_reset(ctx, mode, opts \\ []) do
    Fake.put(:hold, true)
    {server, _pid} = start_running(ctx, mode, opts)

    {cycle, _log} =
      with_log(fn ->
        stall(server)
        assert_receive {:held, cycle}, 2_000
        await_state(&(&1.radio == :recovering))
        cycle
      end)

    assert disable(ctx) == "1"
    assert File.exists?(marker(ctx))
    {server, cycle}
  end

  test "AP: a wedge resets the port and the AP comes back on its bridge", ctx do
    {server, _pid} = start_running(ctx, :ap)
    Fake.put(:log, [])
    log_info()

    log =
      capture_log(fn ->
        stall(server)
        assert_receive {:port_off, 3000, _}, 2_000
        assert_receive {:daemon_pid, :ap, _}, 2_000

        assert %{radio: :ok, network: :bridged} =
                 await_state(&(&1.daemon == :running and &1.radio == :ok))
      end)

    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))
    assert log =~ "adapter stopped responding"
    assert log =~ "morse_skbq_tx fail: -19"
    assert log =~ "adapter recovered after a reset"
    refute log =~ pass()

    # Entering recovery reads as stopped, not as a daemon starting (only the
    # ordinary start after the reset does).
    assert %{daemon: :stopped} =
             Process.get(:payloads) |> Enum.reverse() |> Enum.find(&(&1.radio == :recovering))

    # Two status reads (with their dmesg), then the reset and a plain start;
    # the bridge is never touched.
    assert [
             {:cmd, "dmesg", []},
             {:cmd, "dmesg", []},
             {:daemon_stopped, :ap},
             {:cmd, "rmmod", ["morse"]},
             {:cmd, "modprobe", ["morse", "country=US"]},
             {:cmd, "dmesg", []},
             {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
             {:daemon_started, :ap}
           ] = boot_events()
  end

  test "client: the station goes before the supplicant, and comes back after", ctx do
    {server, _pid} = start_running(ctx, :client)
    Fake.put(:log, [])

    capture_log(fn ->
      stall(server)
      assert_receive {:port_off, _, _}, 2_000
      assert_receive {:daemon_pid, :client, _}, 2_000
      await_state(&(&1.daemon == :running and &1.radio == :ok))
    end)

    events = Enum.reject(Fake.events(), &match?({:cmd, "wpa_cli_s1g", _}, &1))
    deconfigure = Enum.find_index(events, &match?({:net, {:deconfigure, "wlan1", _}}, &1))
    stopped = Enum.find_index(events, &(&1 == {:daemon_stopped, :client}))
    rmmod = Enum.find_index(events, &(&1 == {:cmd, "rmmod", ["morse"]}))
    assert deconfigure < stopped and stopped < rmmod
    assert Enum.any?(Enum.drop(events, rmmod), &match?({:net, {:configure, "wlan1", _, _}}, &1))
  end

  test "a switch-on the device ignores is written again (the Pi 4 failure)", ctx do
    Fake.put(:enable, :ignore_first)
    {server, _pid} = start_running(ctx, :ap)

    log =
      capture_log(fn ->
        stall(server)
        assert_receive {:daemon_pid, :ap, _}, 2_000
        await_state(&(&1.daemon == :running and &1.radio == :ok))
      end)

    assert log =~ "not back after the port came on; switching it on again"
    assert disable(ctx) == "0"
  end

  test "a device that never comes back: port left on, radio given up, no deadline wait", ctx do
    Fake.put(:enable, :dead)
    {server, _pid} = start_running(ctx, :ap)

    log =
      capture_log(fn ->
        stall(server)
        assert %{daemon: :stopped} = await_state(&(&1.radio == {:error, :stalled}))
      end)

    assert log =~ "adapter reset failed (:not_back)"
    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))
  end

  test "the reset outlives the server; a restarted server switches the port back on", ctx do
    {_server, cycle} = held_reset(ctx, :ap)

    stop_supervised!(:server)
    assert Process.alive?(cycle)
    assert disable(ctx) == "1"

    start_server(ctx, recovery_supervisor: ctx.recovery_sup, usb_port_opts: usb_opts(ctx))
    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))

    ref = Process.monitor(cycle)
    send(cycle, :release)
    assert_receive {:DOWN, ^ref, :process, ^cycle, :normal}, 2_000
    assert disable(ctx) == "0"
  end

  test "a reset killed mid-way: the server switches the port back on", ctx do
    {server, cycle} = held_reset(ctx, :ap)

    log =
      capture_log(fn ->
        Process.exit(cycle, :kill)
        await_state(&(&1.radio == {:error, :stalled}))
      end)

    assert log =~ "adapter reset failed ({:crashed, :killed})"
    assert log =~ "back on after an interrupted reset"
    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))
    assert %{daemon: :stopped} = Server.get_state(server)

    # The port back on, the adapter re-enumerates: still the server's own
    # reset, not a replug, so the radio stays given up.
    add_adapter(ctx.sys)
    :ok = Server.check_now(server)

    assert %{present?: true, radio: {:error, :stalled}, daemon: :stopped} =
             Server.get_state(server)

    refute_received {:daemon_pid, _, _}

    # A physical replug after that clears it.
    remove_adapter(ctx.sys)
    :ok = Server.check_now(server)
    add_adapter(ctx.sys)
    :ok = Server.check_now(server)
    assert_receive {:daemon_pid, :ap, _}, 2_000
    await_state(&(&1.daemon == :running and &1.radio == :ok))
  end

  test "a reset that left the adapter off the bus: another port is a replug", ctx do
    Fake.put(:enable, :dead)
    {server, _pid} = start_running(ctx, :ap)

    capture_log(fn ->
      stall(server)
      await_state(&(&1.radio == {:error, :stalled} and not &1.present?))
    end)

    other = Path.join(ctx.sys, "bus/usb/devices/1-1.4")
    File.mkdir_p!(other)
    File.write!(Path.join(other, "idVendor"), "325b\n")
    File.write!(Path.join(other, "idProduct"), "8100\n")
    capture_log(fn -> :ok = Server.check_now(server) end)

    assert %{present?: true, radio: :ok} = Server.get_state(server)
  end

  test "a reset that left the adapter off the bus: back in its slot much later is a replug",
       ctx do
    Fake.put(:enable, :dead)
    now = :atomics.new(1, [])
    {server, _pid} = start_running(ctx, :ap, now_fun: fn -> :atomics.get(now, 1) end)

    capture_log(fn ->
      stall(server)
      await_state(&(&1.radio == {:error, :stalled} and not &1.present?))
    end)

    # Long past any re-enumeration of the reset's own: the user replugged it.
    :atomics.put(now, 1, 60_000)
    add_adapter(ctx.sys)
    capture_log(fn -> :ok = Server.check_now(server) end)
    assert %{present?: true, radio: :ok} = Server.get_state(server)
  end

  test "an adapter moved to another port during a reset is a replug, not a failure", ctx do
    {server, cycle} = held_reset(ctx, :ap)
    Fake.put(:enable, :dead)
    other = Path.join(ctx.sys, "bus/usb/devices/1-1.4")
    File.mkdir_p!(other)
    File.write!(Path.join(other, "idVendor"), "325b\n")
    File.write!(Path.join(other, "idProduct"), "8100\n")

    capture_log(fn ->
      ref = Process.monitor(cycle)
      send(cycle, :release)
      assert_receive {:DOWN, ^ref, :process, ^cycle, :normal}, 2_000
      :ok = Server.check_now(server)
    end)

    assert %{present?: true, radio: :ok} = Server.get_state(server)
  end

  test "an adapter unplugged before its reset starts is not left recovering", ctx do
    {server, _pid} = start_running(ctx, :ap)
    remove_adapter(ctx.sys)
    # A stall seen, its reset not started yet (a job held the pass).
    :sys.replace_state(server, fn s -> put_in(s.status.stall.phase, :pending) end)

    capture_log(fn -> :ok = Server.check_now(server) end)
    assert %{present?: false, radio: :ok} = Server.get_state(server)
    refute_received {:port_off, _, _}
  end

  test "a settings change during a reset that then hangs: the deadline still reports it", ctx do
    {_server, cycle} = held_reset(ctx, :ap, recovery_deadline_ms: 300)

    log =
      capture_log(fn ->
        ap_mode(ctx, "renamed")
        await_state(&(&1.ap.ssid == "renamed" and &1.radio == :ok))
        assert %{daemon: :stopped} = await_state(&(&1.radio == {:error, :stalled}))
      end)

    assert log =~ "did not come back"

    ref = Process.monitor(cycle)
    send(cycle, :release)
    assert_receive {:DOWN, ^ref, :process, ^cycle, :normal}, 2_000
  end

  test "a reset that raises still switches the port back on", ctx do
    test = self()

    opts =
      Keyword.put(usb_opts(ctx), :sleep_fun, fn _ms ->
        send(test, :raising)
        raise "boom"
      end)

    {server, _pid} = start_running(ctx, :ap, usb_port_opts: opts)

    capture_log(fn ->
      stall(server)
      assert_receive :raising, 2_000
      await_state(&(&1.radio == {:error, :stalled}))
    end)

    assert disable(ctx) == "0"
  end

  test "mode :off during a reset: nothing reloads; the port still comes back on", ctx do
    {server, cycle} = held_reset(ctx, :ap)
    Fake.put(:log, [])

    capture_log(fn ->
      off_mode(ctx)
      assert %{radio: :ok, daemon: :stopped} = await_state(&(&1.mode == :off))
      ref = Process.monitor(cycle)
      send(cycle, :release)
      assert_receive {:DOWN, ^ref, :process, ^cycle, :normal}, 2_000
      :ok = Server.check_now(server)
    end)

    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))
    refute Enum.any?(Fake.events(), &match?({:cmd, "modprobe", _}, &1))
    assert %{mode: :off, daemon: :stopped, radio: :ok} = Server.get_state(server)
  end

  test "a settings change during a reset waits for it, then starts as usual", ctx do
    {server, cycle} = held_reset(ctx, :ap)
    Fake.put(:log, [])

    capture_log(fn ->
      ap_mode(ctx, "renamed")
      await_state(&(&1.ap.ssid == "renamed"))
      :ok = Server.check_now(server)
      refute Enum.any?(Fake.events(), &match?({:cmd, "modprobe", _}, &1))

      send(cycle, :release)
      assert_receive {:daemon_pid, :ap, _}, 2_000
      await_state(&(&1.daemon == :running and &1.radio == :ok))
    end)

    assert disable(ctx) == "0"
  end

  test "the deadline gives up a reset that hangs; the port still comes back on", ctx do
    {server, cycle} = held_reset(ctx, :ap, recovery_deadline_ms: 30)

    log =
      capture_log(fn ->
        assert %{daemon: :stopped} = await_state(&(&1.radio == {:error, :stalled}))
        ref = Process.monitor(cycle)
        send(cycle, :release)
        assert_receive {:DOWN, ^ref, :process, ^cycle, :normal}, 2_000
        :ok = Server.check_now(server)
      end)

    assert log =~ "did not come back"
    assert disable(ctx) == "0"
    # Its own re-enumeration is not a replug: still given up.
    assert %{radio: {:error, :stalled}, daemon: :stopped} = Server.get_state(server)
    refute_received {:daemon_pid, _, _}
  end

  test "a marker left by an earlier incarnation is switched back on at start", ctx do
    File.write!(Path.join(ctx.sys, @disable), "1")
    File.mkdir_p!(run_dir(ctx))
    File.write!(marker(ctx), @disable <> "\n0\n")

    capture_log(fn -> start_server(ctx) end)
    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))
  end

  test "one URB hiccup is not a stall; a burst over the threshold in one read is", ctx do
    {server, _pid} = start_running(ctx, :ap, stall_threshold: 6)

    kmsg(@wedge)
    :ok = Server.poll_status(server)
    :ok = Server.poll_status(server)
    kmsg(["morse_mac_ops_start: failed (ret:-19)"])
    :ok = Server.poll_status(server)
    assert %{radio: :ok, daemon: :running} = Server.get_state(server)

    capture_log(fn ->
      kmsg(@wedge ++ @teardown)
      :ok = Server.poll_status(server)
      await_state(&(&1.radio == :recovering))
    end)
  end

  test "benign lines and another adapter's errors are not a stall", ctx do
    # A threshold the three lines of either kind would reach in one read.
    {server, _pid} = start_running(ctx, :ap, stall_threshold: 3)

    kmsg([
      "morse_usb 1-1.3:1.0: morse_usb_reg32_read failed -16",
      "morse_usb 1-1.3:1.0: morse_usb_mem_read error -2",
      "morse_usb 1-1.3:1.0: connection loss observed for 00:3c:b7:a0:d4:68, reason: 'tsf reset'",
      "morse_usb 1-1.4:1.0: morse_usb_cmd error -110",
      "morse_usb 1-1.4:1.0: morse_usb_cmd error -110",
      "morse_usb 1-1.4:1.0: morse_usb_cmd error -110"
    ])

    :ok = Server.poll_status(server)
    :ok = Server.poll_status(server)
    assert %{radio: :ok, daemon: :running} = Server.get_state(server)
    refute_received {:port_off, _, _}

    # The same count of the adapter's own evidence is a stall.
    capture_log(fn ->
      kmsg(@wedge)
      :ok = Server.poll_status(server)
      assert_receive {:port_off, _, _}, 2_000
      await_state(&(&1.daemon == :running and &1.radio == :ok))
    end)
  end

  test "the -19 burst of the server's own module unload is ignored", ctx do
    # The burst alone would reach this threshold if it were judged.
    {server, _pid} = start_running(ctx, :ap, stall_threshold: 3)
    sys = ctx.sys

    # A country change reloads the module; rmmod prints the teardown burst.
    Fake.reply_to("rmmod", "morse", fn ->
      kmsg(@teardown)
      File.rm_rf!(Path.join(sys, "module/morse"))
      File.rm_rf!(Path.join(sys, "class/net/wlan1"))
      {"", 0}
    end)

    File.write!(Path.join(sys, "module/morse/parameters/country"), "JP\n")
    :ok = Server.check_now(server)
    assert_receive {:cmd, "rmmod", ["morse"]}, 2_000
    assert_receive {:daemon_pid, :ap, _}, 2_000
    await_state(&(&1.daemon == :running))

    :ok = Server.poll_status(server)
    :ok = Server.poll_status(server)
    assert %{radio: :ok, daemon: :running} = Server.get_state(server)
    refute_received {:port_off, _, _}
  end

  test "the -19 burst of a mode change is ignored", ctx do
    {server, _pid} = start_running(ctx, :ap, stall_threshold: 3)

    capture_log(fn ->
      client_mode(ctx)
      kmsg(@teardown)
      assert_receive {:daemon_pid, :client, _}, 2_000
      await_state(&(&1.mode == :client and &1.daemon == :running))
    end)

    :ok = Server.poll_status(server)
    :ok = Server.poll_status(server)
    assert %{radio: :ok, daemon: :running} = Server.get_state(server)
    refute_received {:port_off, _, _}
  end

  test "recoveries are bounded; a settings change resets the count", ctx do
    {server, _pid} = start_running(ctx, :ap, stall_max_recoveries: 1)

    log =
      capture_log(fn ->
        stall(server)
        assert_receive {:port_off, _, _}, 2_000
        assert_receive {:daemon_pid, :ap, _}, 2_000
        await_state(&(&1.daemon == :running and &1.radio == :ok))
        :ok = Server.poll_status(server)

        # The second inside the window gives up: no reset, daemon held.
        Fake.put(:log, [])
        stall(server)

        assert %{daemon: :stopped, present?: true} =
                 await_state(&(&1.radio == {:error, :stalled}))

        refute_received {:port_off, _, _}
        refute Enum.any?(Fake.events(), &match?({:cmd, "rmmod", _}, &1))
        refute_received {:daemon_pid, _, _}
      end)

    assert log =~ "giving up until replug/settings"

    capture_log(fn ->
      ap_mode(ctx, "renamed")
      assert_receive {:daemon_pid, :ap, _}, 2_000
      await_state(&(&1.daemon == :running and &1.radio == :ok))
      :ok = Server.poll_status(server)

      stall(server)
      assert_receive {:port_off, _, _}, 2_000
    end)
  end

  test "an old reset falls out of the window and no longer counts", ctx do
    now = :atomics.new(1, [])

    {server, _pid} =
      start_running(ctx, :ap,
        stall_max_recoveries: 1,
        stall_window_ms: 1_000,
        now_fun: fn -> :atomics.get(now, 1) end
      )

    capture_log(fn ->
      stall(server)
      assert_receive {:port_off, _, _}, 2_000
      assert_receive {:daemon_pid, :ap, _}, 2_000
      await_state(&(&1.daemon == :running and &1.radio == :ok))
      :ok = Server.poll_status(server)

      :atomics.put(now, 1, 1_000)
      stall(server)
      assert_receive {:port_off, _, _}, 2_000
      assert_receive {:daemon_pid, :ap, _}, 2_000
      await_state(&(&1.daemon == :running and &1.radio == :ok))
    end)
  end

  test "a reset that cannot be started is given up, not retried in a loop", ctx do
    {server, _pid} = start_running(ctx, :ap, recovery_supervisor: :no_such_supervisor)

    log =
      capture_log(fn ->
        stall(server)
        assert %{daemon: :stopped} = await_state(&(&1.radio == {:error, :stalled}))
      end)

    assert log =~ "adapter reset failed ({:start,"
    assert %{radio: {:error, :stalled}} = Server.get_state(server)
    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))
    refute_received {:port_off, _, _}
  end

  test "a failed rmmod still power-cycles the port", ctx do
    {server, _pid} = start_running(ctx, :ap)
    Fake.reply_to("rmmod", "morse", {"rmmod: ERROR: Module morse is in use\n", 1})

    log =
      capture_log(fn ->
        stall(server)
        assert_receive {:port_off, _, _}, 2_000
        await_state(&(&1.daemon == :running and &1.radio == :ok))
      end)

    assert log =~ "rmmod before the adapter reset failed"
    assert disable(ctx) == "0"
    refute File.exists?(marker(ctx))
  end

  test "a physical replug clears a given-up radio", ctx do
    {server, _pid} = start_running(ctx, :ap, stall_max_recoveries: 0)

    capture_log(fn ->
      stall(server)
      await_state(&(&1.radio == {:error, :stalled}))
    end)

    remove_adapter(ctx.sys)
    :ok = Server.check_now(server)
    await_state(&(not &1.present?))
    add_adapter(ctx.sys)
    add_netdev(ctx.sys)
    :ok = Server.check_now(server)
    assert_receive {:daemon_pid, :ap, _}, 2_000
    await_state(&(&1.daemon == :running and &1.radio == :ok))
  end

  test "no reset control is a given-up radio", ctx do
    File.rm!(Path.join(ctx.sys, @disable))
    {server, _pid} = start_running(ctx, :ap)

    log =
      capture_log(fn ->
        stall(server)
        await_state(&(&1.radio == {:error, :stalled}))
      end)

    assert log =~ "adapter reset failed (:no_reset_control)"
  end

  test "without port power control, the authorized fallback", ctx do
    File.rm!(Path.join(ctx.sys, @disable))
    authorized = Path.join(ctx.sys, "bus/usb/devices/1-1.3/authorized")
    test = self()

    {server, _pid} =
      start_running(ctx, :ap,
        usb_port_opts: [
          sleep_fun: fn _ms -> send(test, {:deauthorized, File.read!(authorized)}) end
        ]
      )

    File.write!(authorized, "1\n")
    log_info()

    log =
      capture_log(fn ->
        stall(server)
        assert_receive {:deauthorized, "0"}, 2_000
        # The node stays; the module load brings the netdev back.
        assert_receive {:daemon_pid, :ap, _}, 2_000
        await_state(&(&1.daemon == :running and &1.radio == :ok))
      end)

    assert File.read!(authorized) == "1"
    refute File.exists?(marker(ctx))
    assert log =~ "USB re-authorization fallback"
  end

  describe "a module load the chip does not answer" do
    test "a reload: one port reset, then the AP starts as usual", ctx do
      {server, _pid} = start_running(ctx, :ap)
      failing_probes(1)
      Fake.put(:log, [])

      log =
        capture_log(fn ->
          reload(ctx, server)
          assert_receive {:port_off, 3000, _}, 2_000
          assert_receive {:daemon_pid, :ap, _}, 2_000
          await_state(&(&1.daemon == :running and &1.radio == :ok))
        end)

      refute_received {:port_off, _, _}
      assert log =~ "did not come up after the module load"
      assert log =~ "timed out waiting for urb"
      assert disable(ctx) == "0"
      refute File.exists?(marker(ctx))

      # The netdev wait, one kernel-log read, the reset, a plain load.
      assert [
               {:daemon_stopped, :ap},
               {:cmd, "rmmod", ["morse"]},
               {:cmd, "modprobe", ["morse", "country=US"]},
               {:cmd, "dmesg", []},
               {:cmd, "rmmod", ["morse"]},
               {:cmd, "modprobe", ["morse", "country=US"]},
               {:cmd, "dmesg", []},
               {:cmd, "iw", ["phy", "phy0", "reg", "get"]},
               {:daemon_started, :ap}
             ] = boot_events()
    end

    test "a first load: the client comes up after the reset, power save off", ctx do
      add_adapter(ctx.sys)
      client_mode(ctx)
      failing_probes(1)

      server =
        start_server(ctx, usb_port_opts: usb_opts(ctx), recovery_supervisor: ctx.recovery_sup)

      capture_log(fn ->
        :ok = Server.check_now(server)
        assert_receive {:port_off, _, _}, 2_000
        assert_receive {:daemon_pid, :client, _}, 2_000
        await_state(&(&1.daemon == :running and &1.radio == :ok))
      end)

      refute_received {:port_off, _, _}
      events = Fake.events()
      reset = Enum.find_index(events, &(&1 == {:cmd, "rmmod", ["morse"]}))

      assert {:cmd, "iw", ["dev", "wlan1", "set", "power_save", "off"]} in Enum.drop(
               events,
               reset
             )
    end

    test "failing again after its reset uses up the budget: given up, no loop", ctx do
      {server, _pid} = start_running(ctx, :ap, stall_max_recoveries: 1)
      failing_probes(100)

      log =
        capture_log(fn ->
          reload(ctx, server)
          assert_receive {:port_off, _, _}, 2_000

          assert %{daemon: :stopped, present?: true} =
                   await_state(&(&1.radio == {:error, :stalled}))
        end)

      refute_received {:port_off, _, _}
      assert log =~ "1 adapter resets in 30 min; giving up until replug/settings"
      assert disable(ctx) == "0"

      # Given up stays given up: no further load or reset.
      Fake.put(:log, [])
      :ok = Server.check_now(server)
      refute Enum.any?(Fake.events(), &match?({:cmd, _, _}, &1))
      assert %{radio: {:error, :stalled}, daemon: :stopped} = Server.get_state(server)
    end

    test "with the default budget: three resets, then given up", ctx do
      {server, _pid} = start_running(ctx, :ap)
      failing_probes(100)

      capture_log(fn ->
        reload(ctx, server)
        for _ <- 1..3, do: assert_receive({:port_off, _, _}, 2_000)
        await_state(&(&1.radio == {:error, :stalled}))
      end)

      refute_received {:port_off, _, _}
    end

    test "a failsafe chip is not reset, even with timeouts logged", ctx do
      {server, _pid} = start_running(ctx, :ap)

      failing_probes(100, [
        "morse_usb 1-1.3:1.0: ERROR: MM8108 firmware is in failsafe mode due to: BCF not found"
      ])

      capture_log(fn ->
        reload(ctx, server)
        assert %{radio: :ok} = await_state(&(&1.daemon == {:error, :no_netdev}))
      end)

      refute_received {:port_off, _, _}
    end

    test "no netdev without the signature stays :no_netdev", ctx do
      {server, _pid} = start_running(ctx, :ap)
      # The timeouts belong to an earlier load; this one printed nothing.
      kmsg(@probe_failed)
      failing_probes(0)
      Fake.put(:netdev_on_load, false)

      Fake.reply_to("modprobe", "country=US", fn ->
        sys = Fake.get(:sys)
        File.mkdir_p!(Path.join(sys, "module/morse/parameters"))
        File.write!(Path.join(sys, "module/morse/parameters/country"), "US\n")
        kmsg(["morse micro driver registration. Version 0-rel"])
        {"", 0}
      end)

      reload(ctx, server)
      assert %{radio: :ok} = await_state(&(&1.daemon == {:error, :no_netdev}))
      refute_received {:port_off, _, _}
    end

    # The next `dmesg` waits for `:release`; later ones answer as usual.
    defp hold_next_dmesg do
      test = self()

      Fake.reply_to("dmesg", nil, fn ->
        Fake.reply_to("dmesg", nil, nil)
        send(test, {:dmesg_held, self()})

        receive do
          :release -> {Fake.get(:dmesg), 0}
        end
      end)
    end

    test "a netdev that appears while the kernel log is read is not reset", ctx do
      {server, _pid} = start_running(ctx, :ap)
      failing_probes(1)
      hold_next_dmesg()

      capture_log(fn ->
        reload(ctx, server)
        assert_receive {:dmesg_held, reader}, 2_000
        # A probe that got there after all.
        add_netdev(ctx.sys)
        send(reader, :release)
        assert_receive {:daemon_pid, :ap, _}, 2_000
        assert %{radio: :ok} = await_state(&(&1.daemon == :running))
      end)

      refute_received {:port_off, _, _}
    end

    test "an adapter unplugged while the kernel log is read is not reset", ctx do
      {server, _pid} = start_running(ctx, :ap)
      failing_probes(1)
      hold_next_dmesg()

      capture_log(fn ->
        reload(ctx, server)
        assert_receive {:dmesg_held, reader}, 2_000
        remove_adapter(ctx.sys)
        send(reader, :release)
        assert %{radio: :ok, daemon: :stopped} = await_state(&(not &1.present?))
      end)

      refute_received {:port_off, _, _}
      assert %{radio: :ok, present?: false} = Server.get_state(server)
    end
  end
end
