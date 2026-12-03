defmodule UniversalProxy.LedStream.Session do
  @moduledoc """
  The stream session state machine: when to snapshot the bulbs, when to
  start and stop streaming, and when to restore them.

      :idle ──frame──► :entering ──snapshot taken, persisted──► :streaming
        ▲                 │ (failure or stream end: back to :idle,     │
        │                 ▼  no new entry for retry_ms)                │ E1.31 terminated,
        └──restore confirmed── :restoring ◄────────────────────────────┘ or silence_ms
                               │   ▲
                               └───┘ a frame resumes :streaming (same snapshot)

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
      persist outside entry is retried after `retry_ms`.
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
    * `{:cancel_restore, id}`: drop the restore in progress (unanswered).

  A **snapshot** is `%{bulbs: %{mac => state}, dests: %{dest => [mac]}}`:
  each bulb's pre-stream state (opaque here) and which bulbs each dest
  reaches (a bulb dest one, a group its members, `:broadcast` all). It
  must hold a `bulbs` entry (a `nil` state will do) for every mac in
  `dests`: a dest with a mac missing from `bulbs` counts as released.

  Rules:

    * The snapshot is persisted before the first music frame, cleared
      only after the restore is confirmed (or when entry fails, before
      anything was sent). `recover/4` (boot, or the Hub restarting with a
      persisted snapshot) enters `:restoring` and never snapshots again,
      so frames that arrive first resume `:streaming` against the
      original snapshot.
    * The stream ends on `:terminated` (the caller decides when a source
      has terminated: see `SourceArbiter`) or when no frame arrived for
      `silence_ms` (default 2 500). The restore then waits
      `restore_grace_ms` (default 1 000), and at least
      `restore_interval_ms` (default 5 000) after the previous restore
      was issued: a frame meanwhile resumes streaming with no radio
      traffic at all. A sender toggling stream end and data therefore
      causes at most one restore per `restore_interval_ms`, and since
      the scheduler's caps survive restarts, never more than its frame
      rate. A stream end during entry (or a failed entry) holds off the
      next entry for `retry_ms` (default 5 000), so snapshots and their
      persist/clear writes are bounded too.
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
          | {:cancel_restore, id()}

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
          persist: nil | %{id: id(), retry_at: integer() | nil},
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
            next_id: 1

  @timers [
    silence_ms: :pos,
    retry_ms: :pos,
    restore_grace_ms: :non_neg,
    restore_interval_ms: :non_neg
  ]

  @doc """
  An idle session for `dests` (what a stream snapshots). `opts`:
  `silence_ms` (default 2 500), `retry_ms` (5 000), `restore_grace_ms`
  (1 000), `restore_interval_ms` (5 000), `mesh_up?` (false).
  `{:error, {:bad_option, key}}` on a bad value.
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
      {:ok, s} -> {:ok, %{s | mesh_up?: Keyword.get(opts, :mesh_up?, false) == true}}
      error -> error
    end
  end

  @doc """
  Boot recovery at `now` with a persisted `snapshot`: `:restoring`,
  restoring at once if `mesh_up?` (else when the mesh comes up). It never
  snapshots again: frames resume streaming against `snapshot`. A snapshot
  with no bulbs left is just cleared. `{:error, :bad_snapshot}` for a
  term that isn't a snapshot.
  """
  @spec recover(term(), [dest()], integer(), keyword()) ::
          {:ok, t(), [effect()]} | {:error, :bad_snapshot | {:bad_option, atom()}}
  def recover(snapshot, dests, now, opts \\ []) do
    with true <- valid_snapshot?(snapshot) || {:error, :bad_snapshot},
         {:ok, s} <- new(dests, opts) do
      if snapshot.bulbs == %{} do
        {:ok, s, [:clear_snapshot]}
      else
        s = put_snapshot(%{s | phase: :restoring}, snapshot)
        {s, effects} = begin_restore(s, now, now, [])
        {:ok, s, effects}
      end
    end
  end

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
    [silence_at(s), persist_retry_at(s), restore_at(s)]
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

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

  @doc "Whether `term` is shaped like a snapshot."
  @spec valid_snapshot?(term()) :: boolean()
  def valid_snapshot?(%{bulbs: bulbs, dests: dests}) when is_map(bulbs) and is_map(dests),
    do: Enum.all?(dests, fn {_dest, macs} -> is_list(macs) end)

  def valid_snapshot?(_term), do: false

  @doc "Applies `event` at `now`; see the moduledoc."
  @spec handle(t(), event(), integer()) :: {t(), [effect()]}
  # Only edges matter: a repeated mesh_up/mesh_down is a no-op.
  def handle(%__MODULE__{mesh_up?: false} = s, :mesh_down, _now), do: {s, []}
  def handle(%__MODULE__{mesh_up?: true} = s, :mesh_up, _now), do: {s, []}
  def handle(%__MODULE__{} = s, :mesh_down, _now), do: mesh(%{s | mesh_up?: false}, :down, nil)
  def handle(%__MODULE__{} = s, :mesh_up, now), do: mesh(%{s | mesh_up?: true}, :up, now)

  def handle(%__MODULE__{persist: %{id: id}} = s, {:persisted, id}, _now),
    do: {%{s | persist: nil}, []}

  def handle(%__MODULE__{persist: %{id: id} = p} = s, {:persist_failed, id, _reason}, now),
    do: {%{s | persist: %{p | retry_at: now + s.retry_ms}}, []}

  # The stream may end on this tick (clearing the snapshot): only a
  # snapshot that survives it is worth re-persisting.
  def handle(%__MODULE__{phase: phase} = s, :tick, now) when phase in [:streaming, :restoring] do
    {s, effects} = tick(s, now)
    {s, more} = retry_persist(s, now)
    {s, effects ++ more}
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
      the session ends. The reply holds the commanded bulbs and every
      other bulb those dests reach that no remaining dest covers (the
      rest of a released group: send it its snapshot state as is). They
      leave the snapshot, which is persisted again.
    * `:restoring`: as when streaming (the reply holds the commanded
      bulbs and the rest of each released group), since a frame may
      still resume the stream before the restore. A restore already
      issued still carries their old state, so it is cancelled and
      issued again without them (or, with no bulbs left, the session
      ends).
    * `:entering`: nothing was sent yet, so the reply is empty; the
      release still applies once streaming starts.
    * `:idle`: nothing to do.
  """
  @spec release(t(), [mac()], integer()) :: {%{mac() => term()}, t(), [effect()]}
  def release(%__MODULE__{phase: :idle} = s, _macs, _now), do: {%{}, s, []}

  def release(%__MODULE__{phase: :entering, entry: entry} = s, macs, _now) do
    released = MapSet.union(entry.released, MapSet.new(macs))
    s = %{s | entry: %{entry | released: released}}

    case entry.stage do
      :snapshot ->
        {%{}, s, []}

      :persist ->
        {_states, snapshot, _dests} = apply_release(s.snapshot, released)
        {id, s} = take_id(s)
        s = put_snapshot(%{s | entry: %{s.entry | id: id}}, snapshot)
        {%{}, s, [{:persist, id, snapshot}]}
    end
  end

  def release(%__MODULE__{phase: :streaming, snapshot: snapshot} = s, macs, _now) do
    case apply_release(snapshot, MapSet.new(macs)) do
      {states, ^snapshot, []} ->
        {states, s, []}

      {states, snapshot, dests} ->
        excluded = if dests == [], do: [], else: [{:exclude, dests}]
        {s, persist} = persist(put_snapshot(s, snapshot))
        {states, s, excluded ++ persist}
    end
  end

  def release(%__MODULE__{phase: :restoring, snapshot: snapshot} = s, macs, now) do
    case apply_release(snapshot, MapSet.new(macs)) do
      {states, ^snapshot, _dests} ->
        {states, s, []}

      {states, snapshot, _dests} ->
        cancel = if s.restore.issued?, do: [{:cancel_restore, s.restore.id}], else: []
        {states, s, effects} = restoring_release(s, snapshot, states, now)
        {states, s, cancel ++ effects}
    end
  end

  defp restoring_release(s, %{bulbs: bulbs}, states, _now) when bulbs == %{},
    do: {states, to_idle(s), [:clear_snapshot]}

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
    if s.retry_at == nil or now >= s.retry_at do
      {id, s} = take_id(s)
      entry = %{stage: :snapshot, id: id, pending: Map.new(mapped), released: MapSet.new()}

      {%{s | phase: :entering, entry: entry, last_frame_at: now, retry_at: nil},
       [{:snapshot, id, s.dests}]}
    else
      {s, []}
    end
  end

  defp idle(s, _event, _now), do: {s, []}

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
      {_states, snap, _dests} = apply_release(snap, entry.released)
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
  defp streaming(s, _event, _now), do: {s, []}

  defp restoring(%{restore: %{id: id}} = s, {:restore_confirmed, id}, _now),
    do: {to_idle(s), [:clear_snapshot]}

  defp restoring(%{restore: %{id: id} = restore} = s, {:restore_failed, id, _reason}, now),
    do: {%{s | restore: %{restore | id: nil, issued?: false, not_before: retry_at(s, now)}}, []}

  defp restoring(%{restore: restore} = s, {:frame, mapped}, now) do
    cancel = if restore.issued?, do: [{:cancel_restore, restore.id}], else: []
    s = %{s | phase: :streaming, restore: nil, last_frame_at: now}
    {s, cancel ++ start_effects(s, mapped)}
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

  defp mesh(%{phase: :streaming} = s, :up, _now), do: {s, [{:start_sending, s.active}]}
  defp mesh(%{phase: :restoring} = s, :up, now), do: maybe_issue(s, now, [])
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
    s = %{s | phase: :idle, entry: nil, retry_at: now + s.retry_ms, last_frame_at: nil}
    {clear_held(s), effects}
  end

  defp abandon_entry(%{entry: %{stage: stage}} = s, now),
    do: fail_entry(s, now, if(stage == :persist, do: [:clear_snapshot], else: []))

  defp end_stream(%{snapshot: %{bulbs: bulbs}} = s, _now) when bulbs == %{},
    do: {to_idle(s), [:stop_sending, :clear_snapshot]}

  defp end_stream(s, now) do
    not_before = spaced(s, now + s.restore_grace_ms)
    begin_restore(%{s | phase: :restoring}, now, not_before, [:stop_sending])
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

  defp clear_held(s), do: %{s | snapshot: nil, active: [], active_set: MapSet.new(), persist: nil}

  defp persist(s) do
    {id, s} = take_id(s)
    {%{s | persist: %{id: id, retry_at: nil}}, [{:persist, id, s.snapshot}]}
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

  # Releases `macs`: the dests reaching them, the bulbs to hand back
  # (the commanded ones, plus the released dests' other bulbs that no
  # still-active dest covers) and the snapshot without them.
  defp apply_release(snapshot, macs) do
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

    remove = MapSet.union(macs, collateral) |> MapSet.to_list()
    states = Map.take(snapshot.bulbs, remove)
    hit_dests = hit |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    {states, %{snapshot | bulbs: Map.drop(snapshot.bulbs, remove)}, hit_dests}
  end
end
