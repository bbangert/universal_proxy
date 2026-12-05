defmodule UniversalProxy.LedStream.Backend.TuyaMesh do
  @moduledoc """
  The `UniversalProxy.LedStream.Backend` for the Tuya Beacon mesh.

    * **Frames** go through `Lights.stream_request/4` (Lights hands out
      every sequence number: the bulbs compare them as plain unsigned
      values, so a second counter would hijack them after a wrap).
    * **Availability** follows the Resolver's status broadcasts
      (`UniversalProxy.TuyaMesh.topic/0`): available while the mesh runs,
      Lights runs and the radio is ready.
    * **Snapshots** read the Resolver's status (which bulbs a dest
      reaches: a bulb itself, a group its members and any other bulb
      `Lights.groups/1` says may still hold it (a leave not yet
      confirmed), `:broadcast` every bulb) and what the Commander still owes each bulb, else its kept
      state (`Commander.led_snapshot/3`, which also marks the bulbs as
      taken by a stream: an HA command from then on makes their restore
      stale), else the DPs Lights last heard from it (in the same
      status; they also fill in the power of a kept state without
      one), never a music mode
      (`Commands.snapshot_dps/1`). All in a task under
      `UniversalProxy.TaskSupervisor`, which answers even when it
      raises, throws or exits. A dest that reaches no known bulb is left
      out; when none reaches one (no bulbs yet) the snapshot fails
      (`{:error, :no_bulbs}`), so the session holds off and snapshots
      again rather than stream to nothing.
    * **Availability at start** is read the same way, in a task. Starting
      a task is the one call the Hub makes through this back end: to the
      local `Task.Supervisor`, which waits on it with no timeout
      (`DynamicSupervisor` calls with `:infinity`), but only spawns the
      task and returns, so it is as quick as a spawn. A supervisor that
      is gone or refuses (`max_children`) answers the fallback at once.
    * **Restores** are Commander commands (`Commander.restore/3`,
      cancelled with `Commander.cancel_restore/2`), answered once their
      frames aired, with the Commander
      monitored so a restart that loses one shows at once. One of a bulb
      HA commanded since the snapshot, or that a newer command takes
      over, is answered `:ok` unsent: HA's state stands.
    * **The overlay** goes to `Commander.streaming/2`, naming the Hub
      (monitored there: should it die, the Commander restores what it
      held) and how to ask it to let bulbs go (`Hub.release/3`).
    * **Keepalive** is `Presence.command_activity/2`, holding presence
      pings off for #{5_000} ms.

  Every call into the mesh is wrapped in `catch :exit`, with a call
  timeout told apart from a missing process (CLAUDE.md).

  `config` (a keyword list, `[]` by default) names the processes, for
  tests: `:resolver`, `:commander`, `:lights`, `:presence`, `:pubsub`,
  `:task_supervisor`.
  """

  @behaviour UniversalProxy.LedStream.Backend

  alias UniversalProxy.LedStream.{Backend, Hub}
  alias UniversalProxy.TuyaBeaconMesh.{Inventory, Lights}
  alias UniversalProxy.TuyaMesh
  alias UniversalProxy.TuyaMesh.{Commander, Commands, Presence, Resolver}

  require Logger

  @hold_ms 5_000

  @impl Backend
  def check_available({pid, tag}, config) do
    in_task({pid, tag}, false, config, fn ->
      case status(config) do
        {:ok, status} -> up?(status)
        {:error, _reason} -> false
      end
    end)
  end

  @impl Backend
  def subscribe(config) do
    Phoenix.PubSub.subscribe(opt(config, :pubsub, UniversalProxy.PubSub), TuyaMesh.topic())
  rescue
    # Registry raises (not exits) when PubSub isn't started.
    ArgumentError -> {:error, :no_pubsub}
  end

  @impl Backend
  def availability({:tuya_mesh_status, status}, _config), do: {:available, up?(status)}
  def availability(_message, _config), do: :ignore

  @impl Backend
  def dests(config) do
    case status(config) do
      {:ok, status} -> all_dests(status)
      {:error, _} -> []
    end
  end

  @impl Backend
  def snapshot(dests, reply_to, config),
    do: in_task(reply_to, {:error, :unavailable}, config, fn -> build_snapshot(dests, config) end)

  # Runs `fun` in a task that always answers `{tag, result}`: `fallback`
  # when the task can't start, `{:error, {:crashed, reason}}` for a
  # snapshot whose task raised (a crash otherwise answers nothing and
  # the Hub would wait out its timeout).
  defp in_task({pid, tag}, fallback, config, fun) do
    supervisor = opt(config, :task_supervisor, UniversalProxy.TaskSupervisor)

    case Task.Supervisor.start_child(supervisor, fn ->
           send(pid, {tag, guarded(fun, fallback)})
         end) do
      {:ok, _task} ->
        :ok

      {:error, reason} ->
        Logger.warning("LedStream TuyaMesh: task not started: #{inspect(reason)}")
        send(pid, {tag, fallback})
        :ok
    end
  catch
    :exit, _not_running ->
      send(pid, {tag, fallback})
      :ok
  end

  defp guarded(fun, fallback) do
    fun.()
  catch
    kind, reason ->
      Logger.error("LedStream TuyaMesh: #{Exception.format(kind, reason)}")
      if is_boolean(fallback), do: fallback, else: {:error, {:crashed, {kind, reason}}}
  end

  @impl Backend
  def send(dest, dps, window_ms, notify, config),
    do: Lights.stream_request(dest, dps, window_ms, notify: notify, server: lights(config))

  @impl Backend
  def send_response(message, request, _config), do: Lights.stream_response(message, request)

  # A `:gen_server.send_request/2` id is an alias-monitor reference.
  @impl Backend
  def abandon(request, _config) when is_reference(request) do
    Process.demonitor(request, [:flush])
    :ok
  end

  def abandon(_request, _config), do: :ok

  @impl Backend
  def restore(%{bulbs: bulbs}, {pid, tag} = reply_to, config) do
    case GenServer.whereis(commander(config)) do
      commander when is_pid(commander) ->
        monitor = Process.monitor(commander)
        :ok = Commander.restore(bulbs, reply_to, commander)
        {:ok, monitor}

      _not_running ->
        send(pid, {tag, {:error, :unavailable}})
        {:ok, nil}
    end
  end

  @impl Backend
  def cancel_restore(reply_to, config), do: Commander.cancel_restore(reply_to, commander(config))

  @impl Backend
  def keepalive(config),
    do: Presence.command_activity(opt(config, :presence, Presence), @hold_ms)

  # The Commander watches the Hub (this process) and asks it to let
  # bulbs go through what this passes.
  @impl Backend
  def streaming(overlay, config) do
    hub = self()
    release = fn macs, reply_to -> Hub.release(macs, reply_to, hub) end
    overlay = Map.merge(overlay, %{owner: hub, release: release})
    Commander.streaming(overlay, commander(config))
  end

  # -- Pure helpers (public for tests) --

  @doc "Whether a Resolver status shows a mesh that can send."
  @spec up?(term()) :: boolean()
  def up?(%{state: :running, lights_running: true, radio: %{ready: true}}), do: true
  def up?(_status), do: false

  @doc """
  The bulbs each of `dests` reaches in a Resolver `status`
  (`%{dest => [mac]}`, dests reaching none left out). A bulb matches by
  MAC (in any form `Inventory.normalize_mac/1` takes, as Lights) or else label, a group by local id or name.
  """
  @spec resolve_dests([Backend.dest()], map()) :: %{Backend.dest() => [Backend.mac()]}
  def resolve_dests(dests, status) do
    bulbs = Map.get(status, :bulbs, [])
    groups = Map.get(status, :groups, [])

    for dest <- dests,
        macs = macs_of(dest, bulbs, groups),
        macs != [],
        into: %{},
        do: {dest, macs}
  end

  @doc "Every dest a Resolver `status` offers: `:broadcast`, each group, each bulb."
  @spec all_dests(map()) :: [Backend.dest()]
  def all_dests(status) do
    [:broadcast] ++
      for(%{local_id: id} <- Map.get(status, :groups, []), do: {:group, id}) ++
      for %{mac: mac} <- Map.get(status, :bulbs, []), do: {:node, mac}
  end

  defp macs_of(:broadcast, bulbs, _groups), do: Enum.map(bulbs, & &1.mac)

  # As Lights resolves a bulb: by MAC in any form it accepts, else by label.
  defp macs_of({:node, who}, bulbs, _groups) do
    by_mac =
      case Inventory.normalize_mac(who) do
        {:ok, mac} -> Enum.find(bulbs, &(&1.mac == mac))
        :error -> nil
      end

    case by_mac || (is_binary(who) && Enum.find(bulbs, &(Map.get(&1, :label) == who))) do
      %{mac: found} -> [found]
      _none -> []
    end
  end

  defp macs_of({:group, id_or_name}, _bulbs, groups) do
    case Enum.find(groups, &(&1.local_id == id_or_name or Map.get(&1, :name) == id_or_name)) do
      %{members: members} = group -> Enum.uniq(members ++ Map.get(group, :holders, []))
      nil -> []
    end
  end

  defp macs_of(_dest, _bulbs, _groups), do: []

  defp build_snapshot(dests, config) do
    with {:ok, status} <- status(config),
         {:ok, status} <- with_holders(status, dests, config),
         by_dest = resolve_dests(dests, status),
         macs = by_dest |> Map.values() |> List.flatten() |> Enum.uniq(),
         true <- macs != [] || {:error, :no_bulbs},
         {:ok, states} <- Commander.led_snapshot(macs, commander(config)) do
      heard = Map.new(Map.get(status, :bulbs, []), &{&1.mac, Map.get(&1, :dps)})

      bulbs =
        Map.new(macs, fn mac ->
          {mac, kept_or_heard(Map.get(states, mac), Commands.snapshot_dps(Map.get(heard, mac)))}
        end)

      {:ok, %{bulbs: bulbs, dests: by_dest}}
    end
  end

  # The Commander's kept state wins; what Lights heard fills in a power
  # it doesn't know (a kept state of values only, such as those it owes
  # back after a broadcast).
  defp kept_or_heard(nil, heard), do: heard
  defp kept_or_heard(%{1 => _on} = kept, _heard), do: kept
  defp kept_or_heard(kept, heard), do: Map.merge(heard || %{}, kept)

  # A bulb taken out of a group may hold it until its leave is confirmed,
  # so it still takes the group's frames: every group dest reaches the
  # bulbs Lights says may hold it (`holders`), not only its members. No
  # Lights to ask: no snapshot (the session tries again).
  defp with_holders(status, dests, config) do
    if Enum.any?(dests, &match?({:group, _}, &1)) do
      with {:ok, %{groups: views}} <- Lights.groups(server: lights(config)) do
        holders = Map.new(views, &{&1.local_id, &1.holders})

        groups =
          for group <- Map.get(status, :groups, []),
              do: Map.put(group, :holders, Map.get(holders, group.local_id, []))

        {:ok, Map.put(status, :groups, groups)}
      end
    else
      {:ok, status}
    end
  end

  # The Resolver's call carries GenServer's default 5 s timeout.
  defp status(config) do
    {:ok, Resolver.status(opt(config, :resolver, Resolver))}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  defp commander(config), do: opt(config, :commander, Commander)
  defp lights(config), do: opt(config, :lights, Lights)
  defp opt(config, key, default) when is_list(config), do: Keyword.get(config, key, default)
  defp opt(_config, _key, default), do: default
end
