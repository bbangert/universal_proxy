defmodule UniversalProxy.USB.Command do
  @moduledoc "Validate USB writes at dispatch and again in the owning audio server."
  alias Espex.Proto
  alias UniversalProxy.Audio
  alias UniversalProxy.USB.{Entities, Inventory}

  def authorize(%{device_id: id, key: key} = request, true, controls)
      when id in 0x80000000..0xFFFFFFFF do
    with %{id: ^id} = target <- controls[key],
         {:ok, value} <- value(request, target) do
      {:ok, {target, key, value}}
    else
      _ -> :denied
    end
  end

  def authorize(_, _, _), do: :denied

  defp value(%Proto.SwitchCommandRequest{state: v}, %{type: :switch, field: f})
       when is_boolean(v) and f in [:muted, :enabled, :line_sense], do: {:ok, v}

  defp value(%Proto.NumberCommandRequest{state: v}, %{type: :number, field: f})
       when is_number(v) and trunc(v) == v do
    case f do
      :volume when v >= 0 and v <= 100 -> {:ok, trunc(v)}
      :threshold_dbfs when v >= -90 and v <= -20 -> {:ok, trunc(v)}
      _ -> :denied
    end
  end

  defp value(_, _), do: :denied

  def current?(target, key) do
    case Inventory.snapshot() do
      {:ok, state} -> Entities.build(state).controls[key] == target
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  def execute({%{field: field} = target, key, value}) do
    server =
      if field in [:line_sense, :threshold_dbfs], do: Audio.Input.Server, else: Audio.Server

    GenServer.call(server, {:usb_control, target, key, value})
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def audio_key(%{path: path, model: {v, p}}), do: {path, v, p}
end
