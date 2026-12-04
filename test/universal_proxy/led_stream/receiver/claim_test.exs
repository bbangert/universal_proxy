defmodule UniversalProxy.LedStream.Receiver.ClaimTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.LedStream.Receiver.Claim

  test "the first protocol to ask holds it; the other is busy until silence" do
    claim = Claim.new()
    assert Claim.owner(claim) == nil
    assert Claim.acquire(claim, :ddp, 100, 2_000) == :acquired
    assert Claim.acquire(claim, :ddp, 200, 2_000) == :held
    assert Claim.acquire(claim, :e131, 2_199, 2_000) == :busy
    assert Claim.acquire(claim, :e131, 2_200, 2_000) == :acquired
    assert Claim.owner(claim) == :e131
    assert Claim.acquire(claim, :ddp, 2_201, 2_000) == :busy
  end

  test "works on a negative monotonic clock" do
    claim = Claim.new()
    assert Claim.acquire(claim, :e131, -5_000, 1_000) == :acquired
    assert Claim.acquire(claim, :ddp, -4_001, 1_000) == :busy
    assert Claim.acquire(claim, :e131, -4_500, 1_000) == :held
    assert Claim.acquire(claim, :ddp, -3_500, 1_000) == :acquired
  end

  test "only the holder releases it" do
    claim = Claim.new()
    :acquired = Claim.acquire(claim, :ddp, 0, 1_000)
    refute Claim.release(claim, :e131)
    assert Claim.release(claim, :ddp)
    refute Claim.release(claim, :ddp)
    assert Claim.owner(claim) == nil
    assert Claim.acquire(claim, :e131, 1, 1_000) == :acquired
  end

  # The refresh is a compare-and-swap: a holder that read the claim just
  # before it was taken over can't keep it (or overwrite the new time).
  test "a holder losing a race with a takeover is busy" do
    claim = Claim.new()
    :acquired = Claim.acquire(claim, :ddp, 0, 1_000)
    read = :atomics.get(claim, 1)

    # The word the holder's refresh at 999 would write, made by the claim
    # itself (no knowledge of its layout here).
    scratch = Claim.new()
    :atomics.put(scratch, 1, read)
    :held = Claim.acquire(scratch, :ddp, 999, 1_000)
    refreshed = :atomics.get(scratch, 1)

    :acquired = Claim.acquire(claim, :e131, 1_000, 1_000)

    # The holder's swap, against the word it read, no longer applies.
    assert :atomics.compare_exchange(claim, 1, read, refreshed) != :ok
    assert Claim.owner(claim) == :e131
    assert Claim.acquire(claim, :ddp, 1_001, 1_000) == :busy
  end

  test "concurrent acquirers never both hold it" do
    for _ <- 1..200 do
      claim = Claim.new()
      parent = self()

      for protocol <- [:ddp, :e131] do
        spawn_link(fn -> send(parent, {protocol, Claim.acquire(claim, protocol, 0, 1_000)}) end)
      end

      results =
        for protocol <- [:ddp, :e131] do
          assert_receive {^protocol, result}, 1_000
          {protocol, result}
        end

      assert [{winner, :acquired}] = Enum.filter(results, &match?({_, :acquired}, &1))
      assert Enum.count(results, &match?({_, :busy}, &1)) == 1
      assert Claim.owner(claim) == winner
    end
  end
end
