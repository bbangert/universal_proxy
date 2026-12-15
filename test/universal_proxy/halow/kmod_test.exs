defmodule UniversalProxy.HaLow.KmodTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.Kmod

  defmodule FakeRunner do
    @behaviour UniversalProxy.HaLow.Runner

    @impl true
    def cmd(binary, args, opts) do
      test = Process.get(:test_pid)
      send(test, {:cmd, binary, args, opts})
      Process.get(:fake_result, {"", 0})
    end
  end

  # Opts carry the fake; the process dictionary is per-test (async-safe).
  defp setup_fake(result \\ {"", 0}) do
    Process.put(:test_pid, self())
    Process.put(:fake_result, result)
    [runner: FakeRunner]
  end

  test "load/2 runs modprobe with argv elements only" do
    assert :ok = Kmod.load("US", setup_fake())
    assert_received {:cmd, "modprobe", ["morse", "country=US"], timeout: 30_000}
  end

  test "load/2 passes whitelisted params" do
    opts = setup_fake() ++ [params: [bcf: "bcf_mf08651.bin"], timeout: 5_000]
    assert :ok = Kmod.load("US", opts)

    assert_received {:cmd, "modprobe", ["morse", "country=US", "bcf=bcf_mf08651.bin"],
                     [timeout: 5_000]}
  end

  test "invalid country or params never reach the runner" do
    opts = setup_fake()

    for bad <- ["ZZ", "us", "US; reboot", nil, ""] do
      assert {:error, {:invalid_country, ^bad}} = Kmod.load(bad, opts)
    end

    assert {:error, {:invalid_param, :bcf}} = Kmod.load("US", [params: [bcf: "../x"]] ++ opts)
    assert {:error, {:invalid_param, :bcf}} = Kmod.load("US", [params: [bcf: "a b"]] ++ opts)
    assert {:error, {:invalid_param, :evil}} = Kmod.load("US", [params: [evil: "1"]] ++ opts)
    assert {:error, {:invalid_country, "ZZ"}} = Kmod.reload("ZZ", opts)
    refute_received {:cmd, _, _, _}
  end

  test "non-zero exit, timeout and enoent map to errors" do
    assert {:error, {1, "boom"}} = Kmod.load("US", setup_fake({"boom\n", 1}))
    assert {:error, {:timeout, "partial"}} = Kmod.unload(setup_fake({"partial", :timeout}))
    assert {:error, {:enoent, ""}} = Kmod.unload(setup_fake({"", :enoent}))
  end

  test "unload/1 uses rmmod, not modprobe -r" do
    assert :ok = Kmod.unload(setup_fake())
    assert_received {:cmd, "rmmod", ["morse"], _}
    refute_received {:cmd, "modprobe", _, _}
  end

  @tag :tmp_dir
  test "reload/2 unloads only when loaded", %{tmp_dir: sys} do
    opts = setup_fake() ++ [sys_root: sys]
    assert :ok = Kmod.reload("US", opts)
    assert_received {:cmd, "modprobe", ["morse", "country=US"], _}
    refute_received {:cmd, "rmmod", _, _}

    File.mkdir_p!(Path.join(sys, "module/morse"))
    assert :ok = Kmod.reload("US", opts)
    assert_received {:cmd, "rmmod", ["morse"], _}
    assert_received {:cmd, "modprobe", ["morse", "country=US"], _}
  end

  @tag :tmp_dir
  test "reload/2 rejects invalid params before unloading", %{tmp_dir: sys} do
    File.mkdir_p!(Path.join(sys, "module/morse"))
    opts = setup_fake() ++ [sys_root: sys]

    assert {:error, {:invalid_param, :bcf}} = Kmod.reload("US", [params: [bcf: "../x"]] ++ opts)
    assert {:error, {:invalid_param, :evil}} = Kmod.reload("US", [params: [evil: "1"]] ++ opts)
    refute_received {:cmd, _, _, _}
  end

  @tag :tmp_dir
  test "reload/2 stops when unload fails", %{tmp_dir: sys} do
    File.mkdir_p!(Path.join(sys, "module/morse"))
    assert {:error, {1, "busy"}} = Kmod.reload("US", setup_fake({"busy", 1}) ++ [sys_root: sys])
    assert_received {:cmd, "rmmod", _, _}
    refute_received {:cmd, "modprobe", _, _}
  end
end
