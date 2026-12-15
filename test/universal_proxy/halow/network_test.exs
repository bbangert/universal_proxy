defmodule UniversalProxy.HaLow.NetworkTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.{BridgeTechnology, FakeNet, Network}

  @mac "b8:27:eb:01:02:03"
  @static %{
    type: VintageNetEthernet,
    ipv4: %{
      method: :static,
      address: {192, 168, 2, 50},
      prefix_length: 24,
      gateway: {192, 168, 2, 1}
    }
  }

  defp fake(props, opts \\ []) do
    agent = start_supervised!({FakeNet, Keyword.put(opts, :props, props)})
    {agent, FakeNet.opts(agent)}
  end

  defp persisted_keys(agent) do
    Agent.get(agent, fn s -> for {{:persisted, _} = k, _} <- s.props, do: k end)
  end

  describe "enable_bridge/1" do
    test "uplink disabled, then br0 with the uplink's ipv4 and MAC; nothing persisted" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      assert :ok = Network.enable_bridge(opts)

      assert FakeNet.calls(agent) == [
               {:configure, "eth0", %{type: VintageNetEthernet, ipv4: %{method: :disabled}},
                [persist: false]},
               {:configure, "br0",
                %{
                  type: BridgeTechnology,
                  ipv4: %{method: :dhcp},
                  halow_bridge: %{interfaces: ["eth0"], mac_address: @mac}
                }, [persist: false]}
             ]

      assert persisted_keys(agent) == []
    end

    test "a static persisted ipv4 carries over to br0" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac, @static))
      assert :ok = Network.enable_bridge(opts)

      assert [_, {:configure, "br0", %{ipv4: ipv4}, [persist: false]}] = FakeNet.calls(agent)
      assert ipv4 == @static.ipv4
      assert persisted_keys(agent) == [{:persisted, "eth0"}]
      assert FakeNet.get(agent, {:persisted, "eth0"}) == @static
    end

    test "a configured uplink mac_address is kept on the disabled uplink" do
      saved = Map.put(@static, :mac_address, "02:00:00:00:00:01")
      {agent, opts} = fake(FakeNet.ethernet("eth0", "02:00:00:00:00:01", saved))
      assert :ok = Network.enable_bridge(opts)

      assert [{:configure, "eth0", uplink, _}, _] = FakeNet.calls(agent)

      assert uplink == %{
               type: VintageNetEthernet,
               ipv4: %{method: :disabled},
               mac_address: "02:00:00:00:00:01"
             }
    end

    test "the uplink is chosen by type and carrier, not by name" do
      props =
        FakeNet.ethernet("end0", "aa:00:00:00:00:01")
        |> Map.put(["interface", "end0", "lower_up"], false)
        |> Map.merge(FakeNet.ethernet("eth1", "aa:00:00:00:00:02"))
        |> Map.merge(%{
          ["interface", "wlan0", "type"] => VintageNetWiFi,
          ["interface", "wlan0", "lower_up"] => true
        })

      {agent, opts} = fake(props)
      assert :ok = Network.enable_bridge(opts)

      assert [{:configure, "eth1", _, _}, {:configure, "br0", br, _}] = FakeNet.calls(agent)
      assert br.halow_bridge == %{interfaces: ["eth1"], mac_address: "aa:00:00:00:00:02"}
    end

    test "no Ethernet interface: {:error, :no_uplink}, no calls" do
      {agent, opts} = fake(%{["interface", "wlan0", "type"] => VintageNetWiFi})
      assert {:error, :no_uplink} = Network.enable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end

    test "unknown uplink MAC: {:error, :no_uplink_mac}" do
      {_agent, opts} = fake(FakeNet.ethernet("eth0", nil))
      assert {:error, :no_uplink_mac} = Network.enable_bridge(opts)
    end

    test "already bridged: no calls (idempotent)" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)

      # The uplink lost its carrier meanwhile: the bridge's own record wins.
      FakeNet.put(agent, ["interface", "eth0", "lower_up"], false)
      assert :ok = Network.enable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end

    test "a configure error stops the sequence" do
      {_agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      opts = Keyword.put(opts, :configure_fn, fn _, _, _ -> {:error, :nope} end)
      assert {:error, :nope} = Network.enable_bridge(opts)
    end
  end

  describe "disable_bridge/1" do
    test "deconfigures br0 then restores the uplink from its saved config" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac, @static))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)

      assert :ok = Network.disable_bridge(opts)

      assert FakeNet.calls(agent) == [
               {:deconfigure, "br0", [persist: false]},
               {:configure, "eth0", @static, [persist: false]}
             ]

      assert FakeNet.get(agent, ["interface", "eth0", "config"]) == @static
    end

    test "with no persisted config the uplink is restored to the app default, else DHCP" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)

      assert :ok = Network.disable_bridge(opts)

      assert [
               {:deconfigure, "br0", _},
               {:configure, "eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}, _}
             ] = FakeNet.calls(agent)

      default = %{type: VintageNetEthernet, ipv4: %{method: :dhcp}, hostname: "x"}
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)
      opts = Keyword.put(opts, :default_config_fn, fn "eth0" -> default end)
      assert :ok = Network.disable_bridge(opts)
      assert [_, {:configure, "eth0", ^default, _}] = FakeNet.calls(agent)
    end

    test "nothing to undo: no calls" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      assert :ok = Network.disable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end

    test "an uplink stranded with ipv4 disabled (bridge already gone) is restored" do
      props =
        FakeNet.ethernet("eth0", @mac, @static)
        |> Map.put(["interface", "eth0", "config"], Network.uplink_disabled(@static))

      {agent, opts} = fake(props)
      assert :ok = Network.disable_bridge(opts)
      assert FakeNet.calls(agent) == [{:configure, "eth0", @static, [persist: false]}]
    end

    test "an uplink whose saved config is itself disabled is left alone" do
      disabled = %{type: VintageNetEthernet, ipv4: %{method: :disabled}}
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac, disabled))
      assert :ok = Network.disable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end
  end

  test "bridge_present?/1 and subscribe_bridge/1" do
    {agent, opts} = fake(%{["interface", "br0", "present"] => true})
    assert Network.bridge_present?(opts)
    FakeNet.put(agent, ["interface", "br0", "present"], nil)
    refute Network.bridge_present?(opts)

    assert :ok = Network.subscribe_bridge(opts)
    assert FakeNet.calls(agent) == [{:subscribe, ["interface", "br0", "present"]}]
  end

  test "without VintageNet (host) everything is a harmless no-op" do
    assert {:error, :no_uplink} = Network.enable_bridge()
    assert :ok = Network.disable_bridge()
    refute Network.bridge_present?()
    assert :ok = Network.subscribe_bridge()
  end

  test "a raising seam degrades instead of crashing" do
    opts = [get_fn: fn _ -> raise "boom" end, match_fn: fn _ -> exit(:down) end]

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :no_uplink} = Network.enable_bridge(opts)
      assert :ok = Network.disable_bridge(opts)
    end)
  end
end
