defmodule UniversalProxy.HaLow.ServerStatusTest do
  # async: false — the fake runner is one named Agent.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import UniversalProxy.HaLow.ServerFixture

  alias UniversalProxy.HaLow.Server
  alias UniversalProxy.HaLow.ServerFixture.Fake

  @moduletag :tmp_dir

  @all_sta """
  00:3c:b7:a0:d4:68
  flags=[AUTH][ASSOC][AUTHORIZED][WMM][MFP][HT][VHT]
  rx_packets=73
  tx_packets=31
  rx_bytes=10402
  tx_bytes=4021
  signal=-20
  connected_time=482
  """

  @station %{
    mac: "00:3c:b7:a0:d4:68",
    signal_dbm: -20,
    connected_secs: 482,
    rx_bytes: 10_402,
    tx_bytes: 4021,
    authorized?: true
  }

  setup ctx, do: setup_world(ctx)

  test "AP: stations are nil until read, then listed from all_sta", ctx do
    {server, _pid} = running(ctx, :ap)
    assert %{ap: %{stations: nil}} = Server.get_state(server)

    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})
    assert :ok = Server.poll_status(server)

    assert_received {:cmd, "hostapd_cli_s1g", args}
    assert args == ["-p", Path.join(run_dir(ctx), "hostapd"), "-i", "wlan1", "all_sta"]
    assert %{ap: %{stations: [@station]}} = await_state(&(&1.ap.stations != nil))
    assert Server.get_state(server).ap.stations == [@station]
  end

  test "AP: no stations is [], a failed read goes back to nil", ctx do
    {server, _pid} = running(ctx, :ap)

    Fake.reply_to("hostapd_cli_s1g", "all_sta", {"", 0})
    :ok = Server.poll_status(server)
    assert await_state(&(&1.ap.stations == [])).ap.stations == []

    Fake.reply_to("hostapd_cli_s1g", "all_sta", {"", :timeout})
    :ok = Server.poll_status(server)
    assert await_state(&(&1.ap.stations == nil)).ap.stations == nil
  end

  test "an unchanged read does not broadcast", ctx do
    {server, _pid} = running(ctx, :ap)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})
    :ok = Server.poll_status(server)
    await_state(&(&1.ap.stations == [@station]))

    :ok = Server.poll_status(server)
    # A broadcast would precede this reply (same sender, ordered).
    Server.get_state(server)
    refute_received {:halow_state, _}
  end

  test "a read whose task cannot start answers :error and forgets the last read", ctx do
    {server, _pid} = running(ctx, :ap)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})
    :ok = Server.poll_status(server)
    await_state(&(&1.ap.stations == [@station]))
    stop_supervised!(:tsup)

    log = capture_log(fn -> assert Server.poll_status(server, 2_000) == :error end)
    assert log =~ "status exited"
    assert %{daemon: :running, ap: %{stations: nil}} = await_state(&(&1.ap.stations == nil))
  end

  test "client: link state, BSSID, RSSI and the supplicant's address", ctx do
    {server, _pid} = running(ctx, :client)

    Fake.reply_to(
      "wpa_cli_s1g",
      "status",
      {"bssid=0c:bf:74:00:00:09\nfreq=5500\nwpa_state=COMPLETED\nip_address=10.0.0.7\n", 0}
    )

    Fake.reply_to("wpa_cli_s1g", "signal_poll", {"RSSI=-52\nFREQUENCY=5500\n", 0})
    :ok = Server.poll_status(server)

    assert_received {:cmd, "wpa_cli_s1g", ["-p", wpa_dir, "-i", "wlan1", "status"]}
    assert wpa_dir == Path.join(run_dir(ctx), "wpa")

    assert %{client: client} = await_state(&(&1.client.state == :completed))

    assert client == %{
             ssid: "up",
             state: :completed,
             bssid: "0c:bf:74:00:00:09",
             rssi: -52,
             ip: "10.0.0.7"
           }

    refute inspect(Server.get_state(server)) =~ "5500"
  end

  test "data is cleared when the daemon stops, and reads stop with it", ctx do
    {server, _pid} = running(ctx, :ap)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})
    :ok = Server.poll_status(server)
    await_state(&(&1.ap.stations == [@station]))

    off_mode(ctx)
    assert %{ap: nil, daemon: :stopped} = await_state(&(&1.mode == :off))
    assert Server.poll_status(server) == :not_running
  end

  test "a mode change starts from nothing", ctx do
    {server, _pid} = running(ctx, :ap)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})
    :ok = Server.poll_status(server)
    await_state(&(&1.ap.stations == [@station]))

    client_mode(ctx)
    assert_receive {:daemon_pid, :client, _}, 2_000

    assert %{client: %{state: nil, bssid: nil, rssi: nil}} =
             await_state(&(&1.mode == :client and &1.daemon == :running))
  end

  test "a read that outlives the next one is killed; the server never waits on it", ctx do
    {server, _pid} = running(ctx, :ap)
    test = self()

    Fake.reply_to("hostapd_cli_s1g", "all_sta", fn ->
      send(test, {:hung, self()})
      Process.sleep(:infinity)
    end)

    poller = Task.async(fn -> Server.poll_status(server) end)
    assert_receive {:hung, hung}, 2_000
    # The server answers while the read hangs.
    assert %{daemon: :running} = Server.get_state(server)

    ref = Process.monitor(hung)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {"", 0})
    assert :ok = Server.poll_status(server)
    assert_receive {:DOWN, ^ref, :process, ^hung, _}, 1_000
    assert :ok = Task.await(poller)
  end

  test "a read crash is logged, not fatal, and forgets the last read", ctx do
    {server, _pid} = running(ctx, :ap)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})
    :ok = Server.poll_status(server)
    await_state(&(&1.ap.stations == [@station]))

    Fake.reply_to("hostapd_cli_s1g", "all_sta", fn -> raise "boom" end)
    log = capture_log(fn -> assert :ok = Server.poll_status(server) end)
    assert log =~ "status read crashed"
    assert %{daemon: :running, ap: %{stations: nil}} = await_state(&(&1.ap.stations == nil))
  end

  test "with timers on, reads run on the interval", ctx do
    add_adapter(ctx.sys)
    ap_mode(ctx)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})

    start_server(ctx,
      start_timer: true,
      poll_interval: 60_000,
      fallback_poll_interval: 60_000,
      status_first_ms: 10,
      status_interval_ms: 20
    )

    assert_receive {:cmd, "hostapd_cli_s1g", _}, 2_000
    assert_receive {:cmd, "hostapd_cli_s1g", _}, 2_000
    await_state(&(&1.ap != nil and &1.ap.stations == [@station]))
  end

  test "a read still hung at the next tick forgets the last read", ctx do
    add_adapter(ctx.sys)
    ap_mode(ctx)
    Fake.reply_to("hostapd_cli_s1g", "all_sta", {@all_sta, 0})

    start_server(ctx,
      start_timer: true,
      poll_interval: 60_000,
      fallback_poll_interval: 60_000,
      status_first_ms: 10,
      status_interval_ms: 100
    )

    await_state(&(&1.ap != nil and &1.ap.stations == [@station]))
    Fake.reply_to("hostapd_cli_s1g", "all_sta", fn -> Process.sleep(:infinity) end)
    await_state(&(&1.ap != nil and &1.ap.stations == nil))
  end

  describe "client power save re-applied after the start" do
    @status {"bssid=0c:bf:74:00:00:09\nfreq=5500\nwpa_state=SCANNING\n", 0}
    @refused {"command failed: Operation not supported (-95)\n", 161}

    # The job in flight has ended and the server has taken its result.
    defp await_job(server) do
      case :sys.get_state(server).job do
        %{pid: pid} ->
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

        nil ->
          :ok
      end

      _ = Server.get_state(server)
    end

    defp power_save_sets do
      for {:cmd, "iw", ["dev", _, "set", "power_save", "off"]} <- Fake.events(), do: :set
    end

    # `iw ... set power_save off` answers `replies` in turn, then succeeds.
    defp power_save_replies(replies) do
      Fake.put(:ps_replies, replies)

      Fake.reply_to("iw", "off", fn ->
        case Fake.get(:ps_replies) do
          [reply | rest] ->
            Fake.put(:ps_replies, rest)
            reply

          [] ->
            {"", 0}
        end
      end)
    end

    test "refused before the start (an AP-type interface): applied once the supplicant answers",
         ctx do
      {server, _pid} = running(ctx, :ap)
      power_save_replies([@refused])
      Fake.reply_to("wpa_cli_s1g", "status", @status)

      log =
        capture_log(fn ->
          client_mode(ctx)
          assert_receive {:daemon_pid, :client, _}, 2_000
          await_state(&(&1.mode == :client and &1.daemon == :running))
          assert power_save_sets() == [:set]

          :ok = Server.poll_status(server)
          assert_receive {:cmd, "iw", ["dev", "wlan1", "get", "power_save"]}, 2_000
          # Once only: later reads do not try again.
          :ok = Server.poll_status(server)
          :ok = Server.poll_status(server)
        end)

      assert power_save_sets() == [:set, :set]
      refute log =~ "not confirmed off"
    end

    test "not before a status read shows the supplicant answering", ctx do
      power_save_replies([@refused])
      {server, _pid} = running(ctx, :client)

      # No control socket answering yet: nothing is retried.
      :ok = Server.poll_status(server)
      assert power_save_sets() == [:set]

      Fake.reply_to("wpa_cli_s1g", "status", @status)
      :ok = Server.poll_status(server)
      assert_receive {:cmd, "iw", ["dev", "wlan1", "get", "power_save"]}, 2_000
    end

    test "failing again after the start is exactly one warning", ctx do
      power_save_replies([@refused, @refused, @refused])
      Fake.reply_to("wpa_cli_s1g", "status", @status)
      {server, _pid} = running(ctx, :client)

      log =
        capture_log(fn ->
          :ok = Server.poll_status(server)
          assert_receive {:cmd, "iw", ["dev", "wlan1", "set", "power_save", "off"]}, 2_000
          await_job(server)
          :ok = Server.poll_status(server)
          await_job(server)
        end)

      assert [_] = log |> String.split("power save on wlan1 not confirmed off") |> tl()
      assert log =~ "Operation not supported"
      assert power_save_sets() == [:set, :set]
      assert %{daemon: :running} = Server.get_state(server)
    end

    test "switched off before the start: no retry", ctx do
      Fake.reply_to("wpa_cli_s1g", "status", @status)
      {server, _pid} = running(ctx, :client)
      :ok = Server.poll_status(server)
      :ok = Server.poll_status(server)
      assert power_save_sets() == [:set]
    end

    test "a restart whose own start switched it off owes no retry", ctx do
      power_save_replies([@refused])
      {server, pid} = running(ctx, :client)

      capture_log(fn ->
        Process.exit(pid, :kill)
        assert_receive {:daemon_pid, :client, _}, 2_000
        await_state(&(&1.daemon == :running))
      end)

      Fake.reply_to("wpa_cli_s1g", "status", @status)
      :ok = Server.poll_status(server)
      :ok = Server.poll_status(server)
      # The first start's set and the restart's: nothing after the start.
      assert power_save_sets() == [:set, :set]
    end
  end
end
