defmodule UniversalProxy.HaLow.ChannelsTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.Channels

  test "countries and widths" do
    assert Channels.countries() == ["US"]
    assert Channels.supported_country?("US")
    refute Channels.supported_country?("us")
    refute Channels.supported_country?("ZZ")
    refute Channels.supported_country?(nil)
    assert Channels.widths("US") == [1, 2, 4, 8]
    assert Channels.widths("ZZ") == []
  end

  test "US channel lists and op classes" do
    assert Channels.channels("US", 1) == Enum.to_list(1..51//2)
    assert Channels.channels("US", 2) == [2, 6, 10, 14, 18, 22, 26, 30, 34, 38, 42, 46, 50]
    assert Channels.channels("US", 4) == [8, 16, 24, 32, 40, 48]
    assert Channels.channels("US", 8) == [12, 28, 44]
    assert Channels.channels("US", 3) == []
    assert Channels.channels("ZZ", 8) == []

    assert [68, 69, 70, 71] == Enum.map([1, 2, 4, 8], &Channels.op_class("US", &1))
    assert Channels.op_class("US", 16) == nil
  end

  test "centre frequency is 902 + 0.5 * channel" do
    assert Channels.center_freq_mhz("US", 28) == 916.0
    assert Channels.freq_khz("US", 28) == 916_000
    assert Channels.freq_khz("US", 1) == 902_500
    assert Channels.freq_khz("US", 51) == 927_500
    assert Channels.freq_khz("US", 4) == nil
    assert Channels.freq_khz("ZZ", 28) == nil

    for w <- Channels.widths("US"), ch <- Channels.channels("US", w) do
      assert Channels.freq_khz("US", ch) == 902_000 + 500 * ch
    end
  end

  describe "valid?/1" do
    test "every table channel with every legal primary placement" do
      for w <- Channels.widths("US"),
          ch <- Channels.channels("US", w),
          pw <- [1, 2],
          idx <- 0..(w - 1),
          not (pw == 2 and w == 1) do
        assert Channels.valid?(sel(w, ch, pw, idx))
      end
    end

    test "rejections" do
      refute Channels.valid?(sel(8, 28, 2, 8))
      refute Channels.valid?(sel(8, 28, 2, -1))
      refute Channels.valid?(sel(1, 1, 2, 0))
      refute Channels.valid?(sel(8, 28, 3, 0))
      refute Channels.valid?(sel(8, 13, 2, 0))
      refute Channels.valid?(sel(8, 2, 2, 0))
      refute Channels.valid?(sel(16, 28, 2, 0))
      refute Channels.valid?(%{sel(8, 28, 2, 0) | country: "ZZ"})
      refute Channels.valid?(Map.put(sel(8, 28, 2, 0), :op_class, 70))
      refute Channels.valid?(%{})
      refute Channels.valid?(nil)
    end

    test "op_class is optional but must match when present" do
      assert Channels.valid?(Map.put(sel(8, 28, 2, 0), :op_class, 71))
    end
  end

  test "default/1" do
    assert %{width_mhz: 8, op_class: 71, channel: 28, primary_width_mhz: 2, primary_index: 0} =
             d = Channels.default("US")

    assert Channels.valid?(d)
    assert Channels.default("ZZ") == nil
  end

  defp sel(w, ch, pw, idx),
    do: %{country: "US", width_mhz: w, channel: ch, primary_width_mhz: pw, primary_index: idx}
end
