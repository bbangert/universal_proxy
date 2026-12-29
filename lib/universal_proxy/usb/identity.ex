defmodule UniversalProxy.USB.Identity do
  @moduledoc "Disjoint ESPHome device IDs and stable per-attachment object IDs."
  alias UniversalProxy.ESPHome.EntityProvider

  @first 0x80000000
  @last 0xFFFFFFFF

  def audit(ids, next) when is_map(ids) and next in 1..@first do
    values = Map.values(ids)

    if Enum.all?(values, &(is_integer(&1) and &1 > 0 and &1 < next)) and
         Enum.uniq(values) == values, do: :ok, else: {:error, :invalid_device_ids}
  end

  def audit(_, _), do: {:error, :invalid_device_ids}

  def allocate_mesh(ids, next, keys) do
    with :ok <- audit(ids, next) do
      new = Enum.uniq(keys) |> Enum.reject(&Map.has_key?(ids, &1))

      if next + length(new) <= @first do
        {:ok, Map.merge(ids, Map.new(Enum.with_index(new, next))), next + length(new)}
      else
        {:error, :device_ids_exhausted}
      end
    end
  end

  def next_usb(0), do: {:ok, @first}

  def next_usb(high) when high >= @first and high < @last and is_integer(high),
    do: {:ok, high + 1}

  def next_usb(_), do: {:error, :device_ids_exhausted}

  def reserved(active, mesh_keys) do
    root = Enum.map(EntityProvider.specs(), &EntityProvider.key_for(&1.object_id))

    usb =
      for {_, row} <- active, entity <- row.entities, do: EntityProvider.key_for(entity.object_id)

    MapSet.new(root ++ usb ++ mesh_keys)
  end

  def object_id(id, channel, field, reserved) when id in @first..@last do
    unique_name("usb_#{id}_#{channel}_#{field}", reserved)
  end

  def unique_name(base, reserved) do
    Enum.find_value(0..MapSet.size(reserved), fn n ->
      name = if n == 0, do: base, else: "#{base}_#{n}"
      key = EntityProvider.key_for(name)
      unless MapSet.member?(reserved, key), do: {name, MapSet.put(reserved, key)}
    end)
  end
end
