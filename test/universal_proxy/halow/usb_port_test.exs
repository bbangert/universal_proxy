defmodule UniversalProxy.HaLow.UsbPortTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.UsbPort

  @moduletag :tmp_dir

  describe "port_disable_path/1" do
    test "a device behind a hub is a port of that hub" do
      assert UsbPort.port_disable_path("1-1.1.3") ==
               {:ok, "bus/usb/devices/1-1.1:1.0/1-1.1-port3/disable"}

      assert UsbPort.port_disable_path("1-1.3") ==
               {:ok, "bus/usb/devices/1-1:1.0/1-1-port3/disable"}

      assert UsbPort.port_disable_path("2-1.4.2.1") ==
               {:ok, "bus/usb/devices/2-1.4.2:1.0/2-1.4.2-port1/disable"}
    end

    test "a device on a root hub is a port of usbN" do
      assert UsbPort.port_disable_path("1-1") ==
               {:ok, "bus/usb/devices/1-0:1.0/usb1-port1/disable"}

      assert UsbPort.port_disable_path("3-2") ==
               {:ok, "bus/usb/devices/3-0:1.0/usb3-port2/disable"}
    end

    test "anything else is refused" do
      for bad <- ["", "usb1", "1-1:1.0", "1-1.", "../1-1", "1-1/../../x", "1-a", nil] do
        assert UsbPort.port_disable_path(bad) == :error, inspect(bad)
      end
    end
  end

  describe "power_cycle/2" do
    setup %{tmp_dir: tmp_dir} do
      test = self()
      sleep = fn ms -> send(test, {:slept, ms}) end
      {:ok, sys: tmp_dir, sleep: sleep}
    end

    defp touch(sys, rel, content \\ "0\n") do
      path = Path.join(sys, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      path
    end

    test "port power: off, wait, on", %{sys: sys, sleep: sleep} do
      disable = touch(sys, "bus/usb/devices/1-1.1:1.0/1-1.1-port3/disable")
      test = self()

      # Observe the value while "asleep" (the port is off then).
      sleep = fn ms ->
        send(test, {:during, File.read!(disable)})
        sleep.(ms)
      end

      assert UsbPort.power_cycle("1-1.1.3", sys_root: sys, sleep_fun: sleep, off_ms: 3000) ==
               {:ok, :port_power}

      assert_received {:during, "1"}
      assert_received {:slept, 3000}
      assert File.read!(disable) == "0"
    end

    test "root-hub device", %{sys: sys, sleep: sleep} do
      disable = touch(sys, "bus/usb/devices/1-0:1.0/usb1-port1/disable")
      assert {:ok, :port_power} = UsbPort.power_cycle("1-1", sys_root: sys, sleep_fun: sleep)
      assert File.read!(disable) == "0"
    end

    test "no disable attribute: the authorized fallback", %{sys: sys, sleep: sleep} do
      authorized = touch(sys, "bus/usb/devices/1-1.1.3/authorized", "1\n")

      assert UsbPort.power_cycle("1-1.1.3", sys_root: sys, sleep_fun: sleep, deauth_ms: 500) ==
               {:ok, :authorized}

      assert_received {:slept, 500}
      assert File.read!(authorized) == "1"
    end

    test "neither: nothing to reset with", %{sys: sys, sleep: sleep} do
      assert UsbPort.power_cycle("1-1.1.3", sys_root: sys, sleep_fun: sleep) ==
               {:error, :no_reset_control}

      refute_received {:slept, _}
    end

    test "an invalid slot touches nothing", %{sys: sys, sleep: sleep} do
      assert UsbPort.power_cycle("../../etc", sys_root: sys, sleep_fun: sleep) ==
               {:error, :invalid_slot}
    end

    test "a write that fails is reported", %{sys: sys, sleep: sleep} do
      # A directory where the attribute should be: File.write/2 fails.
      File.mkdir_p!(Path.join(sys, "bus/usb/devices/1-1:1.0/1-1-port3/disable"))

      assert {:error, {:write, path, :eisdir}} =
               UsbPort.power_cycle("1-1.3", sys_root: sys, sleep_fun: sleep)

      assert path =~ "1-1-port3/disable"
      refute_received {:slept, _}
    end
  end
end
