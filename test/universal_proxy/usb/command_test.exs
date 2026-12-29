defmodule UniversalProxy.USB.CommandTest do
  use ExUnit.Case, async: true
  alias Espex.Proto
  alias UniversalProxy.USB.Command

  test "only encrypted exact targets with valid typed values execute" do
    target = %{type: :number, id: 0x80000000, field: :volume}
    controls = %{4 => target}
    req = %Proto.NumberCommandRequest{device_id: target.id, key: 4, state: 50.0}
    assert {:ok, {^target, 4, 50}} = Command.authorize(req, true, controls)

    for wrong <- [
          %{req | device_id: 0},
          %{req | device_id: target.id + 1},
          %{req | key: 5},
          %{req | state: 101.0},
          %{req | state: 1.5},
          %Proto.SwitchCommandRequest{device_id: target.id, key: 4, state: true}
        ] do
      assert :denied == Command.authorize(wrong, true, controls)
    end

    assert :denied == Command.authorize(req, false, controls)
    assert :denied == Command.authorize(req, nil, controls)
    assert :denied == Command.authorize(req, true, %{})
  end

  test "wire requests retain exact device and key" do
    for req <- [
          %Proto.NumberCommandRequest{device_id: 0xFFFFFFFF, key: 5, state: -20.0},
          %Proto.SwitchCommandRequest{device_id: 0x80000000, key: 7, state: true}
        ] do
      mod = req.__struct__
      assert req == mod.decode(mod.encode(req))
    end
  end
end
