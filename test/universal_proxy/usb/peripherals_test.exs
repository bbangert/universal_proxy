defmodule UniversalProxy.USB.PeripheralsTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.USB.Peripherals

  test "partition capacity and share follow the owning drive only" do
    a = %{
      dev_path: "/dev/sda",
      partitions: [%{dev_path: "/dev/sda1", fs_type: :vfat}],
      size_bytes: 10_000_000_000
    }

    b = %{a | dev_path: "/dev/sdb", partitions: []}

    state = %{
      mount: %{device: "/dev/sda1", stale?: false},
      capacity: %{free_bytes: 4_000_000_000, used_pct: 60},
      share: :running
    }

    assert values(Peripherals.drive(a, state)) == [10.0, true, 4.0, 60, true, "VFAT"]
    assert values(Peripherals.drive(b, state)) == [10.0, false, nil, nil, false, nil]

    assert values(Peripherals.drive(a, put_in(state.mount.stale?, true))) == [
             10.0,
             false,
             nil,
             nil,
             false,
             "VFAT"
           ]

    assert values(Peripherals.drive(a, %{state | share: :error})) == [
             10.0,
             true,
             4.0,
             60,
             false,
             "VFAT"
           ]
  end

  test "held radios remain assigned, unknown roles stay unknown" do
    assert values(Peripherals.bluetooth(%{held: :tuya_mesh})) == ["Tuya Mesh"]
    assert values(Peripherals.bluetooth(%{role: :off})) == ["Off"]
    assert values(Peripherals.bluetooth(%{})) == [nil]
    assert values(Peripherals.hub(%{hub: true, speed: 5000}, "1-1")) == ["1-1", 5000]
  end

  defp values(rows), do: Enum.map(rows, & &1.value)
end
