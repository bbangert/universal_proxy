defmodule UniversalProxy.LedStream.ColorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.Color
  alias UniversalProxy.TuyaBeaconMesh.Dp

  describe "to_hsv/2" do
    test "primaries, secondaries and greys" do
      assert Color.to_hsv({255, 0, 0}) == {0, 100, 100}
      assert Color.to_hsv({0, 255, 0}) == {120, 100, 100}
      assert Color.to_hsv({0, 0, 255}) == {240, 100, 100}
      assert Color.to_hsv({255, 255, 0}) == {60, 100, 100}
      assert Color.to_hsv({0, 255, 255}) == {180, 100, 100}
      assert Color.to_hsv({255, 0, 255}) == {300, 100, 100}
      assert Color.to_hsv({255, 255, 255}) == {0, 0, 100}
      assert Color.to_hsv({128, 128, 128}) == {0, 0, 50}
      assert Color.to_hsv({0, 0, 0}) == {0, 0, 0}
    end

    test "interior hues" do
      assert {30, 100, 100} = Color.to_hsv({255, 128, 0})
      assert {90, 100, 100} = Color.to_hsv({128, 255, 0})
      assert {210, 100, 100} = Color.to_hsv({0, 128, 255})
      assert {270, 100, 100} = Color.to_hsv({128, 0, 255})
      assert {330, 100, 100} = Color.to_hsv({255, 0, 128})
    end

    test "hue rounds into 0..359 near red" do
      assert {0, _, _} = Color.to_hsv({255, 0, 1})
      assert {359, _, _} = Color.to_hsv({255, 0, 4})
      assert {1, _, _} = Color.to_hsv({255, 4, 0})
    end

    test "gamma, brightness and floor shape v only" do
      {:ok, g} = Color.options(gamma: 2.0)
      assert Color.to_hsv({128, 0, 0}, g) == {0, 100, 25}

      {:ok, half} = Color.options(brightness: 50)
      assert Color.to_hsv({255, 0, 0}, half) == {0, 100, 50}

      {:ok, floor} = Color.options(min_v: 10)
      assert Color.to_hsv({1, 0, 0}, floor) == {0, 100, 10}
      assert Color.to_hsv({0, 0, 0}, floor) == {0, 0, 0}
      assert Color.to_hsv({255, 0, 0}, floor) == {0, 100, 100}
    end
  end

  describe "options/1" do
    test "defaults and validation" do
      assert {:ok, %{gamma: 1.0, brightness: 100, min_v: 0}} = Color.options([])
      assert {:ok, %{gamma: 2.2}} = Color.options(%{gamma: 2.2})
      assert {:error, {:bad_option, :gamma}} = Color.options(gamma: 0)
      assert {:error, {:bad_option, :brightness}} = Color.options(brightness: 101)
      assert {:error, {:bad_option, :min_v}} = Color.options(min_v: -1)
      assert {:error, {:bad_option, :hue}} = Color.options(hue: 1)
      assert {:error, {:bad_option, :key}} = Color.options(%{"gamma" => 1})
      assert {:error, {:bad_option, :key}} = Color.options([:gamma])
    end
  end

  describe "DP payloads" do
    test "DP 13 payload is <<0, h::16, s, v>>" do
      assert Color.payload({300, 50, 25}) == <<0, 300::16, 50, 25>>
      assert Color.music_dps({1, 2, 3}) == [{13, :raw, <<0, 1::16, 2, 3>>}]
    end

    test "payload/1 refuses out-of-range HSV" do
      for hsv <- [{360, 0, 0}, {0, 101, 0}, {0, 0, 101}, {-1, 0, 0}] do
        assert_raise FunctionClauseError, fn -> Color.payload(hsv) end
      end
    end

    test "colour-only is 7 bytes; assert (on + mode 3 + colour) is 13 and fits 16" do
      assert {:ok, music} = Dp.encode(Color.music_dps({359, 100, 100}))
      assert music == <<13, 5, 0, 359::16, 100, 100>>

      assert {:ok, assert_bin} = Dp.encode(Color.assert_dps({120, 100, 100}))
      assert byte_size(assert_bin) == 13
      assert [{1, :bool, true}, {2, :enum, 3}, {13, :raw, _}] = Dp.decode(assert_bin)
    end

    test "distance/2 is the largest channel difference" do
      assert Color.distance({0, 0, 0}, {0, 0, 0}) == 0
      assert Color.distance({10, 20, 30}, {12, 15, 31}) == 5
      assert Color.distance({255, 0, 0}, {0, 0, 0}) == 255
    end
  end

  # Channel values biased towards the edges, where rounding bites.
  defp channel, do: frequency([{3, integer(0..255)}, {1, member_of([0, 1, 254, 255])}])

  property "HSV stays in range for any colour and options" do
    check all(
            r <- channel(),
            g <- channel(),
            b <- channel(),
            gamma <- float(min: 0.1, max: 4.0),
            brightness <- integer(0..100),
            min_v <- integer(0..100)
          ) do
      {:ok, opts} = Color.options(gamma: gamma, brightness: brightness, min_v: min_v)
      {h, s, v} = hsv = Color.to_hsv({r, g, b}, opts)
      assert h in 0..359 and s in 0..100 and v in 0..100
      assert {:ok, bin} = Dp.encode(Color.assert_dps(hsv))
      assert byte_size(bin) == 13

      if {r, g, b} == {0, 0, 0}, do: assert(hsv == {0, 0, 0}), else: assert(v >= min_v)
    end
  end

  property "greys have no hue or saturation; v tracks the brightest channel" do
    check all(x <- integer(0..255)) do
      assert {0, 0, v} = Color.to_hsv({x, x, x})
      assert v == round(x * 100 / 255)
    end
  end

  property "v never exceeds brightness with no floor, and grows with brightness" do
    check all(
            r <- channel(),
            g <- channel(),
            b <- channel(),
            gamma <- float(min: 0.1, max: 4.0),
            lo <- integer(0..100),
            hi <- integer(0..100)
          ) do
      {lo, hi} = {min(lo, hi), max(lo, hi)}
      {:ok, o_lo} = Color.options(gamma: gamma, brightness: lo)
      {:ok, o_hi} = Color.options(gamma: gamma, brightness: hi)
      {h, s, v_lo} = Color.to_hsv({r, g, b}, o_lo)
      assert {^h, ^s, v_hi} = Color.to_hsv({r, g, b}, o_hi)
      assert v_lo <= lo and v_hi <= hi
      assert v_lo <= v_hi
    end
  end

  property "s is 0 for greys, and only when the spread rounds to under 1%" do
    check all(r <- channel(), g <- channel(), b <- channel()) do
      {_h, s, _v} = Color.to_hsv({r, g, b})
      max = Enum.max([r, g, b])
      delta = max - Enum.min([r, g, b])
      if delta == 0, do: assert(s == 0)
      if s == 0, do: assert(delta * 200 < max or max == 0)
      if s != 0, do: assert(delta > 0)
    end
  end

  property "red with a little blue wraps into 300..359" do
    check all(b <- integer(1..255)) do
      assert {h, _, _} = Color.to_hsv({255, 0, b})
      assert h == 0 or h in 300..359
    end
  end

  property "HSV converts back to about the same RGB" do
    check all(r <- channel(), g <- channel(), b <- channel()) do
      rgb = {r, g, b}
      assert Color.distance(rgb, from_hsv(Color.to_hsv(rgb))) <= 5
    end
  end

  defp from_hsv({h, s, v}) do
    v = v / 100 * 255
    c = v * s / 100
    x = c * (1 - abs(:math.fmod(h / 60, 2) - 1))
    m = v - c

    {r, g, b} =
      cond do
        h < 60 -> {c, x, 0}
        h < 120 -> {x, c, 0}
        h < 180 -> {0, c, x}
        h < 240 -> {0, x, c}
        h < 300 -> {x, 0, c}
        true -> {c, 0, x}
      end

    {round(r + m), round(g + m), round(b + m)}
  end
end
