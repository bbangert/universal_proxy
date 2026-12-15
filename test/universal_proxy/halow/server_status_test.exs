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
end
