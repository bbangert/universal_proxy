defmodule UniversalProxy.TuyaMesh.LedOverride do
  @moduledoc """
  Who is responsible for each bulb an LED stream touches, and what the
  `Commander` still owes it. Pure: `handle/3` takes an event and `now`
  (integer ms, monotonic; may be negative) and returns the new state and
  the effects for the caller to carry out in order. No processes, no I/O.

  An LED stream owner (the Hub) drives bulbs in music mode (DP2 3). A
  bulb in music mode that nobody will bring back is the one outcome this
  module exists to prevent, so the bookkeeping is level-triggered: after
  every event each record is brought back to its invariants, whatever
  order the events came in.

  ## One record per bulb

    * `phase`: `:held` (the owner holds it, per its latest report),
      `:asked` (an HA command is taking it back: the owner was asked to
      let it go and hasn't been seen to stop), `:free` (the owner
      demonstrably stopped: it answered, reported the bulb no longer
      held, or died).
    * `dirty`: the bulb may show music mode (it was held or streamed)
      and no state has been fully accepted since the owner stopped; or,
      held, a restore of it failed or was cancelled before it settled
      (its base is that restore's state, not known to be on the bulb).
    * `desired`: the one full DP state (components included) still owed
      to it, `%{seq, dps, requested, kind, reply_to}`: the latest HA
      command merged over the best-known base (`:command`), an owner's
      restore (`:restore`, answered to `reply_to`), or the pre-stream
      base restored by this module when nobody else will (`:own`). Its
      frames are the full state (`Commands.restore_entries/1`) plus every
      DP an HA command explicitly set (`requested`) that the full state
      can't carry (an unknown on/off sends only the mode).
    * `seq`s are stamped at receipt from one counter, so a bulb's
      commands are always merged in the order they were received; an
      `attempt` (from the same counter) names each job sent for it.
    * `queued`: commands received while the owner's answer is awaited
      (the first `release_timeout_ms` of an `:asked` bulb, and only
      then), then merged in order over the base: the kept pre-stream
      state, else the owner's answer (an older snapshot never replaces a
      kept state, which may hold a command received after it). Each
      keeps its `origin` (the commanded light and its sub-device id): a
      queued command whose light is gone, or whose group the bulb left,
      is revoked (`{:revoke, origin, macs}`), like any group command
      not yet sent.
    * `release`: the id the owner was asked to let it go under; asked
      again (on the same backoff) under the same id, so a late answer
      still counts and the outstanding ids never outnumber the bulbs.
    * `unaired`: the attempts settled (every frame accepted) whose
      frames haven't all aired yet, and the state to put back if one is
      lost (the latest, with what HA asked for in each); `spoiled`:
      a frame of the job still being sent never aired.

  A desired state stays owed until a job carrying all of its frames is
  accepted after the owner stopped, a newer one replaces it, the bulb
  leaves the mesh, or (for `:own` only) the owner holds the bulb again.
  Accepted is not aired: it is settled then (the bulb clean, its base
  that state, its restore answered), but kept as `unaired` until every
  frame of it aired (`{:aired, mac, attempt}`). A frame of it that never
  aired (`{:lost, mac, attempt}`) undoes that, and the bulb is dirty
  again (not `restored?/3`): a job still sending fails (an owner's
  restore answers the bulb failed; anything else is retried); a settled
  state is owed again, whole, by a free bulb owing nothing, and what HA
  asked for in it joins a newer HA command, which goes again. A free
  bulb's record stays until its frames aired.
  A failed attempt is retried after `retry_ms`, doubling to
  `max_retry_ms`. An `:asked` bulb is asked again on the same backoff
  until the owner stops. A record is dropped once its bulb is `:free`,
  clean and owes nothing; its status reports stay ignored for
  `release_timeout_ms` more (`quiet?/3`). A record kept for frames not
  yet aired keeps the bulb `involved?/2`: a command meanwhile carries
  its full state. A report ignored then is
  ignored for good (`screen/4`): its DP times are kept as the bulb's
  floor, so a status repeating it later (DPs are retained with their
  times) never lets music mode into a view, whatever the view knows.

  Every map here is bounded by the bulbs, never by the number of events
  or the time elapsed: one record, `taken`, `quiet` entry and outstanding
  release per bulb at most (`taken` is kept per bulb a stream took or a
  command was received for, until it leaves the mesh), one restore per
  bulb still pending for it, and a
  floor per bulb and DP until a newer report of that DP.
  Only `queued` grows with commands, and only within one
  `release_timeout_ms`.

  A restore is stale (acknowledged as done, never sent) when any HA
  command for the bulb was received since the stream took it
  (`snapshot/2`), whether or not a restore completed in between. For a
  bulb no stream took since this state began (a snapshot left by a
  stream before it: boot recovery, a restarted Commander), any command
  received since it began counts: it is newer than that stream. A
  command received before a restart is not known here; one for a held
  bulb was answered by the Hub's release, which drops the bulb from
  its snapshot.

  ## Events

    * `{:overlay, %{held:, streaming:, owner:}, views}`: the owner's
      report; `views` holds the kept state of newly held bulbs.
    * `{:owner_down, owner}`: the owner process died.
    * `{:command, origin, macs, request, settings, views}`: an HA
      command for `macs` (a bulb, or a group's members), `origin` the
      light it was for (`{target, device_id}`), `views` their kept
      states. When no bulb of it is involved the only effect is `:pass`.
    * `{:revoke, origin, macs | :all}`: drops the queued commands from
      `origin` for `macs` (its light is gone, or they left its group).
    * `{:released, id, states}`: the owner's answer to release `id`;
      the bulbs it let go no longer stream (`streaming?/2`) until its
      next report says otherwise.
    * `{:job, mac, attempt, :ok | :failed}`: every frame of the attempt
      was accepted, or not (failed, expired, dropped).
    * `{:aired, mac, attempt}`: every frame of an accepted attempt aired.
    * `{:restore, reply_to, states}` / `{:cancel_restore, reply_to}`.
    * `{:lost, mac, attempt}`: a frame of that attempt was accepted
      and never aired (dropped from the Radio's queue, refused on air,
      or given up on); see above. An older attempt's loss is ignored:
      the newer one carries the full state.
    * `{:left_mesh, mac}` and `:tick` (due at `next_deadline/1`).

  ## Effects

    * `:pass`: admit the command as an ordinary one.
    * `{:release, id, macs}`: ask the owner to let `macs` go.
    * `{:send, mac, attempt, seq, dps, batches, kind}`: start (or
      replace) the bulb's job with `batches` (each at most 16 bytes),
      leaving it showing `dps`. `kind` says what it carries: `:restore`
      (an owner's restore), `:own` (the pre-stream base restored here),
      `:let_go` (an HA command that set nothing, such as the effect
      "None": the bulb goes back to its base) or `:command` (what an HA
      command set).
    * `{:cancel, mac, attempt}`: drop that attempt's job. Every attempt
      forgotten other than by its own outcome is cancelled, or replaced
      by the bulb's next `:send`.
    * `{:answer, reply_to, :ok | {:error, {:failed, macs}}}`.
  """

  alias Espex.Proto
  alias UniversalProxy.TuyaMesh.Commands

  @type mac :: String.t()
  @type dps :: Commands.dps()
  @type seq :: integer()
  @type reply_to :: term()

  @type event ::
          {:overlay, %{held: [mac()], streaming: [mac()], owner: term()}, %{mac() => dps() | nil}}
          | {:owner_down, term()}
          | {:command, origin(), [mac()], Proto.LightCommandRequest.t(), Commands.settings(),
             %{mac() => dps() | nil}}
          | {:revoke, origin(), [mac()] | :all}
          | {:released, seq(), %{mac() => dps() | nil}}
          | {:job, mac(), seq(), :ok | :failed}
          | {:restore, reply_to(), %{mac() => dps() | nil}}
          | {:cancel_restore, reply_to()}
          | {:left_mesh, mac()}
          | {:lost, mac(), seq()}
          | {:aired, mac(), seq()}
          | :tick

  @type effect ::
          :pass
          | {:release, seq(), [mac()]}
          | {:send, mac(), seq(), seq(), dps(), [Commands.batch()], send_kind()}
          | {:cancel, mac(), seq()}
          | {:answer, reply_to(), :ok | {:error, {:failed, [mac()]}}}

  @typedoc "What a `:send` carries (see \"Effects\")."
  @type send_kind :: :restore | :own | :let_go | :command

  @typedoc "The light a command was for, `{target, device_id}` (opaque here)."
  @type origin :: term()

  @type desired :: %{
          seq: seq(),
          dps: dps(),
          requested: [Commands.entry()],
          kind: :command | :restore | :own,
          reply_to: term()
        }

  @type bulb :: %{
          phase: :held | :asked | :free,
          waited: boolean(),
          due: integer() | nil,
          ask_every: pos_integer(),
          dirty: boolean(),
          base: dps() | nil,
          release: seq() | nil,
          queued: [{seq(), Proto.LightCommandRequest.t(), Commands.settings(), origin()}],
          desired: desired() | nil,
          attempt: seq() | nil,
          landed: boolean(),
          retry_at: integer() | nil,
          backoff: pos_integer(),
          spoiled: boolean(),
          unaired: %{attempts: %{seq() => true}, desired: desired()} | nil
        }

  @type t :: %__MODULE__{
          owner: term(),
          held: MapSet.t(mac()),
          streaming: MapSet.t(mac()),
          bulbs: %{mac() => bulb()},
          taken: %{mac() => :clean | :commanded},
          releases: %{seq() => [mac()]},
          restores: %{reply_to() => %{pending: MapSet.t(mac()), failed: [mac()]}},
          quiet: %{mac() => integer()},
          floors: %{mac() => %{pos_integer() => integer()}},
          seq: seq(),
          release_timeout_ms: pos_integer(),
          retry_ms: pos_integer(),
          max_retry_ms: pos_integer()
        }

  defstruct owner: nil,
            held: MapSet.new(),
            streaming: MapSet.new(),
            bulbs: %{},
            taken: %{},
            releases: %{},
            restores: %{},
            quiet: %{},
            floors: %{},
            seq: 0,
            release_timeout_ms: 1_000,
            retry_ms: 1_000,
            max_retry_ms: 60_000

  @doc "A new state. Options: `:release_timeout_ms` (1 000), `:retry_ms` (1 000), `:max_retry_ms` (60 000)."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      release_timeout_ms: Keyword.get(opts, :release_timeout_ms, 1_000),
      retry_ms: Keyword.get(opts, :retry_ms, 1_000),
      max_retry_ms: Keyword.get(opts, :max_retry_ms, 60_000)
    }
  end

  @doc "Applies `event` at `now`; returns the new state and its effects, in order."
  @spec handle(t(), event(), integer()) :: {t(), [effect()]}
  def handle(%__MODULE__{} = t, event, now) do
    {t, fx} = event(t, event, now, [])
    {t, fx} = normalize(t, now, fx)
    {t, Enum.reverse(fx)}
  end

  @doc """
  The stream takes `macs` (an LED stream snapshot): HA commands from now
  on make its restores of them stale. Returns what is owed to each, if
  anything (`Commands.snapshot_dps/1`), for the snapshot to start from.
  """
  @spec snapshot(t(), [mac()]) :: {t(), %{mac() => dps() | nil}}
  def snapshot(%__MODULE__{} = t, macs) do
    taken = Enum.reduce(macs, t.taken, &Map.put(&2, &1, :clean))

    owed =
      Map.new(macs, fn mac ->
        case t.bulbs[mac] do
          %{desired: %{dps: dps}} -> {mac, Commands.snapshot_dps(dps)}
          _none -> {mac, nil}
        end
      end)

    {%{t | taken: taken}, owed}
  end

  @doc "Whether a command for `macs` goes through here (any of them has a record)."
  @spec involved?(t(), [mac()]) :: boolean()
  def involved?(%__MODULE__{bulbs: bulbs}, macs), do: Enum.any?(macs, &Map.has_key?(bulbs, &1))

  @doc "Whether the owner holds `mac` (per its latest report, not being taken back)."
  @spec owner_holds?(t(), mac()) :: boolean()
  def owner_holds?(%__MODULE__{bulbs: bulbs}, mac), do: match?(%{phase: :held}, bulbs[mac])

  @doc """
  Whether the owner holds `mac` or is being asked to let it go: not yet
  let go. A bulb it let go that is still owed a state is not.
  """
  @spec not_let_go?(t(), mac()) :: boolean()
  def not_let_go?(%__MODULE__{bulbs: bulbs}, mac),
    do: match?(%{phase: phase} when phase in [:held, :asked], bulbs[mac])

  @doc "Whether something is outstanding for `mac`: an answer awaited, a job in flight or a retry."
  @spec obligation?(t(), mac()) :: boolean()
  def obligation?(%__MODULE__{bulbs: bulbs}, mac) do
    case bulbs[mac] do
      %{phase: :asked, due: due} when is_integer(due) -> true
      %{desired: %{}, attempt: a, retry_at: r} -> a != nil or r != nil
      _none -> false
    end
  end

  @doc """
  Whether a restore of `mac` to `dps` would send nothing new: the owner
  holds it, its restore to exactly that state was accepted since it last
  streamed it (clean), no frame of it was lost since, and nothing is
  owed to it since.
  """
  @spec restored?(t(), mac(), dps() | nil) :: boolean()
  def restored?(%__MODULE__{bulbs: bulbs}, mac, dps) do
    case bulbs[mac] do
      %{phase: :held, dirty: false, desired: nil, queued: [], base: base} -> base == (dps || %{})
      _other -> false
    end
  end

  @doc "Whether the owner streams `mac` now (pushed with the effect \"Streaming\")."
  @spec streaming?(t(), mac()) :: boolean()
  def streaming?(%__MODULE__{streaming: streaming}, mac), do: MapSet.member?(streaming, mac)

  @doc """
  Whether the owner holds any bulb (per its latest report): it streams
  one, or holds one `gone?` doesn't say left the mesh. A held bulb that
  left (the mesh cleared under a stream that ended) can only be restored
  once it is back, so it holds nothing up meanwhile.
  """
  @spec holding?(t(), (mac() -> boolean())) :: boolean()
  def holding?(%__MODULE__{held: held, streaming: streaming}, gone? \\ fn _mac -> false end),
    do: MapSet.size(streaming) > 0 or Enum.any?(held, &(not gone?.(&1)))

  @doc "Whether `mac`'s status reports must stay out of its view (music mode, or may be)."
  @spec quiet?(t(), mac(), integer()) :: boolean()
  def quiet?(%__MODULE__{} = t, mac, now) do
    Map.has_key?(t.bulbs, mac) or
      case t.quiet do
        %{^mac => until} -> until > now
        _none -> false
      end
  end

  @doc """
  Screens a status report of `mac`, `dp_at` (DP id → report time, as
  `Lights` stamps it): what of it may reach the bulb's view. Nothing
  while the bulb is `quiet?/3` (its times become the bulb's floor); else
  only DPs reported after the floor (a later one lifts it).
  """
  @spec screen(t(), mac(), %{pos_integer() => integer()}, integer()) ::
          {t(), %{pos_integer() => integer()}}
  def screen(%__MODULE__{} = t, mac, dp_at, now) do
    floor = Map.get(t.floors, mac, %{})

    if quiet?(t, mac, now) do
      floor = Map.merge(floor, dp_at, fn _dp, a, b -> max(a, b) end)
      {%{t | floors: Map.put(t.floors, mac, floor)}, %{}}
    else
      above? = fn {dp, at} -> not Map.has_key?(floor, dp) or at > floor[dp] end
      rest = Map.reject(floor, fn {dp, at} -> above?.({dp, Map.get(dp_at, dp, at)}) end)
      floors = if rest == %{}, do: Map.delete(t.floors, mac), else: Map.put(t.floors, mac, rest)
      {%{t | floors: floors}, Map.filter(dp_at, above?)}
    end
  end

  @doc "The bulbs with a record."
  @spec macs(t()) :: [mac()]
  def macs(%__MODULE__{bulbs: bulbs}), do: Map.keys(bulbs)

  @doc "The lights queued commands came from (see `{:revoke, origin, macs}`)."
  @spec origins(t()) :: [origin()]
  def origins(%__MODULE__{bulbs: bulbs}) do
    for({_mac, rec} <- bulbs, {_seq, _req, _settings, origin} <- rec.queued, do: origin)
    |> Enum.uniq()
  end

  @doc "Where unanswered restores answer."
  @spec restore_askers(t()) :: [reply_to()]
  def restore_askers(%__MODULE__{restores: restores}), do: Map.keys(restores)

  @doc "When a `:tick` is next due, or `nil` when only another event can make progress."
  @spec next_deadline(t()) :: integer() | nil
  def next_deadline(%__MODULE__{bulbs: bulbs}) do
    bulbs
    |> Map.values()
    |> Enum.flat_map(fn rec -> [rec.due, rec.retry_at] end)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

  @doc "Nothing held, owed or awaited."
  @spec idle?(t()) :: boolean()
  def idle?(%__MODULE__{} = t), do: t.bulbs == %{} and t.releases == %{} and t.restores == %{}

  # ── Events ───────────────────────────────────────────────────────────

  defp event(t, {:overlay, report, views}, now, fx) do
    streaming = MapSet.new(Map.get(report, :streaming, []))
    held = MapSet.union(MapSet.new(Map.get(report, :held, [])), streaming)
    entered = MapSet.difference(held, t.held)
    t = %{t | owner: Map.get(report, :owner), held: held, streaming: streaming}

    {t, fx, retake} =
      Enum.reduce(held, {t, fx, []}, fn mac, {t, fx, retake} ->
        mark? = MapSet.member?(entered, mac) or MapSet.member?(streaming, mac)
        hold(t, fx, mac, mark?, Map.get(views, mac), retake)
      end)

    {t, fx} = ask(t, fx, Enum.reverse(retake), now, true)

    stopped =
      for {mac, %{phase: p}} <- t.bulbs, p != :free, not MapSet.member?(held, mac), do: mac

    Enum.reduce(stopped, {t, fx}, fn mac, {t, fx} -> stop(t, fx, mac, nil) end)
  end

  defp event(%{owner: owner} = t, {:owner_down, owner}, _now, fx) do
    t = %{t | owner: nil, held: MapSet.new(), streaming: MapSet.new()}
    stopped = for {mac, %{phase: p}} <- t.bulbs, p != :free, do: mac
    Enum.reduce(stopped, {t, fx}, fn mac, {t, fx} -> stop(t, fx, mac, nil) end)
  end

  defp event(t, {:owner_down, _other}, _now, fx), do: {t, fx}

  defp event(t, {:command, origin, macs, request, settings, views}, now, fx) do
    {seq, t} = next(t)

    # Every commanded bulb, taken by a stream here or not: a snapshot
    # left by a stream before this state began is older than the command.
    t = %{t | taken: Enum.reduce(macs, t.taken, &Map.put(&2, &1, :commanded))}

    if involved?(t, macs) do
      cmd = {seq, request, settings, origin}

      {t, fx, asks} =
        Enum.reduce(macs, {t, fx, []}, fn mac, {t, fx, asks} ->
          {t, fx} = detach_restore(t, fx, mac)
          command_bulb(t, fx, asks, mac, cmd, Map.get(views, mac))
        end)

      ask(t, fx, Enum.reverse(asks), now, false)
    else
      {t, [:pass | fx]}
    end
  end

  defp event(t, {:released, id, states}, _now, fx) do
    case Map.pop(t.releases, id) do
      {nil, _releases} ->
        {t, fx}

      {macs, releases} ->
        t = %{t | releases: releases}

        Enum.reduce(macs, {t, fx}, fn mac, {t, fx} ->
          case t.bulbs[mac] do
            %{phase: :asked, release: ^id} ->
              # The owner let it go: it no longer streams it.
              t = %{t | streaming: MapSet.delete(t.streaming, mac)}
              stop(t, fx, mac, answered(states, mac))

            _other ->
              {t, fx}
          end
        end)
    end
  end

  defp event(t, {:job, mac, attempt, outcome}, now, fx) do
    case t.bulbs[mac] do
      %{attempt: ^attempt, desired: %{}} = rec -> job_outcome(t, fx, mac, rec, outcome, now)
      _stale -> {t, fx}
    end
  end

  defp event(t, {:restore, reply_to, states}, _now, fx) do
    {seq, t} = next(t)
    valid = Enum.reject(states, fn {mac, _dps} -> stale_restore?(t, mac) end)
    pending = MapSet.new(valid, &elem(&1, 0))
    t = %{t | restores: Map.put(t.restores, reply_to, %{pending: pending, failed: []})}

    {t, fx} =
      Enum.reduce(valid, {t, fx}, fn {mac, dps}, {t, fx} ->
        {t, fx} = detach_restore(t, fx, mac)
        rec = t.bulbs[mac] || new_bulb(t, phase_of(t, mac), dps, false)
        desired = desired(seq, dps || %{}, :restore, reply_to)
        rec = %{rec | base: dps || rec.base, desired: desired}
        send_desired(put(t, mac, rec), fx, mac)
      end)

    maybe_answer(t, fx, reply_to)
  end

  defp event(t, {:cancel_restore, reply_to}, _now, fx) do
    t = %{t | restores: Map.delete(t.restores, reply_to)}

    Enum.reduce(t.bulbs, {t, fx}, fn
      {mac, %{desired: %{reply_to: ^reply_to}} = rec}, {t, fx} ->
        {rec, fx} = forget(rec, fx, mac)
        {put(t, mac, unsettled(rec)), fx}

      _other, acc ->
        acc
    end)
  end

  defp event(t, {:revoke, origin, macs}, _now, fx) do
    bulbs =
      Map.new(t.bulbs, fn {mac, rec} ->
        if macs == :all or mac in macs,
          do: {mac, %{rec | queued: Enum.reject(rec.queued, &(elem(&1, 3) == origin))}},
          else: {mac, rec}
      end)

    {%{t | bulbs: bulbs}, fx}
  end

  defp event(t, {:lost, mac, attempt}, _now, fx) do
    case t.bulbs[mac] do
      %{attempt: ^attempt, desired: %{}} = rec ->
        {put(t, mac, %{rec | spoiled: true, dirty: true}), fx}

      %{unaired: %{attempts: attempts, desired: lost}} = rec when is_map_key(attempts, attempt) ->
        reinstate(t, fx, mac, %{rec | unaired: nil, dirty: true}, lost)

      _replaced_or_unknown ->
        {t, fx}
    end
  end

  defp event(t, {:aired, mac, attempt}, _now, fx) do
    case t.bulbs[mac] do
      %{unaired: %{attempts: attempts} = unaired} = rec when is_map_key(attempts, attempt) ->
        attempts = Map.delete(attempts, attempt)
        unaired = if attempts == %{}, do: nil, else: %{unaired | attempts: attempts}
        {put(t, mac, %{rec | unaired: unaired}), fx}

      _other ->
        {t, fx}
    end
  end

  defp event(t, {:left_mesh, mac}, _now, fx) do
    {t, fx} = detach_restore(t, fx, mac)

    fx =
      case t.bulbs[mac] do
        %{attempt: a} when a != nil -> [{:cancel, mac, a} | fx]
        _other -> fx
      end

    t = %{
      t
      | bulbs: Map.delete(t.bulbs, mac),
        taken: Map.delete(t.taken, mac),
        quiet: Map.delete(t.quiet, mac)
    }

    {t, fx}
  end

  defp event(t, :tick, now, fx) do
    {t, fx, asks} =
      Enum.reduce(t.bulbs, {t, fx, []}, fn {mac, rec}, {t, fx, asks} ->
        {t, fx, asks} = due(t, fx, asks, mac, rec, now)
        {t, fx} = retry(t, fx, mac, now)
        {t, fx, asks}
      end)

    ask(t, fx, Enum.reverse(asks), now, true)
  end

  # ── Transitions ──────────────────────────────────────────────────────

  # A bulb the owner reports held. One it had let go (or never asked for)
  # since an HA command took it is taken back again: HA wins.
  defp hold(t, fx, mac, mark?, view, retake) do
    case t.bulbs[mac] do
      nil ->
        t = %{t | taken: Map.put_new(t.taken, mac, :clean)}
        rec = new_bulb(t, :held, Commands.snapshot_dps(view), true)
        t = put(t, mac, rec)
        if t.taken[mac] == :commanded, do: {t, fx, [mac | retake]}, else: {t, fx, retake}

      %{phase: :free} = rec ->
        if t.taken[mac] == :commanded or match?(%{kind: :command}, rec.desired) do
          {put(t, mac, %{rec | dirty: true}), fx, [mac | retake]}
        else
          # Its own restore would land in the stream: dropped, job and all.
          {rec, fx} =
            if match?(%{kind: :own}, rec.desired), do: forget(rec, fx, mac), else: {rec, fx}

          {put(t, mac, %{rec | phase: :held, dirty: true}), fx, retake}
        end

      rec ->
        {put(t, mac, %{rec | dirty: rec.dirty or mark?}), fx, retake}
    end
  end

  # `desired` settled (`rec.attempt` accepted), on top of what is still
  # unaired: a frame of any of them lost puts back the latest, with what
  # HA asked for in an earlier HA command kept in a later one.
  defp unaired(rec, desired) do
    desired = %{desired | reply_to: nil}

    case rec.unaired do
      nil ->
        %{attempts: %{rec.attempt => true}, desired: desired}

      %{attempts: attempts, desired: earlier} ->
        desired =
          if desired.kind == :command and earlier.kind == :command,
            do: %{desired | requested: requested(earlier, desired.requested)},
            else: desired

        %{attempts: Map.put(attempts, rec.attempt, true), desired: desired}
    end
  end

  # A settled state whose frames never all aired (see "One record per
  # bulb"): a free bulb owing nothing owes it again, whole (what HA asked
  # for that a full state can't carry included); a newer HA command takes
  # in what HA asked for in it and goes again. Anything else only marks
  # the bulb dirty (a held one's asker restores it again).
  defp reinstate(t, fx, mac, %{phase: :free, desired: nil} = rec, lost),
    do: {put(t, mac, %{rec | desired: lost, backoff: t.retry_ms}), fx}

  defp reinstate(
         t,
         fx,
         mac,
         %{desired: %{kind: :command} = newer} = rec,
         %{kind: :command} = lost
       ) do
    newer = %{newer | requested: requested(lost, newer.requested)}
    send_desired(put(t, mac, %{rec | desired: newer}), fx, mac)
  end

  defp reinstate(t, fx, mac, rec, _lost), do: {put(t, mac, rec), fx}

  # A restore dropped before it settled (failed, cancelled): its base is
  # not known to be on the bulb, so a held one is no longer restored. A
  # free one's asker decides (`restored?/3` holds only for a held bulb,
  # and one held again is dirty).
  defp unsettled(%{phase: :free} = rec), do: rec
  defp unsettled(rec), do: %{rec | dirty: true}

  # Drops what is owed, cancelling its job.
  defp forget(rec, fx, mac) do
    fx = if rec.attempt, do: [{:cancel, mac, rec.attempt} | fx], else: fx
    {%{rec | desired: nil, attempt: nil, retry_at: nil, landed: false, spoiled: false}, fx}
  end

  defp command_bulb(t, fx, asks, mac, cmd, view) do
    case t.bulbs[mac] do
      nil ->
        rec = new_bulb(t, :free, Commands.snapshot_dps(view), false)
        rec = %{rec | desired: command_desired(rec, cmd)}
        {t, fx} = send_desired(put(t, mac, rec), fx, mac)
        {t, fx, asks}

      %{phase: :held} = rec ->
        {put(t, mac, %{rec | queued: rec.queued ++ [cmd]}), fx, [mac | asks]}

      %{phase: :asked, waited: false} = rec ->
        {put(t, mac, %{rec | queued: rec.queued ++ [cmd]}), fx, asks}

      rec ->
        rec = %{rec | desired: command_desired(rec, cmd), backoff: t.retry_ms}
        {t, fx} = send_desired(put(t, mac, rec), fx, mac)
        {t, fx, asks}
    end
  end

  # Asks the owner to let `macs` go: the first ask holds commands back
  # for `release_timeout_ms`; a repeated one (`waited?`) does not. A bulb
  # asked again keeps its release id (so a late answer still counts);
  # one newly asked shares a fresh one with the others asked with it.
  defp ask(t, fx, [], _now, _waited?), do: {t, fx}

  defp ask(t, fx, macs, now, waited?) do
    {fresh, t} = next(t)

    {t, by_id} =
      Enum.reduce(macs, {t, %{}}, fn mac, {t, by_id} ->
        rec = t.bulbs[mac]

        every =
          if rec.phase == :asked and waited?,
            do: min(rec.ask_every * 2, t.max_retry_ms),
            else: t.release_timeout_ms

        id = if rec.phase == :asked and rec.release != nil, do: rec.release, else: fresh
        waited = waited? and rec.phase != :held
        rec = %{rec | phase: :asked, waited: waited or rec.waited, due: now + every}
        t = put(t, mac, %{rec | ask_every: every, release: id})
        {t, Map.update(by_id, id, [mac], &[mac | &1])}
      end)

    by_id
    |> Enum.sort()
    |> Enum.reduce({t, fx}, fn {id, asked}, {t, fx} ->
      asked = Enum.reverse(asked)
      releases = Map.update(t.releases, id, asked, &Enum.uniq(&1 ++ asked))
      {%{t | releases: releases}, [{:release, id, asked} | fx]}
    end)
  end

  # The owner stopped streaming `mac` (its answer, a report without it,
  # its death). What was sent meanwhile may have been overwritten by
  # music frames, so whatever is owed goes out again from here. The
  # owner's answer (its pre-stream snapshot) only fills a base not known
  # here: the kept one may hold a command received after that snapshot.
  defp stop(t, fx, mac, answered) do
    rec = t.bulbs[mac]
    rec = %{rec | phase: :free, due: nil, waited: false, release: nil}
    rec = %{rec | base: rec.base || answered}
    rec = fold_queued(rec)

    if rec.desired,
      do: send_desired(put(t, mac, rec), fx, mac),
      else: {put(t, mac, rec), fx}
  end

  defp due(t, fx, asks, mac, %{phase: :asked, due: due} = rec, now) when due <= now do
    if rec.waited do
      {t, fx, [mac | asks]}
    else
      # No answer in time: the commands go out over the kept state.
      rec = fold_queued(%{rec | waited: true, due: now + rec.ask_every})

      {t, fx} =
        if rec.desired, do: send_desired(put(t, mac, rec), fx, mac), else: {put(t, mac, rec), fx}

      {t, fx, asks}
    end
  end

  defp due(t, fx, asks, _mac, _rec, _now), do: {t, fx, asks}

  defp retry(t, fx, mac, now) do
    case t.bulbs[mac] do
      %{retry_at: at, desired: %{}} when is_integer(at) and at <= now -> send_desired(t, fx, mac)
      _other -> {t, fx}
    end
  end

  # Accepted after the owner stopped (or, for the owner's own restore,
  # while it holds the bulb): settled. Accepted while it may still stream:
  # sent again once it stops.
  defp job_outcome(t, fx, mac, %{spoiled: true} = rec, :ok, now),
    do: job_outcome(t, fx, mac, rec, :failed, now)

  defp job_outcome(t, fx, mac, rec, :ok, _now) do
    %{desired: desired} = rec

    rec =
      if rec.phase == :free or (rec.phase == :held and desired.kind == :restore),
        do: %{
          rec
          | base: desired.dps,
            desired: nil,
            dirty: false,
            attempt: nil,
            landed: false,
            backoff: t.retry_ms,
            unaired: unaired(rec, desired)
        },
        else: %{rec | attempt: nil, landed: true, desired: %{desired | reply_to: nil}}

    restore_done(put(t, mac, rec), fx, desired.reply_to, mac, true)
  end

  defp job_outcome(t, fx, mac, %{desired: %{reply_to: reply_to}} = rec, :failed, _now)
       when reply_to != nil do
    rec = unsettled(%{rec | desired: nil, attempt: nil})
    restore_done(put(t, mac, rec), fx, reply_to, mac, false)
  end

  defp job_outcome(t, fx, mac, rec, :failed, now) do
    rec = %{
      rec
      | attempt: nil,
        retry_at: now + rec.backoff,
        backoff: min(rec.backoff * 2, t.max_retry_ms)
    }

    {put(t, mac, rec), fx}
  end

  # After every event: a free bulb that may show music mode and is owed
  # nothing gets its base restored here; a desired state with no job and
  # no retry gets a job; a free, clean bulb owing nothing is forgotten.
  defp normalize(t, now, fx) do
    {t, fx} =
      Enum.reduce(t.bulbs, {t, fx}, fn {mac, _rec}, acc -> normalize_bulb(acc, mac, now) end)

    asked = for {mac, %{phase: :asked, release: id}} <- t.bulbs, into: MapSet.new(), do: {mac, id}

    releases =
      for {id, macs} <- t.releases,
          live = Enum.filter(macs, &MapSet.member?(asked, {&1, id})),
          live != [],
          into: %{},
          do: {id, live}

    quiet = Map.filter(t.quiet, fn {_mac, until} -> until > now end)
    {%{t | releases: releases, quiet: quiet}, fx}
  end

  defp normalize_bulb({t, fx}, mac, now),
    do: normalize_bulb(t, fx, mac, t.bulbs[mac], now)

  defp normalize_bulb(t, fx, mac, %{phase: :free, desired: nil, dirty: true} = rec, _now) do
    {seq, t} = next(t)
    desired = desired(seq, rec.base || %{}, :own, nil)
    send_desired(put(t, mac, %{rec | desired: desired}), fx, mac)
  end

  defp normalize_bulb(t, fx, mac, %{phase: :free, desired: nil, unaired: nil}, now) do
    t = %{t | bulbs: Map.delete(t.bulbs, mac)}
    {%{t | quiet: Map.put(t.quiet, mac, now + t.release_timeout_ms)}, fx}
  end

  defp normalize_bulb(t, fx, mac, rec, _now) do
    if stalled?(rec), do: send_desired(t, fx, mac), else: {t, fx}
  end

  # A desired state nobody is carrying: no job, no retry pending, not
  # landed, and no release answer still awaited.
  defp stalled?(%{desired: nil}), do: false

  defp stalled?(rec) do
    rec.attempt == nil and rec.retry_at == nil and not rec.landed and
      (rec.phase != :asked or rec.waited)
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp new_bulb(t, phase, base, dirty) do
    %{
      phase: phase,
      waited: false,
      due: nil,
      ask_every: t.release_timeout_ms,
      dirty: dirty,
      base: base,
      release: nil,
      queued: [],
      desired: nil,
      attempt: nil,
      landed: false,
      retry_at: nil,
      backoff: t.retry_ms,
      spoiled: false,
      unaired: nil
    }
  end

  defp phase_of(t, mac), do: if(MapSet.member?(t.held, mac), do: :held, else: :free)

  defp put(t, mac, rec), do: %{t | bulbs: Map.put(t.bulbs, mac, rec)}

  defp next(t), do: {t.seq + 1, %{t | seq: t.seq + 1}}

  defp answered(states, mac) do
    case Map.get(states, mac) do
      dps when is_map(dps) -> Commands.snapshot_dps(dps)
      _none -> nil
    end
  end

  # What the next command builds on: what is still owed, else the base.
  defp current(%{desired: %{dps: dps}}), do: dps
  defp current(%{base: base}), do: base || %{}

  defp command_desired(rec, {seq, request, settings, _origin}) do
    current = current(rec)
    entries = Commands.entries(request, settings, current)
    components = Commands.components(request, current)
    dps = current |> Map.merge(expected(entries)) |> Map.merge(components)
    %{desired(seq, dps, :command, nil) | requested: requested(rec.desired, entries)}
  end

  defp desired(seq, dps, kind, reply_to),
    do: %{seq: seq, dps: dps, requested: [], kind: kind, reply_to: reply_to}

  # What HA explicitly set since the last state that landed: the latest
  # value per DP, in order. An off drops the rest (it sets only DP1).
  defp requested(_prev, on: false), do: [on: false]

  # A mode set drops the other mode's values.
  defp requested(%{kind: :command, requested: prev}, entries) do
    keys = Keyword.keys(entries)
    mode = mode_of(entries)
    Enum.reject(prev, fn {key, _v} -> key in keys or other_mode?(key, mode) end) ++ entries
  end

  defp requested(_prev, entries), do: entries

  defp other_mode?(:colour, :white), do: true
  defp other_mode?(key, :colour) when key in [:temp, :brightness], do: true
  defp other_mode?(_key, _mode), do: false

  # The mode requested entries set, or imply by their values.
  defp mode_of(entries) do
    cond do
      Keyword.has_key?(entries, :mode) -> Keyword.get(entries, :mode)
      Keyword.has_key?(entries, :colour) -> :colour
      Keyword.has_key?(entries, :temp) or Keyword.has_key?(entries, :brightness) -> :white
      true -> nil
    end
  end

  # The full state, in the mode HA asked for, then whatever an HA command
  # set that it doesn't carry (in place of its own value for that DP): a
  # full state of unknown on/off is only a mode.
  defp frames(%{dps: dps, requested: requested}) do
    full = Commands.restore_entries(dps)

    full =
      case mode_of(requested) do
        nil ->
          full

        mode ->
          Enum.map(full, fn {key, v} -> if key == :mode, do: {:mode, mode}, else: {key, v} end)
      end

    missing = Commands.unconfirmed(requested, expected(full))
    keys = Keyword.keys(missing)
    Commands.split(Enum.reject(full, fn {key, _v} -> key in keys end) ++ missing)
  end

  # A command with nothing to send (a colour brightness in white mode)
  # still keeps its components.
  defp expected([]), do: %{}
  defp expected(entries), do: Commands.expected(entries)

  defp fold_queued(%{queued: []} = rec), do: rec

  defp fold_queued(rec) do
    desired = Enum.reduce(rec.queued, rec, &%{&2 | desired: command_desired(&2, &1)}).desired
    %{rec | queued: [], desired: desired}
  end

  defp send_desired(t, fx, mac) do
    {attempt, t} = next(t)
    rec = t.bulbs[mac]
    rec = %{rec | attempt: attempt, landed: false, retry_at: nil, spoiled: false}
    %{seq: seq, dps: dps} = rec.desired
    send = {:send, mac, attempt, seq, dps, frames(rec.desired), send_kind(rec.desired)}
    {put(t, mac, rec), [send | fx]}
  end

  defp send_kind(%{kind: :command, requested: []}), do: :let_go
  defp send_kind(%{kind: kind}), do: kind

  defp stale_restore?(t, mac) do
    case t.bulbs[mac] do
      %{phase: :asked} -> true
      %{queued: [_ | _]} -> true
      %{desired: %{kind: :command}} -> true
      _other -> t.taken[mac] == :commanded
    end
  end

  # A restore whose bulb is commanded (or restored) anew is over: it
  # counts as done, and what is left of it isn't sent (its state stays
  # the base).
  defp detach_restore(t, fx, mac) do
    case t.bulbs[mac] do
      %{desired: %{reply_to: reply_to}} = rec when reply_to != nil ->
        {rec, fx} = forget(rec, fx, mac)
        restore_done(put(t, mac, rec), fx, reply_to, mac, true)

      _other ->
        {t, fx}
    end
  end

  defp restore_done(t, fx, nil, _mac, _ok?), do: {t, fx}

  defp restore_done(t, fx, reply_to, mac, ok?) do
    case t.restores do
      %{^reply_to => entry} ->
        entry = %{
          entry
          | pending: MapSet.delete(entry.pending, mac),
            failed: if(ok?, do: entry.failed, else: [mac | entry.failed])
        }

        maybe_answer(%{t | restores: Map.put(t.restores, reply_to, entry)}, fx, reply_to)

      _gone ->
        {t, fx}
    end
  end

  defp maybe_answer(t, fx, reply_to) do
    case t.restores do
      %{^reply_to => %{pending: pending, failed: failed}} ->
        if MapSet.size(pending) == 0 do
          result = if failed == [], do: :ok, else: {:error, {:failed, Enum.sort(failed)}}
          {%{t | restores: Map.delete(t.restores, reply_to)}, [{:answer, reply_to, result} | fx]}
        else
          {t, fx}
        end

      _gone ->
        {t, fx}
    end
  end
end
