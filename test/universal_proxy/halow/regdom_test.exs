defmodule UniversalProxy.HaLow.RegdomTest do
  # async: false — the fake runner keeps its reply in a named Agent.
  use ExUnit.Case, async: false

  alias UniversalProxy.HaLow.Regdom

  @us """
  phy#2
  country US: DFS-invalid
  \t(902 - 904 @ 2), (N/A, 36), (N/A), AUTO-BW

  """

  @world """
  phy#2
  country 00: DFS-invalid
  \t(902 - 928 @ 2), (N/A, 0), (N/A), AUTO-BW, PASSIVE-SCAN

  """

  defmodule FakeIw do
    @moduledoc false
    @behaviour UniversalProxy.HaLow.Runner

    def start(reply), do: Agent.start_link(fn -> %{reply: reply, calls: []} end, name: __MODULE__)
    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

    @impl true
    def cmd(binary, args, _opts) do
      Agent.get_and_update(__MODULE__, fn s ->
        {s.reply, %{s | calls: [[binary | args] | s.calls]}}
      end)
    end
  end

  @opts [runner: FakeIw]

  test "parse_country/1" do
    assert Regdom.parse_country(@us) == "US"
    assert Regdom.parse_country(@world) == "00"
    assert Regdom.parse_country("") == nil
  end

  test "matching domain" do
    FakeIw.start({@us, 0})
    assert Regdom.check("phy2", "US", @opts) == :ok
    assert FakeIw.calls() == [["iw", "phy", "phy2", "reg", "get"]]
  end

  test "drifted domain" do
    FakeIw.start({@world, 0})
    assert Regdom.check("phy2", "US", @opts) == {:mismatch, "00"}
    assert Regdom.current("phy2", @opts) == {:ok, "00"}
  end

  test "iw failure and bad phy names" do
    FakeIw.start({"command failed: No such device (-19)\n", 237})
    assert {:error, {:iw, 237, "command failed" <> _}} = Regdom.check("phy2", "US", @opts)
    assert Regdom.check("phy2; reboot", "US", @opts) == {:error, {:invalid_phy, "phy2; reboot"}}
    assert Regdom.check(nil, "US", @opts) == {:error, {:invalid_phy, nil}}
    assert FakeIw.calls() == [["iw", "phy", "phy2", "reg", "get"]]
  end
end
