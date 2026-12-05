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
    test "bulbs to light owed identical frames, two or more, by frames" do
      sends = [{@a, @off}, {@b, @warm}, {@c, @off}, {@d, @warm}, {@e, [[brightness: 9]]}]

      assert SharedPlan.partition(sends) ==
               [{@off, [@a, @c], [@a, @c]}, {@warm, [@b, @d], [@b, @d]}]
    end

    test "nothing for no bulbs, one bulb, or a bulb alone in its class" do
      assert SharedPlan.partition([]) == []
      assert SharedPlan.partition([{@a, @off}]) == []
      assert SharedPlan.partition([{@a, @off}, {@b, @warm}]) == []
    end

    test "three classes" do
      dim = [[brightness: 9]]
      sends = [{@a, @off}, {@b, @off}, {@c, @warm}, {@d, @warm}, {@e, dim}, {"DC2353000004", dim}]

      assert SharedPlan.partition(sends) == [
               {dim, [@e, "DC2353000004"], [@e, "DC2353000004"]},
               {@off, [@a, @b], [@a, @b]},
               {@warm, [@c, @d], [@c, @d]}
             ]
    end

    test "every bulb to be left off is one class, under the off frames most owe" do
      colour = [[mode: :colour, on: false]]
      scene = [[mode: :scene, on: false]]
      sends = [{@a, @off}, {@b, colour}, {@c, @off}, {@d, scene}, {@e, @warm}]
      assert SharedPlan.partition(sends) == [{@off, [@a, @b, @c, @d], [@a, @c]}]

      # Ties: the least frames in term order, the same whatever the order given.
      tie = [{@a, colour}, {@b, @off}]
      assert SharedPlan.partition(tie) == [{colour, [@a, @b], [@a]}]
      assert SharedPlan.partition(Enum.reverse(tie)) == [{colour, [@b, @a], [@a]}]
    end

    test "off is read from the frames every restore state makes" do
      alias UniversalProxy.TuyaMesh.Commands

      off = [
        %{1 => false},
        %{1 => false, 2 => 0, 3 => 500, 4 => 200},
        %{1 => false, 2 => 1, 11 => <<120::16, 100, 80>>},
        %{1 => false, 2 => 1},
        %{1 => false, 2 => 2},
        %{1 => false, 2 => 3}
      ]

      lit_or_unknown = [
        nil,
        %{},
        %{2 => 0},
        %{1 => true},
        %{1 => true, 2 => 1, 11 => <<1, 2, 3, 4>>}
      ]

      assert Enum.all?(off, &SharedPlan.off?(Commands.restore_batches(&1)))
      refute Enum.any?(lit_or_unknown, &SharedPlan.off?(Commands.restore_batches(&1)))

      refute SharedPlan.off?([])
      refute SharedPlan.off?([[on: false, brightness: 10]])
      refute SharedPlan.off?([[on: false], [on: true]])
      refute SharedPlan.off?([[{1, :bool, false}]])
    end

    test "empty frames are owed nothing: never shared" do
      assert SharedPlan.partition([{@a, []}, {@b, []}]) == []
    end

    test "a bulb listed twice (in any spelling) is planned with neither entry" do
      sends = [{@a, @off}, {@b, @off}, {spelled(@a), @off}, {@c, @off}]
      assert SharedPlan.partition(sends) == [{@off, [@b, @c], [@b, @c]}]
    end
  end

  describe "majority/1" do
    test "every bulb under the frames most owe; exact are those owing them" do
      f = "DC2353000004"
      warm500 = [[on: true, mode: :white, temp: 500], [brightness: 1000]]
      colour = [[on: true, mode: :colour, colour: {238, 100, 100}]]
      sends = [{@a, @warm}, {@b, @warm}, {@c, warm500}, {@d, @warm}, {@e, colour}, {f, @warm}]

      assert SharedPlan.majority(sends) == {@warm, [@a, @b, @c, @d, @e, f], [@a, @b, @d, f]}
    end

    test "ties: the least frames in term order, whatever the order given" do
      sends = [{@a, @warm}, {@b, @off}, {@c, @warm}, {@d, @off}]
      assert {@off, _macs, [@b, @d]} = SharedPlan.majority(sends)
      assert {@off, _macs, [@d, @b]} = SharedPlan.majority(Enum.reverse(sends))
    end

    test "nothing when fewer than two owe exactly the same frames" do
      assert SharedPlan.majority([]) == nil
      assert SharedPlan.majority([{@a, @off}]) == nil
      assert SharedPlan.majority([{@a, @off}, {@b, @warm}, {@c, [[mode: :white]]}]) == nil
      assert SharedPlan.majority([{@a, @off}, {spelled(@a), @off}, {@b, @warm}]) == nil
    end

    test "a bulb owed nothing, or listed twice, is left out" do
      sends = [{@a, @off}, {@b, @off}, {@c, []}, {@d, @warm}, {spelled(@d), @warm}]
      assert SharedPlan.majority(sends) == {@off, [@a, @b], [@a, @b]}
    end
  end

  describe "repair/3" do
    @white_sent [on: true, mode: :white, temp: 200, brightness: 500]
    @hsv <<238::16, 100, 100>>

    test "an off bulb under a lit white frame: its own temperature and brightness back" do
      dps = %{1 => false, 2 => 0, 3 => 800, 4 => 900}
      assert SharedPlan.repair(@white_sent, @off, dps) == [[temp: 900, brightness: 800]]
    end

    test "a colour bulb under a white frame: its white values back, its colour its own" do
      own = [[on: true, mode: :colour, colour: {238, 100, 100}]]
      dps = %{1 => true, 2 => 1, 11 => @hsv, 3 => 700, 4 => 10}
      assert SharedPlan.repair(@white_sent, own, dps) == [[temp: 10, brightness: 700]]
    end

    test "a white bulb under a colour frame: its colour back" do
      sent = [on: true, mode: :colour, colour: {1, 2, 3}]
      own = [[on: true, mode: :white, temp: 0], [brightness: 1000]]
      dps = %{1 => true, 2 => 0, 3 => 1000, 4 => 0, 11 => @hsv}
      assert SharedPlan.repair(sent, own, dps) == [[colour: {238, 100, 100}]]
    end

    test "nothing to repair: its own frames set it, or no valid value is kept" do
      own = [[on: true, mode: :white, temp: 500], [brightness: 1000]]
      assert SharedPlan.repair(@white_sent, own, %{3 => 1, 4 => 2}) == []
      assert SharedPlan.repair(@white_sent, @off, %{1 => false}) == []
      assert SharedPlan.repair(@white_sent, @off, %{3 => "x", 4 => 5000}) == []
      assert SharedPlan.repair(@white_sent, @off, nil) == []

      assert SharedPlan.repair([mode: :white, on: false], [[mode: :colour, on: false]], %{3 => 9}) ==
               []
    end

    test "a saved brightness is clamped as a restore's is" do
      assert SharedPlan.repair(@white_sent, @off, %{3 => 1}) == [[brightness: 10]]
    end
  end

  describe "targets/4" do
    test "a broadcast only for the bulbs both the inventory and Lights know" do
      parts = [{@off, [@a, @b, @c], [@a, @c]}]
      all = [@a, @b, @c]

      assert SharedPlan.targets(parts, all, all, []) == [{:broadcast, all, @off, [@a, @c]}]

      assert SharedPlan.targets(parts, all, [spelled(@c), @b, @a], []) ==
               [{:broadcast, all, @off, [@a, @c]}]

      assert SharedPlan.targets(parts, all, all ++ [@d], []) == []
      assert SharedPlan.targets(parts, all ++ [@d], all, []) == []
      assert SharedPlan.targets(parts, nil, all, []) == []
      assert SharedPlan.targets(parts, all, nil, []) == []
      assert SharedPlan.targets(parts, [], [], []) == []
    end

    test "else each group reaching only bulbs of the class, its exact bulbs with it" do
      parts = [{@off, [@a, @b, @c], [@a, @c]}, {@warm, [@d, @e], [@d, @e]}]
      reach = [{1, [@a, @b]}, {2, [@d, @e]}]

      assert SharedPlan.targets(parts, nil, nil, reach) ==
               [{{:group, 1}, [@a, @b], @off, [@a]}, {{:group, 2}, [@d, @e], @warm, [@d, @e]}]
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
