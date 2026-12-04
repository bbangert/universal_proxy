defmodule UniversalProxy.LedStream.Receiver.Claim do
  @moduledoc """
  Which protocol's receiver may feed the Hub: the cross-protocol half of
  the single-active-source rule.

  Each `UniversalProxy.LedStream.Receiver` arbitrates its own protocol's
  senders with a `UniversalProxy.LedStream.SourceArbiter`; the claim
  makes the two receivers exclusive, so a DDP and an E1.31 sender never
  drive the bulbs at once. Like the arbiter's rule between protocols, the
  first receiver to deliver a frame holds the claim, and the other one
  takes it over only once the holder has been silent for `takeover_ms`.

  One `:atomics` word, shared by the receivers and created by
  `UniversalProxy.LedStream.Receivers.Manager`: the owner and the time of
  its last frame packed together (`time * 4 + owner`), so every change
  is a single compare-and-swap. A holder refreshing its time and the
  other receiver taking over can't both succeed: whichever swaps first
  wins and the other sees the claim changed (a holder that lost it gets
  `:busy` and feeds nothing more). No process, nothing to call.
  """

  @type t :: :atomics.atomics_ref()
  @type protocol :: :ddp | :e131

  @doc "A free claim."
  @spec new() :: t()
  def new, do: :atomics.new(1, signed: true)

  @doc """
  Asks for the claim for `protocol` at `now` (monotonic ms): `:held`
  (already ours; its time is refreshed), `:acquired` (it was free, or
  its holder silent for `takeover_ms`: a new source, reset the frame
  buffer) or `:busy`.
  """
  @spec acquire(t(), protocol(), integer(), pos_integer()) :: :held | :acquired | :busy
  def acquire(claim, protocol, now, takeover_ms) do
    me = id(protocol)
    word = :atomics.get(claim, 1)
    {owner, at} = decode(word)

    cond do
      owner == me -> swap(claim, word, encode(now, me), :held)
      owner == 0 or now - at >= takeover_ms -> swap(claim, word, encode(now, me), :acquired)
      true -> :busy
    end
  end

  @doc "Frees the claim if `protocol` holds it; `true` when it did."
  @spec release(t(), protocol()) :: boolean()
  def release(claim, protocol) do
    me = id(protocol)
    word = :atomics.get(claim, 1)

    case decode(word) do
      {^me, at} ->
        # Only the other receiver can change it meanwhile, by taking it.
        :atomics.compare_exchange(claim, 1, word, encode(at, 0)) == :ok

      _ ->
        false
    end
  end

  @doc "The protocol holding the claim, or `nil`."
  @spec owner(t()) :: protocol() | nil
  def owner(claim) do
    case decode(:atomics.get(claim, 1)) do
      {1, _} -> :ddp
      {2, _} -> :e131
      _ -> nil
    end
  end

  defp swap(claim, expected, new, result) do
    case :atomics.compare_exchange(claim, 1, expected, new) do
      :ok -> result
      _changed -> :busy
    end
  end

  defp encode(at, owner), do: at * 4 + owner
  defp decode(word), do: {Integer.mod(word, 4), Integer.floor_div(word, 4)}

  defp id(:ddp), do: 1
  defp id(:e131), do: 2
end
