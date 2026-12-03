defmodule UniversalProxy.LedStream.RateLimitTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.RateLimit

  defp limiter(opts) do
    {:ok, rl} = RateLimit.new(opts)
    rl
  end

  defp spend(rl, key, now, n) do
    Enum.reduce(1..n, {[], rl}, fn _, {acc, rl} ->
      {result, rl} = RateLimit.check(rl, key, now)
      {[result | acc], rl}
    end)
    |> then(fn {acc, rl} -> {Enum.reverse(acc), rl} end)
  end

  test "a burst passes, then the rate refills" do
    rl = limiter(rate: 10, burst: 3)
    assert {[:ok, :ok, :ok, :limited], rl} = spend(rl, :ip, 0, 4)
    assert {[:limited], rl} = spend(rl, :ip, 99, 1)
    assert {[:ok, :limited], _} = spend(rl, :ip, 100, 2)
  end

  test "refill is capped at the burst; time going backwards refills nothing" do
    rl = limiter(rate: 10, burst: 2)
    {_, rl} = spend(rl, :ip, 0, 2)
    assert {[:ok, :ok, :limited], rl} = spend(rl, :ip, 60_000, 3)
    assert {[:limited], _} = spend(rl, :ip, 0, 1)
  end

  test "a clock that steps back can't earn the same refill twice" do
    rl = limiter(rate: 10, burst: 1)
    {[:ok], rl} = spend(rl, :ip, 1_000, 1)
    # Back to 0 and forward again: the 0..1 000 span was already paid out.
    {[:limited], rl} = spend(rl, :ip, 0, 1)
    assert {[:limited], rl} = spend(rl, :ip, 1_000, 1)
    assert {[:ok], _} = spend(rl, :ip, 1_100, 1)
  end

  test "works on a negative monotonic clock" do
    rl = limiter(rate: 10, burst: 1)
    {[:ok, :limited], rl} = spend(rl, :ip, -50_000, 2)
    assert {[:ok], _} = spend(rl, :ip, -49_900, 1)
  end

  test "keys are independent and bounded" do
    rl = limiter(rate: 1, burst: 1, max_keys: 2)
    {[:ok], rl} = spend(rl, :a, 0, 1)
    {[:ok], rl} = spend(rl, :b, 1, 1)
    {[:ok], rl} = spend(rl, :c, 2, 1)
    assert RateLimit.size(rl) == 2
    # :a was evicted, so it starts from a full bucket.
    assert {[:ok], _} = spend(rl, :a, 3, 1)
  end

  test "validates options" do
    assert {:error, {:bad_option, :rate}} = RateLimit.new(rate: 0)
    assert {:error, {:bad_option, :burst}} = RateLimit.new(burst: 1.5)
    assert {:error, {:bad_option, :max_keys}} = RateLimit.new(max_keys: -1)
    assert {:ok, %RateLimit{rate: 250, burst: 100, max_keys: 64}} = RateLimit.new()
  end

  property "never admits more than burst + rate * elapsed" do
    check all(
            rate <- integer(1..200),
            burst <- integer(1..50),
            gaps <- list_of(integer(0..50), min_length: 1, max_length: 200)
          ) do
      rl = limiter(rate: rate, burst: burst)

      {ok, _rl, now} =
        Enum.reduce(gaps, {0, rl, 0}, fn gap, {ok, rl, now} ->
          now = now + gap
          {result, rl} = RateLimit.check(rl, :k, now)
          {ok + if(result == :ok, do: 1, else: 0), rl, now}
        end)

      assert ok <= burst + div(rate * now, 1_000)
    end
  end

  property "admits at most burst + rate * (furthest time reached - start), even with a wobbling clock" do
    check all(
            rate <- integer(1..200),
            burst <- integer(1..50),
            gaps <- list_of(integer(-200..50), min_length: 1, max_length: 200)
          ) do
      rl = limiter(rate: rate, burst: burst)

      [first | _] = gaps

      {ok, _rl, _now, high} =
        Enum.reduce(gaps, {0, rl, 0, first}, fn gap, {ok, rl, now, high} ->
          now = now + gap
          {result, rl} = RateLimit.check(rl, :k, now)
          {ok + if(result == :ok, do: 1, else: 0), rl, now, max(high, now)}
        end)

      # The bucket starts full at the first check; only time beyond the
      # furthest instant reached so far refills it.
      assert ok <= burst + div(rate * (high - first), 1_000)
    end
  end
end
