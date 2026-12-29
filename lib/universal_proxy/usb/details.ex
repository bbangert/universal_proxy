defmodule UniversalProxy.USB.Details do
  @moduledoc "USB descriptors shared by audio and storage children."
  import UniversalProxy.USB.Entities, only: [field: 5]

  def fields(%{model: {vendor, product}} = row) do
    [
      field(:usb, :manufacturer, "USB Manufacturer", :text_sensor, row.manufacturer),
      field(:usb, :product, "USB Product", :text_sensor, row.name),
      field(:usb, :id, "USB ID", :text_sensor, hex(vendor) <> ":" <> hex(product)),
      field(:usb, :port, "USB Port", :text_sensor, row.path),
      field(:usb, :speed, "USB Speed", :sensor, row.speed)
    ]
  end

  defp hex(n), do: n |> Integer.to_string(16) |> String.pad_leading(4, "0")

  def label(row, output) do
    if output && output.friendly_name != "#{output.card_name} (#{row.path})" do
      output.friendly_name
    else
      suffix = " (#{row.path})"
      name = product(row)
      String.byte_slice(name, 0, 120 - byte_size(suffix)) <> suffix
    end
  end

  defp product(row) do
    maker = row.manufacturer
    name = row.name || "USB Device"

    cond do
      is_nil(maker) -> name
      String.starts_with?(String.downcase(name), String.downcase(maker)) -> name
      name == "USB Audio Adapter" and String.contains?(String.downcase(maker), "audio") -> maker
      true -> maker <> " " <> name
    end
  end
end
