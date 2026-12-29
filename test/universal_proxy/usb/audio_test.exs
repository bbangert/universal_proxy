defmodule UniversalProxy.USB.AudioTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.USB.{Audio, Entities, Lifecycle}

  @out %{
    connection: :connected,
    stream: %{codec: "opus", bit_depth: 16, sample_rate: 48000, channels: 2},
    volume: 33,
    muted: false,
    enabled: true
  }
  @input %{
    connection: :connected,
    status: :streaming,
    signal: :unknown,
    line_sense: %{enabled: true, threshold_dbfs: -60},
    pin: "private"
  }

  test "duplex groups 15 entities, identical adapters retain independent controls" do
    fields = Audio.output(@out) ++ Audio.input(@input)
    refute inspect(fields) =~ "private"
    row = %{fields: fields, model: {1, 2}, name: "DAC", path: "1-1"}

    ready = %{
      "1-1" => row,
      "1-2" => %{row | path: "1-2", fields: Audio.output(%{@out | volume: 88})}
    }

    s = Lifecycle.new(%{active: %{}, high: 0}, 10)

    {:ok, s} =
      Lifecycle.reconcile(s, 0, {:complete, %{"1-1" => row.model, "1-2" => row.model}, ready}, 1)

    result = Entities.build(s)
    assert length(result.devices) == 2
    assert Enum.frequencies_by(result.ads, & &1.device_id) == %{0x80000000 => 15, 0x80000001 => 9}
    assert map_size(result.controls) == 8
    assert Enum.count(result.states, & &1.missing_state) == 1
    assert Enum.map(Enum.filter(result.states, &(&1.state in [33, 88])), & &1.state) == [33, 88]
    assert length(Enum.uniq_by(result.ads, & &1.key)) == 24
  end

  test "idle clears all format details" do
    fields = Audio.output(%{@out | connection: :disconnected})
    assert Enum.map(Enum.slice(fields, 2, 4), & &1.value) == [nil, nil, nil, nil]
  end
end
