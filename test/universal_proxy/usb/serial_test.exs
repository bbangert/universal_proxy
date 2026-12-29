defmodule UniversalProxy.USB.SerialTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.UART.PortConfig
  alias UniversalProxy.USB.Serial

  test "each interface has independent line settings" do
    a = Serial.uart(0, {:ok, %PortConfig{}})
    b = Serial.uart(1, {:error, :not_found})
    assert Enum.map(a, & &1.value) == [true, 9600, "8N1", "none"]
    assert Enum.map(b, & &1.value) == [false, nil, nil, nil]
    assert length(Enum.uniq_by(a ++ b, & &1.name)) == 8
  end

  test "radio clients require a matching subscription and full home IDs remain text" do
    claim = %{tty_name: "ttyACM0", subscribed: true}

    assert Enum.map(Serial.zwave("ttyACM0", claim, 0xFFFFFFFF), & &1.value) == [
             true,
             true,
             "4294967295"
           ]

    assert Enum.map(Serial.zwave("ttyACM1", claim, 0), & &1.value) == [false, false, nil]

    assert Enum.map(
             Serial.zigbee("ttyACM0", %{claim | subscribed: false}, %{error?: false}),
             & &1.value
           ) == [true, false, false]

    assert Enum.map(Serial.zigbee("ttyACM0", nil, %{error?: true}), & &1.value) == [
             false,
             false,
             true
           ]
  end
end
