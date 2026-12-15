defmodule UniversalProxy.HaLow.Station do
  @moduledoc """
  Client-mode addressing for the HaLow netdev. Pure; the VintageNet side
  is `UniversalProxy.HaLow.StationTechnology` (target-only), configured
  by `UniversalProxy.HaLow.Network`.

  The netdev is configured as a `StationTechnology` interface carrying only
  IPv4 settings: `wpa_supplicant_s1g` stays ours (`HaLow.Server` runs it),
  and VintageNet's IPv4 support starts `udhcpc` when the link goes up
  (association) and stops it when it drops. It is deliberately neither
  `VintageNetEthernet`- nor `VintageNetWiFi`-typed, so
  `UniversalProxy.WifiPolicy` never classifies, suspends or restores it.

  Ethernet-preferred: while `WifiPolicy` is `:wired` (or still
  `:deciding`) the station associates but gets `ipv4: %{method:
  :disabled}` — a second address on the same LAN is exactly what the
  policy exists to prevent. `:wireless` gets DHCP.
  """

  alias UniversalProxy.HaLow.BridgeCommands

  @technology UniversalProxy.HaLow.StationTechnology

  @type method :: :dhcp | :disabled

  @doc "The VintageNet technology module the station is typed as."
  @spec technology() :: module()
  def technology, do: @technology

  @doc "The IPv4 method for a WifiPolicy mode."
  @spec method_for(atom()) :: method()
  def method_for(:wireless), do: :dhcp
  def method_for(_wired_or_deciding), do: :disabled

  @doc "The VintageNet config for `method`."
  @spec config(method()) :: map()
  def config(method) when method in [:dhcp, :disabled],
    do: %{type: @technology, ipv4: %{method: method}}

  @doc """
  The `network` state payload for an applied station: `:dhcp`, or
  `{:link_only, :ethernet_preferred | :policy_deciding}`.
  """
  @spec network_status(method(), atom()) :: :dhcp | {:link_only, atom()}
  def network_status(:dhcp, _policy), do: :dhcp
  def network_status(:disabled, :deciding), do: {:link_only, :policy_deciding}
  def network_status(:disabled, _policy), do: {:link_only, :ethernet_preferred}

  @doc """
  The `VintageNet.Interface.RawConfig` fields before IPv4 is added: no
  commands, no children (no supplicant), and the netdev required to exist.
  Raises `ArgumentError` for a bad interface name.
  """
  @spec raw_fields(String.t(), map()) :: map()
  def raw_fields(ifname, normalized) do
    unless BridgeCommands.valid_ifname?(ifname),
      do: raise(ArgumentError, "invalid interface name #{inspect(ifname)}")

    %{
      ifname: ifname,
      type: @technology,
      source_config: normalized,
      required_ifnames: [ifname],
      up_cmds: [],
      down_cmds: [],
      child_specs: []
    }
  end

  @doc "The first IPv4 address in a VintageNet `addresses` list, dotted."
  @spec ipv4([map()] | nil) :: String.t() | nil
  def ipv4(addresses) when is_list(addresses) do
    Enum.find_value(addresses, fn
      %{family: :inet, address: {_, _, _, _} = ip} -> ip |> :inet.ntoa() |> to_string()
      _ -> nil
    end)
  end

  def ipv4(_), do: nil
end
