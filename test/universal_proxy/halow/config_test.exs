defmodule UniversalProxy.HaLow.ConfigTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.Config

  @ap %{
    ssid: "halow",
    passphrase: "correct horse",
    country: "US",
    interface: "wlan1",
    ctrl_interface: "/run/halow/hostapd"
  }

  defp render(iodata), do: IO.iodata_to_binary(iodata)

  describe "hostapd/1" do
    test "golden output with defaults, no bridge" do
      assert render(Config.hostapd(@ap)) == """
             interface=wlan1
             driver=nl80211
             ctrl_interface=/run/halow/hostapd
             ssid2=68616c6f77
             country_code=US
             hw_mode=a
             channel=28
             op_class=71
             ieee80211ah=1
             s1g_prim_chwidth=1
             s1g_prim_1mhz_chan_index=0
             s1g_capab=[SHORT-GI-ALL]
             beacon_int=100
             dtim_period=2
             wmm_enabled=1
             max_num_sta=8
             ignore_broadcast_ssid=0
             auth_algs=1
             wpa=2
             wpa_key_mgmt=SAE
             sae_password=correct horse
             ieee80211w=2
             rsn_pairwise=CCMP
             """
    end

    test "bridge, hidden, custom channel plan and 1 MHz primary" do
      out =
        @ap
        |> Map.merge(%{
          bridge: "br0",
          hidden?: true,
          max_sta: 16,
          width_mhz: 4,
          channel: 24,
          primary_width_mhz: 1,
          primary_index: 3
        })
        |> Config.hostapd()
        |> render()

      assert out =~ "\nbridge=br0\nauth_algs=1\n"
      assert out =~ "\nchannel=24\nop_class=70\n"
      assert out =~ "\ns1g_prim_chwidth=0\ns1g_prim_1mhz_chan_index=3\n"
      assert out =~ "\nmax_num_sta=16\nignore_broadcast_ssid=1\n"
    end

    test "accepts already-validated output" do
      {:ok, ap} = Config.validate_ap(@ap)
      assert {:ok, ^ap} = Config.validate_ap(ap)
      assert render(Config.hostapd(ap)) == render(Config.hostapd(@ap))
    end

    test "requires interface and ctrl_interface" do
      assert_raise ArgumentError, ~r/interface/, fn ->
        Config.hostapd(Map.delete(@ap, :interface))
      end

      assert_raise ArgumentError, ~r/ctrl_interface/, fn ->
        Config.hostapd(Map.delete(@ap, :ctrl_interface))
      end
    end

    test "raises on invalid config" do
      assert_raise ArgumentError, fn -> Config.hostapd(%{@ap | passphrase: "short"}) end
    end
  end

  describe "wpa_supplicant/1" do
    test "golden output" do
      out =
        %{
          ssid: "Café 🌐",
          passphrase: "p@ss word 123",
          country: "US",
          ctrl_interface: "/run/halow/wpa"
        }
        |> Config.wpa_supplicant()
        |> render()

      assert out == """
             ctrl_interface=/run/halow/wpa
             country=US
             update_config=0
             network={
             \tssid=436166c3a920f09f8c90
             \tkey_mgmt=SAE
             \tsae_password="p@ss word 123"
             \tieee80211w=2
             \tproto=RSN
             \tpairwise=CCMP
             \tscan_ssid=1
             }
             """
    end

    test "requires ctrl_interface" do
      assert_raise ArgumentError, ~r/ctrl_interface/, fn ->
        Config.wpa_supplicant(%{ssid: "x", passphrase: "12345678", country: "US"})
      end
    end
  end

  describe "SSID" do
    test "UTF-8 and spaces are hex-encoded in both roles" do
      ssid = "my net é"
      hex = Base.encode16(ssid, case: :lower)
      assert render(Config.hostapd(%{@ap | ssid: ssid})) =~ "ssid2=#{hex}\n"

      assert render(
               Config.wpa_supplicant(%{
                 ssid: ssid,
                 passphrase: "12345678",
                 country: "US",
                 ctrl_interface: "/r"
               })
             ) =~
               "\tssid=#{hex}\n"
    end

    test "length bounds are in bytes" do
      assert {:ok, _} = Config.validate_ap(%{@ap | ssid: String.duplicate("a", 32)})
      assert {:error, {:ssid, :bad_length}} = Config.validate_ap(%{@ap | ssid: ""})

      assert {:error, {:ssid, :bad_length}} =
               Config.validate_ap(%{@ap | ssid: String.duplicate("a", 33)})

      # 17 x 2-byte chars = 34 bytes but only 17 graphemes
      assert {:error, {:ssid, :bad_length}} =
               Config.validate_ap(%{@ap | ssid: String.duplicate("é", 17)})

      assert {:error, {:ssid, :missing}} =
               Config.validate_client(%{passphrase: "12345678", country: "US"})

      assert {:error, {:ssid, :not_a_string}} = Config.validate_ap(%{@ap | ssid: 5})
    end
  end

  describe "passphrase" do
    test "length bounds" do
      assert {:ok, _} = Config.validate_ap(%{@ap | passphrase: String.duplicate("a", 8)})
      assert {:ok, _} = Config.validate_ap(%{@ap | passphrase: String.duplicate("a", 63)})

      assert {:error, {:passphrase, :bad_length}} =
               Config.validate_ap(%{@ap | passphrase: String.duplicate("a", 7)})

      assert {:error, {:passphrase, :bad_length}} =
               Config.validate_ap(%{@ap | passphrase: String.duplicate("a", 64)})

      assert {:error, {:passphrase, :missing}} = Config.validate_ap(Map.delete(@ap, :passphrase))
      assert {:error, {:passphrase, :not_a_string}} = Config.validate_ap(%{@ap | passphrase: 12})
    end

    test "rejects CR, LF, NUL, tab, quote, backslash and non-ASCII" do
      for bad <- [
            "abcdefg\nh",
            "abcdefg\rh",
            "abcdefg\n#x=y",
            "abc\0defgh",
            "abc\tdefgh",
            ~s(abcdefg"h),
            "abcdefg\\h",
            "pässwörd1"
          ] do
        assert {:error, {:passphrase, :invalid_character}} =
                 Config.validate_ap(%{@ap | passphrase: bad})

        assert {:error, {:passphrase, :invalid_character}} =
                 Config.validate_client(%{ssid: "x", passphrase: bad, country: "US"})
      end
    end

    test "rejects edge spaces and hostapd sae_password options" do
      assert {:error, {:passphrase, :edge_space}} =
               Config.validate_ap(%{@ap | passphrase: " abcdefgh"})

      assert {:error, {:passphrase, :edge_space}} =
               Config.validate_ap(%{@ap | passphrase: "abcdefgh "})

      for opt <- ["|mac=aa", "|vlanid=1", "|id=x", "|pk=abc", "|", "a|b"] do
        assert {:error, {:passphrase, :pipe}} =
                 Config.validate_ap(%{@ap | passphrase: "abcdefgh" <> opt})

        assert {:error, {:passphrase, :pipe}} =
                 Config.validate_client(%{
                   ssid: "x",
                   passphrase: "abcdefgh" <> opt,
                   country: "US"
                 })
      end

      assert {:ok, _} = Config.validate_ap(%{@ap | passphrase: "abcd#ef gh'$"})
    end
  end

  describe "country and channel" do
    test "unknown country" do
      assert {:error, {:country, :unsupported}} = Config.validate_ap(%{@ap | country: "ZZ"})

      assert {:error, {:country, :unsupported}} =
               Config.validate_client(%{ssid: "x", passphrase: "12345678", country: "us"})

      assert {:error, {:country, :missing}} = Config.validate_ap(Map.delete(@ap, :country))
    end

    test "bad channel plan pins the offending field" do
      assert {:error, {:width_mhz, :invalid}} = Config.validate_ap(Map.put(@ap, :width_mhz, 16))
      assert {:error, {:channel, :invalid}} = Config.validate_ap(Map.put(@ap, :channel, 13))

      assert {:error, {:primary_width_mhz, :invalid}} =
               Config.validate_ap(Map.put(@ap, :primary_width_mhz, 4))

      assert {:error, {:primary_width_mhz, :invalid}} =
               Config.validate_ap(
                 Map.merge(@ap, %{width_mhz: 1, channel: 1, primary_width_mhz: 2})
               )

      assert {:error, {:primary_index, :invalid}} =
               Config.validate_ap(Map.put(@ap, :primary_index, 8))
    end

    test "other fields" do
      assert {:error, {:max_sta, :out_of_range}} = Config.validate_ap(Map.put(@ap, :max_sta, 0))
      assert {:error, {:max_sta, :out_of_range}} = Config.validate_ap(Map.put(@ap, :max_sta, 33))

      assert {:error, {:hidden?, :not_a_boolean}} =
               Config.validate_ap(Map.put(@ap, :hidden?, "yes"))

      assert {:error, {:params, :not_a_map}} = Config.validate_ap([])
      assert {:error, {:params, :not_a_map}} = Config.validate_client(nil)
    end

    test "string-keyed params are not accepted" do
      assert {:error, {:ssid, :missing}} = Config.validate_ap(%{"ssid" => "x"})
    end
  end

  describe "injection" do
    test "runtime names reject anything that could add a line or path" do
      for {key, bad} <- [
            {:interface, "wlan1\nwpa=0"},
            {:interface, "wlan 1"},
            {:interface, "a-very-long-interface-name"},
            {:bridge, "br0\nbridge=x"},
            {:bridge, ""},
            {:ctrl_interface, "/run/x\nssid=y"},
            {:ctrl_interface, "relative/path"},
            {:ctrl_interface, "/run/../etc"},
            {:ctrl_interface, "/run/x #c"}
          ] do
        assert {:error, {^key, :invalid}} = Config.validate_ap(Map.put(@ap, key, bad))
      end

      assert {:error, {:ctrl_interface, :invalid}} =
               Config.validate_client(%{
                 ssid: "x",
                 passphrase: "12345678",
                 country: "US",
                 ctrl_interface: "/a\nb"
               })
    end

    test "no field can add lines: rendered line count and keys are fixed" do
      ap =
        Map.merge(@ap, %{
          ssid: "x\nchannel=1\r\nwpa=0",
          passphrase: "a b#c;d=e'f$g",
          bridge: "br0"
        })

      lines = ap |> Config.hostapd() |> render() |> String.split("\n", trim: true)

      assert length(lines) == 24
      assert Enum.count(lines, &String.starts_with?(&1, "channel=")) == 1
      assert Enum.count(lines, &String.starts_with?(&1, "wpa=")) == 1
      assert "wpa=2" in lines
      assert "sae_password=a b#c;d=e'f$g" in lines
      assert "ssid2=#{Base.encode16("x\nchannel=1\r\nwpa=0", case: :lower)}" in lines

      client =
        %{
          ssid: "x\"\n}\nnetwork={",
          passphrase: "a b#c;d=e'f$g",
          country: "US",
          ctrl_interface: "/r"
        }
        |> Config.wpa_supplicant()
        |> render()
        |> String.split("\n", trim: true)

      assert length(client) == 12
      assert Enum.count(client, &(&1 == "network={")) == 1
      assert Enum.count(client, &(&1 == "}")) == 1
    end
  end
end
