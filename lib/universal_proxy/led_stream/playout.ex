defmodule UniversalProxy.LedStream.Playout do
  @moduledoc """
  A fixed playout delay: mapped colours received at `t_rx` are released
  at `t_rx + delay_ms`.

  Mesh latency varies frame to frame; a sender can only compensate a
  constant one (LedFx's per-device `delay_ms`). Holding every frame for
  the same `delay_ms` (default 0, at most 500) makes the latency we add
  constant, so the sender can be set to match it. With a delay of 0 an
  entry is due the moment it is pushed.

  Entries are what `PixelMap.map/2` returns (`[{dest, rgb}]`: a few
  tuples, never raw pixels). The queue is bounded (`max_entries`,
  default `div(delay_ms, 16) + 2`, enough for 60 frames/s). A push into
  a full queue drops the oldest entry and counts it (`dropped/1`), but
  first folds its colours into the next entry (that entry's colours win),
  so a dest that only the dropped entry carried (a short frame in map
  mode) keeps its latest colour: dropping is lossless for the
  latest-wins scheduler, only the intermediate step is skipped.
  `pop_due/2` hands out every due entry oldest first, so the scheduler's
  latest-wins slots see them in order. Arrival times must not go
  backwards (`System.monotonic_time(:millisecond)`). Pure data: no
  process.
  """

  @max_delay_ms 500

  @type entry :: [{term(), {byte(), byte(), byte()}}]
  @type t :: %__MODULE__{
          delay_ms: 0..500,
          max_entries: pos_integer(),
          queue: :queue.queue({integer(), entry()}),
          size: non_neg_integer(),
          dropped: non_neg_integer()
        }

  defstruct delay_ms: 0, max_entries: 2, queue: :queue.new(), size: 0, dropped: 0

  @doc """
  An empty playout buffer. `opts`: `max_entries` (default
  `div(delay_ms, 16) + 2`). `{:error, {:bad_option, key}}` for a delay
  outside 0..#{@max_delay_ms} or a bad bound.
  """
  @spec new(non_neg_integer(), keyword()) :: {:ok, t()} | {:error, {:bad_option, atom()}}
  def new(delay_ms \\ 0, opts \\ [])

  def new(delay_ms, opts) when is_integer(delay_ms) and delay_ms in 0..@max_delay_ms do
    case Keyword.get(opts, :max_entries, div(delay_ms, 16) + 2) do
      max when is_integer(max) and max > 0 ->
        {:ok, %__MODULE__{delay_ms: delay_ms, max_entries: max}}

      _ ->
        {:error, {:bad_option, :max_entries}}
    end
  end

  def new(_delay_ms, _opts), do: {:error, {:bad_option, :delay_ms}}

  @doc "The most `delay_ms` accepted."
  @spec max_delay_ms() :: pos_integer()
  def max_delay_ms, do: @max_delay_ms

  @doc "Queues `entry`, received at `t_rx`; drops the oldest entry when full."
  @spec push(t(), integer(), entry()) :: t()
  def push(%__MODULE__{size: size, max_entries: max} = p, t_rx, entry)
      when is_integer(t_rx) and is_list(entry) and size >= max do
    {{:value, {_t, oldest}}, queue} = :queue.out(p.queue)
    queue = :queue.in({t_rx, entry}, queue)
    {{:value, {next_t, next}}, rest} = :queue.out(queue)
    queue = :queue.in_r({next_t, fold(oldest, next)}, rest)
    %{p | queue: queue, dropped: p.dropped + 1}
  end

  def push(%__MODULE__{} = p, t_rx, entry) when is_integer(t_rx) and is_list(entry),
    do: %{p | queue: :queue.in({t_rx, entry}, p.queue), size: p.size + 1}

  # `newer` wins; dests only `older` carried keep its colour.
  defp fold(older, newer) do
    have = MapSet.new(newer, &elem(&1, 0))
    Enum.reject(older, fn {dest, _rgb} -> MapSet.member?(have, dest) end) ++ newer
  end

  @doc "Every entry due at `now` (`t_rx + delay_ms <= now`), oldest first, and the rest."
  @spec pop_due(t(), integer()) :: {[entry()], t()}
  def pop_due(%__MODULE__{} = p, now) when is_integer(now), do: pop_due(p, now, [])

  defp pop_due(p, now, acc) do
    case :queue.peek(p.queue) do
      {:value, {t_rx, entry}} when t_rx + p.delay_ms <= now ->
        pop_due(%{p | queue: :queue.drop(p.queue), size: p.size - 1}, now, [entry | acc])

      _ ->
        {Enum.reverse(acc), p}
    end
  end

  @doc "When the oldest entry falls due, or `nil` when empty: for the caller's timer."
  @spec next_due_at(t()) :: integer() | nil
  def next_due_at(%__MODULE__{} = p) do
    case :queue.peek(p.queue) do
      {:value, {t_rx, _entry}} -> t_rx + p.delay_ms
      :empty -> nil
    end
  end

  @doc "How many entries are queued."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{size: size}), do: size

  @doc "How many entries a full queue has dropped."
  @spec dropped(t()) :: non_neg_integer()
  def dropped(%__MODULE__{dropped: dropped}), do: dropped

  @doc "Empties the queue (the drop count stays)."
  @spec clear(t()) :: t()
  def clear(%__MODULE__{} = p), do: %{p | queue: :queue.new(), size: 0}
end
