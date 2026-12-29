defmodule UniversalProxy.USB.TopologyTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.ESPHome.EntityProvider
  alias UniversalProxy.TuyaMesh.Entities
  alias UniversalProxy.Hardware.USB

  @root ~w(cpu_temperature memory_used load_1min data_storage_used uptime wifi_signal api_clients
  ble_devices_15m ble_ads_per_sec gatt_connections audio_outputs_active
  firmware_version board_target network_type ip_address wifi_ssid bluetooth_powered audio_streaming
  factory_reset reboot firmware_update tv_display_mode led_stream_receiver)

  test "root and mesh wire identities" do
    root = EntityProvider.advertisements(EntityProvider.specs(), true, true)
    mac = "DC23530FB34A"

    mesh =
      Entities.build(
        %{
          bulbs: [%{mac: mac, label: nil}],
          groups: [%{local_id: 1, name: "group"}],
          device_ids: %{{:bulb, mac} => 42, {:group, 1} => 7}
        },
        %{min_mireds: 154, max_mireds: 370, invert: false}
      )

    expected =
      Enum.map(@root, &{&1, 0}) ++
        [
          {"tuya_dc23530fb34a_light", 42},
          {"tuya_dc23530fb34a_connectivity", 42},
          {"tuya_dc23530fb34a_last_seen", 42},
          {"tuya_group_1_light", 7}
        ]

    ads = root ++ Entities.advertisements(mesh)

    assert Enum.sort(Enum.map(ads, &{&1.object_id, &1.device_id, &1.key})) ==
             Enum.sort(Enum.map(expected, fn {id, d} -> {id, d, :erlang.crc32(id)} end))
  end

  @tag :tmp_dir
  test "physical fixture retains both companion paths and nested hubs", %{tmp_dir: dir} do
    rows = [
      {"1-1", 1, 1, [:hub]},
      {"2-1", 1, 2, [:hub]},
      {"1-1.1", 2, 1, [:hub]},
      {"1-1.1.1", 3, 1, [:output, :input]},
      {"1-1.1.2", 3, 1, [:output]},
      {"1-1.2", 4, 1, [{:uart, 0}, {:uart, 1}]},
      {"1-1.3", 5, 1, [:zigbee]},
      {"1-1.4", 5, 2, [:zwave]},
      {"1-1.5", 5, 3, [:bluetooth]},
      {"2-1.6", 6, 1, [:drive]},
      {"2-1.7", 6, 1, [:drive]},
      {"1-2", 0x0A12, 0x4010, [:hub]},
      {"1-2.1", 0x0A12, 0x4007, [:output, :uart]},
      {"1-3", 0x3542, 0x3001, [:output, :hid]},
      {"1-4", 8, 1, []}
    ]

    for {path, v, p, functions} <- rows do
      base = Path.join(dir, path)
      File.mkdir_p!(base)
      File.write!(Path.join(base, "idVendor"), Integer.to_string(v, 16))
      File.write!(Path.join(base, "idProduct"), Integer.to_string(p, 16))
      File.write!(Path.join(base, "bDeviceClass"), if(:hub in functions, do: "09", else: "00"))
      File.write!(Path.join(base, "speed"), if(path == "2-1", do: "5000", else: "480"))
      if :drive in functions, do: File.write!(Path.join(base, "serial"), "duplicate")
    end

    assert map_size(UniversalProxy.Hardware.usb_hubs(usb_devices_dir: dir)) == 4

    assert {:complete, devices} = USB.scan(dir)
    bindings = Map.new(rows, fn {path, v, p, functions} -> {{path, v, p}, functions} end)
    joined = USB.join(devices, bindings, [["1-1", "2-1"], "1-2", "1-3", "1-4"])
    assert map_size(joined) == 12
    assert %{speed: 5000.0, paths: ["1-1", "2-1"]} = joined["1-1"]
    assert joined["1-1.1.1"].functions == [:output, :input]
    assert joined["1-1.1.2"].functions == [:output]
    assert joined["1-1.2"].functions == [{:uart, 0}, {:uart, 1}]
    assert joined["1-1.6"].path == "2-1.6"
    assert joined["1-1.7"].path == "2-1.7"
    refute joined["1-2"]
    assert joined["1-2.1"].functions == [:output]
    assert joined["1-3"].functions == [:output]
    refute joined["1-4"]
    assert USB.join(devices, bindings, []) == %{}
    assert USB.parent("/devices/usb2/2-1/2-1.6/2-1.6:1.0/host0/block/sda/sda1") == "2-1.6"
    File.rm!(Path.join(dir, "1-1/idVendor"))
    assert {:partial, remaining} = USB.scan(dir)
    refute remaining["1-1"]
    assert {:error, :enoent} = USB.scan(Path.join(dir, "missing"))
  end
end
