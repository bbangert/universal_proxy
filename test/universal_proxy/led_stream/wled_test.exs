defmodule UniversalProxy.LedStream.WledTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias UniversalProxy.LedStream.{Store, Wled}

  defp device(settings \\ %{}) do
    %{
      name: "universal-proxy-07507f",
      mac: "b827eb07507f",
      settings: Map.merge(Store.defaults(), settings)
    }
  end

  @map %{mode: :map, pixels: [{:group, 1}, {:group, 2}, {:node, "AA"}]}

  test "info identifies a DDP-capable WLED with the mapped pixel count" do
    info = Wled.info(device(%{pixel_map: @map}))

    assert %{
             brand: "WLED",
             name: "universal-proxy-07507f",
             mac: "b827eb07507f",
             ver: "0.15.0",
             udpport: 21_324,
             leds: %{count: 3, rgbw: false, maxseg: 3}
           } = info

    assert info.vid >= 2_110_060
    assert info.arch != ""
  end

  describe "available?/1: the face is up only while a DDP receiver runs" do
    test "DDP on, alone or with E1.31" do
      assert Wled.available?(%{enabled?: true, protocols: [:ddp]})
      assert Wled.available?(%{enabled?: true, protocols: [:e131, :ddp]})
    end

    # LedFx and xLights would send DDP to a port nothing listens on.
    test "E1.31 only, receivers off, or settings missing the keys" do
      refute Wled.available?(%{enabled?: true, protocols: [:e131]})
      refute Wled.available?(%{enabled?: false, protocols: [:ddp]})
      refute Wled.available?(%{enabled?: true, protocols: []})
      refute Wled.available?(%{})
      refute Wled.available?(Store.defaults())
    end
  end

  test "mirroring is a one-LED strip" do
    assert %{leds: %{count: 1}} = Wled.info(device())
    assert %{seg: [%{id: 0, start: 0, stop: 1, len: 1}]} = Wled.state(device())
  end

  test "an unreadable pixel map counts one LED (an empty :map is invalid)" do
    assert Wled.led_count(%{pixel_map: :garbage}) == 1
    assert Wled.led_count(%{pixel_map: %{mode: :map, pixels: []}}) == 1
    assert Wled.led_count(%{}) == 1
  end

  test "cfg carries the LED total and the live input, DDP's port whenever DDP is on" do
    assert Wled.cfg(device(%{pixel_map: @map, enabled?: true, protocols: [:ddp]})) == %{
             hw: %{led: %{total: 3, ins: [%{start: 0, len: 3}]}},
             if: %{live: %{en: true, port: 4048}}
           }

    assert %{if: %{live: %{port: 4048}}} = Wled.cfg(device(%{protocols: [:e131, :ddp]}))
    assert %{if: %{live: %{en: false, port: 5568}}} = Wled.cfg(device(%{protocols: [:e131]}))
  end

  test "the builders are total over settings missing keys" do
    dev = %{name: "n", mac: "", settings: %{}}
    assert %{if: %{live: %{en: false, port: 5568}}} = Wled.cfg(dev)
    assert %{on: false, seg: [_]} = Wled.state(dev)
    assert %{leds: %{count: 1}} = Wled.info(dev)
  end

  test "state has one one-LED segment per mapped pixel and follows enabled?" do
    assert %{on: true, bri: 255, mainseg: 0, seg: segs} =
             Wled.state(device(%{pixel_map: @map, enabled?: true}))

    assert segs == [
             %{id: 0, start: 0, stop: 1, len: 1, on: true, bri: 255},
             %{id: 1, start: 1, stop: 2, len: 1, on: true, bri: 255},
             %{id: 2, start: 2, stop: 3, len: 1, on: true, bri: 255}
           ]

    assert %{on: false} = Wled.state(device(%{pixel_map: @map}))
  end

  test "nothing but identity, count and version leaves the device" do
    dev = device(%{pixel_map: @map, allowed_sources: ["10.0.0.0/8"], enabled?: true})
    json = Jason.encode!([Wled.info(dev), Wled.cfg(dev), Wled.state(dev)])

    refute json =~ "10.0.0.0"
    refute json =~ "group"
    refute json =~ "\"AA\""
  end

  test "mac_hex writes a MAC the WLED way: 12 lowercase hex digits, or empty" do
    assert Wled.mac_hex("B8:27:EB:07:50:7F") == "b827eb07507f"
    assert Wled.mac_hex(nil) == ""
  end

  test "a state write applies nothing and says success" do
    assert Wled.state_written() == %{success: true}
  end

  describe "device/1" do
    setup %{tmp_dir: tmp_dir} do
      pubsub = :"wled_dev_pubsub_#{System.unique_integer([:positive])}"
      start_supervised!({Phoenix.PubSub, name: pubsub})

      store =
        start_supervised!(
          {Store,
           name: nil,
           table: :"wled_dev_#{System.unique_integer([:positive])}",
           dets_path: Path.join(tmp_dir, "led.dets"),
           pubsub: pubsub}
        )

      %{store: store}
    end

    test "reads the given Store and the injected identity", %{store: store} do
      :ok = Store.put_settings(%{enabled?: true, pixel_map: @map}, store)

      assert %{name: "node-a", mac: "b827eb07507f", settings: %{enabled?: true} = settings} =
               Wled.device(
                 store: store,
                 config_fun: fn -> %{name: "node-a", mac: "b8:27:eb:07:50:7f"} end
               )

      assert Wled.led_count(settings) == 3
    end

    test "no node name or MAC: WLED-safe fallbacks", %{store: store} do
      assert %{name: "universal-proxy", mac: ""} =
               Wled.device(store: store, config_fun: fn -> %{name: nil, mac: nil} end)
    end

    test "a down Store reads as the defaults" do
      assert %{settings: settings} =
               Wled.device(store: :no_such_store, config_fun: fn -> %{name: "n", mac: nil} end)

      assert settings == Store.defaults()
    end

    test "a wedged Store reads as the defaults after `:timeout`", %{store: store} do
      :ok = Store.put_settings(%{enabled?: true}, store)
      :ok = :sys.suspend(store)

      device =
        Wled.device(store: store, timeout: 50, config_fun: fn -> %{name: "n", mac: nil} end)

      :ok = :sys.resume(store)
      assert device.settings == Store.defaults()
    end
  end
end
