defmodule UniversalProxy.USB.Entities do
  @moduledoc "Stable descriptors and the matching ESPHome listings, states and control targets."
  alias Espex.DeviceConfig.Device
  alias Espex.Proto
  alias UniversalProxy.USB.Identity

  @types %{
    binary_sensor: {Proto.ListEntitiesBinarySensorResponse, Proto.BinarySensorStateResponse},
    text_sensor: {Proto.ListEntitiesTextSensorResponse, Proto.TextSensorStateResponse},
    sensor: {Proto.ListEntitiesSensorResponse, Proto.SensorStateResponse},
    number: {Proto.ListEntitiesNumberResponse, Proto.NumberStateResponse},
    switch: {Proto.ListEntitiesSwitchResponse, Proto.SwitchStateResponse}
  }

  def describe(row, device, active) do
    fields = Map.get(device, :fields, [])
    used = Identity.reserved(active, Map.get(device, :mesh_keys, []))
    known = MapSet.new(row.entities, & &1.name)
    reserved = MapSet.new(Map.get(device, :mesh_keys, []))

    {existing, used} =
      Enum.map_reduce(row.entities, used, fn entity, keys ->
        if MapSet.member?(reserved, :erlang.crc32(entity.object_id)) do
          {name, next} = Identity.unique_name(entity.object_id, keys)
          {%{entity | object_id: name}, next}
        else
          {entity, keys}
        end
      end)

    {extra, _} =
      fields
      |> Enum.uniq_by(& &1.name)
      |> Enum.reject(&MapSet.member?(known, &1.name))
      |> Enum.map_reduce(used, fn field, keys ->
        {name, next} = Identity.object_id(row.id, field.channel, field.field, keys)
        {%{name: field.name, type: field.type, object_id: name}, next}
      end)

    %{row | entities: existing ++ extra}
  end

  def field(channel, field, name, type, value),
    do: %{channel: channel, field: field, name: name, type: type, value: value}

  def build(state) do
    rows = Enum.sort(state.durable.active)
    devices = for {_, row} <- rows, do: %Device{id: row.id, name: row.label, relation: :via}

    entries =
      for {slot, row} <- rows, descriptor <- row.entities do
        live = state.live[slot]
        field = Enum.find((live && live[:fields]) || [], &(&1.name == descriptor.name))
        entry(row, descriptor, field, live)
      end

    controls = for {ad, _, control} <- entries, control != nil, into: %{}, do: {ad.key, control}

    %{
      devices: devices,
      ads: Enum.map(entries, &elem(&1, 0)),
      states: Enum.map(entries, &elem(&1, 1)),
      controls: controls
    }
  end

  defp entry(row, d, field, live) do
    {ad, response} = Map.fetch!(@types, d.type)
    key = :erlang.crc32(d.object_id)
    value = field && field.value
    common = [key: key, device_id: row.id]
    listing = struct!(ad, common ++ [name: d.name, object_id: d.object_id] ++ options(d))
    state = struct!(response, [missing_state: is_nil(value)] ++ common)
    state = if is_nil(value), do: state, else: %{state | state: value}

    control =
      if field && d.type in [:number, :switch] do
        %{
          id: row.id,
          revision: live.revision,
          model: row.model,
          path: live.path,
          field: field.field,
          type: d.type
        }
      end

    {listing, state, control}
  end

  defp options(%{type: :number, name: "Volume"}),
    do: [min_value: 0.0, max_value: 100.0, step: 1.0, unit_of_measurement: "%"]

  defp options(%{type: :number}),
    do: [min_value: -90.0, max_value: -20.0, step: 1.0, unit_of_measurement: "dBFS"]

  defp options(%{type: :switch}), do: []

  defp options(%{type: :sensor, name: name}) do
    units = %{
      "Sample Rate" => "Hz",
      "Maximum Sample Rate" => "Hz",
      "USB Speed" => "Mbit/s",
      "Bit Depth" => "bit",
      "Baud Rate" => "baud",
      "Free Space" => "GB",
      "Drive Size" => "GB",
      "Used %" => "%",
      "Link Speed" => "Mbit/s"
    }

    [entity_category: :ENTITY_CATEGORY_DIAGNOSTIC, unit_of_measurement: Map.get(units, name, "")]
  end

  defp options(_), do: [entity_category: :ENTITY_CATEGORY_DIAGNOSTIC]
end
