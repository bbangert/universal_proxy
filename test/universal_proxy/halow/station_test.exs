defmodule UniversalProxy.HaLow.StationTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.Station

  test "the technology is neither Ethernet nor Wi-Fi typed (WifiPolicy ignores it)" do
    assert Station.technology() == UniversalProxy.HaLow.StationTechnology
    refute Station.technology() in [VintageNetEthernet, VintageNetWiFi]
  end

  test "method_for/1: DHCP only when the policy is :wireless" do
    assert Station.method_for(:wireless) == :dhcp
    assert Station.method_for(:wired) == :disabled
    assert Station.method_for(:deciding) == :disabled
  end

  test "config/1" do
    assert Station.config(:dhcp) ==
             %{type: UniversalProxy.HaLow.StationTechnology, ipv4: %{method: :dhcp}}

    assert Station.config(:disabled).ipv4 == %{method: :disabled}
    assert_raise FunctionClauseError, fn -> apply(Station, :config, [:static]) end
  end

  test "network_status/2" do
    assert Station.network_status(:dhcp, :wireless) == :dhcp
    assert Station.network_status(:disabled, :wired) == {:link_only, :ethernet_preferred}
    assert Station.network_status(:disabled, :deciding) == {:link_only, :policy_deciding}
  end

  test "raw_fields/2: no commands, no supplicant child, the netdev required" do
    normalized = %{type: Station.technology(), ipv4: %{method: :dhcp}}

    assert Station.raw_fields("wlan1", normalized) == %{
             ifname: "wlan1",
             type: UniversalProxy.HaLow.StationTechnology,
             source_config: normalized,
             required_ifnames: ["wlan1"],
             up_cmds: [],
             down_cmds: [],
             child_specs: []
           }

    for bad <- ["", "-x", "wlan 1", nil] do
      assert_raise ArgumentError, fn -> Station.raw_fields(bad, normalized) end
    end
  end

  test "ipv4/1 picks the first IPv4 address" do
    addrs = [
      %{family: :inet6, address: {65_152, 0, 0, 0, 0, 0, 0, 1}},
      %{family: :inet, address: {10, 0, 0, 7}},
      %{family: :inet, address: {10, 0, 0, 8}}
    ]

    assert Station.ipv4(addrs) == "10.0.0.7"
    assert Station.ipv4([]) == nil
    assert Station.ipv4(nil) == nil
  end
end
