defmodule UniversalProxy.USB.IdentityTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.USB.Identity
  alias Espex.DeviceConfig.Device
  alias Espex.Proto.DeviceInfo

  test "last mesh ID is usable once without rolling over" do
    assert {:ok, %{a: 0x7FFFFFFF} = ids, 0x80000000} =
             Identity.allocate_mesh(%{}, 0x7FFFFFFF, [:a, :a])

    assert {:error, :device_ids_exhausted} = Identity.allocate_mesh(ids, 0x80000000, [:b])
    assert {:error, :invalid_device_ids} = Identity.audit(%{a: 0x80000000}, 0x80000001)
    assert {:error, :invalid_device_ids} = Identity.audit(%{a: 2}, 2)
    assert {:error, :invalid_device_ids} = Identity.audit(%{a: 1, b: 1}, 2)
  end

  test "USB boundaries survive the wire and never wrap" do
    assert {:ok, 0x80000000} = Identity.next_usb(0)
    assert {:error, :device_ids_exhausted} = Identity.next_usb(0xFFFFFFFF)

    for id <- [0x80000000, 0xFFFFFFFF] do
      encoded = %Device{id: id, name: "DAC"} |> Device.to_proto() |> DeviceInfo.encode()

      assert %DeviceInfo{device_id: ^id, relation: :DEVICE_RELATION_VIA} =
               DeviceInfo.decode(encoded)
    end
  end

  test "resolved name reserves the key for subsequent descriptors" do
    base = "usb_2147483648_output_mute"
    used = Identity.reserved(%{}, [:erlang.crc32(base)])
    assert MapSet.member?(used, :erlang.crc32("reboot"))
    {name, used} = Identity.object_id(0x80000000, :output, :mute, used)
    assert name == base <> "_1"
    assert MapSet.member?(used, :erlang.crc32(name))
  end
end
