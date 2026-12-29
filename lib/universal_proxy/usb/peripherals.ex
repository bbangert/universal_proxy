defmodule UniversalProxy.USB.Peripherals do
  @moduledoc "Per-device diagnostics from storage, Bluetooth and USB snapshots."
  import UniversalProxy.USB.Entities, only: [field: 5]

  def drive(nil, _), do: []

  def drive(row, state) do
    mount = state.mount

    mounted =
      mount != nil and mount[:stale?] != true and
        Enum.any?([row | row.partitions], &(&1.dev_path == mount.device))

    capacity = if mounted, do: state.capacity

    [
      field(:drive, :size, "Drive Size", :sensor, gb(row.size_bytes)),
      field(:drive, :mounted, "Mounted", :binary_sensor, mounted),
      field(:drive, :free, "Free Space", :sensor, gb(capacity[:free_bytes])),
      field(:drive, :used, "Used %", :sensor, capacity[:used_pct]),
      field(:drive, :share, "Share Active", :binary_sensor, mounted and state.share == :running),
      field(:drive, :filesystem, "Filesystem", :text_sensor, filesystem(row))
    ]
  end

  defp filesystem(row) do
    formats = %{vfat: "VFAT", exfat: "exFAT", ext4: "ext4", ntfs3: "NTFS"}

    case for(d <- [row | row.partitions], name = formats[d[:fs_type]], uniq: true, do: name) do
      [] -> nil
      names -> Enum.join(names, ", ")
    end
  end

  defp gb(nil), do: nil
  defp gb(bytes), do: bytes / 1_000_000_000

  def bluetooth(nil), do: []

  def bluetooth(row) do
    role =
      cond do
        row[:held] == :tuya_mesh -> "Tuya Mesh"
        row[:role] == :tuya_mesh -> "Tuya Mesh"
        row[:role] == :audio -> "Audio"
        row[:role] == :proxy or row[:in_use?] == true -> "Proxy"
        row[:role] == :off or is_binary(row[:address]) -> "Off"
        true -> nil
      end

    [field(:bluetooth, :role, "Assigned Role", :text_sensor, role)]
  end

  def hub(%{hub: true, speed: speed}, slot),
    do: [
      field(:hub, :port, "USB Port", :text_sensor, slot),
      field(:hub, :speed, "Link Speed", :sensor, speed)
    ]

  def hub(_, _), do: []
end
