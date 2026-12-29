defmodule UniversalProxy.HaLow.UsbPort do
  @moduledoc """
  Resets a USB device from sysfs by power-cycling the hub port it sits
  on — the one reset that brings a wedged MM8108 back (reloading the
  `morse` module does not: the probe then fails with `-110`).

  The port's `disable` attribute is
  `/sys/bus/usb/devices/<hub>:1.0/<hub>-port<N>/disable`: device
  `1-1.1.3` is port 3 of hub `1-1.1`; a device on a root hub (`1-1`) is
  port 1 of `usb1`, whose interface is `1-0:1.0`. Writing `1` powers the
  port off, `0` back on; the device re-enumerates within a second and the
  kernel's hotplug events announce it.

  Not every hub or kernel has `disable`. Without it the weaker fallback
  is the device's own `authorized` attribute (`0` then `1`): the driver
  is unbound and re-probed, but the chip is not power-cycled.

  ## Never leaving a port off

    * Before anything is switched off, a marker file (`:marker`) records
      the attribute and the value that switches it back on; it is deleted
      once that value has been written. `restore/2` writes it back for a
      marker left behind (the cycle's process killed mid-way) and is safe
      to run at any time. A switch-back that fails keeps the marker.
    * An exception between the two writes still switches the port back
      on before it propagates.
    * A read of `disable` reports the port's power, not whether the hub
      noticed the device again, and an enable write the kernel accepted
      has been seen not to bring the device back while a second one did.
      So after switching on, the device's sysfs node is waited for
      (`:reappear_ms`); still missing, `0` is written once more and waited
      for again (`:retry_ms`). Still missing after that is
      `{:error, :not_back}` — with the port switched on.

  `power_cycle/2` blocks for seconds: run it in a process nobody kills
  (`UniversalProxy.HaLow.Server` uses `UniversalProxy.TaskSupervisor`).

  Files are written with `File.write/2` (no shell). Options: `:sys_root`
  (default `"/sys"`), `:sleep_fun` (arity 1, default `Process.sleep/1`),
  `:marker` (path, default none), `:off_ms` (default #{3_000}),
  `:deauth_ms` (default #{1_000}), `:reappear_ms` (default #{5_000}),
  `:retry_ms` (default #{10_000}), `:poll_ms` (default #{250}).
  """

  require Logger

  alias UniversalProxy.USB.Inventory

  @slot_re ~r/\A(\d{1,3})-(\d{1,3}(?:\.\d{1,3}){0,6})\z/
  @attr_re ~r"\Abus/usb/devices/(?:\d{1,3}-[\d.]{1,27}:1\.0/(?:usb\d{1,3}|\d{1,3}-[\d.]{1,27})-port\d{1,3}/disable|\d{1,3}-[\d.]{1,27}/authorized)\z"
  @off_ms 3_000
  @deauth_ms 1_000
  @reappear_ms 5_000
  @retry_ms 10_000
  @poll_ms 250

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
  `:no_reset_control`, `:not_back`, `{:write, path, posix}`,
  `{:marker, posix}`). Once the switch-off was written, every return
  (and every raise) comes after the switch-back write.
  """
  @spec power_cycle(String.t(), keyword()) :: {:ok, method()} | {:error, term()}
  def power_cycle(slot, opts \\ []) do
    budget =
      Keyword.get(opts, :off_ms, @off_ms) + Keyword.get(opts, :reappear_ms, @reappear_ms) +
        Keyword.get(opts, :retry_ms, @retry_ms) + 2 * Keyword.get(opts, :poll_ms, @poll_ms)

    Inventory.during_reset(slot, Keyword.get(opts, :reset_ms, budget), fn ->
      do_power_cycle(slot, opts)
    end)
  end

  defp do_power_cycle(slot, opts) do
    root = Keyword.get(opts, :sys_root, "/sys")

    with {:ok, rel} <- disable_path(slot) do
      authorized = Path.join(["bus/usb/devices", slot, "authorized"])

      cond do
        File.exists?(Path.join(root, rel)) ->
          cycle(slot, rel, {"1", "0"}, :port_power, opts)

        File.exists?(Path.join(root, authorized)) ->
          cycle(slot, authorized, {"0", "1"}, :authorized, opts)

        true ->
          {:error, :no_reset_control}
      end
    end
  end

  @doc """
  Switch back on whatever a marker left by an interrupted `power_cycle/2`
  says, then delete the marker. `:none` without a marker; a marker that
  names anything but a USB `disable`/`authorized` attribute is deleted
  unused (`{:error, :invalid_marker}`). A write that fails keeps the
  marker for the next call, unless the attribute is gone (`:enoent`: the
  hub or device left, so there is nothing left to switch on).
  """
  @spec restore(String.t(), keyword()) :: {:ok, String.t()} | :none | {:error, term()}
  def restore(marker, opts \\ []) do
    root = Keyword.get(opts, :sys_root, "/sys")

    case File.read(marker) do
      {:ok, content} ->
        result =
          with [rel, on] when on in ["0", "1"] <- String.split(content, "\n", trim: true),
               true <- Regex.match?(@attr_re, rel),
               true <- on == expected_on(rel) do
            with :ok <- write(Path.join(root, rel), on), do: {:ok, rel}
          else
            _ -> {:error, :invalid_marker}
          end

        case result do
          {:error, {:write, _path, posix}} when posix != :enoent -> :ok
          _ -> _ = File.rm(marker)
        end

        result

      {:error, _} ->
        :none
    end
  end

  defp expected_on(rel), do: if(String.ends_with?(rel, "/disable"), do: "0", else: "1")

  defp disable_path(slot) do
    case port_disable_path(slot) do
      {:ok, rel} -> {:ok, rel}
      :error -> {:error, :invalid_slot}
    end
  end

  defp cycle(slot, rel, {off, on}, method, opts) do
    root = Keyword.get(opts, :sys_root, "/sys")
    sleep = Keyword.get(opts, :sleep_fun, &Process.sleep/1)
    attr = Path.join(root, rel)
    marker = Keyword.get(opts, :marker)

    with :ok <- put_marker(marker, rel, on),
         :ok <- write_or_unmark(attr, off, marker) do
      try do
        sleep.(off_ms(method, opts))
      catch
        kind, reason ->
          _ = switch_on(attr, on)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

      with :ok <- switch_on(attr, on),
           :ok <- drop_marker(marker),
           :ok <- if(method == :port_power, do: await_device(slot, attr, opts), else: :ok) do
        {:ok, method}
      end
    end
  end

  defp off_ms(:port_power, opts), do: Keyword.get(opts, :off_ms, @off_ms)
  defp off_ms(:authorized, opts), do: Keyword.get(opts, :deauth_ms, @deauth_ms)

  # One retry: a failed write is not left at that.
  defp switch_on(attr, on) do
    with {:error, _} <- write(attr, on), do: write(attr, on)
  end

  defp await_device(slot, attr, opts) do
    if device_back?(slot, Keyword.get(opts, :reappear_ms, @reappear_ms), opts) do
      :ok
    else
      Logger.warning("HaLow: USB #{slot} not back after the port came on; switching it on again")
      _ = switch_on(attr, "0")

      if device_back?(slot, Keyword.get(opts, :retry_ms, @retry_ms), opts),
        do: :ok,
        else: {:error, :not_back}
    end
  end

  defp device_back?(slot, ms, opts) do
    node = Path.join([Keyword.get(opts, :sys_root, "/sys"), "bus/usb/devices", slot])
    sleep = Keyword.get(opts, :sleep_fun, &Process.sleep/1)
    poll = Keyword.get(opts, :poll_ms, @poll_ms)

    Enum.reduce_while(0..max(div(ms, poll), 0), false, fn _, _ ->
      if File.dir?(node) do
        {:halt, true}
      else
        sleep.(poll)
        {:cont, false}
      end
    end) or File.dir?(node)
  end

  defp put_marker(nil, _rel, _on), do: :ok

  defp put_marker(marker, rel, on) do
    with :ok <- File.mkdir_p(Path.dirname(marker)),
         :ok <- File.write(marker, [rel, "\n", on, "\n"]) do
      :ok
    else
      {:error, posix} -> {:error, {:marker, posix}}
    end
  end

  defp drop_marker(nil), do: :ok

  defp drop_marker(marker) do
    _ = File.rm(marker)
    :ok
  end

  defp write_or_unmark(attr, value, marker) do
    with {:error, _} = error <- write(attr, value) do
      drop_marker(marker)
      error
    end
  end

  defp write(path, value) do
    case File.write(path, value) do
      :ok -> :ok
      {:error, posix} -> {:error, {:write, path, posix}}
    end
  end
end
