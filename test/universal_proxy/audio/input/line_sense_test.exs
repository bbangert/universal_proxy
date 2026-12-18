defmodule UniversalProxy.Audio.Input.LineSenseTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.Audio.Input.LineSense

  # 20 ms of 48 kHz stereo S16LE: 960 sample pairs, 3840 bytes.
  @pairs 960

  # Constant-amplitude square wave alternating sign each pair; peak = amp.
  defp frame(amp) do
    for i <- 1..@pairs, into: <<>> do
      s = if rem(i, 2) == 0, do: amp, else: -amp
      <<s::signed-little-16, s::signed-little-16>>
    end
  end

  defp silence, do: :binary.copy(<<0>>, @pairs * 4)

  defp loud, do: frame(1000)
  defp quiet, do: frame(10)

  # Feeds a list of peaks, returning {detector, results}.
  defp feed_all(d, peaks) do
    Enum.map_reduce(peaks, d, fn p, acc ->
      {acc, r} = LineSense.feed(acc, p)
      {r, acc}
    end)
    |> then(fn {results, d} -> {d, results} end)
  end

  @loud 1000
  @quiet 0

  describe "peak_s16le/1" do
    test "silence is 0" do
      assert LineSense.peak_s16le(silence()) == 0
    end

    test "positive peak" do
      assert LineSense.peak_s16le(
               <<5::signed-little-16, 300::signed-little-16, 7::signed-little-16>>
             ) ==
               300
    end

    test "negative peak larger in magnitude wins" do
      assert LineSense.peak_s16le(<<300::signed-little-16, -500::signed-little-16>>) == 500
    end

    test "-32768 gives 32768" do
      assert LineSense.peak_s16le(<<-32_768::signed-little-16>>) == 32_768
    end

    test "32767 gives 32767" do
      assert LineSense.peak_s16le(<<32_767::signed-little-16>>) == 32_767
    end

    test "empty binary is 0" do
      assert LineSense.peak_s16le(<<>>) == 0
    end

    test "trailing odd byte is ignored" do
      assert LineSense.peak_s16le(<<100::signed-little-16, 0xFF>>) == 100
      assert LineSense.peak_s16le(<<0xFF>>) == 0
    end

    test "a single-sample click inside a silent frame" do
      pre = :binary.copy(<<0>>, 1000)
      post = :binary.copy(<<0>>, 3840 - 1000 - 2)
      bin = pre <> <<-4321::signed-little-16>> <> post
      assert byte_size(bin) == 3840
      assert LineSense.peak_s16le(bin) == 4321
    end

    test "both channels are considered" do
      assert LineSense.peak_s16le(<<10::signed-little-16, -900::signed-little-16>>) == 900
      assert LineSense.peak_s16le(<<900::signed-little-16, 10::signed-little-16>>) == 900
    end

    test "synthesized frame peak equals its amplitude" do
      assert LineSense.peak_s16le(frame(1234)) == 1234
    end
  end

  describe "threshold_linear/2" do
    test "-60 dBFS at 16 bits is 33" do
      assert LineSense.threshold_linear(-60) == 33
      assert LineSense.threshold_linear(-60.0, 16) == 33
    end

    test "0 dBFS is full scale" do
      assert LineSense.threshold_linear(0) == 32_768
    end

    test "very low levels clamp to 1" do
      assert LineSense.threshold_linear(-90) == 1
      assert LineSense.threshold_linear(-120) == 1
      assert LineSense.threshold_linear(-1000) == 1
    end

    test "24-bit -60 dBFS is 8389" do
      assert LineSense.threshold_linear(-60, 24) == 8389
    end

    test "-6 dBFS is about half scale" do
      assert LineSense.threshold_linear(-6) == 16_423
    end

    test "invalid arguments raise" do
      for args <- [[1], ["x"], [-60, 0], [-60, 1.5]] do
        assert_raise FunctionClauseError, fn -> apply(LineSense, :threshold_linear, args) end
      end
    end
  end

  describe "new/1" do
    test "starts unknown and unsettled" do
      d = LineSense.new()
      assert LineSense.signal(d) == :unknown
      refute LineSense.settled?(d)
    end

    test "rejects bad options" do
      assert_raise ArgumentError, fn -> LineSense.new(present_frames: 0) end
      assert_raise ArgumentError, fn -> LineSense.new(present_frames: -1) end
      assert_raise ArgumentError, fn -> LineSense.new(present_frames: 1.5) end
      assert_raise ArgumentError, fn -> LineSense.new(absent_frames: 0) end
      assert_raise ArgumentError, fn -> LineSense.new(absent_frames: "5") end
      assert_raise ArgumentError, fn -> LineSense.new(threshold_dbfs: 3) end
      assert_raise ArgumentError, fn -> LineSense.new(threshold_dbfs: :loud) end
      assert_raise ArgumentError, ~r/unknown/, fn -> LineSense.new(bogus: 1) end
    end

    test ":bits scales the threshold, including after set_threshold_dbfs" do
      d = LineSense.new(present_frames: 1, bits: 24)
      assert {_, :present} = LineSense.feed(d, 8389)
      assert {_, :absent} = LineSense.feed(d, 8388)

      d = LineSense.set_threshold_dbfs(d, -80)
      assert {_, :present} = LineSense.feed(d, 839)
      assert {_, :absent} = LineSense.feed(d, 838)

      assert_raise ArgumentError, fn -> LineSense.new(bits: 0) end
    end

    test "accepts a zero and a float threshold" do
      assert %{} = LineSense.new(threshold_dbfs: 0)
      assert %{} = LineSense.new(threshold_dbfs: -42.5)
    end

    test "defaults: 5 loud frames present, then 249 quiet unchanged, 250th absent" do
      d = LineSense.new()
      {d, results} = feed_all(d, List.duplicate(@loud, 5))
      assert results == [:unchanged, :unchanged, :unchanged, :unchanged, :present]
      assert LineSense.signal(d) == :present

      {d, results} = feed_all(d, List.duplicate(@quiet, 249))
      assert Enum.all?(results, &(&1 == :unchanged))
      assert LineSense.signal(d) == :present

      assert {d, :absent} = LineSense.feed(d, @quiet)
      assert LineSense.signal(d) == :absent
    end

    test "default threshold is -60 dBFS (33 loud, 32 quiet)" do
      d = LineSense.new(present_frames: 1)
      assert {_, :present} = LineSense.feed(d, 33)
      assert {_, :absent} = LineSense.feed(d, 32)
    end
  end

  describe "first decision" do
    test "all K loud frames decide present on frame K" do
      d = LineSense.new(present_frames: 4)
      {d, results} = feed_all(d, List.duplicate(@loud, 4))
      assert results == [:unchanged, :unchanged, :unchanged, :present]
      assert LineSense.signal(d) == :present
      assert LineSense.settled?(d)
    end

    test "silence decides absent on frame K, not M" do
      d = LineSense.new(present_frames: 4, absent_frames: 100)
      {d, results} = feed_all(d, List.duplicate(@quiet, 4))
      assert results == [:unchanged, :unchanged, :unchanged, :absent]
      assert LineSense.signal(d) == :absent
    end

    test "a quiet first frame does not shortcut the decision" do
      d = LineSense.new(present_frames: 3)
      {d, results} = feed_all(d, [@quiet, @loud, @loud])
      assert results == [:unchanged, :unchanged, :absent]
      assert LineSense.signal(d) == :absent
    end

    test "one quiet frame among K makes the first decision absent" do
      d = LineSense.new(present_frames: 5)
      {_, results} = feed_all(d, [@loud, @loud, @quiet, @loud, @loud])
      assert List.last(results) == :absent
      assert Enum.take(results, 4) == [:unchanged, :unchanged, :unchanged, :unchanged]
    end

    test "K = 1 decides on the first frame" do
      d = LineSense.new(present_frames: 1)
      assert {d1, :present} = LineSense.feed(d, @loud)
      assert LineSense.signal(d1) == :present
      assert {d2, :absent} = LineSense.feed(d, @quiet)
      assert LineSense.signal(d2) == :absent
    end

    test "loud run carries over an absent first decision" do
      d = LineSense.new(present_frames: 5)
      {d, results} = feed_all(d, [@quiet, @loud, @loud, @loud, @loud])
      assert results == [:unchanged, :unchanged, :unchanged, :unchanged, :absent]
      assert LineSense.signal(d) == :absent

      assert {d, :present} = LineSense.feed(d, @loud)
      assert LineSense.signal(d) == :present
    end

    test "carry-over is broken by a quiet frame after the decision" do
      d = LineSense.new(present_frames: 5)
      {d, _} = feed_all(d, [@quiet, @loud, @loud, @loud, @loud])
      {d, :unchanged} = LineSense.feed(d, @quiet)
      {d, results} = feed_all(d, [@loud, @loud, @loud, @loud, @loud])
      assert results == [:unchanged, :unchanged, :unchanged, :unchanged, :present]
      assert LineSense.signal(d) == :present
    end
  end

  describe "from absent" do
    setup do
      d = LineSense.new(present_frames: 3, absent_frames: 4)
      {d, _} = feed_all(d, [@quiet, @quiet, @quiet])
      assert LineSense.signal(d) == :absent
      %{d: d}
    end

    test "K consecutive loud frames give present", %{d: d} do
      {d, results} = feed_all(d, [@loud, @loud, @loud])
      assert results == [:unchanged, :unchanged, :present]
      assert LineSense.signal(d) == :present
    end

    test "a quiet frame resets the loud run", %{d: d} do
      {d, results} = feed_all(d, [@loud, @loud, @quiet, @loud, @loud])
      assert results == [:unchanged, :unchanged, :unchanged, :unchanged, :unchanged]
      assert LineSense.signal(d) == :absent
      assert {_, :present} = LineSense.feed(d, @loud)
    end

    test "staying quiet is unchanged, not repeated absent", %{d: d} do
      {_, results} = feed_all(d, List.duplicate(@quiet, 20))
      assert Enum.all?(results, &(&1 == :unchanged))
    end

    test "a one-frame click never produces present", %{d: d} do
      {d, results} = feed_all(d, [@quiet, @loud, @quiet, @quiet, @loud, @quiet])
      assert Enum.all?(results, &(&1 == :unchanged))
      assert LineSense.signal(d) == :absent
    end
  end

  describe "from present" do
    setup do
      d = LineSense.new(present_frames: 3, absent_frames: 4)
      {d, _} = feed_all(d, [@loud, @loud, @loud])
      assert LineSense.signal(d) == :present
      %{d: d}
    end

    test "M consecutive quiet frames give absent", %{d: d} do
      {d, results} = feed_all(d, List.duplicate(@quiet, 4))
      assert results == [:unchanged, :unchanged, :unchanged, :absent]
      assert LineSense.signal(d) == :absent
    end

    test "M-1 quiet, one loud, M-1 quiet stays present", %{d: d} do
      {d, results} = feed_all(d, [@quiet, @quiet, @quiet, @loud, @quiet, @quiet, @quiet])
      assert Enum.all?(results, &(&1 == :unchanged))
      assert LineSense.signal(d) == :present
      assert {_, :absent} = LineSense.feed(d, @quiet)
    end

    test "a one-frame dropout never produces absent", %{d: d} do
      {d, results} = feed_all(d, [@loud, @quiet, @loud, @loud, @quiet, @loud])
      assert Enum.all?(results, &(&1 == :unchanged))
      assert LineSense.signal(d) == :present
    end

    test "loud audio stays unchanged", %{d: d} do
      {_, results} = feed_all(d, List.duplicate(@loud, 20))
      assert Enum.all?(results, &(&1 == :unchanged))
    end

    test "full cycle present -> absent -> present", %{d: d} do
      {d, [_, _, _, :absent]} = feed_all(d, List.duplicate(@quiet, 4))
      {d, results} = feed_all(d, [@loud, @loud, @loud])
      assert results == [:unchanged, :unchanged, :present]
      assert LineSense.signal(d) == :present
    end
  end

  describe "threshold boundary" do
    test "peak exactly at threshold is loud, one below is quiet" do
      d = LineSense.new(present_frames: 1, threshold_dbfs: -60)
      assert {_, :present} = LineSense.feed(d, 33)
      assert {_, :absent} = LineSense.feed(d, 32)
    end

    test "feed_frame: -59 dBFS frame is loud, -61 dBFS frame is quiet" do
      d = LineSense.new(present_frames: 1)
      assert {_, :present} = LineSense.feed_frame(d, frame(LineSense.threshold_linear(-59)))
      assert {_, :absent} = LineSense.feed_frame(d, frame(LineSense.threshold_linear(-61)))
    end

    test "feed_frame uses the peak of the whole frame" do
      d = LineSense.new(present_frames: 1)
      assert {_, :absent} = LineSense.feed_frame(d, silence())

      click =
        binary_part(silence(), 0, 1000) <>
          <<2000::signed-little-16>> <> binary_part(silence(), 0, 3840 - 1002)

      assert {_, :present} = LineSense.feed_frame(d, click)
    end

    test "feed_frame equals feed with the computed peak" do
      d = LineSense.new(present_frames: 2)
      {d1, r1} = LineSense.feed_frame(d, loud())
      {d2, r2} = LineSense.feed(d, LineSense.peak_s16le(loud()))
      assert {d1, r1} == {d2, r2}

      assert {_, :absent} =
               LineSense.feed_frame(elem(LineSense.feed_frame(d, quiet()), 0), quiet())
    end

    test "a one-frame click in silence never yields present with K=5" do
      d = LineSense.new(present_frames: 5)
      frames = List.duplicate(silence(), 10) ++ [frame(20_000)] ++ List.duplicate(silence(), 10)

      {results, _} =
        Enum.map_reduce(frames, d, fn f, acc ->
          {acc, r} = LineSense.feed_frame(acc, f)
          {r, acc}
        end)

      refute :present in results
      assert Enum.count(results, &(&1 == :absent)) == 1
    end
  end

  describe "reset/1" do
    test "returns to unknown, clears counters, keeps configuration" do
      d = LineSense.new(present_frames: 2, absent_frames: 3, threshold_dbfs: -40)
      {d, _} = feed_all(d, [@loud, @loud])
      assert LineSense.signal(d) == :present
      {d, _} = feed_all(d, [@quiet, @quiet])

      d = LineSense.reset(d)
      assert LineSense.signal(d) == :unknown
      refute LineSense.settled?(d)

      # First decision again takes exactly K frames; counters were cleared.
      {d, results} = feed_all(d, [@loud, @loud])
      assert results == [:unchanged, :present]

      # Configuration kept: M = 3 and threshold -40 dBFS (linear 328).
      {d, results} = feed_all(d, [327, 327, 327])
      assert results == [:unchanged, :unchanged, :absent]
      assert LineSense.signal(d) == :absent
    end

    test "clears a partial initial run" do
      d = LineSense.new(present_frames: 3)
      {d, _} = feed_all(d, [@loud, @loud])
      d = LineSense.reset(d)
      {_, results} = feed_all(d, [@loud, @loud, @loud])
      assert results == [:unchanged, :unchanged, :present]
    end
  end

  describe "set_threshold_dbfs/2" do
    test "keeps signal and counters" do
      d = LineSense.new(present_frames: 2, absent_frames: 3)
      {d, _} = feed_all(d, [@loud, @loud])
      {d, _} = feed_all(d, [@quiet, @quiet])

      d = LineSense.set_threshold_dbfs(d, -20)
      assert LineSense.signal(d) == :present
      # One more quiet frame completes the M = 3 run carried over.
      assert {_, :absent} = LineSense.feed(d, 0)
    end

    test "changes the loudness boundary" do
      d = LineSense.new(present_frames: 1)
      assert {_, :present} = LineSense.feed(d, 100)

      d = LineSense.set_threshold_dbfs(d, -40)
      assert {_, :absent} = LineSense.feed(d, 100)
      assert {_, :present} = LineSense.feed(d, 328)
      assert {_, :absent} = LineSense.feed(d, 327)
    end

    test "rejects positive thresholds" do
      assert_raise FunctionClauseError, fn ->
        apply(LineSense, :set_threshold_dbfs, [LineSense.new(), 1])
      end
    end
  end
end
