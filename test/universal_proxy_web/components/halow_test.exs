defmodule UniversalProxyWeb.Components.HaLowTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLowStub
  alias UniversalProxyWeb.Components.HaLow
  alias UniversalProxyWeb.HaLowForm

  defp payload(overrides), do: HaLowStub.payload_fixture(overrides)

  defp running(overrides),
    do: payload([present?: true, daemon: :running, ifname: "wlan1"] ++ overrides)

  @ap %{ssid: "Barn", channel: 28, op_class: 71, width_mhz: 8, freq_mhz: 916.0, stations: []}

  describe "halow_peripherals/1" do
    test "nothing when the build does not run HaLow" do
      assert HaLow.halow_peripherals(payload(supported?: false, present?: true, mode: :ap)) == []
      assert HaLow.halow_peripherals(nil) == []
    end

    test "nothing when unplugged and off" do
      assert HaLow.halow_peripherals(payload(present?: false, mode: :off)) == []
    end

    test "a configured-but-unplugged adapter shows as Not connected" do
      assert [row] = HaLow.halow_peripherals(payload(present?: false, mode: :ap))
      assert row.status == %{label: "Not connected", variant: :neutral}
      assert row.slot_sub == nil
      assert row.detail == "Not connected"
      assert row.managed_by == "Access point"
    end

    test "an attached adapter is a slot-promotable halow row even while off" do
      assert [row] =
               HaLow.halow_peripherals(
                 payload(present?: true, slot_sub: "1-1.2", ifname: "wlan1", mode: :off)
               )

      assert %{kind: :halow, halow?: true, storage?: false, fma120?: false, btd700?: false} = row
      assert row.slot_sub == "1-1.2"
      assert row.sub == "1-1.2"
      assert row.tab == nil
      assert row.type_label == "Wi-Fi HaLow"
      assert row.detail == "Morse Micro MM8108 · wlan1"
      assert row.status.label == "Off"
    end

    test "a running AP accents its claim" do
      assert [row] = HaLow.halow_peripherals(running(mode: :ap, network: :bridged, ap: @ap))
      assert row.status == %{label: "AP running", variant: :success}
      assert row.managed_accent?
    end
  end

  describe "status/1" do
    test "absent adapter outranks everything" do
      assert %{label: "Not connected", text: "Adapter not connected"} =
               HaLow.status(payload(present?: false, mode: :ap, daemon: {:error, :crashloop}))
    end

    test "a stalled radio outranks everything but an unplugged adapter; recovering outranks all" do
      assert %{
               label: "Not responding",
               variant: :danger,
               text: "The HaLow adapter stopped responding. Unplug and replug it, or reboot."
             } = HaLow.status(payload(present?: true, mode: :ap, radio: {:error, :stalled}))

      # Unplugged, as the message asks: it says so, not "replug it".
      assert %{label: "Not connected"} =
               HaLow.status(payload(present?: false, mode: :ap, radio: {:error, :stalled}))

      assert %{label: "Recovering", variant: :warning} =
               HaLow.status(payload(present?: false, mode: :client, radio: :recovering))

      assert %{label: "AP running"} =
               HaLow.status(running(mode: :ap, network: :bridged, radio: :ok, ap: @ap))
    end

    test "off" do
      assert %{label: "Off", variant: :neutral} = HaLow.status(payload(present?: true))
    end

    test "starting and stopped" do
      assert %{text: "Starting…"} =
               HaLow.status(payload(present?: true, mode: :client, daemon: :starting))

      assert %{text: "Stopped"} = HaLow.status(payload(present?: true, mode: :client))
    end

    test "AP running carries SSID, channel, width and centre frequency" do
      status = HaLow.status(running(mode: :ap, network: :bridged, ap: @ap))
      assert status.text == "Access point running"
      assert status.detail == "Barn · Channel 28 · 8 MHz · 916.0 MHz"
      assert status.variant == :success
    end

    test "AP running tolerates a missing ap map" do
      assert %{text: "Access point running", detail: nil} =
               HaLow.status(running(mode: :ap, network: :bridged))
    end

    test "client connected / connecting" do
      client = %{ssid: "Barn", state: nil, bssid: nil, rssi: nil, ip: "192.168.1.50"}

      assert %{label: "Connected", text: "Connected to Barn", detail: "IP address 192.168.1.50"} =
               HaLow.status(running(mode: :client, network: :dhcp, client: client))

      assert %{label: "Connecting", text: "Connecting to Barn…"} =
               HaLow.status(running(mode: :client, network: :dhcp, client: %{client | ip: nil}))

      assert %{text: "Connecting…"} = HaLow.status(running(mode: :client, network: :none))
    end

    test "client link from the supplicant" do
      client = %{
        ssid: "Barn",
        state: :completed,
        bssid: "0c:bf:74:00:00:09",
        rssi: -52,
        ip: "192.168.1.50"
      }

      assert %{
               label: "Connected",
               text: "Connected to Barn",
               detail: "Connected to 0c:bf:74:00:00:09 · -52 dBm · IP address 192.168.1.50"
             } = HaLow.status(running(mode: :client, network: :dhcp, client: client))

      # Associated but Ethernet-preferred: link only, with the link shown.
      assert %{label: "Link only", detail: "Connected to 0c:bf:74:00:00:09 · -52 dBm"} =
               HaLow.status(
                 running(
                   mode: :client,
                   network: {:link_only, :ethernet_preferred},
                   client: %{client | ip: nil}
                 )
               )

      # Not associated: connecting, whatever the addressing says.
      for {state, detail} <- [
            {:scanning, "Scanning for the network"},
            {:associating, "Joining"},
            {:four_way_handshake, "Authenticating"},
            {:disconnected, "Not connected"},
            {:unknown, nil}
          ] do
        assert %{label: "Connecting", text: "Connecting to Barn…", detail: ^detail} =
                 HaLow.status(
                   running(
                     mode: :client,
                     network: {:link_only, :ethernet_preferred},
                     client: %{client | state: state, bssid: nil, rssi: nil}
                   )
                 )
      end
    end

    test "associated without an address yet is still connecting" do
      client = %{ssid: "Barn", state: :completed, bssid: "0c:bf:74:00:00:09", rssi: -52, ip: nil}

      assert %{
               label: "Connecting",
               detail: "Connected to 0c:bf:74:00:00:09 · -52 dBm · waiting for an IP address"
             } = HaLow.status(running(mode: :client, network: :dhcp, client: client))
    end

    test "connected_stations/1 lists only authorized stations" do
      authorized = %{mac: "00:3c:b7:a0:d4:68", authorized?: true}
      joining = %{mac: "00:3c:b7:a0:d4:69", authorized?: false}

      assert HaLow.connected_stations([authorized, joining]) == [authorized]

      assert HaLow.connected_stations([%{mac: "00:3c:b7:a0:d4:70"}]) == [
               %{mac: "00:3c:b7:a0:d4:70"}
             ]

      assert HaLow.connected_stations([]) == []
      assert HaLow.connected_stations(nil) == nil
    end

    test "client_link/1" do
      assert HaLow.client_link(nil) == nil
      assert HaLow.client_link(%{state: nil}) == nil
      assert HaLow.client_link(%{state: :scanning, bssid: "aa:bb:cc:dd:ee:ff"}) == nil
      assert HaLow.client_link(%{state: :completed, bssid: nil, rssi: -40}) == "Connected"

      assert HaLow.client_link(%{state: :completed, bssid: "aa:bb:cc:dd:ee:ff", rssi: nil}) ==
               "Connected to aa:bb:cc:dd:ee:ff"
    end

    test "client link-only while wired" do
      assert %{text: "Ethernet preferred — link only, no IP"} =
               HaLow.status(
                 running(
                   mode: :client,
                   network: {:link_only, :ethernet_preferred},
                   client: %{ssid: "B"}
                 )
               )

      assert %{text: "Waiting for the network policy — link only, no IP"} =
               HaLow.status(running(mode: :client, network: {:link_only, :policy_deciding}))
    end

    test "blocked and waiting for the bridge" do
      assert %{
               label: "Needs Ethernet",
               variant: :warning,
               text: "Needs a wired Ethernet connection"
             } =
               HaLow.status(
                 payload(present?: true, mode: :ap, network: {:blocked, :needs_ethernet})
               )

      assert %{text: "Routed access points aren't supported yet"} =
               HaLow.status(
                 payload(present?: true, mode: :ap, network: {:blocked, :unsupported_topology})
               )

      assert %{text: "Waiting for network bridge"} =
               HaLow.status(
                 payload(present?: true, mode: :ap, network: :waiting_bridge, daemon: :starting)
               )
    end

    test "failsafe warns even while running" do
      assert %{
               label: "Failsafe",
               variant: :danger,
               text: "Radio started without its board calibration file; do not use"
             } = HaLow.status(running(mode: :ap, network: :bridged, failsafe?: true, ap: @ap))
    end

    test "daemon and network errors map to fixed copy" do
      for {reason, copy} <- [
            {:crashloop, "keeps crashing"},
            {:no_netdev, "network interface didn't appear"},
            {{:module, {:exit, 1}}, "driver failed to load"},
            {{:module, {:regdom_mismatch, "00"}},
             "The radio's regulatory domain doesn't match the configured country."},
            {{:weird, make_ref()}, "stopped unexpectedly"}
          ] do
        status = HaLow.status(payload(present?: true, mode: :ap, daemon: {:error, reason}))
        assert status.variant == :danger
        assert status.text =~ copy
      end

      assert %{text: "The network bridge didn't come up."} =
               HaLow.status(
                 payload(present?: true, mode: :ap, network: {:error, :bridge_missing})
               )

      assert %{text: "Couldn't set up networking for HaLow. Retrying."} =
               HaLow.status(payload(present?: true, mode: :ap, network: {:error, :eperm}))
    end
  end

  describe "labels" do
    test "mode_label/1" do
      assert HaLow.mode_label(:ap) == "Access point"
      assert HaLow.mode_label(:client) == "Client"
      assert HaLow.mode_label(:off) == "Off"
    end

    test "channel_options/2 labels channels with centre frequency" do
      assert HaLow.channel_options("US", 8) ==
               [{"12 — 908.0 MHz", 12}, {"28 — 916.0 MHz", 28}, {"44 — 924.0 MHz", 44}]

      assert [{"1 — 902.5 MHz", 1} | _] = HaLow.channel_options("US", 1)
      assert HaLow.channel_options("XX", 8) == []
    end

    test "station helpers tolerate missing keys" do
      assert HaLow.station_signal(%{}) == "—"
      assert HaLow.station_signal(%{signal_dbm: -52}) == "-52 dBm"
      assert HaLow.station_connected(%{}) == "—"
      assert HaLow.station_connected(%{connected_secs: 42}) == "42s"
      assert HaLow.station_connected(%{connected_secs: 125}) == "2m 5s"
      assert HaLow.station_connected(%{connected_secs: 3720}) == "1h 2m"
    end
  end

  describe "HaLowForm" do
    defp settings(overrides \\ []), do: HaLowStub.settings_fixture(overrides)

    test "an untouched draft has no changes" do
      s = settings(mode: :ap, ap: %{ssid: "Barn", passphrase_set?: true})
      assert HaLowForm.changes(HaLowForm.new(s), s) == %{}
    end

    test "changes carry only the active section's changed fields" do
      s = settings(mode: :ap, ap: %{ssid: "Barn", passphrase_set?: true})

      draft =
        s
        |> HaLowForm.new()
        |> HaLowForm.apply_params(%{"ap_ssid" => "Barn 2", "client_ssid" => "Elsewhere"})

      assert HaLowForm.changes(draft, s) == %{ap: %{ssid: "Barn 2"}}
    end

    test "a width change picks the nearest channel and a legal primary" do
      s = settings()
      draft = s |> HaLowForm.new() |> HaLowForm.put_mode(:ap)

      d4 = HaLowForm.apply_params(draft, %{"ap_width" => "4", "ap_channel" => "28"})
      assert d4.ap.width_mhz == 4
      assert d4.ap.channel == 24

      d1 = HaLowForm.apply_params(draft, %{"ap_width" => "1"})
      assert d1.ap.channel == 27
      assert d1.ap.primary_width_mhz == 1

      assert %{width_mhz: 1, channel: 27, primary_width_mhz: 1} =
               HaLowForm.changes(d1, s).ap
    end

    test "out-of-table values are ignored" do
      draft = HaLowForm.new(settings())

      assert HaLowForm.apply_params(draft, %{
               "ap_width" => "3",
               "ap_channel" => "29",
               "country" => "ZZ"
             }) == draft
    end

    test "validation uses Config's rules per field" do
      s = settings()
      draft = s |> HaLowForm.new() |> HaLowForm.put_mode(:ap)

      assert HaLowForm.validate(draft, s) == %{
               {:ap, :ssid} => :missing,
               {:ap, :passphrase} => :missing
             }

      typed = HaLowForm.apply_params(draft, %{"ap_ssid" => "Barn", "ap_passphrase" => "short"})
      assert HaLowForm.validate(typed, s) == %{{:ap, :passphrase} => :bad_length}

      quoted =
        HaLowForm.apply_params(draft, %{"ap_ssid" => "Barn", "ap_passphrase" => ~s(abc"defgh)})

      assert HaLowForm.validate(quoted, s) == %{{:ap, :passphrase} => :invalid_character}

      long = HaLowForm.apply_params(draft, %{"ap_ssid" => String.duplicate("a", 33)})
      assert %{{:ap, :ssid} => :bad_length} = HaLowForm.validate(long, s)
    end

    test "a stored passphrase satisfies the requirement" do
      s = settings(client: %{ssid: "Barn", passphrase_set?: true})
      draft = s |> HaLowForm.new() |> HaLowForm.put_mode(:client)
      assert HaLowForm.validate(draft, s) == %{}
      assert HaLowForm.changes(draft, s) == %{mode: :client}
    end

    test "visible_errors hides :missing until touched" do
      errors = %{{:ap, :ssid} => :missing, {:ap, :passphrase} => :bad_length}

      assert HaLowForm.visible_errors(errors, MapSet.new(), false) ==
               %{{:ap, :passphrase} => "Passphrase must be 8–63 characters."}

      assert %{{:ap, :ssid} => "Enter a network name."} =
               HaLowForm.visible_errors(errors, MapSet.new([{:ap, :ssid}]), false)
    end

    test "bridge_change?/2" do
      s = settings(mode: :off)
      draft = HaLowForm.new(s)
      refute HaLowForm.bridge_change?(draft, s)
      assert HaLowForm.bridge_change?(HaLowForm.put_mode(draft, :ap), s)
      refute HaLowForm.bridge_change?(HaLowForm.put_mode(draft, :client), s)
      assert HaLowForm.bridge_change?(draft, settings(mode: :ap))
    end

    test "save_error/1 places every error shape and never echoes the term" do
      cases = [
        {:timeout, :general},
        {:unavailable, :general},
        {:not_persisted, :general},
        {{:mode, :invalid}, :mode},
        {{:country, :unsupported}, :country},
        {{{:ap, :ssid}, :missing}, {:ap, :ssid}},
        {{{:ap, :passphrase}, :bad_length}, {:ap, :passphrase}},
        {{{:client, :passphrase}, :edge_space}, {:client, :passphrase}},
        {{{:ap, :channel}, :invalid}, {:ap, :channel}},
        {{{:ap, :width_mhz}, :invalid}, {:ap, :width_mhz}},
        {{{:ap, :primary_index}, :invalid}, {:ap, :width_mhz}},
        {{{:ap, :topology}, :invalid}, :general},
        {{:unknown_field, :unknown}, :general},
        {{:ap, :not_a_map}, :general},
        {{:something, "secret-term"}, :general}
      ]

      for {reason, field} <- cases do
        assert {^field, copy} = HaLowForm.save_error(reason)
        assert is_binary(copy)
        refute copy =~ "secret-term"
        refute copy =~ "{"
      end

      assert HaLowForm.save_error({{:ap, :passphrase}, :bad_length}) ==
               {{:ap, :passphrase}, "Passphrase must be 8–63 characters."}
    end
  end
end
