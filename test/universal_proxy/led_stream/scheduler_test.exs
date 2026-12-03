defmodule UniversalProxy.LedStream.SchedulerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.{Color, Scheduler}
  alias UniversalProxy.TuyaBeaconMesh.Dp

  @a {:group, 1}
  @b {:group, 2}
  @c {:node, "porch"}

  @red {255, 0, 0}
  @green {0, 255, 0}
  @blue {0, 0, 255}

  # Idle re-asserts off unless a test is about them.
  defp sched(dests \\ [@a, @b, @c], opts \\ []) do
    {:ok, s} = Scheduler.new(dests, Keyword.put_new(opts, :idle_assert_ms, :off))
    s
  end

  # Sends what's due at `now` and marks it aired.
  defp air(s, now) do
    {{:send, dest, dps, _w}, s} = Scheduler.next(s, now)
    {dest, dps, Scheduler.settle(s, :aired, now)}
  end

  describe "new/2" do
    test "defaults" do
      {:ok, s} = Scheduler.new([@a, @b, @c])
      assert %{window_ms: 100, threshold: 3, assert_ms: 1_000, flush_ms: 250} = s
      assert %{idle_assert_ms: 1_000, idle_assert_spacing_ms: 250, max_backoff_ms: 2_000} = s
      assert %{dest_interval_ms: 120, total_interval_ms: 120} = s
      assert Scheduler.active_dests(s) == [@a, @b, @c]
    end

    test "validates options by key" do
      for {key, bad} <- [
            window_ms: 10,
            window_ms: 3_001,
            threshold: 0,
            threshold: 256,
            assert_ms: 0,
            idle_assert_ms: 0,
            idle_assert_ms: :never,
            idle_assert_spacing_ms: -1,
            flush_ms: 0,
            dest_interval_ms: 0,
            dest_interval_ms: 49,
            total_interval_ms: 0,
            total_interval_ms: :fast,
            max_backoff_ms: -1,
            color: [gamma: -1],
            color: :bad,
            nope: 1
          ] do
        assert {:error, {:bad_option, ^key}} = Scheduler.new([@a], [{key, bad}])
      end

      assert {:ok, %{color: %{gamma: 2.2}}} = Scheduler.new([@a], color: [gamma: 2.2])
      assert {:ok, %{total_interval_ms: 50}} = Scheduler.new([@a], total_interval_ms: 50)
    end

    test "duplicate dests are kept once, in first-seen order" do
      assert Scheduler.active_dests(sched([@b, @a, @b])) == [@b, @a]
    end
  end

  test "idle with nothing to send; no sequence number spent" do
    s = sched()
    assert {:idle, ^s} = Scheduler.next(s, 0)
  end

  test "the first frame to a dest asserts on + music mode; then busy until settled" do
    s = Scheduler.put(sched(), [{@a, @red}], 0)
    assert {{:send, @a, dps, 100}, s} = Scheduler.next(s, 0)
    assert dps == Color.assert_dps({0, 100, 100})
    assert Scheduler.in_flight(s) == @a
    assert {:busy, ^s} = Scheduler.next(s, 500)

    s = Scheduler.settle(s, :aired, 100)
    assert Scheduler.in_flight(s) == nil
    assert {:idle, _} = Scheduler.next(s, 500)
  end

  describe "threshold and flush" do
    test "a sub-threshold change waits for the colour to settle, then goes" do
      {_, _, s} = air(Scheduler.put(sched(), [{@a, {100, 100, 100}}], 0), 0)
      s = Scheduler.put(s, [{@a, {102, 102, 102}}], 200)
      assert {{:wait, 250}, s} = Scheduler.next(s, 200)
      assert {{:send, @a, dps, _}, _} = Scheduler.next(s, 450)
      assert dps == Color.music_dps(Color.to_hsv({102, 102, 102}))
    end

    test "a change of at least the threshold goes at once" do
      {_, _, s} = air(Scheduler.put(sched(), [{@a, {100, 100, 100}}], 0), 0)
      s = Scheduler.put(s, [{@a, {103, 100, 100}}], 300)
      assert {{:send, @a, _, _}, _} = Scheduler.next(s, 300)
    end

    test "a fade ending on black from near-black still goes dark" do
      {_, _, s} = air(Scheduler.put(sched(), [{@a, {2, 2, 2}}], 0), 0)
      s = Scheduler.put(s, [{@a, {0, 0, 0}}], 200)
      assert {{:wait, _}, s} = Scheduler.next(s, 200)
      assert {{:send, @a, dps, _}, _} = Scheduler.next(s, 450)
      assert dps == Color.music_dps({0, 0, 0})
    end

    test "a colour with the same bulb payload as the last one sent is never sent" do
      {_, _, s} = air(Scheduler.put(sched(), [{@a, {255, 0, 0}}], 0), 0)
      # {254, 0, 0} rounds to the same {0, 100, 100}.
      s = Scheduler.put(s, [{@a, {254, 0, 0}}], 200)
      assert {:idle, _} = Scheduler.next(s, 10_000)
    end

    test "a colour that returns to what was sent is no longer due" do
      {_, _, s} = air(Scheduler.put(sched(), [{@a, @red}], 0), 0)
      s = s |> Scheduler.put([{@a, @green}], 100) |> Scheduler.put([{@a, @red}], 150)
      assert {:idle, _} = Scheduler.next(s, 500)
    end
  end

  test "oldest change first; insertion order breaks ties; latest colour wins" do
    s =
      sched([@a, @b, @c], total_interval_ms: 50, dest_interval_ms: 50)
      |> Scheduler.put([{@c, @red}], 0)
      |> Scheduler.put([{@b, @red}, {@a, @red}], 10)
      |> Scheduler.put([{@b, @green}], 20)

    {d1, _, s} = air(s, 30)
    {d2, _, s} = air(s, 80)
    {d3, dps3, s} = air(s, 130)
    assert [d1, d2, d3] == [@c, @a, @b]
    assert dps3 == Color.assert_dps({120, 100, 100})
    assert {:idle, _} = Scheduler.next(s, 200)
  end

  test "every dest gets a turn when all change every frame" do
    s = sched([@a, @b, @c])

    {sent, _s} =
      Enum.reduce(1..9, {[], s}, fn i, {acc, s} ->
        colour = {rem(i * 40, 256), 0, 0}
        s = Scheduler.put(s, [{@a, colour}, {@b, colour}, {@c, colour}], i * 120)
        {dest, _dps, s} = air(s, i * 120)
        {[dest | acc], s}
      end)

    assert Enum.frequencies(sent) == %{@a => 3, @b => 3, @c => 3}
  end

  describe "music-mode re-assert" do
    test "rides along with colour frames from assert_ms on (boundary)" do
      s = sched([@a])
      {_, dps, s} = air(Scheduler.put(s, [{@a, @red}], 0), 0)
      assert length(dps) == 3

      {_, dps, s} = air(Scheduler.put(s, [{@a, @green}], 999), 999)
      assert dps == Color.music_dps({120, 100, 100})

      {_, dps, _s} = air(Scheduler.put(s, [{@a, @red}], 1_119), 1_119)
      assert dps == Color.assert_dps({0, 100, 100})

      {_, _, s} = air(Scheduler.put(sched([@a]), [{@a, @red}], 0), 0)
      {_, dps, _s} = air(Scheduler.put(s, [{@a, @green}], 1_000), 1_000)
      assert dps == Color.assert_dps({120, 100, 100})
    end

    test "a standing colour is re-asserted every idle_assert_ms" do
      s = sched([@a], idle_assert_ms: 1_000)
      {_, _, s} = air(Scheduler.put(s, [{@a, @red}], 0), 0)
      assert {{:wait, 1_000}, s} = Scheduler.next(s, 0)
      assert {{:wait, 1}, s} = Scheduler.next(s, 999)
      assert {{:send, @a, dps, _}, s} = Scheduler.next(s, 1_000)
      assert dps == Color.assert_dps({0, 100, 100})
      s = Scheduler.settle(s, :aired, 1_000)
      assert {{:wait, 1_000}, _} = Scheduler.next(s, 1_000)
    end

    test "idle re-asserts are spaced idle_assert_spacing_ms apart in all" do
      s = sched([@a, @b, @c], idle_assert_ms: 1_000)
      s = Scheduler.put(s, [{@a, @red}, {@b, @red}, {@c, @red}], 0)
      {_, _, s} = air(s, 0)
      {_, _, s} = air(s, 120)
      {_, _, s} = air(s, 240)
      # Due at 1000/1120/1240, but at least 250 ms apart.
      {d1, _, s} = air(s, 1_000)
      assert {{:wait, 250}, s} = Scheduler.next(s, 1_000)
      {d2, _, s} = air(s, 1_250)
      {d3, _, _} = air(s, 1_500)
      assert [d1, d2, d3] == [@a, @b, @c]
    end

    test "idle re-asserts never starve colour frames" do
      dests = for i <- 1..10, do: {:group, i}
      s = sched(dests, idle_assert_ms: 1_000)
      s = Scheduler.put(s, Enum.map(dests, &{&1, @red}), 0)

      {sent, _} =
        Enum.reduce(1..120, {[], s}, fn step, {acc, s} ->
          now = step * 120
          colour = if rem(step, 2) == 0, do: @green, else: @blue
          s = Scheduler.put(s, [{{:group, 1}, colour}], now)

          case Scheduler.next(s, now) do
            {{:send, d, dps, _}, s} -> {[{now, d, dps} | acc], Scheduler.settle(s, :aired, now)}
            {_, s} -> {acc, s}
          end
        end)

      late = Enum.filter(sent, fn {now, _, _} -> now > 2_000 end)
      colour_frames = Enum.count(late, fn {_, d, _} -> d == {:group, 1} end)
      idle_asserts = Enum.count(late, fn {_, d, _} -> d != {:group, 1} end)
      # Idle re-asserts get at most 4/s (one per 250 ms); colour keeps a
      # fair share of the ~8/s budget.
      assert idle_asserts <= div(120 * 120 - 2_000, 250) + 1
      assert colour_frames * 3 >= length(late)
      assert idle_asserts > 0
      # Every static dest was re-asserted at some point.
      assert late |> Enum.map(&elem(&1, 1)) |> MapSet.new() |> MapSet.size() == 10
    end

    test "reassert/3 makes dests due again with on + mode, even unchanged" do
      s = sched([@a, @b])
      s = Scheduler.put(s, [{@a, @red}, {@b, @red}], 0)
      {_, _, s} = air(s, 0)
      {_, _, s} = air(s, 120)
      assert {:idle, s} = Scheduler.next(s, 240)

      s = Scheduler.reassert(s, 300, [@b])
      assert {{:send, @b, dps, _}, s} = Scheduler.next(s, 300)
      assert length(dps) == 3
      s = Scheduler.settle(s, :aired, 300)
      assert {:idle, _} = Scheduler.next(s, 500)
    end

    test "reassert/3 on a dest with no colour waits for one; excluded stays out" do
      s = Scheduler.reassert(sched([@a]), 0)
      assert {:idle, s} = Scheduler.next(s, 0)
      assert {{:send, @a, _, _}, _} = s |> Scheduler.put([{@a, @red}], 1) |> Scheduler.next(1)

      s = sched([@a]) |> Scheduler.put([{@a, @red}], 0) |> Scheduler.exclude([@a])
      assert {:idle, _} = s |> Scheduler.reassert(10) |> Scheduler.next(10)
    end

    test "a reassert while a frame is in flight survives the frame failing" do
      s = sched([@a])
      {_, _, s} = air(Scheduler.put(s, [{@a, @red}], 0), 0)
      s = Scheduler.put(s, [{@a, @green}], 200)
      {{:send, @a, dps, _}, s} = Scheduler.next(s, 200)
      assert dps == Color.music_dps({120, 100, 100})
      s = s |> Scheduler.reassert(210) |> Scheduler.settle(:dropped, 220)
      assert {{:send, @a, dps, _}, _} = Scheduler.next(s, 1_000)
      assert dps == Color.assert_dps({120, 100, 100})
    end
  end

  describe "rate caps" do
    test "total cap spaces any two sends" do
      s = Scheduler.put(sched(), [{@a, @red}, {@b, @red}], 0)
      {_, _, s} = air(s, 0)
      assert {{:wait, 70}, s} = Scheduler.next(s, 50)
      assert {{:send, @b, _, _}, _} = Scheduler.next(s, 120)
    end

    test "per-dest cap spaces sends to one dest" do
      s = sched([@a, @b], dest_interval_ms: 300, total_interval_ms: 50)
      {_, _, s} = air(Scheduler.put(s, [{@a, @red}], 0), 0)
      s = Scheduler.put(s, [{@a, @green}], 10)
      assert {{:wait, 290}, s} = Scheduler.next(s, 10)

      s = Scheduler.put(s, [{@b, @red}], 60)
      assert {{:send, @b, _, _}, s} = Scheduler.next(s, 60)
      s = Scheduler.settle(s, :aired, 60)
      assert {{:wait, 200}, s} = Scheduler.next(s, 100)
      assert {{:send, @a, _, _}, _} = Scheduler.next(s, 300)
    end

    test "a fast failure loop is capped per dest, with a doubling backoff" do
      s =
        Scheduler.put(sched([@a], dest_interval_ms: 300, total_interval_ms: 50), [{@a, @red}], 0)

      {{:send, @a, _, _}, s} = Scheduler.next(s, 0)
      s = Scheduler.settle(s, {:error, :mesh_down}, 0)
      # interval 300 + backoff 300
      assert {{:wait, 600}, s} = Scheduler.next(s, 0)
      {{:send, @a, _, _}, s} = Scheduler.next(s, 600)
      s = Scheduler.settle(s, :dropped, 600)
      # interval 300 + backoff 600
      assert {{:wait, 900}, s} = Scheduler.next(s, 600)
      {{:send, @a, _, _}, s} = Scheduler.next(s, 1_500)
      s = Scheduler.settle(s, :aired, 1_500)
      s = Scheduler.put(s, [{@a, @green}], 1_500)
      assert {{:wait, 300}, _} = Scheduler.next(s, 1_500)
    end

    test "the backoff stops at max_backoff_ms" do
      s = sched([@a], dest_interval_ms: 100, total_interval_ms: 50, max_backoff_ms: 250)
      s = Scheduler.put(s, [{@a, @red}], 0)

      {waits, _} =
        Enum.reduce(1..6, {[], {s, 0}}, fn _, {acc, {s, now}} ->
          {{:send, @a, _, _}, s} = Scheduler.next(s, now)
          s = Scheduler.settle(s, :dropped, now)
          {{:wait, ms}, s} = Scheduler.next(s, now)
          {[ms | acc], {s, now + ms}}
        end)

      # interval 100 + backoff 100, 200, then capped at 250
      assert Enum.reverse(waits) == [200, 300, 350, 350, 350, 350]
    end

    test "a dest that keeps failing goes to the back of the line and can't starve others" do
      s = sched([@a, @b], dest_interval_ms: 300, total_interval_ms: 50)
      s = s |> Scheduler.put([{@a, @red}], 0) |> Scheduler.put([{@b, @red}], 1)
      {{:send, @a, _, _}, s} = Scheduler.next(s, 10)
      s = Scheduler.settle(s, :dropped, 10)
      assert {{:send, @b, _, _}, _} = Scheduler.next(s, 60)
    end

    test "with equal intervals a failing dest still yields its turn" do
      s = sched([@a, @b])
      s = s |> Scheduler.put([{@a, @red}], 0) |> Scheduler.put([{@b, @red}], 1)

      sent =
        Enum.reduce(0..9, {[], s}, fn i, {acc, s} ->
          now = 10 + i * 120

          case Scheduler.next(s, now) do
            {{:send, @a, _, _}, s} -> {[@a | acc], Scheduler.settle(s, :dropped, now)}
            {{:send, d, _, _}, s} -> {[d | acc], Scheduler.settle(s, :aired, now)}
            {_, s} -> {acc, s}
          end
        end)
        |> elem(0)

      assert @b in sent
    end

    # Runs `rounds` radio slots `step` ms apart from `from`; `failing` always
    # fails, everything else airs. Returns the {dest, dps} sent, in order.
    defp run_with_failing(s, failing, from, step, rounds) do
      Enum.reduce(0..(rounds - 1), {[], s}, fn i, {acc, s} ->
        now = from + i * step

        case Scheduler.next(s, now) do
          {{:send, ^failing, dps, _}, s} ->
            {[{failing, dps} | acc], Scheduler.settle(s, :dropped, now)}

          {{:send, d, dps, _}, s} ->
            {[{d, dps} | acc], Scheduler.settle(s, :aired, now)}

          {_, s} ->
            {acc, s}
        end
      end)
      |> then(fn {acc, s} -> {Enum.reverse(acc), s} end)
    end

    for backoff <- [0, 2_000] do
      test "a failing sub-threshold flush yields its turn (max_backoff_ms #{backoff})" do
        grey = {100, 100, 100}
        lighter = {102, 102, 102}
        s = sched([@a, @b], max_backoff_ms: unquote(backoff))
        s = Scheduler.put(s, [{@a, grey}, {@b, grey}], 0)
        {_, _, s} = air(s, 0)
        {_, _, s} = air(s, 120)
        # Both below the threshold: they go out only via the flush, @a first.
        s = Scheduler.put(s, [{@a, lighter}, {@b, lighter}], 1_000)
        {sent, _} = run_with_failing(s, @a, 1_250, 120, 10)

        assert Enum.any?(sent, fn {d, dps} ->
                 d == @b and Enum.member?(dps, hd(Color.music_dps(Color.to_hsv(lighter))))
               end)
      end

      test "a failing idle re-assert yields its turn (max_backoff_ms #{backoff})" do
        s = sched([@a, @b], idle_assert_ms: 1_000, max_backoff_ms: unquote(backoff))
        s = Scheduler.put(s, [{@a, @red}, {@b, @red}], 0)
        {_, _, s} = air(s, 0)
        {_, _, s} = air(s, 120)
        {sent, _} = run_with_failing(s, @a, 1_000, 125, 20)
        assert {@b, Color.assert_dps(Color.to_hsv(@red))} in sent
      end
    end

    test "works on a negative monotonic clock" do
      t = -1_000_000

      s =
        Scheduler.put(
          sched([@a, @b], dest_interval_ms: 300, total_interval_ms: 100),
          [{@a, @red}, {@b, @red}],
          t
        )

      {_, _, s} = air(s, t)
      assert {{:wait, 100}, s} = Scheduler.next(s, t)
      {_, _, s} = air(s, t + 100)
      s = Scheduler.put(s, [{@a, @green}], t + 100)
      assert {{:wait, 200}, _} = Scheduler.next(s, t + 100)
    end

    test "a dest dropped by one restart and re-added keeps its per-dest cap" do
      s = sched([@a], dest_interval_ms: 300, total_interval_ms: 50)
      {_, _, s} = air(Scheduler.put(s, [{@a, @red}], 0), 0)
      s = s |> Scheduler.restart([@b]) |> Scheduler.restart([@a])
      s = Scheduler.put(s, [{@a, @green}], 50)
      assert {{:wait, 250}, _} = Scheduler.next(s, 50)
    end

    test "...and its failure backoff, even when it failed after leaving" do
      s = sched([@a], dest_interval_ms: 100, total_interval_ms: 50)
      {{:send, @a, _, _}, s} = Scheduler.next(Scheduler.put(s, [{@a, @red}], 0), 0)
      s = Scheduler.restart(s, [@b])
      s = Scheduler.settle(s, {:error, :x}, 10)
      s = s |> Scheduler.restart([@a]) |> Scheduler.put([{@a, @red}], 60)
      # failed at 10: interval 100 + backoff 100
      assert {{:wait, 150}, _} = Scheduler.next(s, 60)
    end

    test "cooldown history of departed dests is bounded and expires" do
      s = sched([], dest_interval_ms: 50, total_interval_ms: 50)

      s =
        Enum.reduce(0..99, s, fn i, s ->
          dest = {:group, i}
          t = i * 50
          s = s |> Scheduler.restart([dest]) |> Scheduler.put([{dest, @red}], t)
          {_, _, s} = air(s, t)
          s
        end)

      s = Scheduler.restart(s, [])
      assert Scheduler.cooldown_size(s) <= 64
      # Everything but the last dest's cooldown expired by the last send.
      assert Scheduler.cooldown_size(s) <= 2
    end

    test "the caps hold across restart/2 and reset/1" do
      s = Scheduler.put(sched([@a]), [{@a, @red}], 0)
      {_, _, s} = air(s, 0)
      s = s |> Scheduler.restart([@a, @b]) |> Scheduler.put([{@a, @red}, {@b, @red}], 10)
      assert {{:wait, 110}, s} = Scheduler.next(s, 10)
      {{:send, _, dps, _}, s} = Scheduler.next(s, 120)
      # restart: every dest re-enters music mode
      assert length(dps) == 3

      s =
        s
        |> Scheduler.settle(:aired, 120)
        |> Scheduler.reset()
        |> Scheduler.put([{@a, @red}], 130)

      assert {{:wait, 110}, _} = Scheduler.next(s, 130)
    end
  end

  describe "settle/3" do
    test "a dropped frame keeps the newest colour put while in flight" do
      s = Scheduler.put(sched([@a]), [{@a, @red}], 0)
      {{:send, @a, _, _}, s} = Scheduler.next(s, 0)
      s = s |> Scheduler.put([{@a, @green}], 5) |> Scheduler.settle(:dropped, 10)
      assert {{:send, @a, dps, _}, _} = Scheduler.next(s, 1_000)
      assert dps == Color.assert_dps({120, 100, 100})
    end

    test "dropped, then the colour returns to what aired before: nothing due" do
      s = sched([@a])
      {_, _, s} = air(Scheduler.put(s, [{@a, @red}], 0), 0)
      s = Scheduler.put(s, [{@a, @green}], 200)
      {{:send, @a, _, _}, s} = Scheduler.next(s, 200)
      s = s |> Scheduler.put([{@a, @red}], 210) |> Scheduler.settle(:dropped, 220)
      assert {:idle, _} = Scheduler.next(s, 5_000)
    end

    test "aired while a newer colour came in leaves it due" do
      s = Scheduler.put(sched([@a]), [{@a, @red}], 0)
      {{:send, @a, _, _}, s} = Scheduler.next(s, 0)
      s = s |> Scheduler.put([{@a, @green}], 5) |> Scheduler.settle(:aired, 10)
      assert {{:send, @a, dps, _}, _} = Scheduler.next(s, 120)
      assert dps == Color.music_dps({120, 100, 100})
    end

    test "with nothing in flight it is a no-op" do
      s = sched()
      assert Scheduler.settle(s, :aired, 0) == s
      assert Scheduler.settle(s, :dropped, 0) == s
    end

    test "the frame in flight survives restart/2; one frame in flight holds" do
      s = Scheduler.put(sched([@a]), [{@a, @red}], 0)
      {{:send, @a, _, _}, s} = Scheduler.next(s, 0)
      s = s |> Scheduler.restart([@b]) |> Scheduler.put([{@b, @red}], 200)
      assert Scheduler.in_flight(s) == @a
      assert {:busy, s} = Scheduler.next(s, 200)
      s = Scheduler.settle(s, :dropped, 210)
      assert {{:send, @b, _, _}, _} = Scheduler.next(s, 210)
    end
  end

  test "exclude/2 drops a dest from the stream until restart" do
    s = Scheduler.put(sched([@a, @b]), [{@a, @red}, {@b, @red}], 0)
    s = Scheduler.exclude(s, [@a, {:group, 99}])
    assert Scheduler.active_dests(s) == [@b]
    {dest, _, s} = air(s, 0)
    assert dest == @b
    s = Scheduler.put(s, [{@a, @green}], 500)
    assert {:idle, s} = Scheduler.next(s, 500)
    assert Scheduler.active_dests(Scheduler.reset(s)) == [@b]
    assert Scheduler.active_dests(Scheduler.restart(s, [@a, @b])) == [@a, @b]
  end

  test "a frame in flight to an excluded dest stays tracked until settled" do
    s = Scheduler.put(sched([@a]), [{@a, @red}], 0)
    {{:send, @a, _, _}, s} = Scheduler.next(s, 0)
    s = Scheduler.exclude(s, [@a])
    assert {:busy, s} = Scheduler.next(s, 500)
    s = Scheduler.settle(s, :dropped, 500)
    assert {:idle, _} = Scheduler.next(s, 5_000)
  end

  test "reset/1 forgets colours, keeps exclusions; dests re-enter music mode" do
    s = Scheduler.put(sched([@a, @b]), [{@a, @red}, {@b, @red}], 0)
    s = Scheduler.exclude(s, [@b])
    {_, _, s} = air(s, 0)
    s = Scheduler.reset(s)
    assert {:idle, s} = Scheduler.next(s, 1_000)
    assert Scheduler.active_dests(s) == [@a]
    {{:send, @a, dps, _}, _} = s |> Scheduler.put([{@a, @red}], 1_000) |> Scheduler.next(1_000)
    assert length(dps) == 3
  end

  test "unknown dests are ignored" do
    s = Scheduler.put(sched([@a]), [{@b, @red}], 0)
    assert {:idle, _} = Scheduler.next(s, 0)
  end

  @dests [@a, @b, @c, :broadcast]
  defp rgb_gen, do: tuple({integer(0..255), integer(0..255), integer(0..255)})

  property "one frame in flight, caps held (any intervals), payloads fit, excluded never sent" do
    op =
      one_of([
        tuple({constant(:put), member_of(@dests), rgb_gen()}),
        constant(:next),
        constant(:next),
        member_of([{:settle, :aired}, {:settle, :dropped}, {:settle, {:error, :x}}]),
        tuple({constant(:exclude), member_of(@dests)}),
        constant(:reassert),
        constant(:reset),
        tuple({constant(:restart), list_of(member_of(@dests), max_length: 4)})
      ])

    check all(
            total <- integer(50..300),
            per <- integer(50..300),
            idle <- member_of([:off, 500, 1_000]),
            ops <- list_of(tuple({integer(0..200), op}), max_length: 80)
          ) do
      {:ok, s} =
        Scheduler.new(@dests,
          total_interval_ms: total,
          dest_interval_ms: per,
          idle_assert_ms: idle
        )

      init = %{s: s, now: 0, last: nil, per: %{}, excl: MapSet.new()}

      Enum.reduce(ops, init, fn {gap, op}, m ->
        m = %{m | now: m.now + gap}
        step(m, op, total, per)
      end)
    end
  end

  defp step(m, {:put, d, rgb}, _t, _p), do: %{m | s: Scheduler.put(m.s, [{d, rgb}], m.now)}
  defp step(m, {:settle, o}, _t, _p), do: %{m | s: Scheduler.settle(m.s, o, m.now)}
  defp step(m, :reassert, _t, _p), do: %{m | s: Scheduler.reassert(m.s, m.now)}
  defp step(m, :reset, _t, _p), do: %{m | s: Scheduler.reset(m.s)}

  defp step(m, {:exclude, d}, _t, _p),
    do: %{m | s: Scheduler.exclude(m.s, [d]), excl: MapSet.put(m.excl, d)}

  defp step(m, {:restart, ds}, _t, _p),
    do: %{m | s: Scheduler.restart(m.s, ds), excl: MapSet.new()}

  defp step(m, :next, total, per) do
    in_flight = Scheduler.in_flight(m.s)

    case Scheduler.next(m.s, m.now) do
      {{:send, d, dps, 100}, s} ->
        assert in_flight == nil
        refute MapSet.member?(m.excl, d)
        assert m.last == nil or m.now - m.last >= total
        assert m.per[d] == nil or m.now - m.per[d] >= per
        assert {:ok, bin} = Dp.encode(dps)
        assert byte_size(bin) <= 16
        %{m | s: s, last: m.now, per: Map.put(m.per, d, m.now)}

      {:busy, s} ->
        assert in_flight != nil
        %{m | s: s}

      {{:wait, ms}, s} ->
        assert ms > 0
        %{m | s: s}

      {:idle, s} ->
        %{m | s: s}
    end
  end

  property "the final colour of every dest is eventually sent" do
    check all(
            puts <- list_of(tuple({integer(0..50), member_of(@dests), rgb_gen()}), max_length: 60)
          ) do
      {s, now, finals, sent} =
        Enum.reduce(puts, {sched(@dests), 0, %{}, %{}}, fn {gap, d, rgb},
                                                           {s, now, finals, sent} ->
          now = now + gap
          s = Scheduler.put(s, [{d, rgb}], now)
          {s, sent} = drain_once(s, now, sent)
          {s, now, Map.put(finals, d, rgb), sent}
        end)

      sent = drain(s, now, sent, 0)

      for {d, rgb} <- finals do
        expected = Color.payload(Color.to_hsv(rgb))
        assert {13, :raw, ^expected} = List.last(Map.fetch!(sent, d))
      end
    end
  end

  property "a dest that always fails never starves the others' final colours" do
    check all(
            puts <- list_of(tuple({integer(0..50), member_of(@dests), rgb_gen()}), max_length: 40),
            failing <- member_of(@dests),
            outcome <- member_of([:dropped, {:error, :mesh_down}]),
            backoff <- member_of([0, 2_000]),
            idle <- member_of([:off, 1_000])
          ) do
      s = sched(@dests, max_backoff_ms: backoff, idle_assert_ms: idle)

      settle = fn s, d, now ->
        Scheduler.settle(s, if(d == failing, do: outcome, else: :aired), now)
      end

      {s, now, finals, sent} =
        Enum.reduce(puts, {s, 0, %{}, %{}}, fn {gap, d, rgb}, {s, now, finals, sent} ->
          now = now + gap
          s = Scheduler.put(s, [{d, rgb}], now)

          {s, sent} =
            case Scheduler.next(s, now) do
              {{:send, d, dps, _}, s} -> {settle.(s, d, now), Map.put(sent, d, dps)}
              {_, s} -> {s, sent}
            end

          {s, now, Map.put(finals, d, rgb), sent}
        end)

      # Bounded drain: the failing dest stays due for ever.
      {_s, _now, sent} =
        Enum.reduce_while(1..200, {s, now, sent}, fn _, {s, now, sent} ->
          case Scheduler.next(s, now) do
            {{:send, d, dps, _}, s} -> {:cont, {settle.(s, d, now), now, Map.put(sent, d, dps)}}
            {{:wait, ms}, s} -> {:cont, {s, now + ms, sent}}
            {:idle, _} -> {:halt, {s, now, sent}}
          end
        end)

      for {d, rgb} <- finals, d != failing do
        expected = Color.payload(Color.to_hsv(rgb))
        assert {13, :raw, ^expected} = List.last(Map.fetch!(sent, d))
      end
    end
  end

  defp drain_once(s, now, sent) do
    case Scheduler.next(s, now) do
      {{:send, d, dps, _}, s} -> {Scheduler.settle(s, :aired, now), Map.put(sent, d, dps)}
      {_, s} -> {s, sent}
    end
  end

  # Runs the scheduler to :idle; the last DP list sent per dest.
  defp drain(s, now, sent, guard) when guard < 500 do
    case Scheduler.next(s, now) do
      {{:send, d, dps, _}, s} ->
        drain(Scheduler.settle(s, :aired, now), now, Map.put(sent, d, dps), guard + 1)

      {{:wait, ms}, s} ->
        drain(s, now + ms, sent, guard + 1)

      {:idle, _} ->
        sent
    end
  end
end
