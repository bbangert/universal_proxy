defmodule UniversalProxy.LedStream.E131.SequenceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.E131.Sequence

  @key {<<1::128>>, 1}

  defp key(i), do: {<<i::128>>, 1}

  test "the first packet of a source is accepted" do
    assert {:ok, t} = Sequence.check(Sequence.new(), @key, 200)
    assert Sequence.size(t) == 1
  end

  test "drops a repeat and anything up to 19 behind; accepts 20 behind" do
    {:ok, t} = Sequence.check(Sequence.new(), @key, 100)

    for seq <- 81..100, do: assert({:out_of_order, ^t} = Sequence.check(t, @key, seq))
    assert {:ok, _} = Sequence.check(t, @key, 80)
    assert {:ok, _} = Sequence.check(t, @key, 101)
  end

  test "repeat: true accepts the last number again, nothing older" do
    {:ok, t} = Sequence.check(Sequence.new(), @key, 100)
    assert {:ok, t} = Sequence.check(t, @key, 100, repeat: true)
    assert {:ok, t} = Sequence.check(t, @key, 100, repeat: true)
    assert {:out_of_order, _} = Sequence.check(t, @key, 99, repeat: true)
    assert {:out_of_order, _} = Sequence.check(t, @key, 100)
    assert {:ok, _} = Sequence.check(t, @key, 101, repeat: true)
  end

  test "0 after 0 is accepted (senders that never number packets)" do
    {:ok, t} = Sequence.check(Sequence.new(), @key, 0)
    assert {:ok, t} = Sequence.check(t, @key, 0)
    assert {:ok, _} = Sequence.check(t, @key, 0)
    {:ok, t} = Sequence.check(Sequence.new(), @key, 1)
    assert {:out_of_order, _} = Sequence.check(t, @key, 0)
  end

  test "wraps 255 -> 0 and judges across the wrap" do
    {:ok, t} = Sequence.check(Sequence.new(), @key, 250)
    assert {:ok, t} = Sequence.check(t, @key, 3)
    assert {:out_of_order, _} = Sequence.check(t, @key, 252)
    assert {:ok, _} = Sequence.check(t, @key, 239)
  end

  test "sources and universes are tracked apart" do
    {:ok, t} = Sequence.check(Sequence.new(), @key, 10)
    assert {:ok, t} = Sequence.check(t, {<<1::128>>, 2}, 5)
    assert {:ok, _} = Sequence.check(t, {<<2::128>>, 1}, 5)
  end

  test "forget/2 accepts the next packet whatever its number" do
    {:ok, t} = Sequence.check(Sequence.new(), @key, 10)
    t = Sequence.forget(t, @key)
    assert {:ok, _} = Sequence.check(t, @key, 10)
  end

  test "drop/2 forgets every matching key" do
    {:ok, t} = Sequence.check(Sequence.new(), {:ip, 1}, 10)
    {:ok, t} = Sequence.check(t, {:ip, 2}, 10)
    {:ok, t} = Sequence.check(t, {:other, 1}, 10)
    t = Sequence.drop(t, &match?({:ip, _}, &1))
    assert Sequence.size(t) == 1
    assert {:ok, _} = Sequence.check(t, {:ip, 1}, 10)
    assert {:out_of_order, _} = Sequence.check(t, {:other, 1}, 10)
  end

  test "bounded: evicts the least recently accepted source" do
    t =
      Enum.reduce(1..3, Sequence.new(3), fn i, t ->
        {:ok, t} = Sequence.check(t, key(i), 10)
        t
      end)

    {:ok, t} = Sequence.check(t, key(1), 11)
    {:ok, t} = Sequence.check(t, key(4), 10)
    assert Sequence.size(t) == 3
    # key 2 was evicted: a repeat of its last number is accepted again...
    assert {:ok, _} = Sequence.check(t, key(2), 10)
    # ...while key 1 is still remembered.
    assert {:out_of_order, _} = Sequence.check(t, key(1), 11)
  end

  test "an out-of-order packet doesn't refresh a source's recency" do
    t =
      Enum.reduce(1..2, Sequence.new(2), fn i, t ->
        {:ok, t} = Sequence.check(t, key(i), 10)
        t
      end)

    {:out_of_order, t} = Sequence.check(t, key(1), 10)
    {:ok, t} = Sequence.check(t, key(3), 10)
    # key 1 was still the least recently accepted, so it went.
    assert {:ok, _} = Sequence.check(t, key(1), 10)
    assert {:out_of_order, _} = Sequence.check(t, key(2), 10)
  end

  test "new/1 needs a positive bound" do
    assert_raise FunctionClauseError, fn -> Sequence.new(0) end
  end

  property "out_of_order?/2 is the standard's -19..0 window (but 0 after 0)" do
    check all(prev <- integer(0..255), step <- integer(-128..127)) do
      seq = Integer.mod(prev + step, 256)
      expected = step <= 0 and step > -20 and not (prev == 0 and seq == 0)
      assert Sequence.out_of_order?(prev, seq) == expected
    end
  end

  property "matches a reference model (last accepted per key, LRU bound)" do
    check all(
            max <- integer(1..4),
            ops <- list_of(tuple({integer(1..6), integer(0..255)}), max_length: 60)
          ) do
      Enum.reduce(ops, {Sequence.new(max), []}, fn {k, seq}, {t, model} ->
        # model: [{key, last_seq}] most recently accepted first
        expected =
          case List.keyfind(model, k, 0) do
            {^k, prev} -> if Sequence.out_of_order?(prev, seq), do: :out_of_order, else: :ok
            nil -> :ok
          end

        {result, t} = Sequence.check(t, key(k), seq)
        assert result == expected

        model =
          if result == :ok,
            do: Enum.take([{k, seq} | List.keydelete(model, k, 0)], max),
            else: model

        assert Sequence.size(t) == length(model)
        {t, model}
      end)
    end
  end
end
