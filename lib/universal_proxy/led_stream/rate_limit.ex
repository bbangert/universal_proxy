defmodule UniversalProxy.LedStream.RateLimit do
  @moduledoc """
  A token bucket per key (a source IP): each key may send `rate`
  packets per second on average, in bursts of up to `burst`. It caps
  what one misbehaving sender on the LAN (a flood by mistake, a
  misconfigured controller) can make the receiver parse and forward.

  Tokens are kept in thousandths so the arithmetic stays in integers.
  Time comes in as integer milliseconds from a monotonic clock; a step
  backwards refills nothing, and the bucket keeps its latest timestamp so
  the time isn't credited twice when the clock catches up.

  Bounded: at most `max_keys` buckets. A new key past that evicts the one
  seen least recently, except the key the caller asks to keep (the
  active source's IP, so a flood of new addresses can't reset its
  bucket). Evictions are themselves rate limited, to `max_keys` per
  second (burst `max_keys`): a new key that finds the table full and
  that budget spent is refused (`:limited`) without a bucket, so the
  `O(max_keys)` scan runs at most `max_keys` times a second however
  many senders appear. While that budget is spent, a sender not yet in
  the table is refused too. A new key starts with a full burst, so
  pair a per-IP limiter with a global one (a single key) to bound the
  total load. Pure data: no process.
  """

  @type t :: %__MODULE__{
          rate: pos_integer(),
          burst: pos_integer(),
          max_keys: pos_integer(),
          buckets: %{term() => {tokens_milli :: non_neg_integer(), at :: integer()}},
          evictions: nil | {tokens_milli :: non_neg_integer(), at :: integer()}
        }

  defstruct rate: 250, burst: 100, max_keys: 64, buckets: %{}, evictions: nil

  @doc """
  A limiter. `opts`: `rate` (packets/s, default 250), `burst` (default
  100), `max_keys` (default 64). `{:error, {:bad_option, key}}` for a
  value that isn't a positive integer.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, {:bad_option, atom()}}
  def new(opts \\ []) when is_list(opts) do
    Enum.reduce_while([:rate, :burst, :max_keys], {:ok, %__MODULE__{}}, fn key, {:ok, acc} ->
      case Keyword.get(opts, key, Map.fetch!(acc, key)) do
        value when is_integer(value) and value > 0 -> {:cont, {:ok, Map.put(acc, key, value)}}
        _ -> {:halt, {:error, {:bad_option, key}}}
      end
    end)
  end

  @doc """
  Spends one token for `key` at `now`: `{:ok, limiter}` or `{:limited,
  limiter}`. `keep` is a key that is never evicted to make room.
  """
  @spec check(t(), term(), integer(), term()) :: {:ok | :limited, t()}
  def check(%__MODULE__{buckets: buckets} = rl, key, now, keep \\ nil) when is_integer(now) do
    case Map.fetch(buckets, key) do
      {:ok, {tokens, at}} ->
        spend(rl, key, refill(tokens, at, now, rl.rate, rl.burst * 1_000), max(at, now))

      :error ->
        case make_room(rl, keep, now) do
          {:ok, rl} -> spend(rl, key, rl.burst * 1_000, now)
          {:full, rl} -> {:limited, rl}
        end
    end
  end

  defp spend(rl, key, tokens, at) when tokens >= 1_000,
    do: {:ok, %{rl | buckets: Map.put(rl.buckets, key, {tokens - 1_000, at})}}

  defp spend(rl, key, tokens, at),
    do: {:limited, %{rl | buckets: Map.put(rl.buckets, key, {tokens, at})}}

  defp refill(tokens, at, now, rate, cap), do: min(cap, tokens + max(0, now - at) * rate)

  @doc "How many keys have a bucket."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{buckets: buckets}), do: map_size(buckets)

  defp make_room(%__MODULE__{buckets: buckets, max_keys: max} = rl, _keep, _now)
       when map_size(buckets) < max,
       do: {:ok, rl}

  defp make_room(%__MODULE__{max_keys: max} = rl, keep, now) do
    cap = max * 1_000

    {tokens, at} =
      case rl.evictions do
        nil -> {cap, now}
        {tokens, at} -> {refill(tokens, at, now, max, cap), max(at, now)}
      end

    case tokens >= 1_000 and oldest(rl.buckets, keep) do
      {:ok, oldest} ->
        {:ok, %{rl | buckets: Map.delete(rl.buckets, oldest), evictions: {tokens - 1_000, at}}}

      _no_budget_or_victim ->
        {:full, %{rl | evictions: {tokens, at}}}
    end
  end

  defp oldest(buckets, keep) do
    Enum.reduce(buckets, nil, fn
      {^keep, _bucket}, acc -> acc
      {key, {_tokens, at}}, nil -> {key, at}
      {key, {_tokens, at}}, {_, best} when at < best -> {key, at}
      _other, acc -> acc
    end)
    |> case do
      {key, _at} -> {:ok, key}
      nil -> :none
    end
  end
end
