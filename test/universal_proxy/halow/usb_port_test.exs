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
      sys = Path.join(tmp_dir, "sys")
      File.mkdir_p!(sys)
      {:ok, sys: sys, marker: Path.join(tmp_dir, "run/usb_port_reset")}
    end

    defp touch(sys, rel, content \\ "0") do
      path = Path.join(sys, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      path
    end

    # The hub port, through UsbPort's sleeps: off ("1") the device node
    # goes; on ("0") it comes back, `ignore` switch-ons first.
    defp port(sys, slot, disable, ignore \\ 0) do
      test = self()
      node = Path.join([sys, "bus/usb/devices", slot])
      ignored = :counters.new(1, [])

      fn ms ->
        send(test, {:slept, ms, File.read!(disable)})

        case File.read!(disable) do
          "1" ->
            File.rm_rf!(node)

          "0" ->
            if :counters.get(ignored, 1) < ignore do
              :counters.add(ignored, 1, 1)
              File.write!(disable, "ignored")
            else
              File.mkdir_p!(node)
            end

          _ ->
            :ok
        end
      end
    end

    defp opts(ctx, sleep),
      do: [
        sys_root: ctx.sys,
        sleep_fun: sleep,
        marker: ctx.marker,
        poll_ms: 100,
        reappear_ms: 300,
        retry_ms: 300
      ]

    test "port power: marker, off, wait, on, device back, marker gone", ctx do
      disable = touch(ctx.sys, "bus/usb/devices/1-1.1:1.0/1-1.1-port3/disable")
      File.mkdir_p!(Path.join(ctx.sys, "bus/usb/devices/1-1.1.3"))
      test = self()
      base = port(ctx.sys, "1-1.1.3", disable)

      sleep = fn ms ->
        send(test, {:marker, File.read(ctx.marker)})
        base.(ms)
      end

      assert UsbPort.power_cycle("1-1.1.3", Keyword.put(opts(ctx, sleep), :off_ms, 3000)) ==
               {:ok, :port_power}

      assert_received {:marker, {:ok, "bus/usb/devices/1-1.1:1.0/1-1.1-port3/disable\n0\n"}}
      assert_received {:slept, 3000, "1"}
      assert File.read!(disable) == "0"
      refute File.exists?(ctx.marker)
    end

    test "a switch-on that does not bring the device back is written once more", ctx do
      disable = touch(ctx.sys, "bus/usb/devices/1-1:1.0/1-1-port3/disable")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :port_power} =
                   UsbPort.power_cycle("1-1.3", opts(ctx, port(ctx.sys, "1-1.3", disable, 1)))
        end)

      assert log =~ "switching it on again"
      assert File.read!(disable) == "0"
      assert File.dir?(Path.join(ctx.sys, "bus/usb/devices/1-1.3"))
    end

    test "a device that never comes back is an error, with the port on", ctx do
      disable = touch(ctx.sys, "bus/usb/devices/1-1:1.0/1-1-port3/disable")

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :not_back} =
                 UsbPort.power_cycle("1-1.3", opts(ctx, fn _ms -> :ok end))
      end)

      assert File.read!(disable) == "0"
      refute File.exists?(ctx.marker)
    end

    test "an exception while off still switches the port on, and keeps nothing off", ctx do
      disable = touch(ctx.sys, "bus/usb/devices/1-1:1.0/1-1-port3/disable")

      assert_raise RuntimeError, fn ->
        UsbPort.power_cycle("1-1.3", opts(ctx, fn _ -> raise "boom" end))
      end

      assert File.read!(disable) == "0"
      # The marker stays: whoever sweeps it finds the port already on.
      assert {:ok, _} = UsbPort.restore(ctx.marker, sys_root: ctx.sys)
      assert File.read!(disable) == "0"
    end

    test "root-hub device", ctx do
      disable = touch(ctx.sys, "bus/usb/devices/1-0:1.0/usb1-port1/disable")
      File.mkdir_p!(Path.join(ctx.sys, "bus/usb/devices/1-1"))

      assert {:ok, :port_power} =
               UsbPort.power_cycle("1-1", opts(ctx, port(ctx.sys, "1-1", disable)))

      assert File.read!(disable) == "0"
    end

    test "no disable attribute: the authorized fallback", ctx do
      authorized = touch(ctx.sys, "bus/usb/devices/1-1.1.3/authorized", "1")
      test = self()
      sleep = fn ms -> send(test, {:slept, ms, File.read!(authorized)}) end

      assert UsbPort.power_cycle("1-1.1.3", Keyword.put(opts(ctx, sleep), :deauth_ms, 500)) ==
               {:ok, :authorized}

      assert_received {:slept, 500, "0"}
      assert File.read!(authorized) == "1"
      refute File.exists?(ctx.marker)
    end

    test "neither: nothing to reset with", ctx do
      assert UsbPort.power_cycle("1-1.1.3", opts(ctx, fn _ -> flunk("slept") end)) ==
               {:error, :no_reset_control}

      refute File.exists?(ctx.marker)
    end

    test "an invalid slot touches nothing", ctx do
      assert UsbPort.power_cycle("../../etc", opts(ctx, fn _ -> flunk("slept") end)) ==
               {:error, :invalid_slot}
    end

    test "a switch-off that fails leaves no marker", ctx do
      # A directory where the attribute should be: File.write/2 fails.
      File.mkdir_p!(Path.join(ctx.sys, "bus/usb/devices/1-1:1.0/1-1-port3/disable"))

      assert {:error, {:write, path, :eisdir}} =
               UsbPort.power_cycle("1-1.3", opts(ctx, fn _ -> flunk("slept") end))

      assert path =~ "1-1-port3/disable"
      refute File.exists?(ctx.marker)
    end
  end

  describe "restore/2" do
    setup %{tmp_dir: tmp_dir} do
      sys = Path.join(tmp_dir, "sys")
      {:ok, sys: sys, marker: Path.join(tmp_dir, "usb_port_reset")}
    end

    test "switches a marked port back on and drops the marker", ctx do
      rel = "bus/usb/devices/1-1:1.0/1-1-port3/disable"
      File.mkdir_p!(Path.dirname(Path.join(ctx.sys, rel)))
      File.write!(Path.join(ctx.sys, rel), "1")
      File.write!(ctx.marker, rel <> "\n0\n")

      assert UsbPort.restore(ctx.marker, sys_root: ctx.sys) == {:ok, rel}
      assert File.read!(Path.join(ctx.sys, rel)) == "0"
      refute File.exists?(ctx.marker)
      assert UsbPort.restore(ctx.marker, sys_root: ctx.sys) == :none
    end

    test "re-authorizes a marked device", ctx do
      rel = "bus/usb/devices/1-1.3/authorized"
      File.mkdir_p!(Path.dirname(Path.join(ctx.sys, rel)))
      File.write!(Path.join(ctx.sys, rel), "0")
      File.write!(ctx.marker, rel <> "\n1\n")

      assert UsbPort.restore(ctx.marker, sys_root: ctx.sys) == {:ok, rel}
      assert File.read!(Path.join(ctx.sys, rel)) == "1"
    end

    test "a failed switch-on keeps the marker; a vanished attribute drops it", ctx do
      rel = "bus/usb/devices/1-1:1.0/1-1-port3/disable"
      # A directory in its place: the write fails with :eisdir.
      File.mkdir_p!(Path.join(ctx.sys, rel))
      File.write!(ctx.marker, rel <> "\n0\n")

      assert {:error, {:write, _, :eisdir}} = UsbPort.restore(ctx.marker, sys_root: ctx.sys)
      assert File.exists?(ctx.marker)

      File.rm_rf!(Path.join(ctx.sys, "bus"))
      assert {:error, {:write, _, :enoent}} = UsbPort.restore(ctx.marker, sys_root: ctx.sys)
      refute File.exists?(ctx.marker)
    end

    test "a marker naming anything else is dropped unused", ctx do
      File.mkdir_p!(ctx.sys)

      for content <- [
            "../../etc/passwd\n0\n",
            "bus/usb/devices/1-1:1.0/1-1-port3/disable\n1\n",
            "bus/usb/devices/1-1.3/authorized\n0\n",
            "bus/usb/devices/1-1:1.0/1-1-port3/../../../x/disable\n0\n",
            "garbage"
          ] do
        File.write!(ctx.marker, content)

        assert UsbPort.restore(ctx.marker, sys_root: ctx.sys) == {:error, :invalid_marker},
               content

        refute File.exists?(ctx.marker)
      end
    end
  end
end
