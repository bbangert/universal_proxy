defmodule UniversalProxy.HaLow.UsbPort do
  @moduledoc """
  Resets a USB device from sysfs by power-cycling the hub port it sits
  on — the one reset that brings a wedged MM8108 back (reloading the
  `morse` module does not: the probe then fails with `-110`).

  The port's `disable` attribute is
  `/sys/bus/usb/devices/<hub>:1.0/<hub>-port<N>/disable`: device
  `1-1.1.3` is port 3 of hub `1-1.1`; a device on a root hub (`1-1`) is
  port 1 of `usb1`, whose interface is `1-0:1.0`. Writing `1` powers the
  port off, `0` back on; the device re-enumerates a few seconds later and
  the kernel's hotplug events announce it.

  Not every hub or kernel has `disable`. Without it the weaker fallback
  is the device's own `authorized` attribute (`0` then `1`): the driver
  is unbound and re-probed, but the chip is not power-cycled.

  Files are written with `File.write/2` (no shell). Options: `:sys_root`
  (default `"/sys"`), `:sleep_fun` (arity 1, default `Process.sleep/1`),
  `:off_ms` (port power-off time, default #{3_000}), `:deauth_ms` (default
  #{1_000}).
  """

  @slot_re ~r/\A(\d{1,3})-(\d{1,3}(?:\.\d{1,3}){0,6})\z/
  @off_ms 3_000
  @deauth_ms 1_000

  @typedoc "How the device was reset."
  @type method :: :port_power | :authorized

  @doc """
  The `disable` attribute for the hub port of the device at USB path
  `slot`, relative to the sysfs root (`"bus/usb/devices/..."`), or
  `:error` for something that is not a USB device path.
  """
  @spec port_disable_path(String.t()) :: {:ok, String.t()} | :error
  def port_disable_path(slot) when is_binary(slot) do
    case Regex.run(@slot_re, slot) do
      [_, bus, ports] ->
        {:ok, Path.join(["bus/usb/devices", port_dir(bus, String.split(ports, ".")), "disable"])}

      nil ->
        :error
    end
  end

  def port_disable_path(_slot), do: :error

  # A root-hub port (`1-1`) or a port of hub `<bus>-<parent ports>`.
  defp port_dir(bus, [port]), do: "#{bus}-0:1.0/usb#{bus}-port#{port}"

  defp port_dir(bus, ports) do
    {parent, [port]} = Enum.split(ports, -1)
    hub = "#{bus}-#{Enum.join(parent, ".")}"
    "#{hub}:1.0/#{hub}-port#{port}"
  end

  @doc """
  Power-cycle the port of the device at `slot` (see the moduledoc);
  without a `disable` attribute, re-authorize the device instead.
  `{:ok, method}`, or `{:error, reason}` (`:invalid_slot`,
  `:no_reset_control`, `{:write, path, posix}`).

  A port that powered off but would not power back on is reported as an
  error after one retry: the device then needs a physical replug.
  """
  @spec power_cycle(String.t(), keyword()) :: {:ok, method()} | {:error, term()}
  def power_cycle(slot, opts \\ []) do
    root = Keyword.get(opts, :sys_root, "/sys")
    sleep = Keyword.get(opts, :sleep_fun, &Process.sleep/1)

    with {:ok, rel} <- disable_path(slot) do
      disable = Path.join(root, rel)
      authorized = Path.join([root, "bus/usb/devices", slot, "authorized"])

      cond do
        File.exists?(disable) ->
          toggle(disable, sleep, Keyword.get(opts, :off_ms, @off_ms), :port_power)

        File.exists?(authorized) ->
          toggle_authorized(authorized, sleep, Keyword.get(opts, :deauth_ms, @deauth_ms))

        true ->
          {:error, :no_reset_control}
      end
    end
  end

  defp disable_path(slot) do
    case port_disable_path(slot) do
      {:ok, rel} -> {:ok, rel}
      :error -> {:error, :invalid_slot}
    end
  end

  defp toggle(disable, sleep, off_ms, method) do
    with :ok <- write(disable, "1") do
      sleep.(off_ms)

      case write(disable, "0") do
        :ok -> {:ok, method}
        {:error, _} -> with(:ok <- write(disable, "0"), do: {:ok, method})
      end
    end
  end

  defp toggle_authorized(authorized, sleep, ms) do
    with :ok <- write(authorized, "0") do
      sleep.(ms)

      case write(authorized, "1") do
        :ok -> {:ok, :authorized}
        {:error, _} -> with(:ok <- write(authorized, "1"), do: {:ok, :authorized})
      end
    end
  end

  defp write(path, value) do
    case File.write(path, value) do
      :ok -> :ok
      {:error, posix} -> {:error, {:write, path, posix}}
    end
  end
end
