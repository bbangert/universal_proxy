defmodule UniversalProxy.Sendspin.ClockFilterTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.Sendspin.ClockFilter

  # Local timestamps start negative on purpose: BEAM monotonic time
  # does, and the upstream `time_added <= 0` guard would reject it.
  @t0 -1_000_000_000
  # Server clock an hour ahead of the local basis.
  @server_offset 3_600_000_000

  setup do
    :rand.seed(:exsss, {101, 102, 103})
    :ok
  end

  describe "new/1" do
    test "starts unconverged and maps timestamps through unchanged" do
      filter = ClockFilter.new()

      assert ClockFilter.count(filter) == 0
      assert filter.offset_covariance == nil
      assert ClockFilter.server_time(filter, @t0) == @t0
      assert ClockFilter.client_time(filter, @t0) == @t0
    end

    test "accepts upstream tuning overrides" do
      filter = ClockFilter.new(forget_factor: 3.0, min_samples: 4, max_error_scale: 1.0)

      assert filter.forget_variance_factor == 9.0
      assert filter.min_samples == 4
      assert filter.max_error_scale == 1.0
    end
  end

  describe "update_measurement/4 (upstream parity)" do
    test "the first measurement establishes the offset baseline" do
      filter = ClockFilter.update_measurement(ClockFilter.new(), 1000, 100, 5000)

      assert ClockFilter.count(filter) == 1
      assert ClockFilter.server_time(filter, 5000) == 6000
      assert ClockFilter.client_time(filter, 6000) == 5000
    end

    test "ignores measurements whose timestamp does not advance" do
      filter =
        ClockFilter.new()
        |> ClockFilter.update_measurement(1000, 100, 5000)

      before = ClockFilter.server_time(filter, 5000)

      # Same timestamp, then an earlier one: both dropped, wild
      # measurements must not move the estimate.
      filter = ClockFilter.update_measurement(filter, 999_999, 100, 5000)
      assert ClockFilter.server_time(filter, 5000) == before

      filter = ClockFilter.update_measurement(filter, -999_999, 100, 4000)
      assert ClockFilter.server_time(filter, 5000) == before
      assert ClockFilter.count(filter) == 1
    end

    test "converges on a constant offset with shrinking uncertainty" do
      filter =
        Enum.reduce(1..100, ClockFilter.new(), fn i, filter ->
          ClockFilter.update_measurement(filter, 5000, 100, i * 100_000)
        end)

      t = 100 * 100_000
      assert_in_delta ClockFilter.server_time(filter, t) - t, 5000, 5

      std_dev = :math.sqrt(filter.offset_covariance)
      assert std_dev > 0
      assert std_dev < 50
    end
  end

  # Hand-computed against `messaging.md` "Time filter" (1.0.0-rc2).
  describe "spec vectors" do
    test "measure/4 divides by 2 truncating toward zero" do
      # ((5 - 0) + (6 - 10)) / 2 = 1 / 2 -> 0; ((10 - 0) - (6 - 5)) / 2 = 9 / 2 -> 4
      assert ClockFilter.measure(0, 5, 6, 10) == {0, 4}
      # ((-5 - 0) + (-4 - 10)) / 2 = -19 / 2 -> -9 (not floor's -10)
      assert ClockFilter.measure(0, -5, -4, 10) == {-9, 4}
      # ((0 - 0) + (11 - 0)) / 2 = 11 / 2 -> 5; ((0 - 0) - (11 - 0)) / 2 = -11 / 2 -> -5
      assert ClockFilter.measure(0, 0, 11, 0) == {5, -5}
      # (-1 + 0) / 2 -> 0 and (0 - 1) / 2 -> 0 (floor would give -1 for both)
      assert ClockFilter.measure(0, -1, 0, 0) == {0, 0}
    end

    test "discards a measurement whose time_added does not advance, even with a valid max_error" do
      seeded = ClockFilter.update_measurement(ClockFilter.new(), 1000, 100, 5000)

      assert ClockFilter.update_measurement(seeded, 2000, 100, 5000) == seeded
      assert ClockFilter.update_measurement(seeded, 2000, 100, 4999) == seeded
    end

    test "accepts a negative last_update and orders against it" do
      # The spec text's `time_added <= 0` discard would drop both of these.
      first = ClockFilter.update_measurement(ClockFilter.new(), 1000, 100, -5000)
      assert first.count == 1
      assert first.last_update == -5000

      second = ClockFilter.update_measurement(first, 1100, 100, -4000)
      assert second.count == 2
      assert second.last_update == -4000

      assert ClockFilter.update_measurement(second, 1200, 100, -4500) == second
    end

    test "discards a measurement whose max_error is not positive" do
      filter = ClockFilter.new()

      assert ClockFilter.update_measurement(filter, 1000, 0, 5000) == filter
      assert ClockFilter.update_measurement(filter, 1000, -3, 5000) == filter

      # The same holds once the filter has state, and last_update stays put.
      seeded = ClockFilter.update_measurement(filter, 1000, 100, 5000)
      assert ClockFilter.update_measurement(seeded, 9999, 0, 6000) == seeded
    end

    test "seeds offset, then drift, then runs the Kalman update" do
      # Step 3: offset = measurement, P_oo = (0.5 * 100)^2.
      first = ClockFilter.update_measurement(ClockFilter.new(), 1000, 100, 1000)
      assert first.count == 1
      assert first.offset == 1000.0
      assert first.offset_covariance == 2500.0
      assert first.drift == 0.0

      # Step 4: drift = (1100 - 1000) / 1000, P_dd = (2500 + 2500) / 1000^2.
      second = ClockFilter.update_measurement(first, 1100, 100, 2000)
      assert second.count == 2
      assert second.offset == 1100.0
      assert second.offset_covariance == 2500.0
      assert_in_delta second.drift, 0.1, 1.0e-15
      assert_in_delta second.drift_covariance, 0.005, 1.0e-15
      refute second.use_drift
      # Without use_drift the conversion ignores drift: 3000 + 1100, not + 1200.
      assert ClockFilter.server_time(second, 3000) == 4100

      # Steps 5-8 with dt = 1000: offset_p = 1200, P_oo_p = 7500, P_od_p = 5,
      # P_dd_p = 0.005 (+ 1e-19); y = 10, S = 10_000, K_o = 0.75, K_d = 0.0005.
      third = ClockFilter.update_measurement(second, 1210, 100, 3000)
      assert third.count == 3
      assert_in_delta third.offset, 1207.5, 1.0e-9
      assert_in_delta third.drift, 0.105, 1.0e-12
      assert_in_delta third.offset_covariance, 1875.0, 1.0e-9
      assert_in_delta third.offset_drift_covariance, 1.25, 1.0e-12
      assert_in_delta third.drift_covariance, 0.0025, 1.0e-12
      # 0.105^2 = 0.011025 > 2^2 * 0.0025 = 0.01
      assert third.use_drift

      # round(1207.5) rounds the half away from zero.
      assert ClockFilter.server_time(third, 3000) == 4208
      # round((4208 - 1207.5 + 0.105 * 3000) / 1.105) = round(3000.45...)
      assert ClockFilter.client_time(third, 4208) == 3000
    end

    test "inflates the predicted covariances on a large residual once min_samples is reached" do
      filter =
        ClockFilter.new(min_samples: 2)
        |> ClockFilter.update_measurement(1000, 100, 1000)
        |> ClockFilter.update_measurement(1100, 100, 2000)

      # y = 10_000 > 3 * 100: P_oo_p 7500 -> 30_000, P_od_p 5 -> 20, P_dd_p -> 0.02;
      # S = 32_500, K_o = 30_000 / 32_500. count stays at min_samples.
      filter = ClockFilter.update_measurement(filter, 11_200, 100, 3000)
      assert filter.count == 2
      assert_in_delta filter.offset, 1200 + 30_000 / 32_500 * 10_000, 1.0e-6
      assert_in_delta filter.offset_covariance, 30_000 - 30_000 * 30_000 / 32_500, 1.0e-6
    end

    test "does not inflate below min_samples, however large the residual" do
      filter =
        ClockFilter.new()
        |> ClockFilter.update_measurement(1000, 100, 1000)
        |> ClockFilter.update_measurement(1100, 100, 2000)

      # The same y = 10_000 with the default min_samples (100): no inflation,
      # so S = 7500 + 2500, K_o = 0.75. count grows.
      filter = ClockFilter.update_measurement(filter, 11_200, 100, 3000)
      assert filter.count == 3
      assert_in_delta filter.offset, 1200 + 0.75 * 10_000, 1.0e-9
      assert_in_delta filter.offset_covariance, 1875.0, 1.0e-9
    end

    test "does not inflate when the residual equals adaptive_cutoff * max_error" do
      filter =
        ClockFilter.new(min_samples: 2)
        |> ClockFilter.update_measurement(1000, 100, 1000)
        |> ClockFilter.update_measurement(1100, 100, 2000)

      # y = 1500 - 1200 = 300 == 3 * 100: the cutoff is strict, so the
      # ordinary update runs: K_o = 7500 / 10_000.
      filter = ClockFilter.update_measurement(filter, 1500, 100, 3000)
      assert filter.count == 2
      assert_in_delta filter.offset, 1200 + 0.75 * 300, 1.0e-9
      assert_in_delta filter.offset_covariance, 1875.0, 1.0e-9
    end
  end

  describe "update/5" do
    test "converges within a handful of exchanges under network jitter" do
      filter = run_exchanges(ClockFilter.new(), 5, jitter: 400)

      assert ClockFilter.count(filter) == 5
      assert abs(mapping_error(filter, @t0 + 10_000_000)) < 1_000
    end

    test "tracks a drifting server clock and extrapolates past the last sync" do
      filter = run_exchanges(ClockFilter.new(), 60, ppm: 50, jitter: 200)

      assert filter.use_drift
      assert_in_delta filter.drift, 50.0e-6, 5.0e-6

      # 60 s past the last exchange, where a filter that dropped the
      # drift term would already be 3 ms out (60 s * 50 ppm).
      assert abs(mapping_error(filter, @t0 + 120 * 1_000_000, 50)) < 500
    end

    test "accepts negative local timestamps" do
      filter = run_exchanges(ClockFilter.new(), 5, jitter: 100)

      assert ClockFilter.count(filter) == 5
      assert filter.last_update < 0
      assert ClockFilter.server_time(filter, @t0) > 0
    end

    test "an RTT outlier does not wreck a converged estimate" do
      filter = run_exchanges(ClockFilter.new(), 20, jitter: 200)
      before = mapping_error(filter, @t0 + 100_000_000)

      # One badly asymmetric exchange: 250 ms of extra upstream delay
      # inflates max_error, so the sample earns almost no Kalman gain.
      filter = exchange(filter, @t0 + 21 * 1_000_000, jitter: 200, up: 250_000)

      assert ClockFilter.count(filter) == 21
      after_outlier = mapping_error(filter, @t0 + 100_000_000)
      assert abs(after_outlier - before) < 2_000
      assert abs(after_outlier) < 2_000
    end

    test "frame timestamps stay non-decreasing across mid-stream updates" do
      warm = run_exchanges(ClockFilter.new(), 5, jitter: 200)
      start = @t0 + 6 * 1_000_000

      # 500 frames of 20 ms audio, with a sync exchange every 25 frames.
      {stamps, _filter} =
        Enum.map_reduce(0..499, warm, fn i, filter ->
          local = start + i * 20_000

          filter =
            if rem(i, 25) == 0 and i > 0 do
              exchange(filter, local, jitter: 200)
            else
              filter
            end

          {ClockFilter.server_time(filter, local), filter}
        end)

      assert stamps == Enum.sort(stamps)
    end
  end

  describe "conversions" do
    test "server_time/2 and client_time/2 round-trip" do
      filter = run_exchanges(ClockFilter.new(), 10, ppm: 50, jitter: 100)
      local = @t0 + 11_000_000

      assert_in_delta ClockFilter.client_time(filter, ClockFilter.server_time(filter, local)),
                      local,
                      1
    end
  end

  describe "reset/1" do
    test "clears the estimate but keeps the tuning" do
      filter = run_exchanges(ClockFilter.new(min_samples: 4), 5, jitter: 100)
      reset = ClockFilter.reset(filter)

      assert ClockFilter.count(reset) == 0
      assert reset.offset_covariance == nil
      assert reset.min_samples == 4
      assert ClockFilter.server_time(reset, @t0) == @t0
    end
  end

  ## Helpers

  defp run_exchanges(filter, count, opts) do
    Enum.reduce(1..count, filter, fn i, filter ->
      exchange(filter, @t0 + i * 1_000_000, opts)
    end)
  end

  # One client/time -> server/time round trip against a synthetic
  # server clock, with independent up/down network delays.
  defp exchange(filter, t1, opts) do
    ppm = Keyword.get(opts, :ppm, 0)
    jitter = Keyword.get(opts, :jitter, 0)
    up = Keyword.get(opts, :up, 1_000) + jitter(jitter)
    down = Keyword.get(opts, :down, 1_000) + jitter(jitter)
    processing = 200

    server_received = server_clock(t1 + up, ppm)
    server_transmitted = server_received + processing
    t4 = t1 + up + processing + down

    ClockFilter.update(filter, t1, server_received, server_transmitted, t4)
  end

  defp server_clock(local_us, ppm) do
    local_us + @server_offset + round((local_us - @t0) * ppm / 1_000_000)
  end

  defp mapping_error(filter, local_us, ppm \\ 0) do
    ClockFilter.server_time(filter, local_us) - server_clock(local_us, ppm)
  end

  defp jitter(0), do: 0
  defp jitter(bound), do: :rand.uniform(2 * bound + 1) - 1 - bound
end
