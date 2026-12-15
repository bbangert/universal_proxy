defmodule UniversalProxy.HaLow.ProbeTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.Probe

  @moduletag :tmp_dir

  defp usb_dev(sys, name, vid, pid) do
    dir = Path.join([sys, "bus/usb/devices", name])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "idVendor"), vid <> "\n")
    File.write!(Path.join(dir, "idProduct"), pid <> "\n")
  end

  defp netdev(sys, ifname, driver, mac) do
    dir = Path.join([sys, "class/net", ifname])
    drivers = Path.join([sys, "bus/usb/drivers", driver])
    File.mkdir_p!(Path.join(dir, "device"))
    File.mkdir_p!(drivers)
    File.ln_s!(Path.join("../../../../bus/usb/drivers", driver), Path.join(dir, "device/driver"))
    File.write!(Path.join(dir, "address"), mac <> "\n")
  end

  defp module(sys, country) do
    dir = Path.join(sys, "module/morse/parameters")
    File.mkdir_p!(dir)
    if country, do: File.write!(Path.join(dir, "country"), country)
  end

  describe "find_adapter/1" do
    test "returns the bus path of the HaLow adapter", %{tmp_dir: sys} do
      usb_dev(sys, "1-1", "05e3", "0610")
      usb_dev(sys, "1-1.3", "325b", "8100")
      usb_dev(sys, "1-1.4", "325b", "0001")
      File.mkdir_p!(Path.join(sys, "bus/usb/devices/1-1.3:1.0"))
      assert Probe.find_adapter(sys_root: sys) == "1-1.3"
    end

    test "nil when absent or sysfs missing", %{tmp_dir: sys} do
      assert Probe.find_adapter(sys_root: sys) == nil
      usb_dev(sys, "1-1", "05e3", "0610")
      assert Probe.find_adapter(sys_root: sys) == nil
      assert Probe.find_adapter(sys_root: Path.join(sys, "nope")) == nil
    end
  end

  describe "find_netdev/1" do
    test "finds wlan1 by driver", %{tmp_dir: sys} do
      netdev(sys, "wlan0", "brcmfmac", "aa:aa:aa:aa:aa:aa")
      netdev(sys, "wlan1", "morse_usb", "02:11:22:33:44:55")

      assert Probe.find_netdev(sys_root: sys) ==
               %{ifname: "wlan1", mac: "02:11:22:33:44:55", phy: nil}
    end

    test "reports the wiphy name", %{tmp_dir: sys} do
      netdev(sys, "wlan1", "morse_usb", "02:11:22:33:44:55")
      File.mkdir_p!(Path.join(sys, "class/net/wlan1/phy80211"))
      File.write!(Path.join(sys, "class/net/wlan1/phy80211/name"), "phy2\n")
      assert %{phy: "phy2"} = Probe.find_netdev(sys_root: sys)
    end

    test "name is not significant: wlan0 of another driver is ignored", %{tmp_dir: sys} do
      netdev(sys, "wlan0", "brcmfmac", "aa:aa:aa:aa:aa:aa")
      assert Probe.find_netdev(sys_root: sys) == nil

      netdev(sys, "wlan2", "morse_usb", "02:00:00:00:00:01")
      assert %{ifname: "wlan2"} = Probe.find_netdev(sys_root: sys)
    end

    test "interfaces without a device/driver link are skipped", %{tmp_dir: sys} do
      File.mkdir_p!(Path.join(sys, "class/net/lo"))
      assert Probe.find_netdev(sys_root: sys) == nil
    end
  end

  describe "module state" do
    test "unloaded", %{tmp_dir: sys} do
      refute Probe.module_loaded?(sys_root: sys)
      assert Probe.loaded_country(sys_root: sys) == nil
    end

    test "loaded, country with trailing newline", %{tmp_dir: sys} do
      module(sys, "US\n")
      assert Probe.module_loaded?(sys_root: sys)
      assert Probe.loaded_country(sys_root: sys) == "US"
    end

    test "loaded without a readable country", %{tmp_dir: sys} do
      module(sys, nil)
      assert Probe.module_loaded?(sys_root: sys)
      assert Probe.loaded_country(sys_root: sys) == nil
    end
  end

  test "scan/1 summarises everything", %{tmp_dir: sys} do
    assert Probe.scan(sys_root: sys) == %{
             adapter: nil,
             netdev: nil,
             module_loaded?: false,
             country: nil
           }

    usb_dev(sys, "2-1", "325b", "8100")
    netdev(sys, "wlan1", "morse_usb", "02:11:22:33:44:55")
    module(sys, "US\n")

    assert Probe.scan(sys_root: sys) == %{
             adapter: "2-1",
             netdev: %{ifname: "wlan1", mac: "02:11:22:33:44:55", phy: nil},
             module_loaded?: true,
             country: "US"
           }
  end

  describe "parse_failsafe/1" do
    test "clean log" do
      assert Probe.parse_failsafe("") == :ok
      assert Probe.parse_failsafe("[ 1.0] morse_usb 1-1: chip ready\n") == :ok
    end

    test "chip started line only" do
      assert Probe.parse_failsafe("[ 5.1] morse_usb: Chip started in failsafe mode\n") ==
               {:failsafe, nil}
    end

    test "reason line wins and is trimmed" do
      log = """
      [ 5.1] morse_usb: Chip started in failsafe mode
      [ 5.2] morse_usb: firmware is in failsafe mode due to: BCF not found  \r
      [ 5.3] other
      """

      assert Probe.parse_failsafe(log) == {:failsafe, "BCF not found"}
    end

    test "last reason wins; empty reason is nil" do
      log = "firmware is in failsafe mode due to: old\nfirmware is in failsafe mode due to: new\n"
      assert Probe.parse_failsafe(log) == {:failsafe, "new"}
      assert Probe.parse_failsafe("firmware is in failsafe mode due to:\n") == {:failsafe, nil}
    end

    test "only the latest module load counts" do
      old_load =
        "[ 3.4] morse micro driver registration. Version 0-rel\n" <>
          "[ 3.5] morse_usb 1-1.3:1.0: ERROR: MM8108 firmware is in failsafe mode due to: BCF not found\n" <>
          "[ 3.6] morse_usb 1-1.3:1.0: Chip started in failsafe mode\n"

      new_load =
        "[ 9.1] morse micro driver registration. Version 0-rel\n" <>
          "[ 9.2] morse_usb 1-1.3:1.0: Loaded BCF from morse/bcf_boardtype_0a02.bin\n"

      assert Probe.parse_failsafe(old_load) == {:failsafe, "BCF not found"}
      assert Probe.parse_failsafe(old_load <> new_load) == :ok
      assert Probe.parse_failsafe(new_load <> old_load) == {:failsafe, "BCF not found"}
    end
  end
end
