defmodule UniversalProxy.USB.Lifecycle do
  @moduledoc "USB attachment lifetimes. Only metadata in durable crosses a reboot."
  alias UniversalProxy.USB.{Entities, Identity}

  def new(snapshot, deadline) do
    %{
      durable: snapshot,
      deadline: deadline,
      missing: %{},
      seen: %{},
      live: %{},
      generation: 0,
      recovery: %{}
    }
  end

  def reconcile(state, generation, _, _) when generation != state.generation, do: {:ok, state}
  def reconcile(state, _, {:error, _}, _), do: {:ok, bump(%{state | live: %{}})}

  def reconcile(state, _, {status, physical, ready}, now) do
    {physical, ready} = preserve_companions(state, physical, ready)

    state =
      Enum.reduce(state.durable.active, state, fn {slot, row}, acc ->
        case acc.recovery[slot] do
          %{until: deadline} when now >= deadline ->
            retire(acc, slot)

          %{model: model}
          when not is_map_key(physical, slot) or :erlang.map_get(slot, physical) == model ->
            acc

          _ ->
            observe(acc, slot, row, physical[slot], status, now)
        end
      end)

    ready
    |> Map.drop(Map.keys(state.recovery))
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{state | live: %{}}}, fn {slot, device}, {:ok, acc} ->
      case attach(acc, slot, device, now, state.live[slot]) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, next} -> {:ok, bump(next)}
      error -> error
    end
  end

  # A companion can have a different PID. Continuity requires an observed
  # common path and the same model on that path.
  defp preserve_companions(state, physical, ready) do
    Enum.reduce(ready, {physical, ready}, fn
      {slot, %{hub: true, models: models} = row}, {p, r} ->
        previous = get_in(state.live, [slot, :models]) || %{}

        if Enum.any?(models, fn {k, v} -> previous[k] == v end) do
          model = state.durable.active[slot].model
          {Map.put(p, slot, model), Map.put(r, slot, %{row | model: model})}
        else
          {p, r}
        end

      _, acc ->
        acc
    end)
  end

  defp observe(state, slot, %{model: model}, model, _, now), do: seen(state, slot, now)

  defp observe(state, slot, _, nil, :complete, now) do
    count = Map.get(state.missing, slot, 0) + 1

    if Map.has_key?(state.seen, slot) or (now >= state.deadline and count >= 2) do
      retire(state, slot)
    else
      put_in(state, [:missing, slot], count)
    end
  end

  defp observe(state, _, _, nil, _, _), do: state
  defp observe(state, slot, _, _, _, _), do: retire(state, slot)

  defp seen(state, slot, now),
    do: %{
      state
      | seen: Map.put_new(state.seen, slot, now),
        missing: Map.delete(state.missing, slot)
    }

  defp attach(state, slot, device, now, previous) do
    old = state.durable.active[slot]

    with {:ok, id} <- if(old, do: {:ok, old.id}, else: Identity.next_usb(state.durable.high)) do
      row = old || %{model: device.model, id: id, label: device.name || slot, entities: []}

      row =
        Entities.describe(%{row | label: device.name || row.label}, device, state.durable.active)

      durable = %{
        state.durable
        | high: max(id, state.durable.high),
          active: Map.put(state.durable.active, slot, row)
      }

      revision =
        cond do
          is_nil(old) ->
            id

          previous && previous[:functions] == device[:functions] &&
              previous[:path] == device[:path] ->
            previous.revision

          true ->
            {id, state.generation}
        end

      live = Map.put(state.live, slot, Map.put(device, :revision, revision))
      {:ok, seen(%{state | durable: durable, live: live}, slot, now)}
    end
  end

  def begin_reset(state, slot, token, until) do
    case state.durable.active[slot] do
      nil ->
        state

      row ->
        entry = %{id: row.id, model: row.model, token: token, until: until, removed: false}

        bump(%{
          state
          | recovery: Map.put(state.recovery, slot, entry),
            live: Map.delete(state.live, slot)
        })
    end
  end

  def finish_reset(state, slot, token, result, now) do
    case state.recovery[slot] do
      %{token: ^token, until: deadline, removed: removed} ->
        state = bump(%{state | recovery: Map.delete(state.recovery, slot)})

        if removed and (result != :ok or now >= deadline),
          do: retire(state, slot),
          else: seen(%{state | seen: Map.delete(state.seen, slot)}, slot, now)

      _ ->
        state
    end
  end

  def remove_branch(state, slot, bus, model, at) do
    Enum.reduce(state.durable.active, state, fn {key, row}, acc ->
      paths = get_in(acc, [:live, key, :paths]) || [key]

      cond do
        at < Map.get(acc.seen, key, at) ->
          acc

        key == slot and length(paths) > 1 and get_in(acc, [:live, key, :models, bus]) == model ->
          acc
          |> put_in([:live, key, :paths], List.delete(paths, bus))
          |> update_in([:live, key, :models], &Map.delete(&1, bus))
          |> bump()

        key == slot ->
          if get_in(acc, [:live, key, :models, bus]) == model,
            do: remove(acc, key, row.model, at),
            else: remove(acc, key, model, at)

        Enum.any?(paths, &UniversalProxy.Hardware.downstream_of?(&1, bus)) ->
          remove(acc, key, row.model, at)

        true ->
          acc
      end
    end)
  end

  def remove(state, slot, model, at) do
    case state.durable.active[slot] do
      %{model: ^model} ->
        cond do
          at < Map.get(state.seen, slot, at) ->
            state

          state.recovery[slot] && at < state.recovery[slot].until ->
            put_in(state, [:recovery, slot, :removed], true)

          true ->
            bump(retire(state, slot))
        end

      _ ->
        state
    end
  end

  defp retire(state, slot) do
    state = update_in(state.durable.active, &Map.delete(&1, slot))

    %{
      state
      | recovery: Map.delete(state.recovery, slot),
        live: Map.delete(state.live, slot),
        seen: Map.delete(state.seen, slot),
        missing: Map.delete(state.missing, slot)
    }
  end

  defp bump(state), do: %{state | generation: state.generation + 1}
end
