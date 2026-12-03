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
      and no state has been fully accepted since the owner stopped.
    * `desired`: the one full DP state (components included) still owed
      to it, `%{seq, dps, kind, reply_to}`: the latest HA command merged
      over the best-known base (`:command`), an owner's restore
      (`:restore`, answered to `reply_to`), or the pre-stream base
      restored by this module when nobody else will (`:own`).
    * `seq`s are stamped at receipt from one counter, so a bulb's
      commands are always merged in the order they were received; an
      `attempt` (from the same counter) names each job sent for it.
    * `queued`: commands received while the owner's answer is awaited
      (the first `release_timeout_ms` of an `:asked` bulb), then merged
      in order over the base: the kept pre-stream state, else the
      owner's answer (an older snapshot never replaces a kept state,
      which may hold a command received after it).

  A desired state stays owed until a job carrying all of its frames is
  accepted after the owner stopped, a newer one replaces it, the bulb
  leaves the mesh, or (for `:own` only) the owner holds the bulb again.
  A failed attempt is retried after `retry_ms`, doubling to
  `max_retry_ms`. An `:asked` bulb is asked again on the same backoff
  until the owner stops. A record is dropped once its bulb is `:free`,
  clean and owes nothing; its status reports stay ignored for
  `release_timeout_ms` more (`quiet?/3`).

  A restore is stale (acknowledged as done, never sent) when any HA
  command for the bulb was received since the stream took it
  (`snapshot/2`), whether or not a restore completed in between.

  ## Events

    * `{:overlay, %{held:, streaming:, owner:}, views}`: the owner's
      report; `views` holds the kept state of newly held bulbs.
    * `{:owner_down, owner}`: the owner process died.
    * `{:command, macs, request, settings, views}`: an HA command for
      `macs` (a bulb, or a group's members), `views` their kept states.
      When no bulb of it is involved the only effect is `:pass`.
    * `{:released, id, states}`: the owner's answer to release `id`.
    * `{:job, mac, attempt, :ok | :failed}`: every frame of the attempt
      was accepted, or not (failed, expired, dropped).
    * `{:restore, reply_to, states}` / `{:cancel_restore, reply_to}`.
    * `{:left_mesh, mac}` and `:tick` (due at `next_deadline/1`).

  ## Effects

    * `:pass`: admit the command as an ordinary one.
    * `{:release, id, macs}`: ask the owner to let `macs` go.
    * `{:send, mac, attempt, seq, dps}`: start (or replace) the bulb's
      job with `Commands.restore_batches(dps)`.
    * `{:cancel, mac, attempt}`: drop that attempt's job.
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
          | {:command, [mac()], Proto.LightCommandRequest.t(), Commands.settings(),
             %{mac() => dps() | nil}}
          | {:released, seq(), %{mac() => dps() | nil}}
          | {:job, mac(), seq(), :ok | :failed}
          | {:restore, reply_to(), %{mac() => dps() | nil}}
          | {:cancel_restore, reply_to()}
          | {:left_mesh, mac()}
          | :tick

  @type effect ::
          :pass
          | {:release, seq(), [mac()]}
          | {:send, mac(), seq(), seq(), dps()}
          | {:cancel, mac(), seq()}
          | {:answer, reply_to(), :ok | {:error, {:failed, [mac()]}}}

  @type desired :: %{seq: seq(), dps: dps(), kind: :command | :restore | :own, reply_to: term()}

  @type bulb :: %{
          phase: :held | :asked | :free,
          waited: boolean(),
          due: integer() | nil,
          ask_every: pos_integer(),
          dirty: boolean(),
          base: dps() | nil,
          queued: [{seq(), Proto.LightCommandRequest.t(), Commands.settings()}],
          desired: desired() | nil,
          attempt: seq() | nil,
          landed: boolean(),
          retry_at: integer() | nil,
          backoff: pos_integer()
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

  @doc "Whether something is outstanding for `mac`: an answer awaited, a job in flight or a retry."
  @spec obligation?(t(), mac()) :: boolean()
  def obligation?(%__MODULE__{bulbs: bulbs}, mac) do
    case bulbs[mac] do
      %{phase: :asked, due: due} when is_integer(due) -> true
      %{desired: %{}, attempt: a, retry_at: r} -> a != nil or r != nil
      _none -> false
    end
  end

  @doc "Whether the owner streams `mac` now (pushed with the effect \"Streaming\")."
  @spec streaming?(t(), mac()) :: boolean()
  def streaming?(%__MODULE__{streaming: streaming}, mac), do: MapSet.member?(streaming, mac)

  @doc "Whether `mac`'s status reports must stay out of its view (music mode, or may be)."
  @spec quiet?(t(), mac(), integer()) :: boolean()
  def quiet?(%__MODULE__{} = t, mac, now) do
    Map.has_key?(t.bulbs, mac) or
      case t.quiet do
        %{^mac => until} -> until > now
        _none -> false
      end
  end

  @doc "The bulbs with a record."
  @spec macs(t()) :: [mac()]
  def macs(%__MODULE__{bulbs: bulbs}), do: Map.keys(bulbs)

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

    {t, retake} =
      Enum.reduce(held, {t, []}, fn mac, {t, retake} ->
        mark? = MapSet.member?(entered, mac) or MapSet.member?(streaming, mac)
        hold(t, mac, mark?, Map.get(views, mac), retake)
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

  defp event(t, {:command, macs, request, settings, views}, now, fx) do
    {seq, t} = next(t)

    taken =
      Enum.reduce(macs, t.taken, fn mac, taken ->
        if Map.has_key?(taken, mac) or Map.has_key?(t.bulbs, mac),
          do: Map.put(taken, mac, :commanded),
          else: taken
      end)

    t = %{t | taken: taken}

    if involved?(t, macs) do
      cmd = {seq, request, settings}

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
            %{phase: :asked} -> stop(t, fx, mac, answered(states, mac))
            _other -> {t, fx}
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
        desired = %{seq: seq, dps: dps || %{}, kind: :restore, reply_to: reply_to}
        rec = %{rec | base: dps || rec.base, desired: desired}
        send_desired(put(t, mac, rec), fx, mac)
      end)

    maybe_answer(t, fx, reply_to)
  end

  defp event(t, {:cancel_restore, reply_to}, _now, fx) do
    t = %{t | restores: Map.delete(t.restores, reply_to)}

    Enum.reduce(t.bulbs, {t, fx}, fn
      {mac, %{desired: %{reply_to: ^reply_to}} = rec}, {t, fx} ->
        fx = if rec.attempt, do: [{:cancel, mac, rec.attempt} | fx], else: fx
        {put(t, mac, %{rec | desired: nil, attempt: nil, retry_at: nil}), fx}

      _other, acc ->
        acc
    end)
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
  defp hold(t, mac, mark?, view, retake) do
    case t.bulbs[mac] do
      nil ->
        t = %{t | taken: Map.put_new(t.taken, mac, :clean)}
        rec = new_bulb(t, :held, Commands.snapshot_dps(view), true)
        t = put(t, mac, rec)
        if t.taken[mac] == :commanded, do: {t, [mac | retake]}, else: {t, retake}

      %{phase: :free} = rec ->
        if t.taken[mac] == :commanded or match?(%{kind: :command}, rec.desired) do
          {put(t, mac, %{rec | dirty: true}), [mac | retake]}
        else
          desired = if match?(%{kind: :own}, rec.desired), do: nil, else: rec.desired
          rec = %{rec | phase: :held, dirty: true, desired: desired}
          rec = if desired, do: rec, else: %{rec | attempt: nil, retry_at: nil}
          {put(t, mac, rec), retake}
        end

      rec ->
        {put(t, mac, %{rec | dirty: rec.dirty or mark?}), retake}
    end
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
  # for `release_timeout_ms`; a repeated one (`waited?`) does not.
  defp ask(t, fx, [], _now, _waited?), do: {t, fx}

  defp ask(t, fx, macs, now, waited?) do
    {id, t} = next(t)

    t =
      Enum.reduce(macs, t, fn mac, t ->
        rec = t.bulbs[mac]

        every =
          if rec.phase == :asked and waited?,
            do: min(rec.ask_every * 2, t.max_retry_ms),
            else: t.release_timeout_ms

        waited = waited? and rec.phase != :held
        rec = %{rec | phase: :asked, waited: waited or rec.waited, due: now + every}
        put(t, mac, %{rec | ask_every: every})
      end)

    {%{t | releases: Map.put(t.releases, id, macs)}, [{:release, id, macs} | fx]}
  end

  # The owner stopped streaming `mac` (its answer, a report without it,
  # its death). What was sent meanwhile may have been overwritten by
  # music frames, so whatever is owed goes out again from here. The
  # owner's answer (its pre-stream snapshot) only fills a base not known
  # here: the kept one may hold a command received after that snapshot.
  defp stop(t, fx, mac, answered) do
    rec = t.bulbs[mac]
    rec = %{rec | phase: :free, due: nil, waited: false, base: rec.base || answered}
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
            backoff: t.retry_ms
        },
        else: %{rec | attempt: nil, landed: true, desired: %{desired | reply_to: nil}}

    restore_done(put(t, mac, rec), fx, desired.reply_to, mac, true)
  end

  defp job_outcome(t, fx, mac, %{desired: %{reply_to: reply_to}} = rec, :failed, _now)
       when reply_to != nil do
    rec = %{rec | desired: nil, attempt: nil}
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

    live = for {mac, %{phase: :asked}} <- t.bulbs, do: mac
    releases = Map.filter(t.releases, fn {_id, macs} -> Enum.any?(macs, &(&1 in live)) end)
    quiet = Map.filter(t.quiet, fn {_mac, until} -> until > now end)
    {%{t | releases: releases, quiet: quiet}, fx}
  end

  defp normalize_bulb({t, fx}, mac, now),
    do: normalize_bulb(t, fx, mac, t.bulbs[mac], now)

  defp normalize_bulb(t, fx, mac, %{phase: :free, desired: nil, dirty: true} = rec, _now) do
    {seq, t} = next(t)
    desired = %{seq: seq, dps: rec.base || %{}, kind: :own, reply_to: nil}
    send_desired(put(t, mac, %{rec | desired: desired}), fx, mac)
  end

  defp normalize_bulb(t, fx, mac, %{phase: :free, desired: nil}, now) do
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
      queued: [],
      desired: nil,
      attempt: nil,
      landed: false,
      retry_at: nil,
      backoff: t.retry_ms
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

  defp command_desired(rec, {seq, request, settings}) do
    current = current(rec)
    set = expected(Commands.entries(request, settings, current))
    components = Commands.components(request, current)
    dps = current |> Map.merge(set) |> Map.merge(components)
    %{seq: seq, dps: dps, kind: :command, reply_to: nil}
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
    rec = %{rec | attempt: attempt, landed: false, retry_at: nil}
    %{seq: seq, dps: dps} = rec.desired
    {put(t, mac, rec), [{:send, mac, attempt, seq, dps} | fx]}
  end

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
        fx = if rec.attempt, do: [{:cancel, mac, rec.attempt} | fx], else: fx
        t = put(t, mac, %{rec | desired: nil, attempt: nil, retry_at: nil})
        restore_done(t, fx, reply_to, mac, true)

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
