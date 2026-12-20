defmodule UniversalProxy.LedStream.WledTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias UniversalProxy.LedStream.{ReceiversStub, Store, Wled}

  defp device(settings \\ %{}) do
    %{
      name: "universal-proxy-07507f",
      mac: "b827eb07507f",
      settings: Map.merge(Store.defaults(), settings)
    }
  end

  @map %{mode: :map, pixels: [{:group, 1}, {:group, 2}, {:node, "AA"}]}

  # For the tests that aren't about the deadline: the Store read is a
  # real DETS lookup, which a loaded host can hold past the 500 ms
  # default. A healthy read still answers at once.
  @generous_ms 5_000

  # A receiver that never answers, and tells the test each time it is asked.
  defp stalled_receiver do
    test = self()
    start_supervised!({Task, fn -> stalled(test) end}, id: :e131)
  end

  defp stalled(test) do
    receive do
      message ->
        send(test, {:stalled_receiver_asked, message})
        stalled(test)
    end
  end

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

  test "mac_hex refuses what isn't a real MAC" do
    assert Wled.mac_hex("00:00:00:00:00:00") == ""
    assert Wled.mac_hex("not-a-mac") == ""
    assert Wled.mac_hex("b8:27:eb:07:50") == ""
  end

  test "identity/0 reads one config snapshot: name and MAC, or nils" do
    assert %{name: name, mac: mac} = Wled.identity()
    assert is_binary(name) or is_nil(name)
    assert is_binary(mac) or is_nil(mac)
  end

  describe "device/1: up only with readable settings and a bound DDP receiver" do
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

      :ok = Store.put_settings(%{enabled?: true, protocols: [:ddp], pixel_map: @map}, store)
      receivers = start_supervised!(ReceiversStub)

      opts = [
        store: store,
        receivers: receivers,
        deadline_ms: @generous_ms,
        config_fun: fn -> %{name: "node-a", mac: "b8:27:eb:07:50:7f"} end
      ]

      %{store: store, receivers: receivers, opts: opts}
    end

    test "reads the given Store and the injected identity", ctx do
      assert {:ok, %{name: "node-a", mac: "b827eb07507f", settings: settings}} =
               Wled.device(ctx.opts)

      assert Wled.led_count(settings) == 3
    end

    test "no node name or MAC: WLED-safe fallbacks", ctx do
      opts = Keyword.put(ctx.opts, :config_fun, fn -> %{name: nil, mac: nil} end)
      assert {:ok, %{name: "universal-proxy", mac: ""}} = Wled.device(opts)
    end

    test "settings off or E1.31 only: down", ctx do
      :ok = Store.put_settings(%{protocols: [:e131]}, ctx.store)
      assert Wled.device(ctx.opts) == :down
      :ok = Store.put_settings(%{protocols: [:ddp], enabled?: false}, ctx.store)
      assert Wled.device(ctx.opts) == :down
    end

    test "unreadable settings (Store down or wedged): down", ctx do
      assert Wled.device(Keyword.put(ctx.opts, :store, :no_such_store)) == :down

      :ok = :sys.suspend(ctx.store)
      down = Wled.device(Keyword.put(ctx.opts, :deadline_ms, 50))
      :ok = :sys.resume(ctx.store)
      assert down == :down
    end

    # The receivers' supervisor gave up, or the socket isn't bound (yet).
    test "no DDP receiver listening: down", ctx do
      :ok = ReceiversStub.set_port(ctx.receivers, nil)
      assert Wled.device(ctx.opts) == :down
      :ok = ReceiversStub.set_port(ctx.receivers, :none)
      assert Wled.device(ctx.opts) == :down
      assert Wled.device(Keyword.put(ctx.opts, :receivers, :no_such_manager)) == :down

      :ok = ReceiversStub.set_port(ctx.receivers, 4048)
      assert {:ok, _} = Wled.device(ctx.opts)
    end

    # Only the DDP receiver is asked: a stalled E1.31 one beside it
    # (Receiver.status/1 waits 1 s) mustn't push past the deadline.
    test "a stalled E1.31 receiver beside a healthy DDP one: still up", ctx do
      receivers =
        start_supervised!({ReceiversStub, others: %{e131: stalled_receiver()}}, id: :with_e131)

      assert {:ok, %{name: "node-a"}} = Wled.device(Keyword.put(ctx.opts, :receivers, receivers))
      refute_received {:stalled_receiver_asked, _}
    end

    test "one deadline covers the identity too: a wedged config read is down", ctx do
      opts =
        Keyword.merge(ctx.opts,
          deadline_ms: 50,
          config_fun: fn -> receive(do: (:never -> %{name: "x", mac: nil})) end
        )

      assert Wled.device(opts) == :down
    end

    test "a raising identity read is down, not a crash", ctx do
      opts = Keyword.put(ctx.opts, :config_fun, fn -> raise "no config" end)
      assert Wled.device(opts) == :down
    end
  end

  describe "check/1 (the advertiser's view)" do
    setup %{tmp_dir: tmp_dir} do
      pubsub = :"wled_chk_pubsub_#{System.unique_integer([:positive])}"
      start_supervised!({Phoenix.PubSub, name: pubsub})

      store =
        start_supervised!(
          {Store,
           name: nil,
           table: :"wled_chk_#{System.unique_integer([:positive])}",
           dets_path: Path.join(tmp_dir, "led.dets"),
           pubsub: pubsub}
        )

      %{store: store, receivers: start_supervised!(ReceiversStub)}
    end

    test "says why it is down", ctx do
      opts = [store: ctx.store, receivers: ctx.receivers, timeout: @generous_ms]
      assert Wled.check(opts) == {:down, :off}
      :ok = Store.put_settings(%{enabled?: true}, ctx.store)
      assert {:ok, %{enabled?: true}} = Wled.check(opts)
      :ok = ReceiversStub.set_port(ctx.receivers, nil)
      assert Wled.check(opts) == {:down, :not_listening}
      assert Wled.check(Keyword.put(opts, :store, :no_such_store)) == {:down, :unreadable}
    end

    # The advertiser's check: a stalled E1.31 receiver neither downs the
    # face nor holds the check up, because it is never asked.
    test "a stalled E1.31 receiver doesn't hold the check up", ctx do
      :ok = Store.put_settings(%{enabled?: true}, ctx.store)

      receivers =
        start_supervised!({ReceiversStub, others: %{e131: stalled_receiver()}}, id: :with_e131)

      assert {:ok, %{enabled?: true}} =
               Wled.check(store: ctx.store, receivers: receivers, timeout: @generous_ms)

      refute_received {:stalled_receiver_asked, _}
    end
  end
end
