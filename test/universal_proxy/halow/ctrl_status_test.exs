defmodule UniversalProxy.HaLow.CtrlStatusTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.CtrlStatus

  # `hostapd_cli_s1g -p /run/halow/hostapd -i wlan1 all_sta`, one station
  # (captured on hardware).
  @all_sta_one """
  00:3c:b7:a0:d4:68
  flags=[AUTH][ASSOC][AUTHORIZED][WMM][MFP][HT][VHT]
  aid=1
  capability=0x0
  listen_interval=0
  supported_rates=
  timeout_next=NULLFUNC POLL
  rx_packets=73
  tx_packets=31
  rx_bytes=10402
  tx_bytes=4021
  inactive_msec=1200
  signal=-20
  rx_rate_info=0
  tx_rate_info=0
  connected_time=482
  """

  @wpa_status """
  bssid=0c:bf:74:00:00:01
  freq=5500
  ssid=barn
  id=0
  mode=station
  pairwise_cipher=CCMP
  group_cipher=CCMP
  key_mgmt=SAE
  pmf=2
  mgmt_group_cipher=BIP
  sae_group=19
  wpa_state=COMPLETED
  ip_address=192.168.1.77
  address=0c:bf:74:00:00:02
  uuid=c9d1-...
  """

  describe "parse_all_sta/1" do
    test "one station" do
      assert CtrlStatus.parse_all_sta(@all_sta_one) ==
               {:ok,
                [
                  %{
                    mac: "00:3c:b7:a0:d4:68",
                    signal_dbm: -20,
                    connected_secs: 482,
                    rx_bytes: 10_402,
                    tx_bytes: 4021,
                    authorized?: true
                  }
                ]}
    end

    test "several stations, sorted by MAC; an unauthorized one is flagged" do
      text = """
      0c:bf:74:00:00:09
      flags=[AUTH][ASSOC]
      signal=-71
      #{@all_sta_one}
      """

      assert {:ok, [first, second]} = CtrlStatus.parse_all_sta(text)
      assert first.mac == "00:3c:b7:a0:d4:68"
      assert first.authorized?

      assert second == %{
               mac: "0c:bf:74:00:00:09",
               signal_dbm: -71,
               connected_secs: nil,
               rx_bytes: nil,
               tx_bytes: nil,
               authorized?: false
             }
    end

    test "no stations is an empty list" do
      assert CtrlStatus.parse_all_sta("") == {:ok, []}
      assert CtrlStatus.parse_all_sta("\n") == {:ok, []}
    end

    test "CLI failures are errors" do
      for text <- [
            "Failed to connect to hostapd - wpa_ctrl_open: No such file or directory\n",
            "FAIL\n",
            "UNKNOWN COMMAND\n",
            "'ALL_STA' command timed out.\n"
          ] do
        assert CtrlStatus.parse_all_sta(text) == :error, text
      end
    end

    test "garbage and partial output never raise" do
      # Output that names no station is unknown, not "no stations".
      assert CtrlStatus.parse_all_sta("hello\nworld=1\n") == :error
      assert CtrlStatus.parse_all_sta(<<0xFF, 0xFE>>) == :error
      assert CtrlStatus.parse_all_sta("\n  \n") == {:ok, []}

      # Cut off mid-station: what arrived is kept, malformed numbers are nil.
      text = "00:3C:B7:A0:D4:68\nflags=[AUTH]\nsignal=-2x\nrx_bytes=-5\nconnected_t"

      assert {:ok, [%{mac: "00:3c:b7:a0:d4:68", signal_dbm: nil, rx_bytes: nil}]} =
               CtrlStatus.parse_all_sta(text)
    end

    test "never reports the fake-mapped 5 GHz numbers" do
      {:ok, [station]} = CtrlStatus.parse_all_sta(@all_sta_one <> "freq=5500\nchannel=100\n")
      refute Map.has_key?(station, :freq)
      refute Map.has_key?(station, :channel)
    end
  end

  describe "parse_wpa_status/1" do
    test "a completed link" do
      assert CtrlStatus.parse_wpa_status(@wpa_status) ==
               {:ok,
                %{state: :completed, bssid: "0c:bf:74:00:00:01", ip: "192.168.1.77", rssi: nil}}
    end

    test "every known state, and an unknown one" do
      for {raw, state} <- [
            {"DISCONNECTED", :disconnected},
            {"INTERFACE_DISABLED", :interface_disabled},
            {"INACTIVE", :inactive},
            {"SCANNING", :scanning},
            {"AUTHENTICATING", :authenticating},
            {"ASSOCIATING", :associating},
            {"ASSOCIATED", :associated},
            {"4WAY_HANDSHAKE", :four_way_handshake},
            {"GROUP_HANDSHAKE", :group_handshake},
            {"COMPLETED", :completed},
            {"SOMETHING_NEW", :unknown}
          ] do
        assert {:ok, %{state: ^state}} = CtrlStatus.parse_wpa_status("wpa_state=#{raw}\n")
      end
    end

    test "scanning: no bssid, no address" do
      assert CtrlStatus.parse_wpa_status("wpa_state=SCANNING\naddress=0c:bf:74:00:00:02\n") ==
               {:ok, %{state: :scanning, bssid: nil, ip: nil, rssi: nil}}
    end

    test "bad values are dropped, not passed through" do
      text = "wpa_state=COMPLETED\nbssid=not-a-mac\nip_address=999.1.1.1\n"

      assert CtrlStatus.parse_wpa_status(text) ==
               {:ok, %{state: :completed, bssid: nil, ip: nil, rssi: nil}}
    end

    test "no wpa_state or a CLI failure is an error" do
      assert CtrlStatus.parse_wpa_status("") == :error
      assert CtrlStatus.parse_wpa_status("bssid=0c:bf:74:00:00:01\n") == :error

      assert CtrlStatus.parse_wpa_status(
               "Failed to connect to non-global ctrl_ifname: wlan1  error: No such file or directory\n"
             ) == :error

      assert CtrlStatus.parse_wpa_status("wpa_state=COMPLETED\n'STATUS' command timed out.\n") ==
               :error
    end

    test "an SSID that reads like a failure is still a link; CRLF output parses" do
      for ssid <- ["timed out", "wpa_ctrl lab", "Failed to connect", "FAIL"] do
        text = "bssid=0c:bf:74:00:00:01\r\nssid=#{ssid}\r\nwpa_state=COMPLETED\r\n"

        assert {:ok, %{state: :completed, bssid: "0c:bf:74:00:00:01"}} =
                 CtrlStatus.parse_wpa_status(text),
               ssid
      end
    end
  end

  describe "parse_signal_poll/1" do
    test "RSSI in dBm" do
      text = "RSSI=-52\nLINKSPEED=4\nNOISE=9999\nFREQUENCY=5500\n"
      assert CtrlStatus.parse_signal_poll(text) == -52
    end

    test "missing, malformed or failed is nil" do
      assert CtrlStatus.parse_signal_poll("") == nil
      assert CtrlStatus.parse_signal_poll("RSSI=abc\n") == nil
      assert CtrlStatus.parse_signal_poll("RSSI=-9999\n") == nil
      assert CtrlStatus.parse_signal_poll("FAIL\n") == nil
    end
  end
end
