defmodule UniversalProxy.HaLow.BridgeCommandsTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.BridgeCommands

  @mac "B8:27:EB:01:02:03"

  test "up/3: exact commands, MAC pinned before the port is added" do
    assert BridgeCommands.up("br0", "eth0", @mac) == [
             {:run_ignore_errors, "ip", ["link", "set", "br0", "down"]},
             {:run_ignore_errors, "brctl", ["delbr", "br0"]},
             {:run, "brctl", ["addbr", "br0"]},
             {:run, "ip", ["link", "set", "br0", "address", "b8:27:eb:01:02:03"]},
             {:run, "brctl", ["stp", "br0", "off"]},
             {:run, "brctl", ["setfd", "br0", "0"]},
             {:run_ignore_errors, "brctl", ["addif", "br0", "eth0"]}
           ]
  end

  test "up/3: address is set after addbr and before any addif" do
    cmds = BridgeCommands.up("br0", "eth0", @mac)
    index = fn pred -> Enum.find_index(cmds, pred) end

    addbr = index.(&match?({_, "brctl", ["addbr" | _]}, &1))
    address = index.(&match?({_, "ip", ["link", "set", _, "address", _]}, &1))
    addif = index.(&match?({_, "brctl", ["addif" | _]}, &1))

    assert addbr < address
    assert address < addif
  end

  test "down/1: link down before delbr" do
    assert BridgeCommands.down("br0") == [
             {:run_ignore_errors, "ip", ["link", "set", "br0", "down"]},
             {:run, "brctl", ["delbr", "br0"]}
           ]
  end

  test "addif/2 ignores errors" do
    assert BridgeCommands.addif("br0", "eth1") ==
             {:run_ignore_errors, "brctl", ["addif", "br0", "eth1"]}
  end

  test "rejects bad interface names" do
    for bad <- [
          "",
          "a b",
          "eth0;reboot",
          "-x",
          ".hidden",
          String.duplicate("a", 16),
          nil,
          ~c"eth0"
        ] do
      assert_raise ArgumentError, fn -> BridgeCommands.up("br0", bad, @mac) end
      assert_raise ArgumentError, fn -> BridgeCommands.up(bad, "eth0", @mac) end
      assert_raise ArgumentError, fn -> BridgeCommands.down(bad) end
    end
  end

  test "rejects bad MACs and a bridge that is its own port" do
    for bad <- ["", "b8:27:eb:01:02", "b8-27-eb-01-02-03", "b8:27:eb:01:02:0g", "x", nil] do
      assert_raise ArgumentError, fn -> BridgeCommands.up("br0", "eth0", bad) end
    end

    assert_raise ArgumentError, fn -> BridgeCommands.up("br0", "br0", @mac) end
  end

  test "normalize!/1" do
    assert BridgeCommands.normalize!(%{interfaces: ["eth0"], mac_address: @mac}) ==
             %{interfaces: ["eth0"], mac_address: "b8:27:eb:01:02:03"}

    for bad <- [
          nil,
          %{},
          %{interfaces: [], mac_address: @mac},
          %{interfaces: ["eth0", "eth1"], mac_address: @mac},
          %{interfaces: ["bad name"], mac_address: @mac},
          %{interfaces: ["eth0"], mac_address: "nope"}
        ] do
      assert_raise ArgumentError, fn -> BridgeCommands.normalize!(bad) end
    end
  end

  @tag :tmp_dir
  test "member?/3 follows the port's master link", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "br0"))
    File.mkdir_p!(Path.join(dir, "eth0"))
    File.mkdir_p!(Path.join(dir, "eth1"))
    File.ln_s!("../br0", Path.join([dir, "eth0", "master"]))
    File.ln_s!("../other", Path.join([dir, "eth1", "master"]))

    assert BridgeCommands.member?("br0", "eth0", dir)
    refute BridgeCommands.member?("br0", "eth1", dir)
    refute BridgeCommands.member?("br0", "br0", dir)
    refute BridgeCommands.member?("br0", "missing", dir)
  end
end
