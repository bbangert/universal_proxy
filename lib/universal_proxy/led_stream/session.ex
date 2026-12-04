defmodule UniversalProxy.LedStream.Session do
  @moduledoc """
  The stream session state machine: when to snapshot the bulbs, when to
  start and stop streaming, and when to restore them.

      :idle ──frame──► :entering ──snapshot taken, persisted──► :streaming
        ▲                 │ (failure or stream end: back to :idle,     │
        │                 ▼  no new entry for retry_ms)                │ E1.31 terminated,
        └──restore confirmed── :restoring ◄────────────────────────────┘ or silence_ms
                               │   ▲
                               └───┘ a frame resumes :streaming (same snapshot;
                                     never one from recover/4)

  `handle/3` takes an event and `now` (integer ms, monotonic) and
  returns the new session and a list of **effects** for the caller (the
  Hub) to carry out **in order**. Nothing here does I/O or allocates
  sequence numbers. Requests carry an id (`next_id`, shared by snapshot,
  persist and restore requests, strictly increasing in emission order;
  a retried request gets a new id) and their answers must echo it: an
  answer to a request the session no longer waits for is ignored, so
  the caller may answer asynchronously. Effects:

    * `{:snapshot, id, dests}`: snapshot the bulbs behind `dests`; answer
      `{:snapshot_taken, id, snapshot}` or `{:snapshot_failed, id, reason}`.
    * `{:persist, id, snapshot}`: write the snapshot durably; answer
      `{:persisted, id}` or `{:persist_failed, id, reason}`. A failed
      persist outside entry is retried after `retry_ms`, doubling per
      consecutive failure up to `max_holdoff_ms`.
    * `:clear_snapshot`: delete the durable snapshot.
    * `{:start_sending, dests}`: (re)start sending to `dests`
      (`Scheduler.restart/2`: every dest re-enters music mode; the rate
      caps carry over, so restarts never raise the frame rate).
    * `{:put, [{dest, rgb}]}`: colours to queue (playout, then scheduler).
    * `{:exclude, dests}`: take `dests` out of the running scheduler.
    * `:stop_sending`: stop sending and forget queued colours
      (`Scheduler.reset/1`).
    * `{:restore, id, snapshot}`: restore the bulbs; answer
      `{:restore_confirmed, id}` or `{:restore_failed, id, reason}`.
    * `{:restore_released, id, %{mac => state}}`: restore bulbs an HA
      command let go with the one it named (the rest of a released group,
      see `release/3`); answer `{:restore_confirmed, id}` or
      `{:restore_failed, id, reason}` like a restore. They stay in the
      snapshot until confirmed, so a crash meanwhile still restores them.
      A failed one is retried after `retry_ms`, doubling per failure up
      to `max_holdoff_ms`.
    * `{:cancel_restore, id}`: drop the restore (or released-bulb restore)
      in progress (unanswered).

  A **snapshot** is `%{bulbs: %{mac => state}, dests: %{dest => [mac]}}`:
  each bulb's pre-stream state (opaque here) and which bulbs each dest
  reaches (a bulb dest one, a group its members, `:broadcast` all). It
  must hold a `bulbs` entry (a `nil` state will do) for every mac in
  `dests`: a dest with a mac missing from `bulbs` counts as released.

  Rules:

    * The snapshot is persisted before the first music frame, cleared
      only after the restore is confirmed (or when entry fails, before
      anything was sent). `recover/4` (boot, or the Hub restarting with a
      persisted snapshot) enters `:restoring` and only restores: frames
      never resume `:streaming` against that snapshot (a group's members
      may have changed since), and the first frame after the restore
      snapshots afresh. So does a stream that ended with the mesh down,
      or whose mesh went down before its restore was confirmed (a mesh
      cleared and uploaded again may group the bulbs differently).
    * The stream ends on `:terminated` (the caller decides when a source
      has terminated: see `SourceArbiter`) or when no frame arrived for
      `silence_ms` (default 2 500). The restore then waits
      `restore_grace_ms` (default 1 000), and at least
      `restore_interval_ms` (default 5 000) after the previous restore
      was issued: a frame meanwhile resumes streaming with no radio
      traffic at all. A sender toggling stream end and data therefore
      causes at most one restore per `restore_interval_ms`, and since
      the scheduler's caps survive restarts, never more than its frame
      rate.
    * **Hold-off.** A session that ends holds off the next entry: for
      `holdoff_ms` (default 2 000) once it ran its course (restore
      confirmed, or nothing left to restore, an HA command having taken
      every bulb included), for `retry_ms` (default 5 000) when entry
      failed or the stream ended during entry. A short session (under
      `max_holdoff_ms`) that started within `max_holdoff_ms` of the
      previous hold-off doubles the previous hold-off instead (up to
      `max_holdoff_ms`, default 60 000); a session that lasted
      `max_holdoff_ms` or more is not churn and starts over. So a source
      that keeps starting and stopping short streams soon costs at most
      one snapshot, persist, clear and restore per `max_holdoff_ms` (plus
      the session itself), bounding flash writes and visible flapping.
      Frames during a hold-off are not dropped for good: the latest one
      is kept and, if it is still recent (within `silence_ms`) when the
      hold-off ends, it starts the session then (`next_tick_at/1` names
      that time; `holdoff_until/2` reports it). A lone frame older than
      that is dropped: the session would only restore again. So is the
      held frame on `:terminated` (its stream ended), mesh down, or an HA
      command (`release/3`, which it predates); a newer frame replaces
      it.
    * A failed persist outside entry is retried after `retry_ms`, doubling
      per consecutive failure up to `max_holdoff_ms`.
    * Mesh down: frames are dropped (no `{:put, _}`), nothing is sent;
      mesh up: sending restarts, so every dest re-enters music mode. A
      frame doesn't start a session while the mesh is down. A restore
      waits for the mesh. Only edges count: a repeated `:mesh_up` or
      `:mesh_down` is a no-op.
    * `release/3` (an HA command wins): every dest that reaches one of
      the macs leaves the stream until the session ends (a group member
      releases the whole group, v1).
    * `next_tick_at/1` says when a `:tick` is due; it is `nil` when only
      another event (a frame, the mesh coming up, an answer) can make
      progress, and a tick at the time it names always makes progress.

  Pure: no process.
  """

  alias UniversalProxy.TuyaBeaconMesh.Lights

  @type mac :: String.t()
  @type dest :: Lights.stream_dest()
  @type rgb :: {byte(), byte(), byte()}
  @type snapshot :: %{bulbs: %{mac() => term()}, dests: %{dest() => [mac()]}}
  @type phase :: :idle | :entering | :streaming | :restoring
  @type id :: pos_integer()

  @type event ::
          {:frame, [{dest(), rgb()}]}
          | :terminated
          | :tick
          | :mesh_up
          | :mesh_down
          | {:snapshot_taken, id(), snapshot()}
          | {:snapshot_failed, id(), term()}
          | {:persisted, id()}
          | {:persist_failed, id(), term()}
          | {:restore_confirmed, id()}
          | {:restore_failed, id(), term()}

  @type effect ::
          {:snapshot, id(), [dest()]}
          | {:persist, id(), snapshot()}
          | :clear_snapshot
          | {:start_sending, [dest()]}
          | {:put, [{dest(), rgb()}]}
          | {:exclude, [dest()]}
          | :stop_sending
          | {:restore, id(), snapshot()}
          | {:restore_released, id(), %{mac() => term()}}
          | {:cancel_restore, id()}

  @typep side :: %{
           id: id() | nil,
           macs: [mac()],
           retry_at: integer() | nil,
           backoff: pos_integer()
         }

  @type t :: %__MODULE__{
          phase: phase(),
          dests: [dest()],
          mesh_up?: boolean(),
          silence_ms: pos_integer(),
          retry_ms: pos_integer(),
          restore_grace_ms: non_neg_integer(),
          restore_interval_ms: non_neg_integer(),
          snapshot: snapshot() | nil,
          active: [dest()],
          active_set: MapSet.t(dest()),
          last_frame_at: integer() | nil,
          retry_at: integer() | nil,
          entry: nil | map(),
          restore: nil | %{id: id() | nil, issued?: boolean(), not_before: integer()},
          last_restore_at: integer() | nil,
          persist: nil | %{id: id(), retry_at: integer() | nil, backoff: pos_integer()},
          side: [side()],
          side_hold: %{mac() => %{not_before: integer(), backoff: pos_integer()}},
          holdoff_ms: pos_integer(),
          max_holdoff_ms: pos_integer(),
          holdoff: pos_integer() | nil,
          entered_at: integer() | nil,
          ended_at: integer() | nil,
          deferred: nil | {[{dest(), rgb()}], integer()},
          restore_only?: boolean(),
          next_id: id()
        }

  defstruct phase: :idle,
            dests: [],
            mesh_up?: false,
            silence_ms: 2_500,
            retry_ms: 5_000,
            restore_grace_ms: 1_000,
            restore_interval_ms: 5_000,
            snapshot: nil,
            active: [],
            active_set: MapSet.new(),
            last_frame_at: nil,
            retry_at: nil,
            entry: nil,
            restore: nil,
            last_restore_at: nil,
            persist: nil,
            side: [],
            side_hold: %{},
            holdoff_ms: 2_000,
            max_holdoff_ms: 60_000,
            holdoff: nil,
            entered_at: nil,
            ended_at: nil,
            deferred: nil,
            restore_only?: false,
            next_id: 1

  @timers [
    silence_ms: :pos,
    retry_ms: :pos,
    restore_grace_ms: :non_neg,
    restore_interval_ms: :non_neg,
    holdoff_ms: :pos,
    max_holdoff_ms: :pos
  ]

  @doc """
  An idle session for `dests` (what a stream snapshots). `opts`:
  `silence_ms` (default 2 500), `retry_ms` (5 000), `restore_grace_ms`
  (1 000), `restore_interval_ms` (5 000), `holdoff_ms` (2 000),
  `max_holdoff_ms` (60 000), `mesh_up?` (false).
  `{:error, {:bad_option, key}}` on a bad value; `holdoff_ms` and
  `retry_ms` may not exceed `max_holdoff_ms` (the cap of every backoff),
  else `{:error, {:bad_option, :max_holdoff_ms}}`.
  """
  @spec new([dest()], keyword()) :: {:ok, t()} | {:error, {:bad_option, atom()}}
  def new(dests, opts \\ []) when is_list(dests) and is_list(opts) do
    Enum.reduce_while(@timers, {:ok, %__MODULE__{dests: Enum.uniq(dests)}}, fn {key, kind},
                                                                               {:ok, s} ->
      value = Keyword.get(opts, key, Map.fetch!(s, key))

      if is_integer(value) and (value > 0 or (kind == :non_neg and value == 0)),
        do: {:cont, {:ok, Map.put(s, key, value)}},
        else: {:halt, {:error, {:bad_option, key}}}
    end)
    |> case do
      {:ok, %{max_holdoff_ms: max} = s} when s.holdoff_ms <= max and s.retry_ms <= max ->
        {:ok, %{s | mesh_up?: Keyword.get(opts, :mesh_up?, false) == true}}

      {:ok, _s} ->
        {:error, {:bad_option, :max_holdoff_ms}}

      error ->
        error
    end
  end

  @doc """
  Boot recovery at `now` with a persisted `snapshot`: `:restoring`,
  restoring at once if `mesh_up?` (else when the mesh comes up). Frames
  never resume streaming against `snapshot`: the mesh (a group's
  members) may have changed since it was taken, so it is only restored,
  and the first frame after that snapshots afresh. A snapshot
  with no bulbs left is just cleared. `{:error, :bad_snapshot}` for a
  term that isn't a snapshot.

  `opts` are `new/2`'s plus `last_restore_at` (when a restore was last
  issued, by an earlier session; a time after `now` counts as `now`):
  the restore then waits `restore_interval_ms` after it, so a Hub that
  keeps restarting doesn't restore any faster than one that runs.
  """
  @spec recover(term(), [dest()], integer(), keyword()) ::
          {:ok, t(), [effect()]} | {:error, :bad_snapshot | {:bad_option, atom()}}
  def recover(snapshot, dests, now, opts \\ []) do
    with true <- valid_snapshot?(snapshot) || {:error, :bad_snapshot},
         {:ok, s} <- new(dests, opts) do
      if snapshot.bulbs == %{} do
        {:ok, s, [:clear_snapshot]}
      else
        last = Keyword.get(opts, :last_restore_at)
        s = %{s | last_restore_at: if(is_integer(last), do: min(last, now))}
        s = put_snapshot(%{s | phase: :restoring, restore_only?: true}, snapshot)
        {s, effects} = begin_restore(s, now, spaced(s, now), [])
        {:ok, s, effects}
      end
    end
  end

  @doc """
  An idle session `new` (new dests or options) that keeps the hold-off
  of the idle session `old` it replaces: when the next entry may start,
  the churn that doubles it, and when the last restore was issued. A
  frame held from the hold-off is not kept: it was mapped for `old`'s
  dests (the stream's next frame is held again). Either one not idle:
  `new` as it is.
  """
  @spec carry_over(t(), t()) :: t()
  def carry_over(%__MODULE__{phase: :idle} = new, %__MODULE__{phase: :idle} = old) do
    %{
      new
      | retry_at: old.retry_at,
        holdoff: old.holdoff,
        entered_at: old.entered_at,
        ended_at: old.ended_at,
        last_restore_at: old.last_restore_at
    }
  end

  def carry_over(%__MODULE__{} = new, %__MODULE__{}), do: new

  @doc "The current phase."
  @spec phase(t()) :: phase()
  def phase(%__MODULE__{phase: phase}), do: phase

  @doc "The snapshot held (persisted, or being persisted), or `nil`."
  @spec snapshot(t()) :: snapshot() | nil
  def snapshot(%__MODULE__{snapshot: snapshot}), do: snapshot

  @doc "Whether frames are being sent: streaming with the mesh up."
  @spec sending?(t()) :: boolean()
  def sending?(%__MODULE__{phase: :streaming, mesh_up?: up?}), do: up?
  def sending?(%__MODULE__{}), do: false

  @doc """
  The dests still streamed: in the snapshot and not released (the
  configured dests in order, then any others the snapshot holds).
  """
  @spec active_dests(t()) :: [dest()]
  def active_dests(%__MODULE__{active: active}), do: active

  @doc """
  When the caller should next send `:tick`, or `nil` (see the
  moduledoc).
  """
  @spec next_tick_at(t()) :: integer() | nil
  def next_tick_at(%__MODULE__{} = s) do
    [silence_at(s), persist_retry_at(s), restore_at(s), side_at(s), deferred_at(s)]
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

  defp side_at(%{phase: :streaming, mesh_up?: true, side: side}) do
    side
    |> Enum.map(& &1.retry_at)
    |> Enum.filter(&is_integer/1)
    |> Enum.min(fn -> nil end)
  end

  defp side_at(_s), do: nil

  defp deferred_at(%{phase: :idle, deferred: {_mapped, _at}, retry_at: at}) when is_integer(at),
    do: at

  defp deferred_at(_s), do: nil

  @doc """
  Until when a new session is held off (see "Hold-off" in the
  moduledoc), or `nil` when a frame at `now` would start one.
  """
  @spec holdoff_until(t(), integer()) :: integer() | nil
  def holdoff_until(%__MODULE__{phase: :idle, retry_at: at}, now)
      when is_integer(at) and now < at,
      do: at

  def holdoff_until(%__MODULE__{}, _now), do: nil

  defp silence_at(%{phase: phase, last_frame_at: at, silence_ms: silence})
       when phase in [:entering, :streaming] and is_integer(at),
       do: at + silence

  defp silence_at(_s), do: nil

  defp persist_retry_at(%{persist: %{retry_at: at}}), do: at
  defp persist_retry_at(_s), do: nil

  defp restore_at(%{
         phase: :restoring,
         mesh_up?: true,
         restore: %{issued?: false, not_before: at}
       }),
       do: at

  defp restore_at(_s), do: nil

  @doc """
  Whether `term` is shaped like a snapshot: `bulbs` maps MAC strings to
  states, `dests` maps dests to lists of MAC strings. A stored term from
  another build that isn't is never acted on. States are opaque here:
  the back end validates its own (the Tuya one skips a state that isn't
  a DP map).
  """
  @spec valid_snapshot?(term()) :: boolean()
  def valid_snapshot?(%{bulbs: bulbs, dests: dests}) when is_map(bulbs) and is_map(dests) do
    Enum.all?(bulbs, fn {mac, _state} -> is_binary(mac) end) and
      Enum.all?(dests, fn {dest, macs} -> valid_dest?(dest) and macs?(macs) end)
  end

  def valid_snapshot?(_term), do: false

  @doc """
  The usable part of a stored term that fails `valid_snapshot?/1`: the
  bulbs keyed by a MAC string and the dests that are valid with only MAC
  strings for members. A dest with any other member is dropped whole:
  that member is a bulb nothing can restore, and streaming the dest
  again would put it in music mode with no snapshot. Restoring the rest
  is safe (a bulb no dest reaches any more is still restored, and never
  streamed: a recovered snapshot is only restored).
  `{:ok, snapshot, dropped}`, where
  `dropped` lists what was left out (`%{bulbs: [key], dests: [dest]}`),
  or `:error` for a term with no `bulbs`/`dests` maps at all.
  """
  @spec salvage_snapshot(term()) ::
          {:ok, snapshot(), %{bulbs: [term()], dests: [term()]}} | :error
  def salvage_snapshot(%{bulbs: bulbs, dests: dests}) when is_map(bulbs) and is_map(dests) do
    {good_bulbs, bad_bulbs} = Enum.split_with(bulbs, fn {mac, _state} -> is_binary(mac) end)

    {good_dests, bad_dests} =
      Enum.split_with(dests, fn {dest, macs} -> valid_dest?(dest) and macs?(macs) end)

    dests = Map.new(good_dests)

    dropped = %{
      bulbs: Enum.map(bad_bulbs, &elem(&1, 0)),
      dests: Enum.map(bad_dests, &elem(&1, 0))
    }

    {:ok, %{bulbs: Map.new(good_bulbs), dests: dests}, dropped}
  end

  def salvage_snapshot(_term), do: :error

  # A proper list of MAC strings (a stored term may be anything).
  defp macs?([]), do: true
  defp macs?([mac | rest]) when is_binary(mac), do: macs?(rest)
  defp macs?(_other), do: false

  defp valid_dest?(:broadcast), do: true
  defp valid_dest?({:node, who}), do: is_binary(who)
  defp valid_dest?({:group, id}), do: is_binary(id) or (is_integer(id) and id in 0..255)
  defp valid_dest?(_dest), do: false

  @doc "Applies `event` at `now`; see the moduledoc."
  @spec handle(t(), event(), integer()) :: {t(), [effect()]}
  # Only edges matter: a repeated mesh_up/mesh_down is a no-op.
  def handle(%__MODULE__{mesh_up?: false} = s, :mesh_down, _now), do: {s, []}
  def handle(%__MODULE__{mesh_up?: true} = s, :mesh_up, _now), do: {s, []}
  def handle(%__MODULE__{} = s, :mesh_down, _now), do: mesh(%{s | mesh_up?: false}, :down, nil)
  def handle(%__MODULE__{} = s, :mesh_up, now), do: mesh(%{s | mesh_up?: true}, :up, now)

  def handle(%__MODULE__{persist: %{id: id}} = s, {:persisted, id}, _now),
    do: {%{s | persist: nil}, []}

  def handle(%__MODULE__{persist: %{id: id} = p} = s, {:persist_failed, id, _reason}, now) do
    backoff = min(p.backoff * 2, s.max_holdoff_ms)
    {%{s | persist: %{p | retry_at: now + p.backoff, backoff: backoff}}, []}
  end

  # The stream may end on this tick (clearing the snapshot): only a
  # snapshot that survives it is worth re-persisting.
  def handle(%__MODULE__{phase: phase} = s, :tick, now) when phase in [:streaming, :restoring] do
    {s, effects} = tick(s, now)
    {s, more} = retry_persist(s, now)
    {s, side} = issue_side(s, now)
    {s, effects ++ more ++ side}
  end

  def handle(%__MODULE__{phase: :idle} = s, event, now), do: idle(s, event, now)
  def handle(%__MODULE__{phase: :entering} = s, event, now), do: entering(s, event, now)
  def handle(%__MODULE__{phase: :streaming} = s, event, now), do: streaming(s, event, now)
  def handle(%__MODULE__{phase: :restoring} = s, event, now), do: restoring(s, event, now)

  @doc """
  An HA command for `macs` wins over the stream. Returns the snapshot
  states the caller must merge the command over (and send for the other
  bulbs), the new session and effects.

    * `:streaming`: every dest reaching one of `macs` is excluded until
      the session ends. The reply holds the commanded bulbs' states;
      they leave the snapshot, which is persisted again. Every other bulb
      those dests reach that no remaining dest covers (the rest of a
      released group) is restored here (`{:restore_released, id,
      states}`, retried after `retry_ms` on failure, doubling up to
      `max_holdoff_ms`) and stays in the snapshot until that restore is
      confirmed, so it is restored even if the caller or this process
      dies first. A released-bulb restore still carrying a commanded bulb
      is cancelled and issued again without it.
    * `:restoring`: the same dests are released and the commanded bulbs
      leave the snapshot (the reply holds them); the rest of their groups
      stays in it, for the session's restore. A restore already issued
      still carries the commanded bulbs' old state, so it is cancelled
      and issued again without them (or, with no bulbs left, the session
      ends). A frame resuming the stream before the restore restores the
      bulbs no active dest covers (`{:restore_released, …}`), so none is
      left frozen in music mode.
    * `:entering`: nothing was sent yet, so the reply is empty; the
      release still applies once streaming starts.
    * `:idle`: nothing to do.
  """
  @spec release(t(), [mac()], integer()) :: {%{mac() => term()}, t(), [effect()]}
  # A frame held from a hold-off predates the command: never replayed
  # over it.
  def release(%__MODULE__{phase: :idle} = s, _macs, _now), do: {%{}, %{s | deferred: nil}, []}

  def release(%__MODULE__{phase: :entering, entry: entry} = s, macs, _now) do
    released = MapSet.union(entry.released, MapSet.new(macs))
    s = %{s | entry: %{entry | released: released}}

    case entry.stage do
      :snapshot ->
        {%{}, s, []}

      :persist ->
        {_states, snapshot, _dests, _} = apply_release(s.snapshot, released, :drop_collateral)
        {id, s} = take_id(s)
        s = put_snapshot(%{s | entry: %{s.entry | id: id}}, snapshot)
        {%{}, s, [{:persist, id, snapshot}]}
    end
  end

  def release(%__MODULE__{phase: :streaming, snapshot: snapshot} = s, macs, now) do
    case apply_release(snapshot, MapSet.new(macs), :keep_collateral) do
      {states, ^snapshot, [], _collateral} ->
        {states, s, []}

      {states, snapshot, dests, collateral} ->
        excluded = if dests == [], do: [], else: [{:exclude, dests}]
        {s, persist} = persist(put_snapshot(s, snapshot))
        {s, side} = release_side(s, Map.keys(states), collateral, now)
        {states, s, excluded ++ persist ++ side}
    end
  end

  def release(%__MODULE__{phase: :restoring, snapshot: snapshot} = s, macs, now) do
    case apply_release(snapshot, MapSet.new(macs), :keep_collateral) do
      {states, ^snapshot, _dests, _collateral} ->
        {states, s, []}

      {states, snapshot, _dests, _collateral} ->
        cancel = if s.restore.issued?, do: [{:cancel_restore, s.restore.id}], else: []
        {states, s, effects} = restoring_release(s, snapshot, states, now)
        {states, s, cancel ++ effects}
    end
  end

  defp restoring_release(s, %{bulbs: bulbs}, states, now) when bulbs == %{},
    do: {states, finish_session(s, now), [:clear_snapshot]}

  defp restoring_release(%{restore: restore} = s, snapshot, states, now) do
    {s, persist} = persist(put_snapshot(s, snapshot))

    if restore.issued? do
      # HA's command is trusted: re-issue at once, no grace.
      {s, effects} = begin_restore(%{s | last_restore_at: nil}, now, now, persist)
      {states, s, effects}
    else
      {states, s, persist}
    end
  end

  # -- phases -----------------------------------------------------------

  defp idle(%{mesh_up?: true} = s, {:frame, [_ | _] = mapped}, now) do
    if s.retry_at == nil or now >= s.retry_at,
      do: enter(s, mapped, now, now),
      else: {%{s | deferred: {mapped, now}}, []}
  end

  # The hold-off is over: a frame kept from it starts the session if the
  # stream it came from may still be running.
  defp idle(%{mesh_up?: true, deferred: {mapped, at}} = s, :tick, now)
       when is_integer(s.retry_at) and now >= s.retry_at do
    if now - at < s.silence_ms,
      do: enter(s, mapped, at, now),
      else: {%{s | deferred: nil}, []}
  end

  # The stream a held frame came from has ended.
  defp idle(s, :terminated, _now), do: {%{s | deferred: nil}, []}

  defp idle(s, _event, _now), do: {s, []}

  defp enter(s, mapped, frame_at, now) do
    {id, s} = take_id(s)
    entry = %{stage: :snapshot, id: id, pending: Map.new(mapped), released: MapSet.new()}

    s = %{
      s
      | phase: :entering,
        entry: entry,
        last_frame_at: frame_at,
        retry_at: nil,
        deferred: nil,
        entered_at: now
    }

    {s, [{:snapshot, id, s.dests}]}
  end

  # A frame while the mesh is down still counts as stream activity, but
  # is dropped like any other mesh-down frame.
  defp entering(%{mesh_up?: false} = s, {:frame, _mapped}, now),
    do: {%{s | last_frame_at: now}, []}

  defp entering(s, {:frame, mapped}, now) do
    entry = %{s.entry | pending: Map.merge(s.entry.pending, Map.new(mapped))}
    {%{s | entry: entry, last_frame_at: now}, []}
  end

  defp entering(
         %{entry: %{stage: :snapshot, id: id} = entry} = s,
         {:snapshot_taken, id, snap},
         now
       ) do
    if valid_snapshot?(snap) do
      {_states, snap, _dests, _} = apply_release(snap, entry.released, :drop_collateral)
      {pid, s} = take_id(s)
      s = put_snapshot(%{s | entry: %{entry | stage: :persist, id: pid}}, snap)
      {s, [{:persist, pid, snap}]}
    else
      fail_entry(s, now, [])
    end
  end

  defp entering(%{entry: %{stage: :snapshot, id: id}} = s, {:snapshot_failed, id, _reason}, now),
    do: fail_entry(s, now, [])

  defp entering(%{entry: %{stage: :persist, id: id} = entry} = s, {:persisted, id}, _now) do
    s = %{s | phase: :streaming, entry: nil}
    {s, start_effects(s, Map.to_list(entry.pending))}
  end

  defp entering(%{entry: %{stage: :persist, id: id}} = s, {:persist_failed, id, _reason}, now),
    do: fail_entry(s, now, [:clear_snapshot])

  defp entering(s, :terminated, now), do: abandon_entry(s, now)

  defp entering(s, :tick, now) do
    if silent?(s, now), do: abandon_entry(s, now), else: {s, []}
  end

  defp entering(s, _event, _now), do: {s, []}

  defp streaming(s, {:frame, mapped}, now) do
    s = %{s | last_frame_at: now}
    {s, put_effects(s, mapped)}
  end

  defp streaming(s, :terminated, now), do: end_stream(s, now)

  defp streaming(s, {:restore_confirmed, id}, _now) do
    case pop_side(s, id) do
      {nil, s} ->
        {s, []}

      {%{macs: macs}, s} ->
        bulbs = Map.drop(s.snapshot.bulbs, macs)

        if map_size(bulbs) == map_size(s.snapshot.bulbs),
          do: {s, []},
          else: persist(put_snapshot(s, %{s.snapshot | bulbs: bulbs}))
    end
  end

  defp streaming(s, {:restore_failed, id, _reason}, now) do
    case pop_side(s, id) do
      {nil, s} ->
        {s, []}

      {side, s} ->
        side = %{
          side
          | id: nil,
            retry_at: now + side.backoff,
            backoff: min(side.backoff * 2, s.max_holdoff_ms)
        }

        {%{s | side: s.side ++ [side]}, []}
    end
  end

  defp streaming(s, _event, _now), do: {s, []}

  defp restoring(%{restore: %{id: id}} = s, {:restore_confirmed, id}, now),
    do: {finish_session(s, now), [:clear_snapshot]}

  defp restoring(%{restore: %{id: id} = restore} = s, {:restore_failed, id, _reason}, now),
    do: {%{s | restore: %{restore | id: nil, issued?: false, not_before: retry_at(s, now)}}, []}

  # A recovered snapshot, or one the mesh went down under (its groups may
  # have changed meanwhile), is restored, never resumed.
  defp restoring(%{restore_only?: true} = s, {:frame, _mapped}, _now), do: {s, []}

  # Bulbs no active dest covers (the rest of a group released while
  # restoring) get their own restore: streaming won't touch them again.

  defp restoring(%{restore: restore} = s, {:frame, mapped}, now) do
    cancel = if restore.issued?, do: [{:cancel_restore, restore.id}], else: []
    s = %{s | phase: :streaming, restore: nil, last_frame_at: now}

    s =
      case uncovered(s) do
        [] -> s
        macs -> %{s | side: [side_entry(s, macs, now)]}
      end

    {s, side} = issue_side(s, now)
    {s, cancel ++ start_effects(s, mapped) ++ side}
  end

  defp restoring(s, _event, _now), do: {s, []}

  defp tick(%{phase: :streaming} = s, now) do
    if silent?(s, now), do: end_stream(s, now), else: {s, []}
  end

  defp tick(%{phase: :restoring} = s, now), do: maybe_issue(s, now, [])

  # -- transitions ------------------------------------------------------

  defp mesh(%{phase: :streaming} = s, :down, _now), do: {s, [:stop_sending]}

  # As :stop_sending forgets queued colours, so does entry: only frames
  # from after the mesh came back are sent.
  defp mesh(%{phase: :entering, entry: entry} = s, :down, _now),
    do: {%{s | entry: %{entry | pending: %{}}}, []}

  defp mesh(%{phase: :streaming} = s, :up, now) do
    {s, side} = issue_side(s, now)
    {s, [{:start_sending, s.active} | side]}
  end

  defp mesh(%{phase: :restoring} = s, :up, now), do: maybe_issue(s, now, [])
  defp mesh(%{phase: :restoring} = s, :down, _now), do: {%{s | restore_only?: true}, []}
  defp mesh(%{phase: :idle} = s, :down, _now), do: {%{s | deferred: nil}, []}
  defp mesh(s, _change, _now), do: {s, []}

  defp start_effects(%{mesh_up?: false}, _mapped), do: []
  defp start_effects(s, mapped), do: [{:start_sending, s.active} | put_effects(s, mapped)]

  defp put_effects(%{mesh_up?: false}, _mapped), do: []

  defp put_effects(%{active_set: active}, mapped) do
    case Enum.filter(mapped, fn {dest, _rgb} -> MapSet.member?(active, dest) end) do
      [] -> []
      kept -> [{:put, kept}]
    end
  end

  defp fail_entry(s, now, effects) do
    s = hold_off(%{s | phase: :idle, entry: nil, last_frame_at: nil}, now, s.retry_ms)
    {clear_held(s), effects}
  end

  defp abandon_entry(%{entry: %{stage: stage}} = s, now),
    do: fail_entry(s, now, if(stage == :persist, do: [:clear_snapshot], else: []))

  defp end_stream(%{snapshot: %{bulbs: bulbs}} = s, now) when bulbs == %{},
    do: {finish_session(s, now), [:stop_sending | cancel_side(s)] ++ [:clear_snapshot]}

  # Released bulbs still awaiting their own restore are in the snapshot:
  # the session's restore covers them. Their restores' schedule is kept
  # for a resume in the grace (see `side_entry/3`).
  defp end_stream(s, now) do
    not_before = spaced(s, now + s.restore_grace_ms)
    effects = [:stop_sending | cancel_side(s)]

    s = %{
      s
      | phase: :restoring,
        side: [],
        side_hold: hold_side(s, now),
        restore_only?: s.restore_only? or not s.mesh_up?
    }

    begin_restore(s, now, not_before, effects)
  end

  # Per bulb, when its released-bulb restore may go again and with what
  # backoff: a waiting one keeps its time; one out (cancelled now) counts
  # as failed, so a stream flapping in and out of the grace never issues
  # a restore per flap.
  defp hold_side(s, now) do
    Enum.reduce(s.side, s.side_hold, fn entry, hold ->
      held =
        case entry do
          %{id: nil, retry_at: at} when is_integer(at) ->
            %{not_before: at, backoff: entry.backoff}

          _out ->
            %{
              not_before: now + entry.backoff,
              backoff: min(entry.backoff * 2, s.max_holdoff_ms)
            }
        end

      Enum.reduce(entry.macs, hold, &Map.put(&2, &1, held))
    end)
  end

  # -- released bulbs ---------------------------------------------------

  # Entries carrying a commanded bulb are cancelled and go again at once
  # without it (keeping their backoff); others keep their schedule.
  defp release_side(s, commanded, collateral, now) do
    {cancels, side} =
      Enum.reduce(s.side, {[], []}, fn entry, {cancels, kept} ->
        if Enum.any?(entry.macs, &(&1 in commanded)) do
          cancels = if entry.id, do: [{:cancel_restore, entry.id} | cancels], else: cancels
          left = entry.macs -- commanded

          kept =
            if left == [], do: kept, else: [%{entry | id: nil, macs: left, retry_at: now} | kept]

          {cancels, kept}
        else
          {cancels, [entry | kept]}
        end
      end)

    new = if collateral == [], do: [], else: [side_entry(s, collateral, now)]
    {s, issued} = issue_side(%{s | side: Enum.reverse(side) ++ new}, now)
    {s, Enum.reverse(cancels) ++ issued}
  end

  # Bulbs whose restore was held over a stream end keep its schedule.
  defp side_entry(s, macs, now) do
    held = Enum.flat_map(macs, &List.wrap(Map.get(s.side_hold, &1)))
    retry_at = Enum.reduce(held, now, &max(&1.not_before, &2))
    backoff = Enum.reduce(held, s.retry_ms, &max(&1.backoff, &2))
    %{id: nil, macs: macs, retry_at: retry_at, backoff: backoff}
  end

  defp issue_side(%{phase: :streaming, mesh_up?: true} = s, now) do
    {side, {s, effects}} =
      Enum.map_reduce(s.side, {s, []}, fn
        %{id: nil, retry_at: at} = entry, {s, effects} when is_integer(at) and at <= now ->
          {id, s} = take_id(s)
          states = Map.take(s.snapshot.bulbs, entry.macs)
          {%{entry | id: id, retry_at: nil}, {s, [{:restore_released, id, states} | effects]}}

        entry, acc ->
          {entry, acc}
      end)

    {%{s | side: side}, Enum.reverse(effects)}
  end

  defp issue_side(s, _now), do: {s, []}

  defp pop_side(s, id) do
    case Enum.split_with(s.side, &(&1.id == id)) do
      {[entry], rest} -> {entry, %{s | side: rest}}
      _none -> {nil, s}
    end
  end

  defp uncovered(%{snapshot: %{bulbs: bulbs, dests: dests}, active: active}) do
    covered = for dest <- active, mac <- Map.get(dests, dest, []), into: MapSet.new(), do: mac
    bulbs |> Map.keys() |> Enum.reject(&MapSet.member?(covered, &1)) |> Enum.sort()
  end

  defp cancel_side(s), do: for(%{id: id} <- s.side, id != nil, do: {:cancel_restore, id})

  # A session ran its course: hold off the next entry, longer while
  # short sessions keep following each other (see "Hold-off").
  defp finish_session(s, now), do: hold_off(to_idle(s), now, s.holdoff_ms)

  defp hold_off(s, now, base) do
    churn? =
      is_integer(s.ended_at) and is_integer(s.entered_at) and is_integer(s.holdoff) and
        now - s.entered_at < s.max_holdoff_ms and
        s.entered_at - (s.ended_at + s.holdoff) < s.max_holdoff_ms

    holdoff = if churn?, do: min(s.holdoff * 2, s.max_holdoff_ms), else: base

    %{
      s
      | holdoff: holdoff,
        retry_at: now + holdoff,
        ended_at: now,
        entered_at: nil,
        deferred: nil
    }
  end

  # A failed restore retries after retry_ms, but never sooner than
  # restore_interval_ms after the last issue.
  defp retry_at(s, now), do: spaced(s, now + s.retry_ms)

  # Monotonic time can be negative: with no restore issued yet there is no
  # earlier deadline to respect (nil, never 0).
  defp spaced(%{last_restore_at: nil}, at), do: at
  defp spaced(s, at), do: max(at, s.last_restore_at + s.restore_interval_ms)

  # A pending restore has no id: each issue (and re-issue) takes a fresh
  # one, so ids rise in the order effects are emitted and an answer to an
  # earlier attempt never matches a later one.
  defp begin_restore(s, now, not_before, effects) do
    s = %{s | restore: %{id: nil, issued?: false, not_before: not_before}}
    maybe_issue(s, now, effects)
  end

  defp maybe_issue(%{restore: %{issued?: false} = restore, mesh_up?: true} = s, now, effects)
       when now >= restore.not_before do
    {id, s} = take_id(s)
    s = %{s | restore: %{restore | id: id, issued?: true}, last_restore_at: now}
    {s, effects ++ [{:restore, id, s.snapshot}]}
  end

  defp maybe_issue(s, _now, effects), do: {s, effects}

  defp to_idle(s),
    do: clear_held(%{s | phase: :idle, restore: nil, entry: nil, last_frame_at: nil})

  defp clear_held(s),
    do: %{
      s
      | snapshot: nil,
        active: [],
        active_set: MapSet.new(),
        persist: nil,
        side: [],
        side_hold: %{},
        restore_only?: false
    }

  # A persist after a failed one keeps its backoff.
  defp persist(s) do
    {id, s} = take_id(s)
    backoff = (s.persist && s.persist.backoff) || s.retry_ms
    {%{s | persist: %{id: id, retry_at: nil, backoff: backoff}}, [{:persist, id, s.snapshot}]}
  end

  defp retry_persist(%{persist: %{retry_at: at}} = s, now) when is_integer(at) and now >= at,
    do: persist(s)

  defp retry_persist(s, _now), do: {s, []}

  defp take_id(%{next_id: id} = s), do: {id, %{s | next_id: id + 1}}

  defp silent?(%{last_frame_at: at, silence_ms: silence}, now), do: now - at >= silence

  # -- snapshot bookkeeping ---------------------------------------------

  defp put_snapshot(s, snapshot) do
    released = released_dests(snapshot)
    configured = MapSet.new(s.dests)

    in_order = Enum.filter(s.dests, &Map.has_key?(snapshot.dests, &1))

    extra =
      snapshot.dests |> Map.keys() |> Enum.reject(&MapSet.member?(configured, &1)) |> Enum.sort()

    active = Enum.reject(in_order ++ extra, &MapSet.member?(released, &1))
    %{s | snapshot: snapshot, active: active, active_set: MapSet.new(active)}
  end

  defp released_dests(snapshot) do
    for {dest, macs} <- snapshot.dests,
        Enum.any?(macs, &(not Map.has_key?(snapshot.bulbs, &1))),
        into: MapSet.new(),
        do: dest
  end

  # Releases `macs`: the commanded bulbs' states, the snapshot without
  # them, the dests reaching them and the collateral (the released dests'
  # other bulbs that no still-active dest covers). `:drop_collateral`
  # (before anything was sent) also hands the collateral back and drops
  # it; `:keep_collateral` keeps it in the snapshot for its own restore.
  defp apply_release(snapshot, macs, mode) do
    released = released_dests(snapshot)
    live = Enum.reject(snapshot.dests, fn {dest, _} -> MapSet.member?(released, dest) end)

    {hit, kept} =
      Enum.split_with(live, fn {_d, ms} -> Enum.any?(ms, &MapSet.member?(macs, &1)) end)

    covered = for {_dest, ms} <- kept, mac <- ms, into: MapSet.new(), do: mac

    collateral =
      for {_dest, ms} <- hit,
          mac <- ms,
          not MapSet.member?(covered, mac),
          into: MapSet.new(),
          do: mac

    hit_dests = hit |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    case mode do
      :drop_collateral ->
        remove = MapSet.union(macs, collateral) |> MapSet.to_list()
        states = Map.take(snapshot.bulbs, remove)
        {states, %{snapshot | bulbs: Map.drop(snapshot.bulbs, remove)}, hit_dests, []}

      :keep_collateral ->
        remove = MapSet.to_list(macs)
        kept = collateral |> MapSet.difference(macs) |> MapSet.to_list()
        kept = kept |> Enum.filter(&Map.has_key?(snapshot.bulbs, &1)) |> Enum.sort()
        states = Map.take(snapshot.bulbs, remove)
        {states, %{snapshot | bulbs: Map.drop(snapshot.bulbs, remove)}, hit_dests, kept}
    end
  end
end
