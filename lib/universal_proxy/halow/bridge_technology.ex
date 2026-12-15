# VintageNet is a dependency of the Nerves targets only (mix.exs). All the
# logic lives in the pure, host-tested `UniversalProxy.HaLow.BridgeCommands`.
if Code.ensure_loaded?(VintageNet.Technology) do
  defmodule UniversalProxy.HaLow.BridgeTechnology do
    @moduledoc """
    VintageNet technology for the bridge a bridged HaLow AP joins
    (configured by `UniversalProxy.HaLow.Network`):

        %{
          type: UniversalProxy.HaLow.BridgeTechnology,
          ipv4: <the uplink's own IPv4 config>,
          halow_bridge: %{interfaces: ["eth0"], mac_address: "aa:bb:cc:dd:ee:ff"}
        }

    The raw config is `BridgeCommands.up/3`, then
    `VintageNet.IP.IPv4Config` (link up, DHCP or static address, the
    connectivity checker), then `BridgeCommands.down/1` after IPv4Config's
    own down commands. Because VintageNet owns the bridge, its
    `connection` / `addresses` / routes properties work for every existing
    consumer.

    A `PortWatcher` child re-adds the uplink when its netdev reappears (a
    USB Ethernet adapter replugged). The HaLow netdev is added by hostapd,
    never here.
    """

    @behaviour VintageNet.Technology

    alias UniversalProxy.HaLow.BridgeCommands
    alias VintageNet.Interface.RawConfig
    alias VintageNet.IP.IPv4Config

    @impl VintageNet.Technology
    def normalize(config) do
      config
      |> IPv4Config.normalize()
      |> Map.put(:halow_bridge, BridgeCommands.normalize!(Map.get(config, :halow_bridge)))
    end

    @impl VintageNet.Technology
    def to_raw_config(ifname, config, opts) do
      normalized = normalize(config)
      %{interfaces: [uplink], mac_address: mac} = normalized.halow_bridge

      raw =
        %RawConfig{
          ifname: ifname,
          type: __MODULE__,
          source_config: normalized,
          required_ifnames: [],
          up_cmds: BridgeCommands.up(ifname, uplink, mac),
          child_specs: [{__MODULE__.PortWatcher, %{bridge: ifname, ports: [uplink]}}]
        }
        |> IPv4Config.add_config(normalized, opts)

      %{raw | down_cmds: raw.down_cmds ++ BridgeCommands.down(ifname)}
    end

    @impl VintageNet.Technology
    def ioctl(_ifname, _command, _args), do: {:error, :unsupported}

    @impl VintageNet.Technology
    def check_system(_opts), do: :ok
  end

  defmodule UniversalProxy.HaLow.BridgeTechnology.PortWatcher do
    @moduledoc false
    # Re-adds a bridge port whose netdev came back (the
    # vintage_net_bridge Server approach). The initial add is in the up
    # commands, which VintageNet runs before starting this watcher, so a
    # port that reappears in between is caught by a reconcile once
    # subscribed; ports already in the bridge are left alone.

    use GenServer

    require Logger

    alias UniversalProxy.HaLow.{BridgeCommands, Runner}

    def start_link(args), do: GenServer.start_link(__MODULE__, args)

    @impl true
    def init(%{bridge: bridge, ports: ports}) do
      Enum.each(ports, &VintageNet.subscribe(["interface", &1, "present"]))
      {:ok, %{bridge: bridge, ports: ports}, {:continue, :reconcile}}
    end

    @impl true
    def handle_continue(:reconcile, state) do
      Enum.each(state.ports, fn port ->
        if VintageNet.get(["interface", port, "present"]) == true, do: add_port(state, port)
      end)

      {:noreply, state}
    end

    @impl true
    def handle_info({VintageNet, ["interface", port, "present"], _old, true, _meta}, state) do
      add_port(state, port)
      {:noreply, state}
    end

    def handle_info(_msg, state), do: {:noreply, state}

    defp add_port(state, port) do
      if not BridgeCommands.member?(state.bridge, port) do
        {_kind, cmd, args} = BridgeCommands.addif(state.bridge, port)

        case Runner.Default.cmd(cmd, args, timeout: 5_000) do
          {_, 0} ->
            Logger.info("HaLow: re-added #{port} to #{state.bridge}")

          {out, status} ->
            Logger.warning("HaLow: brctl addif #{port} failed (#{inspect(status)}): #{out}")
        end
      end
    end
  end
end
