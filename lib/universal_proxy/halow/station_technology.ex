# VintageNet is a dependency of the Nerves targets only (mix.exs). The logic
# lives in the pure, host-tested `UniversalProxy.HaLow.Station`.
if Code.ensure_loaded?(VintageNet.Technology) do
  defmodule UniversalProxy.HaLow.StationTechnology do
    @moduledoc """
    VintageNet technology for the HaLow netdev in client mode: IPv4 only
    (`VintageNet.IP.IPv4Config`), no supplicant child — `HaLow.Server`
    runs `wpa_supplicant_s1g` itself. See `UniversalProxy.HaLow.Station`.
    """

    @behaviour VintageNet.Technology

    alias UniversalProxy.HaLow.Station
    alias VintageNet.Interface.RawConfig
    alias VintageNet.IP.IPv4Config

    @impl VintageNet.Technology
    def normalize(config), do: IPv4Config.normalize(config)

    @impl VintageNet.Technology
    def to_raw_config(ifname, config, opts) do
      normalized = normalize(config)

      RawConfig
      |> struct!(Station.raw_fields(ifname, normalized))
      |> IPv4Config.add_config(normalized, opts)
    end

    @impl VintageNet.Technology
    def ioctl(_ifname, _command, _args), do: {:error, :unsupported}

    @impl VintageNet.Technology
    def check_system(_opts), do: :ok
  end
end
