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
    File.write!(Path.join(world.sys, @disable), "0\n")
    Fake.put(:ts, 100)
    world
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

  # The port powering off takes the adapter off the bus.
  defp usb_opts(ctx) do
    test = self()

    [
      sleep_fun: fn ms ->
        remove_adapter(ctx.sys)
        send(test, {:port_off, File.read!(Path.join(ctx.sys, @disable)), ms})
      end
    ]
  end

  defp start_running(ctx, mode, opts \\ []) do
    {server, pid} = running(ctx, mode, Keyword.put_new(opts, :usb_port_opts, usb_opts(ctx)))
    # The first read after a start is the baseline.
    :ok = Server.poll_status(server)
    {server, pid}
  end

  # The adapter re-enumerates; the hotplug pass picks it up.
  defp replug(ctx, server) do
    add_adapter(ctx.sys)
    :ok = Server.check_now(server)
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

  test "AP: a wedge resets the port and the AP comes back on its bridge", ctx do
    {server, _pid} = start_running(ctx, :ap)
    Fake.put(:log, [])
    log_info()

    log =
      capture_log(fn ->
        stall(server)
        assert %{radio: :recovering} = await_state(&(&1.radio == :recovering))
        assert_receive {:port_off, "1", 3000}, 2_000
        await_state(&(not &1.present?))
        assert File.read!(Path.join(ctx.sys, @disable)) == "0"

        replug(ctx, server)
        assert_receive {:daemon_pid, :ap, _}, 2_000

        assert %{radio: :ok, network: :bridged} =
                 await_state(&(&1.daemon == :running and &1.radio == :ok))
      end)

    assert log =~ "adapter stopped responding"
    assert log =~ "morse_skbq_tx fail: -19"
    assert log =~ "adapter recovered after a reset"
    refute log =~ pass()

    # Two status reads (with their dmesg), then the reset and a plain start.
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
      await_state(&(not &1.present?))
      replug(ctx, server)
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

  test "one URB hiccup is not a stall; a burst over the threshold in one read is", ctx do
    {server, _pid} = start_running(ctx, :ap)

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
    {server, _pid} = start_running(ctx, :ap)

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
  end

  test "the -19 burst of the server's own module unload is ignored", ctx do
    {server, _pid} = start_running(ctx, :ap)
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
    {server, _pid} = start_running(ctx, :ap)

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
        await_state(&(not &1.present?))
        replug(ctx, server)
        assert_receive {:daemon_pid, :ap, _}, 2_000
        await_state(&(&1.daemon == :running and &1.radio == :ok))
        :ok = Server.poll_status(server)

        # The second inside the window gives up: no reset, daemon held.
        Fake.put(:log, [])
        stall(server)

        assert %{daemon: :stopped, present?: true} =
                 await_state(&(&1.radio == {:error, :stalled}))

        refute_receive {:port_off, _, _}, 50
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

  test "an adapter that does not come back is given up after the deadline", ctx do
    {server, _pid} = start_running(ctx, :ap, recovery_deadline_ms: 30)

    log =
      capture_log(fn ->
        stall(server)
        assert_receive {:port_off, _, _}, 2_000
        assert %{daemon: :stopped} = await_state(&(&1.radio == {:error, :stalled}))
      end)

    assert log =~ "did not come back"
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
    assert log =~ "USB re-authorization fallback"
  end
end
