defmodule UniversalProxy.Hardware.USB do
  @moduledoc """
  Physical USB observations, independent of driver readiness. Keep the raw
  devices for absence checks even when no function is ready to advertise.
  Bindings are indexed by the existing {bus path, vendor, product} keys.
  """
  alias UniversalProxy.Hardware

  @device ~r/^\d+-\d+(?:\.\d+)*$/
  @audio [{0x0A12, 0x4007}, {0x3542, 0x3001}]

  def scan(dir \\ "/sys/bus/usb/devices") do
    with {:ok, names} <- File.ls(dir) do
      names
      |> Enum.filter(&Regex.match?(@device, &1))
      |> Enum.reduce({:complete, %{}}, fn path, {status, devices} ->
        base = Path.join(dir, path)

        with {:ok, v} <- hex(base, "idVendor"),
             {:ok, p} <- hex(base, "idProduct"),
             {:ok, c} <- hex(base, "bDeviceClass") do
          row = %{
            model: {v, p},
            hub: c == 9,
            speed: speed(base),
            name: descriptor(base, "product"),
            manufacturer: descriptor(base, "manufacturer")
          }

          {status, Map.put(devices, path, row)}
        else
          _ -> {:partial, devices}
        end
      end)
    end
  end

  defp attr(base, key) do
    case File.read(Path.join(base, key)) do
      {:ok, value} -> String.trim(value)
      _ -> nil
    end
  end

  defp descriptor(base, key) do
    case attr(base, key) do
      value when is_binary(value) and value != "" ->
        if String.valid?(value),
          do: value |> String.replace(~r/[[:cntrl:]]/u, " ") |> String.byte_slice(0, 255)

      _ ->
        nil
    end
  end

  defp hex(base, key) do
    case Integer.parse(attr(base, key) || "", 16) do
      {value, ""} when value in 0..65_535 -> {:ok, value}
      _ -> :error
    end
  end

  defp speed(base) do
    case Float.parse(attr(base, "speed") || "") do
      {value, ""} -> value
      _ -> nil
    end
  end

  @doc "Nearest physical USB ancestor of a resolved sysfs interface or partition."
  def parent(path),
    do: path |> Path.split() |> Enum.reverse() |> Enum.find(&Regex.match?(@device, &1))

  def join(devices, bindings, slots \\ Hardware.physical_slots()) do
    devices
    |> Enum.reject(fn {_, row} -> row.hub and row.model == {0x0A12, 0x4010} end)
    |> Enum.group_by(fn {path, _} -> canonical(path, slots) end)
    |> Map.delete(nil)
    |> Enum.flat_map(fn {slot, rows} ->
      rows = Enum.sort_by(rows, &elem(&1, 0))
      {path, row} = Enum.max_by(rows, fn {_, r} -> r.speed || -1 end)
      {v, p} = row.model
      functions = functions(row, Map.get(bindings, {path, v, p}, []))

      if functions == [] do
        []
      else
        [
          {slot,
           Map.merge(row, %{
             path: path,
             paths: Enum.map(rows, &elem(&1, 0)),
             models: Map.new(rows, fn {k, v} -> {k, v.model} end),
             functions: functions
           })}
        ]
      end
    end)
    |> Map.new()
  end

  defp functions(%{hub: true}, _), do: [:hub]

  defp functions(%{model: model}, list) when model in @audio,
    do: Enum.filter(list, &(&1 in [:output, :input]))

  defp functions(_, list),
    do:
      Enum.filter(list, fn
        {:uart, index} when is_integer(index) and index >= 0 -> true
        kind -> kind in [:input, :output, :uart, :drive, :zigbee, :zwave, :bluetooth]
      end)

  def canonical(path, nil), do: path

  def canonical(path, slots) do
    Enum.find_value(slots, fn slot ->
      [first | _] = aliases = Hardware.slot_paths(slot)

      Enum.find_value(aliases, fn prefix ->
        if path == prefix or Hardware.downstream_of?(path, prefix),
          do: String.replace_prefix(path, prefix, first)
      end)
    end)
  end
end
