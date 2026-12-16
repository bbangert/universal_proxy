defmodule UniversalProxy.HaLow.PowerSaveTest do
  # The fake runner keeps its replies in the test process's dictionary:
  # `PowerSave` calls the runner from the calling process.
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.PowerSave

  defmodule FakeIw do
    @moduledoc false
    @behaviour UniversalProxy.HaLow.Runner

    # `replies`: keyed by the subcommand ("set" / "get").
    def start(replies), do: Process.put(__MODULE__, %{replies: replies, calls: []})
    def calls, do: Enum.reverse(Process.get(__MODULE__).calls)

    @impl true
    def cmd(binary, args, opts) do
      s = Process.get(__MODULE__)
      Process.put(__MODULE__, %{s | calls: [{[binary | args], opts[:timeout]} | s.calls]})
      Map.fetch!(s.replies, Enum.at(args, 2))
    end
  end

  @opts [runner: FakeIw]

  test "parse/1" do
    assert PowerSave.parse("Power save: off\n") == :off
    assert PowerSave.parse("Power save: on\n") == :on
    assert PowerSave.parse("\tPower save: OFF") == :off
    assert PowerSave.parse("") == nil
    assert PowerSave.parse("command failed: No such device (-19)\n") == nil
  end

  test "set off, then read back off" do
    FakeIw.start(%{"set" => {"", 0}, "get" => {"Power save: off\n", 0}})
    assert PowerSave.disable("wlan1", @opts) == :ok

    assert FakeIw.calls() == [
             {["iw", "dev", "wlan1", "set", "power_save", "off"], 5_000},
             {["iw", "dev", "wlan1", "get", "power_save"], 5_000}
           ]
  end

  test "binary and timeout options" do
    FakeIw.start(%{"set" => {"", 0}, "get" => {"Power save: off\n", 0}})
    assert PowerSave.disable("wlan1", runner: FakeIw, iw: "/usr/sbin/iw", timeout: 100) == :ok
    assert [{["/usr/sbin/iw" | _], 100}, {["/usr/sbin/iw" | _], 100}] = FakeIw.calls()
  end

  test "a failed set is an error and is not read back" do
    FakeIw.start(%{"set" => {"command failed: Operation not supported (-95)\n", 161}})

    assert PowerSave.disable("wlan1", @opts) ==
             {:error, {:set, 161, "command failed: Operation not supported (-95)"}}

    assert [_] = FakeIw.calls()
  end

  test "a timed-out set is an error" do
    FakeIw.start(%{"set" => {"", :timeout}})
    assert PowerSave.disable("wlan1", @opts) == {:error, {:set, :timeout, ""}}
  end

  test "still on after the set is an error" do
    FakeIw.start(%{"set" => {"", 0}, "get" => {"Power save: on\n", 0}})
    assert PowerSave.disable("wlan1", @opts) == {:error, {:still_on, "Power save: on"}}
  end

  test "an unreadable state is an error" do
    FakeIw.start(%{"set" => {"", 0}, "get" => {"command failed: No such device (-19)\n", 237}})

    assert PowerSave.disable("wlan1", @opts) ==
             {:error, {:get, 237, "command failed: No such device (-19)"}}
  end

  test "an interface name that is not one runs nothing" do
    FakeIw.start(%{})

    for bad <- ["", "wlan1; reboot", "a-very-long-interface-name", nil, ~c"wlan1"] do
      assert {:error, {:invalid_ifname, ^bad}} = PowerSave.disable(bad, @opts)
    end

    assert FakeIw.calls() == []
  end
end
