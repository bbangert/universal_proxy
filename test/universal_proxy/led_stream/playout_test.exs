defmodule UniversalProxy.LedStream.PlayoutTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.Playout

  @e1 [{:broadcast, {1, 1, 1}}]
  @e2 [{:broadcast, {2, 2, 2}}]
  @e3 [{:broadcast, {3, 3, 3}}]

  test "a zero delay releases on the next pop" do
    {:ok, p} = Playout.new()
    p = Playout.push(p, 1_000, @e1)
    assert Playout.next_due_at(p) == 1_000
    assert {[@e1], p} = Playout.pop_due(p, 1_000)
    assert Playout.size(p) == 0
    assert Playout.next_due_at(p) == nil
  end

  test "entries release at t_rx + delay, oldest first" do
    {:ok, p} = Playout.new(200)
    p = p |> Playout.push(0, @e1) |> Playout.push(50, @e2) |> Playout.push(100, @e3)
    assert {[], p} = Playout.pop_due(p, 199)
    assert {[@e1, @e2], p} = Playout.pop_due(p, 250)
    assert Playout.next_due_at(p) == 300
    assert {[@e3], _} = Playout.pop_due(p, 1_000)
  end

  test "a zero delay releases two entries pushed at the same instant together" do
    {:ok, p} = Playout.new(0)
    p = p |> Playout.push(5, @e1) |> Playout.push(5, @e2)
    assert {[], ^p} = Playout.pop_due(p, 4)
    assert {[@e1, @e2], _} = Playout.pop_due(p, 5)
  end

  test "the 500 ms maximum delay: due exactly at t_rx + 500, not before" do
    {:ok, p} = Playout.new(500)
    p = Playout.push(p, 1_000, @e1)
    assert Playout.next_due_at(p) == 1_500
    assert {[], ^p} = Playout.pop_due(p, 1_499)
    assert {[@e1], _} = Playout.pop_due(p, 1_500)
  end

  test "a full queue drops the oldest, folding its colours into the next" do
    a = {:node, "a"}
    b = {:node, "b"}
    {:ok, p} = Playout.new(100, max_entries: 2)

    p =
      p
      |> Playout.push(0, [{a, {1, 1, 1}}, {b, {1, 1, 1}}])
      |> Playout.push(1, [{b, {2, 2, 2}}])
      |> Playout.push(2, @e3)

    assert Playout.size(p) == 2
    assert Playout.dropped(p) == 1
    # `a` lived only in the dropped entry: it survives; `b` keeps the newer colour.
    assert {[first, @e3], _} = Playout.pop_due(p, 500)
    assert Enum.sort(first) == Enum.sort([{a, {1, 1, 1}}, {b, {2, 2, 2}}])
  end

  test "with max_entries 1 the survivor is the newest, carrying older dests" do
    {:ok, p} = Playout.new(100, max_entries: 1)
    p = p |> Playout.push(0, [{:x, {1, 1, 1}}]) |> Playout.push(1, @e2)
    assert {[[{:x, {1, 1, 1}}, {:broadcast, {2, 2, 2}}]], _} = Playout.pop_due(p, 101)
  end

  test "the default bound fits 60 frames/s for the delay" do
    for {delay, bound} <- [{500, 33}, {0, 2}] do
      {:ok, p} = Playout.new(delay)
      p = Enum.reduce(1..(bound + 3), p, &Playout.push(&2, &1, @e1))
      assert Playout.size(p) == bound
      assert Playout.dropped(p) == 3
    end
  end

  test "validation and clear" do
    assert {:error, {:bad_option, :delay_ms}} = Playout.new(501)
    assert {:error, {:bad_option, :delay_ms}} = Playout.new(-1)
    assert {:error, {:bad_option, :max_entries}} = Playout.new(0, max_entries: 0)
    assert {:error, {:bad_option, :delay_ms}} = Playout.new(1.5)
    assert {:error, {:bad_option, :delay_ms}} = Playout.new("x")
    assert Playout.max_delay_ms() == 500

    {:ok, p} = Playout.new(0, max_entries: 1)
    p = p |> Playout.push(0, @e1) |> Playout.push(0, @e2) |> Playout.clear()
    assert Playout.size(p) == 0
    assert Playout.dropped(p) == 1
    assert {[], _} = Playout.pop_due(p, 10)
  end

  property "bounded, ordered, never early; survivors are the newest" do
    check all(
            delay <- integer(0..500),
            max <- integer(1..10),
            steps <- list_of(tuple({integer(0..40), boolean()}), max_length: 50)
          ) do
      {:ok, p} = Playout.new(delay, max_entries: max)

      {p, released, t} =
        steps
        |> Enum.with_index()
        |> Enum.reduce({p, [], 0}, fn {{gap, pop?}, i}, {p, acc, t} ->
          t = t + gap
          p = Playout.push(p, t, [{{:node, i}, {rem(i, 256), 0, 0}}, {:t, t}])
          assert Playout.size(p) <= max

          if pop? do
            {due, p} = Playout.pop_due(p, t)
            # Never early: every released entry was received at least delay ago.
            for entry <- due, do: assert(entry_t(entry) + delay <= t)
            {p, acc ++ due, t}
          else
            {p, acc, t}
          end
        end)

      queued = Playout.size(p)
      {rest, p} = Playout.pop_due(p, t + 1_000)
      assert length(rest) == queued
      all = released ++ rest
      ids = Enum.map(all, &newest_id/1)
      assert ids == Enum.sort(ids)
      assert length(all) + Playout.dropped(p) == length(steps)

      # Nothing ever pushed is lost: every node id appears in some released entry.
      seen = for entry <- all, {{:node, i}, _} <- entry, into: MapSet.new(), do: i
      assert MapSet.size(seen) == length(steps)

      # What is still queued at the end is the newest pushes.
      if rest != [] do
        assert Enum.map(rest, &newest_id/1) ==
                 Enum.to_list((length(steps) - length(rest))..(length(steps) - 1))
      end
    end
  end

  defp entry_t(entry) do
    {:t, t} = List.keyfind(entry, :t, 0)
    t
  end

  defp newest_id(entry),
    do:
      entry
      |> Enum.flat_map(fn
        {{:node, i}, _} -> [i]
        _ -> []
      end)
      |> Enum.max()
end
