defmodule UniversalProxy.USB.Discovery do
  @moduledoc "Collect driver bindings separately from physical presence."
  alias UniversalProxy.{Audio, Bluetooth, Hardware, Storage}
  alias UniversalProxy.Hardware.USB
  alias UniversalProxy.TuyaMesh.Entities
  alias UniversalProxy.USB.Audio, as: AudioFields
  alias UniversalProxy.USB.{Details, Peripherals, Serial}

  def scan do
    slots = Hardware.physical_slots()

    with {status, devices} when status in [:complete, :partial] <- USB.scan() do
      outputs = Map.new(safe(&Audio.list_outputs/0), &{&1.key, &1})

      inputs =
        case Audio.Input.fetch_inputs() do
          {:ok, rows} -> Map.new(rows, &{&1.key, &1})
          :error -> %{}
        end

      serials =
        safe(fn -> Hardware.list_ports(slots: nil) end)
        |> Enum.group_by(&{&1.slot_sub, &1.vendor_id, &1.product_id})

      storage = Storage.state()
      drives = Map.new(storage.drives, &{{&1.slot_sub, &1.vendor_id, &1.product_id}, &1})

      radios =
        for %{bus: :usb, port: path} = radio <- safe(&Bluetooth.list_radios/0),
            %{model: {v, p}} <- [devices[path]],
            into: %{},
            do: {{path, v, p}, radio}

      bindings = bindings(drives, radios, outputs, inputs, serials)

      keys =
        case Entities.read() do
          {:ok, mesh} -> Map.keys(mesh.keys)
          :unknown -> []
        end

      ready =
        Map.new(USB.join(devices, bindings, slots), fn {slot, row} ->
          {v, p} = row.model
          key = {row.path, v, p}
          out = outputs[key]
          input = inputs[key]

          fields =
            if(out, do: AudioFields.output(out), else: []) ++
              if input, do: AudioFields.input(input), else: []

          fields =
            fields ++
              Serial.read(Map.get(serials, key, [])) ++
              Peripherals.drive(drives[key], storage) ++
              Peripherals.bluetooth(radios[key]) ++ Peripherals.hub(row, slot)

          {label, fields} = details(row, fields, out, input, drives[key])
          {slot, Map.merge(row, %{name: label, fields: fields, mesh_keys: keys})}
        end)

      physical = Map.new(devices, fn {path, row} -> {USB.canonical(path, slots), row.model} end)

      {status, Map.merge(physical, Map.new(ready, fn {slot, row} -> {slot, row.model} end)),
       ready}
    end
  end

  defp details(row, fields, nil, nil, nil), do: {row.name, fields}

  defp details(row, fields, out, input, drive) do
    label = if out || drive, do: Details.label(row, out), else: input.friendly_name
    {label, fields ++ Details.fields(row) ++ AudioFields.capabilities(out)}
  end

  defp bindings(disks, bt, outs, ins, serials) do
    outputs = for key <- Map.keys(outs), do: {key, :output}
    inputs = for key <- Map.keys(ins), do: {key, :input}

    drives = for key <- Map.keys(disks), do: {key, :drive}
    radios = for key <- Map.keys(bt), do: {key, :bluetooth}

    ports =
      for {_, rows} <- serials,
          row <- rows,
          do: {{row.slot_sub, row.vendor_id, row.product_id}, serial(row)}

    Enum.group_by(outputs ++ inputs ++ drives ++ radios ++ ports, &elem(&1, 0), &elem(&1, 1))
  end

  defp serial(%{kind: k}) when k in [:zigbee, :zwave], do: k
  defp serial(_), do: :uart

  defp safe(fun) do
    fun.()
  catch
    :exit, _ -> []
  end
end
