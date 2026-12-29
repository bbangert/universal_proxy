defmodule UniversalProxy.USB.Audio do
  @moduledoc "USB audio fields. Only selected public values leave the subsystem."
  import UniversalProxy.USB.Entities, only: [field: 5]

  def capabilities(nil), do: []

  def capabilities(%{card_index: index}) do
    streams =
      Path.wildcard("/proc/asound/card#{index}/stream*")
      |> Enum.flat_map(fn path ->
        case File.read(path) do
          {:ok, data} -> [data]
          _ -> []
        end
      end)

    playback_fields(streams)
  end

  def playback_fields(streams) do
    playback =
      Enum.map_join(streams, "\n", fn stream ->
        case String.split(stream, "\nPlayback:", parts: 2) do
          [_, body] -> hd(String.split(body, "\nCapture:", parts: 2))
          _ -> ""
        end
      end)

    rates = numbers(playback, "Rates")
    depths = numbers(playback, "Bits")
    channels = numbers(playback, "Channels")

    [
      field(:output, :max_rate, "Maximum Sample Rate", :sensor, List.last(rates)),
      field(:output, :depths, "Supported Bit Depths", :text_sensor, list(depths)),
      field(:output, :output_channels, "Output Channels", :text_sensor, channels(channels))
    ]
  end

  defp numbers(body, key) do
    Regex.scan(~r/^\s*#{key}:([^\n]+)/m, body, capture: :all_but_first)
    |> Enum.flat_map(fn [line] -> Regex.scan(~r/\d+/, line) end)
    |> Enum.map(fn [n] -> String.to_integer(n) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp channels([1]), do: "Mono"
  defp channels([2]), do: "Stereo"
  defp channels(values), do: list(values)
  defp list([]), do: nil
  defp list(values), do: Enum.join(values, ", ")

  def output(row) do
    stream = if row.connection == :connected, do: row.stream

    [
      field(:output, :connected, "Sendspin Connected", :binary_sensor, connected(row.connection)),
      field(:output, :streaming, "Streaming", :binary_sensor, not is_nil(stream)),
      field(:output, :codec, "Codec", :text_sensor, stream[:codec]),
      field(:output, :sample_rate, "Sample Rate", :sensor, stream[:sample_rate]),
      field(:output, :bit_depth, "Bit Depth", :sensor, stream[:bit_depth]),
      field(:output, :channels, "Channel Count", :sensor, stream[:channels]),
      field(:output, :volume, "Volume", :number, row.volume),
      field(:output, :muted, "Mute", :switch, row.muted),
      field(:output, :enabled, "Sendspin Player Enabled", :switch, row.enabled)
    ]
  end

  def input(row) do
    [
      field(:input, :connected, "Input Connected", :binary_sensor, connected(row.connection)),
      field(:input, :streaming, "Input Streaming", :binary_sensor, row.status == :streaming),
      field(
        :input,
        :signal,
        "Signal Present",
        :binary_sensor,
        Map.get(%{present: true, absent: false}, row.signal)
      ),
      field(:input, :status, "Source Status", :text_sensor, to_string(row.status)),
      field(:input, :line_sense, "Line Sensing", :switch, row.line_sense.enabled),
      field(
        :input,
        :threshold_dbfs,
        "Detection Threshold",
        :number,
        row.line_sense.threshold_dbfs
      )
    ]
  end

  defp connected(:connected), do: true
  defp connected(:disconnected), do: false
  defp connected(_), do: nil
end
