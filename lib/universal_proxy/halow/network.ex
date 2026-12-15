defmodule UniversalProxy.HaLow.Network do
  # VintageNet is target-only: `apply/3` keeps the compiler and Dialyzer from
  # resolving it on host, where every call is gated by Code.ensure_loaded?/1.
  # credo:disable-for-this-file Credo.Check.Refactor.Apply
  @moduledoc """
  The VintageNet side of the HaLow network shape: the Ethernet bridge a
  bridged access point joins.

  ## Bridged AP

  Putting the Ethernet uplink into a Linux bridge moves the device's IP
  from the uplink to the bridge (`br0`). `enable_bridge/1`:

    1. configures the uplink with `ipv4: %{method: :disabled}` (it stays
       `VintageNetEthernet`-typed and up, so `UniversalProxy.WifiPolicy`
       still sees its carrier);
    2. configures the bridge as a `UniversalProxy.HaLow.BridgeTechnology`
       interface carrying the uplink's **own** saved IPv4 config (DHCP or
       static carries over) and its MAC, so the lease and the address stay
       the same.

  hostapd is started afterwards with `bridge=br0` and adds the HaLow
  netdev itself; the netdev is never listed in the bridge's interfaces.

  `disable_bridge/1` deconfigures the bridge and re-applies the uplink's
  saved config. It also restores any Ethernet interface left with IPv4
  disabled while its saved config is not (a crash between the two steps),
  so it is safe to run whenever no bridge is wanted.

  The uplink is the `VintageNetEthernet`-typed interface with a carrier,
  never a name; its saved config is the persisted one
  (`VintageNet.Persistence`), else the application default from
  `config :vintage_net, config: [...]`, else DHCP.

  **Nothing here is persisted** (`persist: false` everywhere): a persisted
  "uplink IPv4 disabled" would survive a rollback to firmware without this
  module and leave the device unreachable. After a reboot the on-disk
  config brings the uplink up normally and `HaLow.Server` bridges again.

  ## Seams

  Every function takes `opts` with injectable VintageNet functions:
  `:get_fn` (property path), `:match_fn` (pattern), `:configure_fn`
  (`ifname, config, opts`), `:deconfigure_fn` (`ifname, opts`),
  `:load_persisted_fn` (`ifname -> config | nil`), `:default_config_fn`
  (`ifname -> config | nil`) and `:subscribe_fn` (property path). The
  defaults call VintageNet when it is loaded and do nothing otherwise.
  """

  require Logger

  alias UniversalProxy.HaLow.{BridgeCommands, BridgeTechnology}

  @bridge "br0"
  @dhcp %{method: :dhcp}
  @disabled %{method: :disabled}

  @doc "The bridge interface name."
  @spec bridge_ifname() :: String.t()
  def bridge_ifname, do: @bridge

  # -- Bridge --

  @doc """
  Create the bridge (see the moduledoc). A no-op when the bridge is ours
  already and its uplink has IPv4 disabled. `{:error, :no_uplink}` without
  an Ethernet interface, `{:error, :no_uplink_mac}` when its MAC is
  unknown.
  """
  @spec enable_bridge(keyword()) :: :ok | {:error, term()}
  def enable_bridge(opts \\ []) do
    case current_bridge(opts) do
      %{interfaces: [uplink | _], mac_address: mac} ->
        if disabled?(get(["interface", uplink, "config"], opts)),
          do: :ok,
          else: bridge(uplink, mac, opts)

      nil ->
        with {:ok, uplink} <- find_uplink(opts),
             {:ok, mac} <- uplink_mac(uplink, opts),
             do: bridge(uplink, mac, opts)
    end
  end

  defp bridge(uplink, mac, opts) do
    saved = saved_config(uplink, opts)

    Logger.info("HaLow: bridging #{uplink} into #{@bridge} (#{mac})")

    with :ok <- configure(uplink, uplink_disabled(saved), opts),
         do: configure(@bridge, bridge_config(uplink, mac, Map.get(saved, :ipv4, @dhcp)), opts)
  end

  @doc """
  Remove the bridge and restore the uplink from its saved config; also
  restores any Ethernet interface stranded with IPv4 disabled. No calls
  when there is nothing to undo.
  """
  @spec disable_bridge(keyword()) :: :ok | {:error, term()}
  def disable_bridge(opts \\ []) do
    bridge_uplinks =
      case current_bridge(opts) do
        %{interfaces: interfaces} -> interfaces
        nil -> []
      end

    result =
      if ours?(get(["interface", @bridge, "config"], opts)) do
        Logger.info("HaLow: removing #{@bridge}")
        deconfigure(@bridge, opts)
      else
        :ok
      end

    with :ok <- result do
      (bridge_uplinks ++ ethernet_ifnames(opts))
      |> Enum.uniq()
      |> Enum.filter(&stranded?(&1, opts))
      |> Enum.reduce_while(:ok, fn ifname, :ok ->
        Logger.info("HaLow: restoring #{ifname} from its saved config")

        case configure(ifname, saved_config(ifname, opts), opts) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc "Whether VintageNet has the bridge configured as ours (a property read)."
  @spec bridge_configured?(keyword()) :: boolean()
  def bridge_configured?(opts \\ []), do: ours?(get(["interface", @bridge, "config"], opts))

  @doc "Whether the bridge netdev exists (VintageNet's `present` property)."
  @spec bridge_present?(keyword()) :: boolean()
  def bridge_present?(opts \\ []), do: get(["interface", @bridge, "present"], opts) == true

  @doc "Subscribe the caller to the bridge's `present` property."
  @spec subscribe_bridge(keyword()) :: :ok
  def subscribe_bridge(opts \\ []) do
    fun = Keyword.get(opts, :subscribe_fn, &vintage_subscribe/1)
    _ = safe(fn -> fun.(["interface", @bridge, "present"]) end, :ok)
    :ok
  end

  @doc "The bridge's VintageNet config. Pure."
  @spec bridge_config(String.t(), String.t(), map()) :: map()
  def bridge_config(uplink, mac, ipv4) do
    %{
      type: BridgeTechnology,
      ipv4: ipv4,
      halow_bridge: %{interfaces: [uplink], mac_address: String.downcase(mac)}
    }
  end

  @doc """
  The uplink's config while bridged: IPv4 disabled, everything else
  dropped except a configured `:mac_address` (so the port keeps its
  address). Pure.
  """
  @spec uplink_disabled(map()) :: map()
  def uplink_disabled(saved) do
    saved
    |> Map.take([:mac_address])
    |> Map.merge(%{type: VintageNetEthernet, ipv4: @disabled})
  end

  @doc """
  The Ethernet uplink: the `VintageNetEthernet`-typed interface with a
  carrier, else the first one by name.
  """
  @spec find_uplink(keyword()) :: {:ok, String.t()} | {:error, :no_uplink}
  def find_uplink(opts \\ []) do
    ethernet = ethernet_ifnames(opts)

    case Enum.find(ethernet, &(get(["interface", &1, "lower_up"], opts) == true)) ||
           List.first(ethernet) do
      nil -> {:error, :no_uplink}
      ifname -> {:ok, ifname}
    end
  end

  @doc """
  The config `ifname` returns to when the bridge goes: persisted, else the
  application default, else DHCP Ethernet.
  """
  @spec saved_config(String.t(), keyword()) :: map()
  def saved_config(ifname, opts \\ []) do
    load = Keyword.get(opts, :load_persisted_fn, &vintage_load_persisted/1)
    default = Keyword.get(opts, :default_config_fn, &app_default_config/1)

    case safe(fn -> load.(ifname) end, nil) do
      %{type: _} = config ->
        config

      _ ->
        case safe(fn -> default.(ifname) end, nil) do
          %{type: _} = config -> config
          _ -> %{type: VintageNetEthernet, ipv4: @dhcp}
        end
    end
  end

  # -- Helpers --

  defp current_bridge(opts) do
    case get(["interface", @bridge, "config"], opts) do
      %{type: BridgeTechnology, halow_bridge: %{interfaces: [_ | _]} = bridge} -> bridge
      _ -> nil
    end
  end

  defp ours?(config), do: match?(%{type: BridgeTechnology}, config)

  defp uplink_mac(uplink, opts) do
    mac = get(["interface", uplink, "mac_address"], opts)
    if BridgeCommands.valid_mac?(mac), do: {:ok, mac}, else: {:error, :no_uplink_mac}
  end

  defp ethernet_ifnames(opts) do
    match = Keyword.get(opts, :match_fn, &vintage_match/1)

    found =
      for {["interface", ifname, "type"], VintageNetEthernet} <-
            safe(fn -> match.(["interface", :_, "type"]) end, []) || [],
          do: ifname

    Enum.sort(found)
  end

  # IPv4 disabled now while the saved config has it enabled.
  defp stranded?(ifname, opts) do
    disabled?(get(["interface", ifname, "config"], opts)) and
      not disabled?(saved_config(ifname, opts))
  end

  defp disabled?(%{ipv4: %{method: :disabled}}), do: true
  defp disabled?(_), do: false

  defp get(path, opts) do
    fun = Keyword.get(opts, :get_fn, &vintage_get/1)
    safe(fn -> fun.(path) end, nil)
  end

  defp configure(ifname, config, opts) do
    fun = Keyword.get(opts, :configure_fn, &vintage_configure/3)
    result(safe(fn -> fun.(ifname, config, persist: false) end, {:error, :unavailable}))
  end

  defp deconfigure(ifname, opts) do
    fun = Keyword.get(opts, :deconfigure_fn, &vintage_deconfigure/2)
    result(safe(fn -> fun.(ifname, persist: false) end, {:error, :unavailable}))
  end

  defp result(:ok), do: :ok
  defp result({:error, _} = error), do: error
  defp result(other), do: {:error, other}

  defp safe(fun, default) do
    fun.()
  rescue
    e ->
      Logger.warning("HaLow: VintageNet call raised: #{Exception.message(e)}")
      default
  catch
    :exit, _ -> default
  end

  # -- VintageNet wrappers (target-only) --

  defp vintage_get(path) do
    if Code.ensure_loaded?(VintageNet), do: apply(VintageNet, :get, [path]), else: nil
  end

  defp vintage_match(pattern) do
    if Code.ensure_loaded?(VintageNet), do: apply(VintageNet, :match, [pattern]), else: []
  end

  defp vintage_subscribe(path) do
    if Code.ensure_loaded?(VintageNet), do: apply(VintageNet, :subscribe, [path]), else: :ok
  end

  defp vintage_configure(ifname, config, opts) do
    if Code.ensure_loaded?(VintageNet),
      do: apply(VintageNet, :configure, [ifname, config, opts]),
      else: :ok
  end

  defp vintage_deconfigure(ifname, opts) do
    if Code.ensure_loaded?(VintageNet),
      do: apply(VintageNet, :deconfigure, [ifname, opts]),
      else: :ok
  end

  # The persisted (on-disk) config, or nil; a corrupt file is "nothing
  # saved" (the WifiPolicy approach).
  defp vintage_load_persisted(ifname) do
    if Code.ensure_loaded?(VintageNet.Persistence) do
      case apply(VintageNet.Persistence, :call, [:load, [ifname]]) do
        {:ok, config} -> config
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp app_default_config(ifname) do
    case List.keyfind(Application.get_env(:vintage_net, :config, []), ifname, 0) do
      {^ifname, config} -> config
      nil -> nil
    end
  end
end
