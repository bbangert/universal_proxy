defmodule UniversalProxy.LedStream.RateLimit do
  @moduledoc """
  A token bucket per key (a source IP): each key may send `rate`
  packets per second on average, in bursts of up to `burst`. The LED
  stream listeners are unauthenticated UDP, so this caps what any one
  host can make the receiver parse and forward.

  Tokens are kept in thousandths so the arithmetic stays in integers.
  Time comes in as integer milliseconds from a monotonic clock; a step
  backwards refills nothing, and the bucket keeps its latest timestamp so
  the time isn't credited twice when the clock catches up.

  Bounded: at most `max_keys` buckets; a new key past that evicts the one
  seen least recently (an `O(max_keys)` scan, fine for tens of keys). A
  new key starts with a full burst, so a host rotating spoofed source
  addresses is not held back per address: pair a per-IP limiter with a
  global one (a single key) to bound the total load. Pure data: no
  process.
  """

  @type t :: %__MODULE__{
          rate: pos_integer(),
          burst: pos_integer(),
          max_keys: pos_integer(),
          buckets: %{term() => {tokens_milli :: non_neg_integer(), at :: integer()}}
        }

  defstruct rate: 250, burst: 100, max_keys: 64, buckets: %{}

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

  @doc "Spends one token for `key` at `now`: `{:ok, limiter}` or `{:limited, limiter}`."
  @spec check(t(), term(), integer()) :: {:ok | :limited, t()}
  def check(%__MODULE__{buckets: buckets} = rl, key, now) when is_integer(now) do
    cap = rl.burst * 1_000

    {tokens, at, rl} =
      case Map.fetch(buckets, key) do
        {:ok, {tokens, at}} -> {min(cap, tokens + max(0, now - at) * rl.rate), max(at, now), rl}
        :error -> {cap, now, make_room(rl)}
      end

    if tokens >= 1_000 do
      {:ok, %{rl | buckets: Map.put(rl.buckets, key, {tokens - 1_000, at})}}
    else
      {:limited, %{rl | buckets: Map.put(rl.buckets, key, {tokens, at})}}
    end
  end

  @doc "How many keys have a bucket."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{buckets: buckets}), do: map_size(buckets)

  defp make_room(%__MODULE__{buckets: buckets, max_keys: max} = rl) when map_size(buckets) < max,
    do: rl

  defp make_room(%__MODULE__{buckets: buckets} = rl) do
    {oldest, _} = Enum.min_by(buckets, fn {_key, {_tokens, at}} -> at end)
    %{rl | buckets: Map.delete(buckets, oldest)}
  end
end
