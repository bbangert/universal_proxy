defmodule UniversalProxy.USB.StoreTest do
  use ExUnit.Case, async: true
  alias UniversalProxy.USB.Store
  @moduletag :tmp_dir
  @moduletag :capture_log

  defp open(dir, opts \\ []) do
    start_supervised!(
      {Store, [name: nil, table: __MODULE__, path: Path.join(dir, "usb.dets")] ++ opts}
    )
  end

  defp attach(empty) do
    row = %{
      model: {1, 2},
      id: 0x80000000,
      label: "DAC",
      entities: [%{object_id: "usb_2147483648_output_mute", type: :switch, name: "Mute"}]
    }

    %{empty | high: row.id, active: %{"1-1" => row}}
  end

  test "durable descriptors, retirement, stale writers and reset", %{tmp_dir: dir} do
    pid = open(dir)
    {:ok, empty} = Store.read(pid)
    full = attach(empty)
    assert :ok = Store.commit(empty, full, pid)
    assert {:error, :stale} = Store.commit(empty, empty, pid)
    stop_supervised!(Store)
    pid = open(dir)
    assert {:ok, ^full} = Store.read(pid)
    retired = %{full | active: %{}}
    assert :ok = Store.commit(full, retired, pid)
    stop_supervised!(Store)
    pid = open(dir)
    assert {:ok, ^retired} = Store.read(pid)
    assert {:error, :invalid} = Store.commit(retired, full, pid)
    stop_supervised!(Store)
    assert :ok = UniversalProxy.System.factory_reset(data_root: dir, reboot: false, sleep_ms: 0)
    assert {:ok, ^empty} = Store.read(open(dir))
  end

  test "failed sync blocks publication until recovery", %{tmp_dir: dir} do
    pid = open(dir, sync: fn _ -> {:error, :enospc} end)
    {:ok, empty} = Store.read(pid)
    full = attach(empty)
    assert {:error, :enospc} = Store.commit(empty, full, pid)
    assert {:error, :unavailable} = Store.read(pid)
    stop_supervised!(Store)
    assert {:ok, ^full} = Store.read(open(dir))
  end

  test "corruption is not a fresh store", %{tmp_dir: dir} do
    path = Path.join(dir, "usb.dets")
    File.write!(path, "broken")
    assert {:error, :unavailable} = Store.read(open(dir))
    assert File.read!(path) == "broken"
  end
end
