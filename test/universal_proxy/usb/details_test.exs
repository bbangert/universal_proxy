defmodule UniversalProxy.USB.DetailsTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.USB.{Audio, Details}

  @row %{
    path: "1-1.2",
    model: {0x0BDA, 0x23},
    manufacturer: "Type-C Audio",
    name: "USB Audio Adapter",
    speed: 480.0
  }

  test "generated names retain full bus paths through hubs and respect custom names" do
    output = %{card_name: @row.name, friendly_name: "USB Audio Adapter (1-1.2)"}
    assert Details.label(@row, output) == "Type-C Audio (1-1.2)"
    assert Details.label(@row, %{output | friendly_name: "Office"}) == "Office"
    drive = %{@row | manufacturer: "Lexar", name: "USB Flash Drive"}

    assert Details.label(%{drive | path: "2-1.3.4.2"}, nil) ==
             "Lexar USB Flash Drive (2-1.3.4.2)"

    assert Details.label(%{drive | manufacturer: nil}, nil) ==
             "USB Flash Drive (1-1.2)"

    assert Enum.map(Details.fields(@row), & &1.value) == [
             "Type-C Audio",
             "USB Audio Adapter",
             "0BDA:0023",
             "1-1.2",
             480.0
           ]
  end

  test "idle playback capabilities combine formats without including capture" do
    stream = """
    USB Audio
    Playback:
      Status: Stop
      Channels: 2
      Rates: 44100, 384000, 48000
      Bits: 16
      Channels: 2
      Rates: 44100 - 192000 (continuous)
      Bits: 24
    Capture:
      Channels: 1
      Rates: 768000
      Bits: 32
    """

    assert Enum.map(Audio.playback_fields([stream]), & &1.value) == [384_000, "16, 24", "Stereo"]
    assert Enum.map(Audio.playback_fields([]), & &1.value) == [nil, nil, nil]
  end
end
