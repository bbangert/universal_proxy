defmodule UniversalProxy.LedStream.Scheduler do
  @moduledoc """
  Decides which stream frame goes on air next, one frame at a time.

  The mesh airs one advert at a time and each frame costs a sequence
  number, so the budget is frames, not pixels: about 8 frames/s in all
  on hardware (window 100 ms, about 120 ms real spacing). The scheduler
  never allocates sequence numbers or sends anything: when the radio is
  free the caller asks `next/2`, which answers with one send intent
  `{:send, dest, dps, window_ms}` (for `Lights.stream/4`), `:busy` (a
  frame is still in flight), `{:wait, ms}` (something becomes sendable
  in `ms`: a rate cap, a backoff, a pending flush or re-assert; arm a
  timer) or `:idle` (nothing will be sent until `put/3` brings a colour).

  One scheduler lives as long as the Hub: `restart/2` (a session
  starts, the mesh came back) and `reset/1` (sending stops) clear the
  colours but keep the rate-cap state and the frame in flight, so the
  caps and "one frame in flight" hold across sessions too.

  Per dest it keeps one latest-wins slot, no queue:

    * `put/3` stores the newest colour for each dest.
    * A dest is **due** when its colour moved at least `threshold`
      (default 3/255 on any channel) from the last colour sent, or it
      must (re)enter music mode (every dest after `restart/2`, and
      `reassert/3`). A colour that converts to the same bulb payload as
      the last one sent is never due: it would cost a sequence number
      for nothing.
    * **Flush:** a smaller change is due once the colour has stood
      still for `flush_ms` (default 250), so the last colour of a fade
      (black after `{2, 2, 2}`) is always sent.
    * **Idle re-assert:** a bulb that loses power comes back solid red
      in music mode, so a dest whose colour stands still gets a frame
      with on + music mode + its colour every `idle_assert_ms` (default
      1 000; `:off` disables). These frames cost sequence numbers, so
      they are spaced at least `idle_assert_spacing_ms` (default 250)
      apart in all: at most 4/s, half the budget, leaving colour frames
      the rest. With 10 static dests each one is re-asserted about every
      2.5 s; a mirror (one dest) costs 1 frame/s while the music is
      static.
    * A frame also carries on + music mode (`Color.assert_dps/1`) when
      the dest hasn't had one for `assert_ms` (default 1 000); otherwise
      colour only (`Color.music_dps/1`).
    * Due dests go in the order they became due (insertion order, the
      order given to `new/2` or `restart/2`, breaks ties), so colour
      changes and re-asserts share the budget first-come first-served
      and every dest gets a turn.
    * `total_interval_ms` (default 120, at least 50) spaces any two
      sends and `dest_interval_ms` (default 120, at least 50) two sends
      to one dest.

  **In flight.** The scheduler tracks the one dest in flight; the caller
  owns the request and the `notify:` reference, maps `{:radio_tx, ref,
  outcome}` (and a failed send reply) to `settle/3` and ignores
  references it doesn't know. `:aired` keeps the frame. `:dropped` or
  `{:error, _}` makes the colour (and any re-assert it carried) due
  again, but from the back of the line and only after the dest's
  interval plus a backoff that doubles with each consecutive failure (up
  to `max_backoff_ms`, default 2 000): a dest that keeps failing can
  neither starve the others nor burn sequence numbers in a loop. A
  caller that writes a frame off (a timeout) settles it as `:dropped`.

  Pure data: no process, time comes in as integer milliseconds from a
  monotonic clock.
  """

  alias UniversalProxy.LedStream.Color
  alias UniversalProxy.TuyaBeaconMesh.Dp
  alias UniversalProxy.TuyaBeaconMesh.Lights

  @type dest :: Lights.stream_dest()
  @type rgb :: Color.rgb()
  @type outcome :: :aired | :dropped | {:error, term()}
  @type decision ::
          {:send, dest(), [Dp.dp()], pos_integer()}
          | :idle
          | :busy
          | {:wait, pos_integer()}

  @type slot :: %{
          rank: non_neg_integer(),
          target: rgb() | nil,
          target_hsv: Color.hsv() | nil,
          target_at: integer() | nil,
          sent: rgb() | nil,
          sent_hsv: Color.hsv() | nil,
          sent_at: integer() | nil,
          mode_at: integer() | nil,
          due_since: integer() | nil,
          requeued_at: integer() | nil,
          queue_seq: non_neg_integer(),
          failures: non_neg_integer(),
          excluded?: boolean()
        }

  @type t :: %__MODULE__{
          window_ms: 20..3000,
          threshold: 1..255,
          assert_ms: pos_integer(),
          idle_assert_ms: pos_integer() | :off,
          idle_assert_spacing_ms: non_neg_integer(),
          flush_ms: pos_integer(),
          dest_interval_ms: pos_integer(),
          total_interval_ms: pos_integer(),
          max_backoff_ms: non_neg_integer(),
          color: Color.options(),
          slots: %{dest() => slot()},
          cooldowns: %{dest() => {integer(), non_neg_integer()}},
          epoch: non_neg_integer(),
          next_seq: non_neg_integer(),
          last_send_at: integer() | nil,
          last_idle_assert_at: integer() | nil,
          in_flight: nil | map()
        }

  defstruct window_ms: 100,
            threshold: 3,
            assert_ms: 1_000,
            idle_assert_ms: 1_000,
            idle_assert_spacing_ms: 250,
            flush_ms: 250,
            dest_interval_ms: 120,
            total_interval_ms: 120,
            max_backoff_ms: 2_000,
            color: Color.default_options(),
            slots: %{},
            cooldowns: %{},
            epoch: 0,
            next_seq: 0,
            last_send_at: nil,
            last_idle_assert_at: nil,
            in_flight: nil

  @option_keys [
    :window_ms,
    :threshold,
    :assert_ms,
    :idle_assert_ms,
    :idle_assert_spacing_ms,
    :flush_ms,
    :dest_interval_ms,
    :total_interval_ms,
    :max_backoff_ms,
    :color
  ]

  @min_interval_ms 50
  @max_cooldowns 64

  @doc """
  A scheduler for `dests` (no colours yet). `opts` (see the moduledoc for
  defaults): `window_ms` (20..3000), `threshold` (1..255), `assert_ms`,
  `idle_assert_ms` (or `:off`), `idle_assert_spacing_ms`, `flush_ms`,
  `dest_interval_ms` and `total_interval_ms` (at least
  #{@min_interval_ms}), `max_backoff_ms`, `color` (`Color.options/1`).
  `{:error, {:bad_option, key}}` names the bad key.
  """
  @spec new([dest()], keyword()) :: {:ok, t()} | {:error, {:bad_option, atom()}}
  def new(dests, opts \\ []) when is_list(dests) and is_list(opts) do
    with :ok <- check_keys(opts),
         {:ok, color} <- color_option(Keyword.get(opts, :color, [])) do
      s = struct(%__MODULE__{color: color}, Keyword.delete(opts, :color))

      case first_bad(s) do
        nil -> {:ok, fresh_slots(s, dests, %{})}
        key -> {:error, {:bad_option, key}}
      end
    end
  end

  @doc """
  Starts over with `dests` (a new session, or the mesh came back): every
  colour and exclusion is forgotten and every dest re-enters music mode
  with its first frame. The rate caps and the frame in flight carry over,
  and so does every dest's interval and backoff: a dest left out keeps
  its cooldown (in a history bounded to #{@max_cooldowns} dests, pruned
  once a cooldown has run out), so dropping and re-adding it can't
  dodge its cap.
  """
  @spec restart(t(), [dest()]) :: t()
  def restart(%__MODULE__{} = s, dests) when is_list(dests) do
    dests = Enum.uniq(dests)
    kept = MapSet.new(dests)

    departed =
      for {dest, %{sent_at: at} = slot} <- s.slots,
          at != nil and not MapSet.member?(kept, dest),
          into: %{},
          do: {dest, {at, slot.failures}}

    history = Map.merge(s.cooldowns, departed)

    old =
      Map.new(dests, fn dest ->
        case {s.slots, history} do
          {%{^dest => slot}, _} -> {dest, %{sent_at: slot.sent_at, failures: slot.failures}}
          {_, %{^dest => {at, n}}} -> {dest, %{sent_at: at, failures: n}}
          _ -> {dest, %{sent_at: nil, failures: 0}}
        end
      end)

    cooldowns = history |> Map.drop(dests) |> prune_cooldowns(s)
    %{fresh_slots(s, dests, old) | cooldowns: cooldowns, epoch: s.epoch + 1}
  end

  @doc "How many departed dests' cooldowns are remembered (see `restart/2`)."
  @spec cooldown_size(t()) :: non_neg_integer()
  def cooldown_size(%__MODULE__{cooldowns: cooldowns}), do: map_size(cooldowns)

  @doc """
  Forgets every colour (sending stopped, or the mesh went down), keeping
  the dests, their exclusions, the rate caps and the frame in flight.
  """
  @spec reset(t()) :: t()
  def reset(%__MODULE__{slots: slots} = s) do
    excluded = for {dest, %{excluded?: true}} <- slots, do: dest
    s |> restart(active_dests(s) ++ excluded) |> exclude(excluded)
  end

  @doc """
  Stores the newest colour for each `{dest, rgb}` (the `PixelMap.map/2`
  output); dests the scheduler doesn't know or has excluded are ignored.
  """
  @spec put(t(), [{dest(), rgb()}], integer()) :: t()
  def put(%__MODULE__{slots: slots} = s, mapped, now) when is_list(mapped) do
    slots =
      Enum.reduce(mapped, slots, fn {dest, rgb}, acc ->
        case acc do
          %{^dest => %{excluded?: false, target: ^rgb}} ->
            acc

          %{^dest => %{excluded?: false} = slot} ->
            hsv = Color.to_hsv(rgb, s.color)
            slot = %{slot | target: rgb, target_hsv: hsv, target_at: now}
            Map.put(acc, dest, mark_due(s, slot, now))

          _ ->
            acc
        end
      end)

    %{s | slots: slots}
  end

  @doc "What to do with a free radio at `now` (see the moduledoc)."
  @spec next(t(), integer()) :: {decision(), t()}
  def next(%__MODULE__{in_flight: %{}} = s, _now), do: {:busy, s}

  def next(%__MODULE__{slots: slots} = s, now) do
    candidates =
      for {dest, slot} <- slots, due = due(s, slot), due != nil do
        {kind, due_at} = due
        {dest, slot, kind, due_at, ready_at(s, slot, kind, due_at)}
      end

    case Enum.filter(candidates, fn {_, _, _, _, ready_at} -> ready_at <= now end) do
      [] when candidates == [] ->
        {:idle, s}

      [] ->
        {_, _, _, _, ready_at} = Enum.min_by(candidates, &elem(&1, 4))
        {{:wait, ready_at - now}, s}

      ready ->
        {dest, slot, kind, _, _} =
          Enum.min_by(ready, fn {_, slot, _, due_at, _} -> {due_at, slot.queue_seq} end)

        send_slot(s, dest, slot, kind, now)
    end
  end

  @doc """
  Settles the frame in flight at `now`: `:aired` keeps it; `:dropped` or
  `{:error, _}` makes its colour due again from the back of the line,
  after the dest's interval and backoff (see the moduledoc). A no-op with
  nothing in flight.
  """
  @spec settle(t(), outcome(), integer()) :: t()
  def settle(%__MODULE__{in_flight: nil} = s, _outcome, _now), do: s

  def settle(%__MODULE__{in_flight: %{dest: dest}, slots: slots} = s, :aired, _now) do
    case {slots, s.cooldowns} do
      {%{^dest => slot}, _} ->
        %{s | slots: Map.put(slots, dest, %{slot | failures: 0}), in_flight: nil}

      {_, %{^dest => {at, _}}} ->
        %{s | cooldowns: Map.put(s.cooldowns, dest, {at, 0}), in_flight: nil}

      _ ->
        %{s | in_flight: nil}
    end
  end

  def settle(%__MODULE__{in_flight: flight, slots: slots} = s, _failed, now) do
    dest = flight.dest

    case {slots, s.cooldowns} do
      {%{^dest => slot}, _} ->
        slot = %{failed_slot(s, flight, slot, now) | requeued_at: now, queue_seq: s.next_seq}

        %{
          s
          | slots: Map.put(slots, dest, slot),
            next_seq: s.next_seq + 1,
            in_flight: nil
        }

      {_, %{^dest => {_at, n}}} ->
        %{s | cooldowns: Map.put(s.cooldowns, dest, {now, n + 1}), in_flight: nil}

      _ ->
        %{s | in_flight: nil}
    end
  end

  @doc """
  Makes every dest (or only `dests`) re-enter music mode with its next
  frame, and due as soon as it has a colour.
  """
  @spec reassert(t(), integer(), [dest()] | :all) :: t()
  def reassert(%__MODULE__{slots: slots} = s, now, dests \\ :all) do
    slots =
      Map.new(slots, fn {dest, slot} ->
        if dests == :all or dest in dests,
          do: {dest, mark_due(s, %{slot | mode_at: nil}, now)},
          else: {dest, slot}
      end)

    %{s | slots: slots}
  end

  @doc """
  Takes `dests` out of the stream until the next `restart/2` (an HA
  override): their colours are dropped and `put/3` ignores them. A frame
  in flight to one of them stays tracked until settled.
  """
  @spec exclude(t(), [dest()]) :: t()
  def exclude(%__MODULE__{slots: slots} = s, dests) when is_list(dests) do
    slots =
      Enum.reduce(dests, slots, fn dest, acc ->
        case acc do
          %{^dest => slot} ->
            Map.put(acc, dest, %{
              slot
              | excluded?: true,
                target: nil,
                target_hsv: nil,
                due_since: nil
            })

          _ ->
            acc
        end
      end)

    %{s | slots: slots}
  end

  @doc "The dest in flight, or `nil`."
  @spec in_flight(t()) :: dest() | nil
  def in_flight(%__MODULE__{in_flight: nil}), do: nil
  def in_flight(%__MODULE__{in_flight: %{dest: dest}}), do: dest

  @doc "The dests still in the stream (not excluded), in insertion order."
  @spec active_dests(t()) :: [dest()]
  def active_dests(%__MODULE__{slots: slots}) do
    for({dest, %{excluded?: false, rank: rank}} <- slots, do: {rank, dest})
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  # -- due / ready ---------------------------------------------------------

  # When a slot is due and why: {:change, at} for a colour or a mode
  # entry, {:idle_assert, at} for a re-assert of a standing colour.
  defp due(_s, %{excluded?: true}), do: nil
  defp due(_s, %{target: nil}), do: nil

  defp due(s, slot) do
    cond do
      slot.due_since != nil -> {:change, slot.due_since}
      slot.target_hsv != slot.sent_hsv -> {:change, requeued(slot, slot.target_at + s.flush_ms)}
      s.idle_assert_ms == :off -> nil
      true -> {:idle_assert, requeued(slot, slot.mode_at + s.idle_assert_ms)}
    end
  end

  # A failed frame goes behind everything already due.
  defp requeued(%{requeued_at: nil}, at), do: at
  defp requeued(%{requeued_at: requeued}, at), do: max(at, requeued)

  defp ready_at(s, slot, kind, due_at) do
    [due_at, dest_ready(s, slot), after_ms(s.last_send_at, s.total_interval_ms)]
    |> then(fn times ->
      if kind == :idle_assert,
        do: [after_ms(s.last_idle_assert_at, s.idle_assert_spacing_ms) | times],
        else: times
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.max()
  end

  defp dest_ready(_s, %{sent_at: nil}), do: nil
  defp dest_ready(s, slot), do: slot.sent_at + s.dest_interval_ms + backoff(s, slot.failures)

  defp backoff(_s, 0), do: 0

  defp backoff(s, failures),
    do: min(s.max_backoff_ms, s.dest_interval_ms * Integer.pow(2, min(failures, 16) - 1))

  defp after_ms(nil, _ms), do: nil
  defp after_ms(at, ms), do: at + ms

  # Due because the colour changed enough, or the bulb must (re)enter
  # music mode; never for a colour that gives the same bulb payload.
  defp change_due?(_s, %{excluded?: true}), do: false
  defp change_due?(_s, %{target: nil}), do: false
  defp change_due?(_s, %{sent: nil}), do: true
  defp change_due?(_s, %{mode_at: nil}), do: true

  defp change_due?(s, slot),
    do: slot.target_hsv != slot.sent_hsv and Color.distance(slot.target, slot.sent) >= s.threshold

  defp mark_due(s, slot, now) do
    cond do
      not change_due?(s, slot) -> %{slot | due_since: nil}
      slot.due_since == nil -> %{slot | due_since: now}
      true -> slot
    end
  end

  # -- sending --------------------------------------------------------------

  defp send_slot(s, dest, slot, kind, now) do
    assert? = kind == :idle_assert or slot.mode_at == nil or now - slot.mode_at >= s.assert_ms

    dps =
      if assert?, do: Color.assert_dps(slot.target_hsv), else: Color.music_dps(slot.target_hsv)

    mode_at = if assert?, do: now, else: slot.mode_at

    sent = %{
      slot
      | sent: slot.target,
        sent_hsv: slot.target_hsv,
        sent_at: now,
        mode_at: mode_at,
        due_since: nil,
        requeued_at: nil
    }

    s = %{
      s
      | slots: Map.put(s.slots, dest, sent),
        last_send_at: now,
        last_idle_assert_at: if(kind == :idle_assert, do: now, else: s.last_idle_assert_at),
        in_flight: %{dest: dest, before: slot, mode_at: mode_at, epoch: s.epoch}
    }

    {{:send, dest, dps, s.window_ms}, s}
  end

  # A failed frame: its colour (and any mode entry it carried) is due
  # again, from the back of the line, after the interval and backoff.
  defp failed_slot(s, %{epoch: epoch} = flight, slot, now) when epoch == s.epoch do
    before = flight.before
    # A reassert/3 made while the frame was in flight stays in force.
    mode_at = if slot.mode_at == flight.mode_at, do: before.mode_at, else: slot.mode_at

    slot = %{
      slot
      | sent: before.sent,
        sent_hsv: before.sent_hsv,
        mode_at: mode_at,
        sent_at: now,
        failures: slot.failures + 1,
        due_since: nil
    }

    mark_due(s, slot, now)
  end

  # The scheduler restarted while the frame was in flight: the slot is
  # fresh, only the cap and backoff carry over.
  defp failed_slot(_s, _flight, slot, now),
    do: %{slot | sent_at: now, failures: slot.failures + 1}

  # -- construction ---------------------------------------------------------

  # Ranks give the configured order; queue_seq (the tie-break between
  # equally due slots) starts in rank order and a failed frame takes the
  # next one, so it queues behind every other slot.
  defp fresh_slots(s, dests, old) do
    dests = Enum.uniq(dests)

    slots =
      dests
      |> Enum.with_index()
      |> Map.new(fn {dest, rank} ->
        kept = Map.get(old, dest, %{sent_at: nil, failures: 0})

        {dest,
         %{
           empty_slot(rank)
           | sent_at: kept.sent_at,
             failures: kept.failures,
             queue_seq: s.next_seq + rank
         }}
      end)

    %{s | slots: slots, next_seq: s.next_seq + length(dests)}
  end

  # Drops cooldowns that had run out by the last send (no `now` here; the
  # last send is a safe lower bound), then keeps the latest-ending ones.
  defp prune_cooldowns(cooldowns, s) do
    ready = fn {_dest, {at, n}} -> at + s.dest_interval_ms + backoff(s, n) end

    live =
      case s.last_send_at do
        nil -> Enum.to_list(cooldowns)
        last -> Enum.filter(cooldowns, &(ready.(&1) > last))
      end

    live |> Enum.sort_by(ready, :desc) |> Enum.take(@max_cooldowns) |> Map.new()
  end

  defp empty_slot(rank) do
    %{
      rank: rank,
      target: nil,
      target_hsv: nil,
      target_at: nil,
      sent: nil,
      sent_hsv: nil,
      sent_at: nil,
      mode_at: nil,
      due_since: nil,
      requeued_at: nil,
      queue_seq: rank,
      failures: 0,
      excluded?: false
    }
  end

  defp check_keys(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 not in @option_keys)) do
      nil -> :ok
      key -> {:error, {:bad_option, key}}
    end
  end

  defp color_option(color) when is_list(color) or is_map(color) do
    case Color.options(color) do
      {:ok, color} -> {:ok, color}
      {:error, _} -> {:error, {:bad_option, :color}}
    end
  end

  defp color_option(_color), do: {:error, {:bad_option, :color}}

  defp first_bad(s) do
    checks = [
      window_ms: is_integer(s.window_ms) and s.window_ms in 20..3000,
      threshold: is_integer(s.threshold) and s.threshold in 1..255,
      assert_ms: pos?(s.assert_ms),
      idle_assert_ms: s.idle_assert_ms == :off or pos?(s.idle_assert_ms),
      idle_assert_spacing_ms: non_neg?(s.idle_assert_spacing_ms),
      flush_ms: pos?(s.flush_ms),
      dest_interval_ms: is_integer(s.dest_interval_ms) and s.dest_interval_ms >= @min_interval_ms,
      total_interval_ms:
        is_integer(s.total_interval_ms) and s.total_interval_ms >= @min_interval_ms,
      max_backoff_ms: non_neg?(s.max_backoff_ms)
    ]

    Enum.find_value(checks, fn {key, ok?} -> if ok?, do: nil, else: key end)
  end

  defp pos?(v), do: is_integer(v) and v > 0
  defp non_neg?(v), do: is_integer(v) and v >= 0
end
