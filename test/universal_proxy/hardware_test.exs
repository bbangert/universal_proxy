defmodule UniversalProxy.HardwareTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.Hardware

  describe "known_devices/0" do
    test "includes the Sennheiser BTD 700 as a locked bt_audio device" do
      assert {0x3542, 0x3001, info} =
               Enum.find(Hardware.known_devices(), fn {vid, pid, _} ->
                 {vid, pid} == {0x3542, 0x3001}
               end)

      assert info.kind == :bt_audio
      assert info.name == "Sennheiser BTD 700"
      assert info.locked == true
    end
  end

  describe "Morse Micro HaLow adapter" do
    test "325b:8100 is a locked :halow device" do
      assert {0x325B, 0x8100, info} =
               Enum.find(Hardware.known_devices(), fn {vid, pid, _} ->
                 {vid, pid} == {0x325B, 0x8100}
               end)

      assert %{kind: :halow, vendor: "Morse Micro", chip: "MM8108", locked: true} = info
    end

    test "the table entry and HaLow.Probe name the same adapter" do
      ids = {UniversalProxy.HaLow.Probe.vendor_id(), UniversalProxy.HaLow.Probe.product_id()}

      assert Enum.any?(Hardware.known_devices(), fn {vid, pid, info} ->
               {vid, pid} == ids and info.kind == :halow
             end)
    end

    test "resolves to the :halow kind and label in a port row" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{"ttyACM0" => %{vendor_id: 0x325B, product_id: 0x8100}},
          bus_paths: %{"ttyACM0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.kind == :halow
      assert port.kind_label == "Wi-Fi HaLow"
      assert port.name == "Wi-Fi HaLow adapter"
      assert port.vidpid == "325B:8100"
    end
  end

  describe "list_ports/1 in dynamic mode (no slot mapping)" do
    test "auto-detects a Z-Wave ZWA-2 by VID/PID and locks the kind" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{
              vendor_id: 0x303A,
              product_id: 0x4001,
              manufacturer: "Nabu Casa",
              description: "Home Assistant Connect ZWA-2",
              serial_number: "DH001K8R"
            }
          },
          bus_paths: %{"ttyACM0" => "1-1.1"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :auto
      assert port.kind == :zwave
      assert port.kind_label == "Z-Wave"
      assert port.name == "Home Assistant Connect ZWA-2"
      assert port.vendor == "Nabu Casa"
      assert port.chip == "Silicon Labs EFR32ZG23"
      assert port.serial == "DH001K8R"
      assert port.vidpid == "303A:4001"
      assert port.configured == true
      assert port.locked == true
      assert port.connected == true
      assert port.device == "/dev/ttyACM0"
      assert port.tty_name == "ttyACM0"
      assert port.slot == "USB 1"
      assert port.slot_sub == "1-1.1"
      assert port.id == "p_1_1_1"
    end

    test "auto-detects a generic FTDI cable as TTL (editable, not locked)" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x0403,
              product_id: 0x6001,
              manufacturer: "FTDI",
              description: "FT232R USB UART",
              serial_number: "BG018NOP"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.3"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :auto
      assert port.kind == :ttl
      assert port.kind_label == "TTL"
      assert port.name == "USB Serial Adapter"
      assert port.vendor == "FTDI"
      assert port.chip == "FT232RL"
      assert port.locked == false
      assert port.configured == true
    end

    test "auto-detects a CH340 cable as TTL" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x1A86,
              product_id: 0x7523,
              manufacturer: "QinHeng Electronics",
              description: "USB Serial",
              serial_number: nil
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.4"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :auto
      assert port.kind == :ttl
      assert port.name == "USB Serial Adapter"
      assert port.chip == "CH340"
      assert port.locked == false
    end

    test "saved config overrides chipset default kind" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x0403,
              product_id: 0x6001,
              manufacturer: "FTDI",
              description: "USB Serial Adapter",
              serial_number: "FTAB5QZ1"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.3"},
          saved_configs: %{
            {"1-1.3", 0x0403, 0x6001} => %{
              slot_sub: "1-1.3",
              vendor_id: 0x0403,
              product_id: 0x6001,
              serial_number: "FTAB5QZ1",
              port_type: :rs485,
              friendly_name: "Modbus bus"
            }
          },
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      # Saved RS-485 wins over the chipset default of TTL.
      assert port.detection == :manual
      assert port.kind == :rs485
      assert port.kind_label == "RS-485"
      assert port.locked == false
      assert port.name == "Modbus bus"
      # Chip info still flows through from the device table.
      assert port.chip == "FT232RL"
    end

    test "saved config does NOT override branded locked devices" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{
              vendor_id: 0x303A,
              product_id: 0x4001,
              serial_number: "DH001K8R"
            }
          },
          bus_paths: %{"ttyACM0" => "1-1.1"},
          # Even if a saved config somehow exists for this port + chip,
          # we must not let it override the hardware-fixed Z-Wave kind.
          saved_configs: %{
            {"1-1.1", 0x303A, 0x4001} => %{
              slot_sub: "1-1.1",
              vendor_id: 0x303A,
              product_id: 0x4001,
              serial_number: "DH001K8R",
              port_type: :rs485
            }
          },
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.kind == :zwave
      assert port.detection == :auto
      assert port.locked == true
    end

    # Regression guard for the ZWA-2 VID/PID mixup: 10C4:EA60 is the
    # generic CP2102/CP2102N bridge (used by SONOFF Z-Wave dongles and
    # countless TTL adapters) — it must classify as editable TTL, never
    # as a locked ZWA-2.
    test "auto-detects a CP2102 (10C4:EA60) as generic TTL, not a ZWA-2" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x10C4,
              product_id: 0xEA60,
              manufacturer: "Silicon Labs",
              description: "CP2102N USB to UART Bridge Controller",
              serial_number: "DH001K8R"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :auto
      assert port.kind == :ttl
      assert port.name == "USB Serial Adapter"
      assert port.chip == "CP2102/CP2102N"
      assert port.locked == false
    end

    # A SONOFF Z-Wave dongle shares the CP210x VID/PID with plain serial
    # cables; the USB descriptor string is what distinguishes it (HA does
    # the same). NOT HW-validated — no SONOFF stick on the testbed.
    test "auto-detects a SONOFF Z-Wave dongle (10C4:EA60) by descriptor" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x10C4,
              product_id: 0xEA60,
              manufacturer: "ITEAD",
              description: "SONOFF Zwave 800 Dongle Plus",
              serial_number: "SZW800"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :auto
      assert port.kind == :zwave
      assert port.locked == true
      assert port.name == "SONOFF Zwave 800 Dongle Plus"
    end

    test "auto-detects a Nortek-style CP210x by '*z-wave*' descriptor" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x10C4,
              product_id: 0x8A2A,
              description: "HubZ Smart Home Controller — Z-Wave",
              serial_number: "N1"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.kind == :zwave
      assert port.locked == true
    end

    test "auto-detects an Aeotec Z-Stick (0658:0200) as locked Z-Wave" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{vendor_id: 0x0658, product_id: 0x0200, serial_number: "AE1"}
          },
          bus_paths: %{"ttyACM0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.kind == :zwave
      assert port.locked == true
      assert port.name == "Aeotec Z-Stick Gen5+"
    end

    test "auto-detects branded IRdroid IR Toy as locked IR" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM1" => %{
              vendor_id: 0x04D8,
              product_id: 0xFD08,
              serial_number: "IRT-7B2A-9F"
            }
          },
          bus_paths: %{"ttyACM1" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :auto
      assert port.kind == :ir
      assert port.name == "IRdroid IR Toy"
      assert port.locked == true
    end

    test "auto-detects Hardware Group USB Infrared Transceiver as locked IR" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{
              vendor_id: 0x04D8,
              product_id: 0xF58B,
              manufacturer: "Hardware Group LTD",
              description: "USB Infrared Transceiver",
              serial_number: "352"
            }
          },
          bus_paths: %{"ttyACM0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :auto
      assert port.kind == :ir
      assert port.name == "USB Infrared Transceiver"
      assert port.locked == true
    end

    test "marks an unknown VID/PID with no saved config as needs setup" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x9999,
              product_id: 0xAAAA,
              manufacturer: "Acme Co",
              description: "Mystery Adapter",
              serial_number: nil
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.4"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :unknown
      assert port.kind == nil
      assert port.kind_label == "Generic USB serial"
      assert port.configured == false
      assert port.locked == false
      assert port.vidpid == "9999:AAAA"
    end

    test "an unknown adapter with a saved config becomes manual-configured" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x9999,
              product_id: 0xAAAA,
              manufacturer: "Acme Co",
              description: "Mystery Adapter",
              serial_number: "MY123"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.3"},
          saved_configs: %{
            {"1-1.3", 0x9999, 0xAAAA} => %{
              slot_sub: "1-1.3",
              vendor_id: 0x9999,
              product_id: 0xAAAA,
              serial_number: "MY123",
              port_type: :rs485,
              friendly_name: "Bus A"
            }
          },
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.detection == :manual
      assert port.kind == :rs485
      assert port.kind_label == "RS-485"
      assert port.configured == true
      assert port.locked == false
      assert port.name == "Bus A"
    end

    test "zwave-claimed port shows in_use with the Z-Wave JS user label" do
      base = [
        slots: nil,
        enumerated: %{
          "ttyACM0" => %{vendor_id: 0x303A, product_id: 0x4001, serial_number: "DH001K8R"}
        },
        bus_paths: %{"ttyACM0" => "1-1.1"},
        saved_configs: %{},
        line_settings: %{},
        in_use_ports: MapSet.new()
      ]

      [subscribed] =
        Hardware.list_ports(base ++ [zwave_claim: %{tty_name: "ttyACM0", subscribed: true}])

      assert subscribed.in_use == true
      assert subscribed.user == "Z-Wave JS · Home Assistant"

      [idle] =
        Hardware.list_ports(base ++ [zwave_claim: %{tty_name: "ttyACM0", subscribed: false}])

      assert idle.in_use == true
      assert idle.user == "Z-Wave proxy"

      [unclaimed] = Hardware.list_ports(base ++ [zwave_claim: nil])
      assert unclaimed.in_use == false
      assert unclaimed.user == nil
    end

    test "zigbee-claimed port shows in_use with the ZHA user label" do
      base = [
        slots: nil,
        enumerated: %{
          "ttyACM0" => %{
            vendor_id: 0x303A,
            product_id: 0x831A,
            description: "ZBT-2",
            serial_number: "Z1"
          }
        },
        bus_paths: %{"ttyACM0" => "1-1.1"},
        saved_configs: %{},
        line_settings: %{},
        in_use_ports: MapSet.new(),
        zwave_claim: nil,
        tty_class_dir: "/nonexistent-#{System.unique_integer([:positive])}"
      ]

      [subscribed] =
        Hardware.list_ports(base ++ [zigbee_claim: %{tty_name: "ttyACM0", subscribed: true}])

      assert subscribed.in_use == true
      assert subscribed.user == "ZHA · Home Assistant"

      [idle] =
        Hardware.list_ports(base ++ [zigbee_claim: %{tty_name: "ttyACM0", subscribed: false}])

      assert idle.user == "Zigbee proxy"

      [other_tty] =
        Hardware.list_ports(base ++ [zigbee_claim: %{tty_name: "ttyACM9", subscribed: true}])

      assert other_tty.in_use == false
    end

    test "rows carry the raw USB manufacturer and product strings" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{
              vendor_id: 0x303A,
              product_id: 0x831A,
              manufacturer: "Nabu Casa",
              description: "ZBT-2",
              serial_number: "Z1"
            }
          },
          bus_paths: %{"ttyACM0" => "1-1.1"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new(),
          zwave_claim: nil,
          zigbee_claim: nil,
          tty_class_dir: "/nonexistent-#{System.unique_integer([:positive])}"
        )

      assert port.usb_manufacturer == "Nabu Casa"
      assert port.usb_product == "ZBT-2"
      # The device table still names the row.
      assert port.chip == "EFR32MG24"
    end

    test "an empty USB description does not shadow the product string" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{
              vendor_id: 0x303A,
              product_id: 0x831A,
              manufacturer: "",
              description: "",
              product: "Home Assistant Connect ZBT-2",
              serial_number: "Z1"
            }
          },
          bus_paths: %{"ttyACM0" => "1-1.1"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new(),
          zwave_claim: nil,
          zigbee_claim: nil,
          tty_class_dir: "/nonexistent-#{System.unique_integer([:positive])}"
        )

      assert port.usb_product == "Home Assistant Connect ZBT-2"
      assert port.usb_manufacturer == nil
    end

    test "zwave claim on a different tty does not mark this port in_use" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "X"}
          },
          bus_paths: %{"ttyUSB0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new(),
          zwave_claim: %{tty_name: "ttyACM0", subscribed: true}
        )

      assert port.in_use == false
      assert port.user == nil
    end

    test "marks port as in_use when its tty name is currently opened" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{vendor_id: 0x10C4, product_id: 0xEA60, serial_number: "DH001K8R"}
          },
          bus_paths: %{"ttyACM0" => "1-1.1"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new(["ttyACM0"])
        )

      assert port.in_use == true
      assert port.user == "ESPHome serial proxy"
    end

    test "skips built-in SoC UARTs (ttyAMA, ttyS)" do
      ports =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyAMA0" => %{},
            "ttyS0" => %{},
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "X"}
          },
          bus_paths: %{"ttyUSB0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert [%{tty_name: "ttyUSB0"}] = ports
    end

    test "sorts ports by physical bus path" do
      ports =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB1" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "A"},
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "B"},
            "ttyACM0" => %{vendor_id: 0x10C4, product_id: 0xEA60, serial_number: "C"}
          },
          bus_paths: %{"ttyUSB1" => "1-1.4", "ttyUSB0" => "1-1.3", "ttyACM0" => "1-1.2"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert Enum.map(ports, & &1.slot_sub) == ["1-1.2", "1-1.3", "1-1.4"]
      assert Enum.map(ports, & &1.slot) == ["USB 1", "USB 2", "USB 3"]
    end
  end

  describe "list_ports/1 persisted line settings" do
    test "a matching :line_settings entry decorates the port with real values" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x0403,
              product_id: 0x6001,
              manufacturer: "FTDI",
              description: "FT232R USB UART",
              serial_number: "BG018NOP"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.3"},
          saved_configs: %{},
          line_settings: %{
            "p_1_1_3" => [
              speed: 115_200,
              data_bits: 8,
              stop_bits: 1,
              parity: :none,
              flow_control: :none
            ]
          },
          in_use_ports: MapSet.new()
        )

      assert port.id == "p_1_1_3"
      assert port.baud == 115_200
      assert port.data_bits == 8
      assert port.stop_bits == 1
      assert port.parity == "none"
    end

    test "no matching :line_settings entry leaves baud nil (unchanged shape)" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyUSB0" => %{
              vendor_id: 0x0403,
              product_id: 0x6001,
              manufacturer: "FTDI",
              description: "FT232R USB UART",
              serial_number: "BG018NOP"
            }
          },
          bus_paths: %{"ttyUSB0" => "1-1.3"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.baud == nil
    end
  end

  describe "list_ports/1 in slot mode (per-target topology)" do
    test "renders one row per declared slot, even unplugged ones" do
      ports =
        Hardware.list_ports(
          slots: ["1-1.1.2", "1-1.1.3", "1-1.2", "1-1.3"],
          enumerated: %{
            "ttyACM0" => %{vendor_id: 0x04D8, product_id: 0xF58B, serial_number: "352"},
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "BG018NOP"},
            "ttyUSB1" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "FTEM3U93"}
          },
          bus_paths: %{
            "ttyUSB1" => "1-1.1.2",
            "ttyACM0" => "1-1.2",
            "ttyUSB0" => "1-1.3"
          },
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert length(ports) == 4
      assert Enum.map(ports, & &1.slot_sub) == ["1-1.1.2", "1-1.1.3", "1-1.2", "1-1.3"]
      assert Enum.map(ports, & &1.slot) == ["USB 1", "USB 2", "USB 3", "USB 4"]
      assert Enum.map(ports, & &1.connected) == [true, false, true, true]

      [_, empty, _, _] = ports
      assert empty.slot_sub == "1-1.1.3"
      assert empty.connected == false
      assert empty.in_use == false
      assert empty.configured == false
      assert empty.id == "p_1_1_1_3"
      assert empty.kind == nil
      assert empty.device == nil
    end

    test "preserves declared slot order even when sysfs returns sources unordered" do
      ports =
        Hardware.list_ports(
          slots: ["1-1.1.2", "1-1.1.3", "1-1.2", "1-1.3"],
          enumerated: %{},
          bus_paths: %{},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert Enum.map(ports, & &1.slot_sub) == ["1-1.1.2", "1-1.1.3", "1-1.2", "1-1.3"]
      assert Enum.all?(ports, &(&1.connected == false))
    end

    test "appends bonus rows for plugged adapters not in the slot list" do
      ports =
        Hardware.list_ports(
          slots: ["1-1.2", "1-1.3"],
          enumerated: %{
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "X"},
            "ttyUSB9" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "Y"}
          },
          bus_paths: %{
            "ttyUSB0" => "1-1.2",
            "ttyUSB9" => "1-1.99"
          },
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert length(ports) == 3
      assert Enum.map(ports, & &1.slot_sub) == ["1-1.2", "1-1.3", "1-1.99"]
    end
  end

  # Pi 4 shape: the blue USB 3 receptacles are one slot reachable at two bus
  # paths (USB 2 hub port + SuperSpeed root port).
  @rpi4_slots [["1-1.1", "2-1"], ["1-1.2", "2-2"], "1-1.3", "1-1.4"]

  defp rpi4_ports(bus_paths, opts \\ []) do
    enumerated =
      Map.new(bus_paths, fn {tty, _} ->
        {tty, %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "S-" <> tty}}
      end)

    Hardware.list_ports(
      slots: @rpi4_slots,
      enumerated: enumerated,
      bus_paths: bus_paths,
      saved_configs: Keyword.get(opts, :saved_configs, %{}),
      line_settings: %{},
      in_use_ports: MapSet.new()
    )
  end

  describe "list_ports/1 with aliased slots (rpi4 USB 3 receptacles)" do
    test "an empty board renders one row per receptacle at its primary path" do
      ports = rpi4_ports(%{})

      assert Enum.map(ports, & &1.slot) == ["USB 1", "USB 2", "USB 3", "USB 4"]
      assert Enum.map(ports, & &1.slot_sub) == ["1-1.1", "1-1.2", "1-1.3", "1-1.4"]

      assert Enum.map(ports, & &1.slot_paths) == [
               ["1-1.1", "2-1"],
               ["1-1.2", "2-2"],
               ["1-1.3"],
               ["1-1.4"]
             ]

      assert Enum.all?(ports, &(&1.connected == false))
    end

    test "a SuperSpeed device fills its receptacle's row, keeping its real bus path" do
      ports = rpi4_ports(%{"ttyUSB0" => "2-2"})

      assert length(ports) == 4
      usb2 = Enum.at(ports, 1)
      assert usb2.slot == "USB 2"
      assert usb2.connected
      assert usb2.slot_sub == "2-2"
      assert usb2.id == "p_2_2"
      assert usb2.slot_paths == ["1-1.2", "2-2"]
    end

    test "a USB 2 device in a blue receptacle fills the same row via the primary path" do
      ports = rpi4_ports(%{"ttyUSB0" => "1-1.2"})

      assert length(ports) == 4
      assert %{slot: "USB 2", slot_sub: "1-1.2", connected: true} = Enum.at(ports, 1)
    end

    test "saved configs keep keying by the SuperSpeed path" do
      saved = %{{"2-1", 0x0403, 0x6001} => %{port_type: :rs485, friendly_name: "Meter"}}
      [usb1 | _] = rpi4_ports(%{"ttyUSB0" => "2-1"}, saved_configs: saved)

      assert usb1.slot_sub == "2-1"
      assert usb1.kind == :rs485
      assert usb1.name == "Meter"
    end

    test "a device behind a hub on either path is a bonus row with its own bus path" do
      ports = rpi4_ports(%{"ttyUSB0" => "2-1.3", "ttyUSB1" => "1-1.1.2"})

      assert length(ports) == 6
      assert Enum.take(ports, 4) |> Enum.all?(&(&1.connected == false))

      assert ports |> Enum.drop(4) |> Enum.map(& &1.slot_sub) |> Enum.sort() ==
               ["1-1.1.2", "2-1.3"]
    end
  end

  describe "slot_for/2" do
    test "resolves direct, aliased and behind-a-hub paths to the slot's primary path" do
      assert Hardware.slot_for("1-1.1", @rpi4_slots) == "1-1.1"
      assert Hardware.slot_for("2-1", @rpi4_slots) == "1-1.1"
      assert Hardware.slot_for("2-1.4", @rpi4_slots) == "1-1.1"
      assert Hardware.slot_for("1-1.1.2.1", @rpi4_slots) == "1-1.1"
      assert Hardware.slot_for("2-2", @rpi4_slots) == "1-1.2"
      assert Hardware.slot_for("1-1.4.1", @rpi4_slots) == "1-1.4"
    end

    test "board-internal hubs, unknown paths and dynamic targets resolve to nil" do
      assert Hardware.slot_for("1-1", @rpi4_slots) == nil
      assert Hardware.slot_for("2-3", @rpi4_slots) == nil
      assert Hardware.slot_for("2-10", @rpi4_slots) == nil
      assert Hardware.slot_for("1-1.1", nil) == nil
    end

    test "plain rpi3-shape string lists still work" do
      slots = ["1-1.1.2", "1-1.1.3", "1-1.2", "1-1.3"]
      assert Hardware.slot_for("1-1.1.3.1", slots) == "1-1.1.3"
      assert Hardware.slot_for("1-1.1", slots) == nil
      assert Hardware.slot_paths("1-1.2") == ["1-1.2"]
    end
  end

  describe "list_ports/1 fallback behaviour" do
    test "returns an empty list when nothing is plugged in and dynamic mode" do
      assert Hardware.list_ports(
               slots: nil,
               enumerated: %{},
               bus_paths: %{},
               saved_configs: %{},
               line_settings: %{},
               in_use_ports: MapSet.new()
             ) == []
    end

    test "derives a stable HTML-safe id from the slot path" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{"ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001}},
          bus_paths: %{"ttyUSB0" => "1-1.2.3"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert port.slot_sub == "1-1.2.3"
      assert port.id == "p_1_1_2_3"
    end
  end

  describe "ZWA-2 / ZBT-2 disambiguation by USB product string" do
    defp nabucasa_port(vid, pid, extra) do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => Map.merge(%{vendor_id: vid, product_id: pid, serial_number: "S1"}, extra)
          },
          bus_paths: %{"ttyACM0" => "1-1.1"},
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new(),
          zwave_claim: nil,
          tty_class_dir: "/nonexistent-#{System.unique_integer([:positive])}"
        )

      port
    end

    test "ZBT-2 product on 303A:4001 is a locked Zigbee port, not a ZWA-2" do
      port = nabucasa_port(0x303A, 0x4001, %{description: "Home Assistant Connect ZBT-2"})

      assert port.kind == :zigbee
      assert port.kind_label == "Zigbee"
      assert port.name == "Home Assistant Connect ZBT-2"
      assert port.vendor == "Nabu Casa"
      assert port.chip == "EFR32MG24"
      assert port.detection == :auto
      assert port.configured == true
      assert port.locked == true
      assert port.vidpid == "303A:4001"
    end

    test "ZBT-2 product on 303A:831A is a locked Zigbee port" do
      port = nabucasa_port(0x303A, 0x831A, %{description: "Home Assistant Connect ZBT-2"})

      assert port.kind == :zigbee
      assert port.locked == true
      assert port.vidpid == "303A:831A"
    end

    test "ZBT-2 matches on the :product key too" do
      port = nabucasa_port(0x303A, 0x831A, %{product: "ZBT-2"})
      assert port.kind == :zigbee
    end

    test "ZWA-2 product on 303A:4001 stays Z-Wave" do
      port = nabucasa_port(0x303A, 0x4001, %{description: "Home Assistant Connect ZWA-2"})

      assert port.kind == :zwave
      assert port.name == "Home Assistant Connect ZWA-2"
      assert port.chip == "Silicon Labs EFR32ZG23"
      assert port.locked == true
    end

    test "ZWA-2 product on another 303A PID is still Z-Wave" do
      port = nabucasa_port(0x303A, 0x831A, %{description: "Home Assistant Connect ZWA-2"})
      assert port.kind == :zwave
    end

    test "303A:4001 with no product string falls back to the ZWA-2 table entry" do
      port = nabucasa_port(0x303A, 0x4001, %{})
      assert port.kind == :zwave
      assert port.locked == true
    end

    test "303A:4001 with an unrelated product string stays a ZWA-2" do
      port = nabucasa_port(0x303A, 0x4001, %{description: "USB JTAG/serial debug unit"})
      assert port.kind == :zwave
    end

    test "303A:831A with no product string is generic and unconfigured" do
      port = nabucasa_port(0x303A, 0x831A, %{})

      assert port.kind == nil
      assert port.detection == :unknown
      assert port.configured == false
      assert port.locked == false
    end

    test "303A:831A with an unrelated product string is generic and unconfigured" do
      port = nabucasa_port(0x303A, 0x831A, %{description: "Some ESP32-S3 board"})
      assert port.kind == nil
      assert port.configured == false
    end

    test "the product match is case- and hyphen-insensitive" do
      for product <- ["zbt-2", "ZBT2", "zbt2", "Home Assistant Connect ZBT-2", "HA ZBT-2 (v2)"] do
        port = nabucasa_port(0x303A, 0x831A, %{description: product})
        assert port.kind == :zigbee, "expected #{inspect(product)} to be Zigbee"
      end

      for product <- ["zwa-2", "ZWA2", "Home Assistant Connect ZWA-2"] do
        port = nabucasa_port(0x303A, 0x831A, %{description: product})
        assert port.kind == :zwave, "expected #{inspect(product)} to be Z-Wave"
      end
    end

    test "product match respects word boundaries" do
      for product <- ["ZBT-20", "XZBT2", "ZWA-21", "AZWA2"] do
        port = nabucasa_port(0x303A, 0x831A, %{description: product})
        assert port.kind == nil, "expected #{inspect(product)} to be unclassified"
      end
    end

    test "a ZBT-2 product string under another vendor id is not Zigbee" do
      port = nabucasa_port(0x10C4, 0xEA60, %{description: "ZBT-2"})

      refute port.kind == :zigbee
      assert port.locked == false
    end

    test "a saved port type cannot override the locked Zigbee kind" do
      [port] =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{
              vendor_id: 0x303A,
              product_id: 0x831A,
              description: "Home Assistant Connect ZBT-2",
              serial_number: "S1"
            }
          },
          bus_paths: %{"ttyACM0" => "1-1.1"},
          saved_configs: %{
            {"1-1.1", 0x303A, 0x831A} => %{port_type: :ttl, friendly_name: "Mine"}
          },
          line_settings: %{},
          in_use_ports: MapSet.new(),
          zwave_claim: nil
        )

      assert port.kind == :zigbee
      assert port.detection == :auto
    end
  end

  describe "list_ports/1 USB descriptors for Zigbee ports" do
    # Fake /sys/class/tty + /sys/bus/usb/devices trees: the tty symlink
    # target carries the interface dir name, which locates the sysfs files.
    setup do
      root = Path.join(System.tmp_dir!(), "uph-usbdesc-#{System.unique_integer([:positive])}")
      tty_dir = Path.join(root, "tty")
      usb_dir = Path.join(root, "usb")
      File.mkdir_p!(tty_dir)
      File.mkdir_p!(usb_dir)
      on_exit(fn -> File.rm_rf!(root) end)
      {:ok, tty_dir: tty_dir, usb_dir: usb_dir}
    end

    defp link_tty(tty_dir, tty, interface_dir) do
      bus = interface_dir |> String.split(":") |> hd()

      File.ln_s!(
        "../../devices/platform/soc/usb1/1-1/#{bus}/#{interface_dir}/tty/#{tty}",
        Path.join(tty_dir, tty)
      )
    end

    defp write_attrs(dir, attrs) do
      File.mkdir_p!(dir)
      Enum.each(attrs, fn {file, value} -> File.write!(Path.join(dir, file), value <> "\n") end)
    end

    defp list(tty_dir, usb_dir, enumerated) do
      Hardware.list_ports(
        slots: nil,
        enumerated: enumerated,
        tty_class_dir: tty_dir,
        usb_devices_dir: usb_dir,
        saved_configs: %{},
        line_settings: %{},
        in_use_ports: MapSet.new(),
        zwave_claim: nil
      )
    end

    @zbt2_enum %{
      vendor_id: 0x303A,
      product_id: 0x831A,
      description: "Home Assistant Connect ZBT-2",
      serial_number: "S1"
    }

    test "reads bcdDevice, interface number/class and iInterface", %{tty_dir: t, usb_dir: u} do
      link_tty(t, "ttyACM0", "1-1.3:1.0")
      write_attrs(Path.join(u, "1-1.3"), [{"bcdDevice", "0100"}])

      write_attrs(Path.join(u, "1-1.3:1.0"), [
        {"bInterfaceNumber", "00"},
        {"bInterfaceClass", "02"},
        {"interface", "ZBT-2 Zigbee"}
      ])

      [port] = list(t, u, %{"ttyACM0" => @zbt2_enum})

      assert port.kind == :zigbee

      assert port.usb_descriptor == %{
               bcd_device: 0x0100,
               interface_number: 0,
               interface_class: 0x02,
               interface_description: "ZBT-2 Zigbee"
             }
    end

    test "hex attributes parse as hex and a missing interface file is nil",
         %{tty_dir: t, usb_dir: u} do
      link_tty(t, "ttyACM0", "1-1.2:1.2")
      write_attrs(Path.join(u, "1-1.2"), [{"bcdDevice", "021a"}])

      write_attrs(Path.join(u, "1-1.2:1.2"), [
        {"bInterfaceNumber", "02"},
        {"bInterfaceClass", "0a"}
      ])

      [port] = list(t, u, %{"ttyACM0" => @zbt2_enum})

      assert port.usb_descriptor == %{
               bcd_device: 0x021A,
               interface_number: 2,
               interface_class: 0x0A,
               interface_description: nil
             }
    end

    test "absent sysfs files yield nil fields rather than failing", %{tty_dir: t, usb_dir: u} do
      link_tty(t, "ttyACM0", "1-1.3:1.0")

      [port] = list(t, u, %{"ttyACM0" => @zbt2_enum})

      assert port.usb_descriptor == %{
               bcd_device: nil,
               interface_number: nil,
               interface_class: nil,
               interface_description: nil
             }
    end

    test "is nil when the tty has no sysfs symlink", %{tty_dir: t, usb_dir: u} do
      [port] = list(t, u, %{"ttyACM0" => @zbt2_enum})

      assert port.kind == :zigbee
      assert port.usb_descriptor == nil
    end

    test "non-Zigbee ports never read descriptors", %{tty_dir: t, usb_dir: u} do
      link_tty(t, "ttyACM0", "1-1.3:1.0")
      write_attrs(Path.join(u, "1-1.3"), [{"bcdDevice", "0100"}])

      [port] =
        list(t, u, %{
          "ttyACM0" => %{
            vendor_id: 0x303A,
            product_id: 0x4001,
            description: "Home Assistant Connect ZWA-2",
            serial_number: "S2"
          }
        })

      assert port.kind == :zwave
      assert port.usb_descriptor == nil
    end
  end

  describe "list_ports/1 sysfs walk" do
    # Builds a fake /sys/class/tty/ tree with matching symlinks so the
    # parse_bus_path/1 logic gets exercised end-to-end.
    test "extracts bus paths from /sys/class/tty symlinks" do
      dir = Path.join(System.tmp_dir!(), "uph-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      # Match the real Pi3 layout from the dev device.
      File.ln_s!(
        "../../devices/platform/soc/3f980000.usb/usb1/1-1/1-1.3/1-1.3:1.0/ttyUSB0/tty/ttyUSB0",
        Path.join(dir, "ttyUSB0")
      )

      File.ln_s!(
        "../../devices/platform/soc/3f980000.usb/usb1/1-1/1-1.1/1-1.1.2/1-1.1.2:1.0/ttyUSB1/tty/ttyUSB1",
        Path.join(dir, "ttyUSB1")
      )

      File.ln_s!(
        "../../devices/platform/soc/3f980000.usb/usb1/1-1/1-1.2/1-1.2:1.0/tty/ttyACM0",
        Path.join(dir, "ttyACM0")
      )

      # Built-in UART that should be ignored by usb_serial?/1
      File.ln_s!("../../foo/ttyAMA0", Path.join(dir, "ttyAMA0"))

      ports =
        Hardware.list_ports(
          slots: nil,
          enumerated: %{
            "ttyACM0" => %{vendor_id: 0x04D8, product_id: 0xF58B, serial_number: "352"},
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "BG018NOP"},
            "ttyUSB1" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "FTEM3U93"}
          },
          tty_class_dir: dir,
          saved_configs: %{},
          line_settings: %{},
          in_use_ports: MapSet.new()
        )

      assert Enum.map(ports, & &1.slot_sub) == ["1-1.1.2", "1-1.2", "1-1.3"]
    end
  end

  describe "port_ids_by_serial/1" do
    test "maps serial_number to port_id for every connected adapter with both" do
      result =
        Hardware.port_ids_by_serial(
          enumerated: %{
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "BG018NOP"},
            "ttyACM0" => %{vendor_id: 0x303A, product_id: 0x4001, serial_number: "DH001K8R"}
          },
          bus_paths: %{"ttyUSB0" => "1-1.3", "ttyACM0" => "1-1.1"}
        )

      assert result == %{"BG018NOP" => "p_1_1_3", "DH001K8R" => "p_1_1_1"}
    end

    test "omits adapters without a serial number" do
      result =
        Hardware.port_ids_by_serial(
          enumerated: %{
            "ttyUSB0" => %{vendor_id: 0x1A86, product_id: 0x7523, serial_number: nil}
          },
          bus_paths: %{"ttyUSB0" => "1-1.4"}
        )

      assert result == %{}
    end

    test "omits a tty with no matching bus path" do
      result =
        Hardware.port_ids_by_serial(
          enumerated: %{
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "BG018NOP"}
          },
          bus_paths: %{}
        )

      assert result == %{}
    end

    test "skips built-in SoC UARTs (ttyAMA, ttyS)" do
      result =
        Hardware.port_ids_by_serial(
          enumerated: %{
            "ttyAMA0" => %{serial_number: "should-not-appear"},
            "ttyUSB0" => %{vendor_id: 0x0403, product_id: 0x6001, serial_number: "BG018NOP"}
          },
          bus_paths: %{"ttyUSB0" => "1-1.3"}
        )

      assert result == %{"BG018NOP" => "p_1_1_3"}
    end
  end

  describe "usb_hubs/1" do
    # Build a fake /sys/bus/usb/devices tree with a hub, a non-hub device,
    # and a root hub, then assert only the real hub is detected.
    test "detects hub-class devices and parses their descriptors" do
      dir = Path.join(System.tmp_dir!(), "uhub-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)

      # The FMA120's internal hub at the USB 2 receptacle.
      hub = Path.join(dir, "1-1.1.3")
      File.mkdir_p!(hub)
      File.write!(Path.join(hub, "bDeviceClass"), "09\n")
      File.write!(Path.join(hub, "idVendor"), "0a12\n")
      File.write!(Path.join(hub, "idProduct"), "4010\n")
      # (no product/manufacturer file — many hubs report none)

      # The FMA120 functions one level below the hub — NOT a hub.
      dev = Path.join(dir, "1-1.1.3.1")
      File.mkdir_p!(dev)
      File.write!(Path.join(dev, "bDeviceClass"), "ef\n")
      File.write!(Path.join(dev, "idVendor"), "0a12\n")
      File.write!(Path.join(dev, "idProduct"), "4007\n")
      File.write!(Path.join(dev, "product"), "FlooGoo FMA120\n")

      # A root hub, which must be skipped (name doesn't match a bus path).
      root = Path.join(dir, "usb1")
      File.mkdir_p!(root)
      File.write!(Path.join(root, "bDeviceClass"), "09\n")

      hubs = Hardware.usb_hubs(usb_devices_dir: dir)

      assert Map.keys(hubs) == ["1-1.1.3"]

      assert hubs["1-1.1.3"] == %{
               vendor_id: 0x0A12,
               product_id: 0x4010,
               name: "USB hub",
               speed: nil
             }
    end

    test "parses the sysfs link speed, nil when missing or unparseable" do
      dir = Path.join(System.tmp_dir!(), "uhub-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)

      for {name, speed} <- [
            {"1-1.1", "480\n"},
            {"2-1", "5000\n"},
            {"2-2", "bogus\n"},
            {"2-3", nil}
          ] do
        hub = Path.join(dir, name)
        File.mkdir_p!(hub)
        File.write!(Path.join(hub, "bDeviceClass"), "09\n")
        if speed, do: File.write!(Path.join(hub, "speed"), speed)
      end

      hubs = Hardware.usb_hubs(usb_devices_dir: dir)

      assert hubs["1-1.1"].speed == 480
      assert hubs["2-1"].speed == 5000
      assert hubs["2-2"].speed == nil
      assert hubs["2-3"].speed == nil
    end

    test "returns an empty map when the sysfs root is absent" do
      assert Hardware.usb_hubs(usb_devices_dir: "/nonexistent-#{System.unique_integer()}") == %{}
    end
  end
end
