defmodule UniversalProxy.LedStream.E131.Sequence do
  @moduledoc """
  Per-source E1.31 sequence tracking (E1.31-2018 §6.7.2): for each
  source (CID) and universe, the sequence number of the last accepted
  packet. A new packet is out of order, and dropped, when `new - last`
  taken as a signed 8-bit difference is in `-19..0` (the standard's
  "less than or equal to 0 but greater than -20"). Anything else is
  accepted, so a sender that restarted (a jump of 20 or more back) is
  picked up again straight away. One exception: `0` after `0` is
  accepted, for lightweight senders that never number their packets.

  Run it only on packets the source arbiter already admitted, keyed with
  the sender's IP as well as its CID (`SourceArbiter.admit_e131/4` does
  both): a CID is visible to every listener, so another sender reusing
  the active CID (a cloned controller config) could otherwise make the
  real packets look out of order.

  Bounded: at most `max_keys` sources are remembered; a new one past
  that forgets the least recently accepted. `forget/2` drops a source
  (on stream termination). Pure data: no process.
  """

  @default_max_keys 32
  @window 20

  @typedoc "Who a sequence belongs to; `SourceArbiter` uses `{ip, cid, universe}`."
  @type key :: term()
  @type t :: %__MODULE__{
          max_keys: pos_integer(),
          tick: non_neg_integer(),
          last: %{key() => {seq :: byte(), tick :: non_neg_integer()}}
        }

  defstruct max_keys: @default_max_keys, tick: 0, last: %{}

  @doc "An empty tracker remembering at most `max_keys` sources (default #{@default_max_keys})."
  @spec new(pos_integer()) :: t()
  def new(max_keys \\ @default_max_keys) when is_integer(max_keys) and max_keys > 0,
    do: %__MODULE__{max_keys: max_keys}

  @doc """
  Checks `seq` for `key`: `{:ok, tracker}` (recorded) or
  `{:out_of_order, tracker}` (unchanged; drop the packet).

  `repeat: true` also accepts the last accepted number again (not an
  older one): for stream-terminated packets, which some senders repeat
  under one sequence number. Data packets are checked without it.
  """
  @spec check(t(), key(), byte(), keyword()) :: {:ok | :out_of_order, t()}
  def check(%__MODULE__{last: last} = t, key, seq, opts \\ []) when seq in 0..255 do
    case Map.fetch(last, key) do
      {:ok, {prev, _tick}} ->
        repeat? = Keyword.get(opts, :repeat, false) and seq == prev

        if out_of_order?(prev, seq) and not repeat?,
          do: {:out_of_order, t},
          else: {:ok, record(t, key, seq)}

      :error ->
        {:ok, t |> make_room() |> record(key, seq)}
    end
  end

  @doc "Forgets `key` (its next packet is accepted whatever its number)."
  @spec forget(t(), key()) :: t()
  def forget(%__MODULE__{last: last} = t, key), do: %{t | last: Map.delete(last, key)}

  @doc "Forgets every key for which `fun` returns true."
  @spec drop(t(), (key() -> as_boolean(term()))) :: t()
  def drop(%__MODULE__{last: last} = t, fun) when is_function(fun, 1),
    do: %{t | last: Map.reject(last, fn {key, _} -> fun.(key) end)}

  @doc "How many sources are remembered."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{last: last}), do: map_size(last)

  @doc """
  Whether `seq` arriving after `prev` is out of order: the signed 8-bit
  difference is in -19..0, except `0` after `0`.
  """
  @spec out_of_order?(byte(), byte()) :: boolean()
  def out_of_order?(0, 0), do: false

  def out_of_order?(prev, seq) do
    diff = signed8(seq - prev)
    diff <= 0 and diff > -@window
  end

  defp signed8(n) do
    n = Integer.mod(n, 256)
    if n >= 128, do: n - 256, else: n
  end

  defp record(%__MODULE__{last: last, tick: tick} = t, key, seq),
    do: %{t | last: Map.put(last, key, {seq, tick}), tick: tick + 1}

  defp make_room(%__MODULE__{last: last, max_keys: max} = t) when map_size(last) < max, do: t

  defp make_room(%__MODULE__{last: last} = t) do
    {oldest, _} = Enum.min_by(last, fn {_key, {_seq, tick}} -> tick end)
    %{t | last: Map.delete(last, oldest)}
  end
end
