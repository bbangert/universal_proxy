defmodule UniversalProxy.TuyaMesh.SharedPlanTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.TuyaMesh.SharedPlan

  @a "DC23530FB34A"
  @b "DC23533FCD62"
  @c "DC2353000001"
  @d "DC2353000002"
  @e "DC2353000003"
  @off [[mode: :white, on: false]]
  @warm [[on: true, mode: :white, temp: 200], [brightness: 500]]

  defp spelled(mac),
    do: mac |> String.downcase() |> String.graphemes() |> Enum.chunk_every(2) |> Enum.join(":")

  describe "partition/1" do
    test "bulbs owed the same frames, two or more, by frames" do
      sends = [{@a, @off}, {@b, @warm}, {@c, @off}, {@d, @warm}, {@e, [[brightness: 9]]}]
      assert SharedPlan.partition(sends) == [{@off, [@a, @c]}, {@warm, [@b, @d]}]
    end

    test "nothing for no bulbs, one bulb, or a bulb alone in its frames" do
      assert SharedPlan.partition([]) == []
      assert SharedPlan.partition([{@a, @off}]) == []
      assert SharedPlan.partition([{@a, @off}, {@b, @warm}]) == []
    end

    test "three partitions" do
      dim = [[brightness: 9]]
      sends = [{@a, @off}, {@b, @off}, {@c, @warm}, {@d, @warm}, {@e, dim}, {"DC2353000004", dim}]

      assert SharedPlan.partition(sends) ==
               [{dim, [@e, "DC2353000004"]}, {@off, [@a, @b]}, {@warm, [@c, @d]}]
    end

    test "empty frames are owed nothing: never shared" do
      assert SharedPlan.partition([{@a, []}, {@b, []}]) == []
    end

    test "a bulb listed twice (in any spelling) is planned with neither entry" do
      sends = [{@a, @off}, {@b, @off}, {spelled(@a), @off}, {@c, @off}]
      assert SharedPlan.partition(sends) == [{@off, [@b, @c]}]
    end
  end

  describe "targets/4" do
    test "a broadcast only for the bulbs both the inventory and Lights know" do
      parts = [{@off, [@a, @b, @c]}]
      all = [@a, @b, @c]

      assert SharedPlan.targets(parts, all, all, []) == [{:broadcast, [@a, @b, @c], @off}]

      assert SharedPlan.targets(parts, all, [spelled(@c), @b, @a], []) == [
               {:broadcast, all, @off}
             ]

      assert SharedPlan.targets(parts, all, all ++ [@d], []) == []
      assert SharedPlan.targets(parts, all ++ [@d], all, []) == []
      assert SharedPlan.targets(parts, nil, all, []) == []
      assert SharedPlan.targets(parts, all, nil, []) == []
      assert SharedPlan.targets(parts, [], [], []) == []
    end

    test "else each group reaching only bulbs of the partition" do
      parts = [{@off, [@a, @b, @c]}, {@warm, [@d, @e]}]
      reach = [{1, [@a, @b]}, {2, [@d, @e]}]

      assert SharedPlan.targets(parts, nil, nil, reach) ==
               [{{:group, 1}, [@a, @b], @off}, {{:group, 2}, [@d, @e], @warm}]
    end
  end

  describe "covering/2" do
    test "largest first, disjoint, ties by group id" do
      reach = [{3, [@b, @c]}, {1, [@a, @b, @c]}, {2, [@d, @e]}, {4, [@a, @b]}]

      assert SharedPlan.covering(reach, [@a, @b, @c, @d, @e]) == [
               {1, Enum.sort([@a, @b, @c])},
               {2, [@d, @e]}
             ]

      tie = [{5, [@c, @d]}, {4, [@a, @b]}, {6, [@b, @c]}]
      assert SharedPlan.covering(tie, [@a, @b, @c, @d]) == [{4, [@a, @b]}, {5, [@c, @d]}]
    end

    test "a reach beyond the bulbs (a member or a holder) never goes" do
      assert SharedPlan.covering([{1, [@a, @b, @c]}], [@a, @b]) == []
    end

    test "a reach of one bulb never goes" do
      assert SharedPlan.covering([{1, [@a]}, {2, [@b]}], [@a, @b]) == []
    end

    test "a group with no members but two holders reaches the holders" do
      # `Lights.groups/1` reach is members ++ holders.
      assert SharedPlan.covering([{1, [] ++ [@a, @b]}], [@a, @b]) == [{1, [@a, @b]}]
    end

    test "duplicate and otherwise spelled MACs: compared normalised, given back as passed" do
      reach = [{1, [spelled(@a), @b, @b]}]
      assert SharedPlan.covering(reach, [@a, @b]) == [{1, [@a, @b]}]
    end
  end

  test "reaches?/2 compares normalised sets" do
    assert SharedPlan.reaches?([@a, @b], [spelled(@b), @a])
    refute SharedPlan.reaches?([@a, @b], [@a, @b, @c])
    refute SharedPlan.reaches?([@a, @b], [@a])
  end

  describe "baseline/2 and remaining/4" do
    defp bulb(mac, dps, stamps), do: %{mac: mac, dps: dps, dp_reported_at: stamps}

    test "report times by bulb; unreadable or unlisted is unknown" do
      read = {:ok, [bulb(spelled(@a), %{1 => false}, %{1 => 3})]}

      assert SharedPlan.baseline(read, [@a, @b]) == %{@a => %{1 => 3}, @b => :unknown}
      assert SharedPlan.baseline({:error, :timeout}, [@a]) == %{@a => :unknown}
      assert SharedPlan.baseline({:ok, [%{mac: @a, dps: %{}}]}, [@a]) == %{@a => %{}}
    end

    test "a sent batch is confirmed by a later report of every DP it set" do
      now = bulb(@a, %{1 => false, 2 => 0}, %{1 => 5, 2 => 5})
      assert SharedPlan.remaining(@off, @off, %{1 => 4, 2 => 4}, now) == []
    end

    test "a report no later than the baseline confirms nothing" do
      now = bulb(@a, %{1 => false, 2 => 0}, %{1 => 4, 2 => 4})
      assert SharedPlan.remaining(@off, @off, %{1 => 4, 2 => 4}, now) == @off
    end

    test "an unknown baseline confirms nothing" do
      now = bulb(@a, %{1 => false, 2 => 0}, %{1 => 5, 2 => 5})
      assert SharedPlan.remaining(@off, @off, :unknown, now) == @off
    end

    test "other values, or a bulb not listed, confirm nothing" do
      on = bulb(@a, %{1 => true, 2 => 0}, %{1 => 5, 2 => 5})
      assert SharedPlan.remaining(@off, @off, %{}, on) == @off
      assert SharedPlan.remaining(@off, @off, %{}, nil) == @off
    end

    test "only sent batches are confirmed; each batch on its own" do
      [first, second] = @warm
      both = bulb(@a, %{1 => true, 2 => 0, 3 => 500, 4 => 200}, %{1 => 5, 2 => 5, 3 => 5, 4 => 5})

      assert SharedPlan.remaining(@warm, [first], %{}, both) == [second]
      assert SharedPlan.remaining(@warm, @warm, %{}, both) == []

      first_only = %{both | dp_reported_at: %{1 => 5, 2 => 5, 4 => 5}}
      assert SharedPlan.remaining(@warm, @warm, %{}, first_only) == [second]
    end
  end
end
