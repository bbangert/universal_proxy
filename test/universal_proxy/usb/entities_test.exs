defmodule UniversalProxy.USB.EntitiesTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.USB.Entities

  test "all five wire types preserve values, IDs and unknown state after reboot" do
    fields =
      for {type, value} <- [
            binary_sensor: false,
            switch: false,
            sensor: 0.0,
            number: 0.0,
            text_sensor: ""
          ] do
        Entities.field(
          :output,
          type,
          if(type == :number, do: "Volume", else: to_string(type)),
          type,
          value
        )
      end

    live = %{fields: fields, path: "1-1", revision: 0x80000000}

    row =
      Entities.describe(
        %{id: live.revision, model: {1, 2}, label: "DAC", entities: []},
        live,
        %{}
      )

    durable = %{active: %{"1-1" => row}}
    build = Entities.build(%{durable: durable, live: %{"1-1" => live}})
    cold = Entities.build(%{durable: durable, live: %{}})
    assert cold.ads == build.ads
    assert cold.controls == %{}
    assert map_size(build.controls) == 2

    for {ad, state, missing} <- Enum.zip([build.ads, build.states, cold.states]) do
      assert ad.device_id == live.revision and state.device_id == ad.device_id
      assert ad.key == state.key and missing.key == state.key
      assert missing.missing_state
      refute state.missing_state

      for msg <- [ad, state, missing] do
        mod = msg.__struct__
        assert mod.decode(mod.encode(msg)) == msg
      end
    end
  end
end
