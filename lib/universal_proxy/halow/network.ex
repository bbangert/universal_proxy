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

    1. checks the bridge config VintageNet would get
       (`VintageNet.configuration_valid?/2`) — an invalid one is an error
       before anything is touched;
    2. configures the uplink with `ipv4: %{method: :disabled}` (it stays
       `VintageNetEthernet`-typed and up, so `UniversalProxy.WifiPolicy`
       still sees its carrier);
    3. configures the bridge as a `UniversalProxy.HaLow.BridgeTechnology`
       interface carrying the uplink's **own** saved IPv4 config (DHCP or
       static carries over), its `:hostname` (the DHCP hostname) and its
       MAC, so the lease and the address stay the same.

  If step 2 or 3 fails, the uplink's saved config is re-applied before the
  error is returned, so a failed enable never leaves the uplink without
  its address. `bridge_connected?/1` is the health check that follows:
  `HaLow.Server` rolls the bridge back when it never gets an address.

  hostapd is started afterwards with `bridge=br0` and adds the HaLow
  netdev itself; the netdev is never listed in the bridge's interfaces.

  `disable_bridge/1` deconfigures the bridge and re-applies the uplink's
  saved config. It also restores any Ethernet interface left with IPv4
  disabled while its saved config is not (a crash between the two steps),
  so it is safe to run whenever no bridge is wanted.

  ## Settling

  VintageNet's interface state machine has no clause for a `configure`
  call while it is `:reconfiguring` (running the previous config's down
  commands): the call crashes it, and it restarts applying the config
  that was already stored. Every configure/deconfigure here therefore
  first waits (bounded, `:settle_timeout_ms`) for the interface to leave
  `:reconfiguring`, and a call that exits is retried
  (`:configure_attempts`, `:retry_delay_ms` apart) — VintageNet answers a
  repeat of a config it already stored with `:ok`, which is the check
  that it took.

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
  (`ifname -> config | nil`), `:valid_fn` (`ifname, config -> boolean`),
  `:subscribe_fn` (property path) and `:sleep_fn` (ms). The defaults call
  VintageNet when it is loaded and do nothing otherwise.
  """

  require Logger

  alias UniversalProxy.HaLow.{BridgeCommands, BridgeTechnology}

  @bridge "br0"
  @dhcp %{method: :dhcp}
  @disabled %{method: :disabled}
  @settle_timeout_ms 10_000
  @settle_poll_ms 100
  @configure_attempts 3
  @retry_delay_ms 500

  @doc "The bridge interface name."
  @spec bridge_ifname() :: String.t()
  def bridge_ifname, do: @bridge

  # -- Bridge --

  @doc """
  Create the bridge (see the moduledoc). A no-op when the bridge is ours
  already and its uplink has IPv4 disabled. `{:error, :no_uplink}` without
  an Ethernet interface, `{:error, :no_uplink_mac}` when its MAC is
  unknown, `{:error, :invalid_bridge_config}` when VintageNet would refuse
  the bridge config (nothing is touched then).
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
    config = bridge_config(uplink, mac, Map.get(saved, :ipv4, @dhcp), Map.get(saved, :hostname))

    if valid?(@bridge, config, opts) do
      Logger.info("HaLow: bridging #{uplink} into #{@bridge} (#{mac})")

      with {:error, _} = error <- configure_bridge(uplink, saved, config, opts) do
        Logger.error("HaLow: bridging failed (#{inspect(error)}); restoring #{uplink}")
        _ = configure(uplink, saved, opts)
        error
      end
    else
      {:error, :invalid_bridge_config}
    end
  end

  defp configure_bridge(uplink, saved, config, opts) do
    with :ok <- configure(uplink, uplink_disabled(saved), opts),
         do: configure(@bridge, config, opts)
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

  @doc """
  Whether the bridge has the connectivity the uplink would have had:
  VintageNet's `connection` is `:lan` or `:internet`, or — for a static
  config — the bridge holds its address. A bridge with IPv4 disabled has
  nothing to wait for.
  """
  @spec bridge_connected?(keyword()) :: boolean()
  def bridge_connected?(opts \\ []) do
    case get(["interface", @bridge, "config"], opts) do
      %{ipv4: %{method: :disabled}} ->
        true

      %{ipv4: %{method: :static, address: address}} ->
        connected?(opts) or has_address?(address, opts)

      _ ->
        connected?(opts)
    end
  end

  @doc "Subscribe the caller to the bridge's `present`, `connection` and `addresses`."
  @spec subscribe_bridge(keyword()) :: :ok
  def subscribe_bridge(opts \\ []) do
    fun = Keyword.get(opts, :subscribe_fn, &vintage_subscribe/1)

    for prop <- ["present", "connection", "addresses"],
        do: safe(fn -> fun.(["interface", @bridge, prop]) end, :ok)

    :ok
  end

  @doc """
  The bridge's VintageNet config, with the uplink's `:hostname` (what DHCP
  sends) when it has one. Pure.
  """
  @spec bridge_config(String.t(), String.t(), map(), String.t() | nil) :: map()
  def bridge_config(uplink, mac, ipv4, hostname \\ nil) do
    config = %{
      type: BridgeTechnology,
      ipv4: ipv4,
      halow_bridge: %{interfaces: [uplink], mac_address: String.downcase(mac)}
    }

    if is_binary(hostname), do: Map.put(config, :hostname, hostname), else: config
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
    load = Keyword.get(opts, :load_persisted_fn, &UniversalProxy.WifiPolicy.load_persisted/1)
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

  defp connected?(opts), do: get(["interface", @bridge, "connection"], opts) in [:lan, :internet]

  defp has_address?(address, opts) do
    wanted = ip_tuple(address)

    (get(["interface", @bridge, "addresses"], opts) || [])
    |> Enum.any?(&(is_map(&1) and Map.get(&1, :address) == wanted and wanted != nil))
  end

  defp ip_tuple(address) when is_tuple(address), do: address

  defp ip_tuple(address) when is_binary(address) do
    case :inet.parse_address(String.to_charlist(address)) do
      {:ok, ip} -> ip
      _ -> nil
    end
  end

  defp ip_tuple(_), do: nil

  defp valid?(ifname, config, opts) do
    fun = Keyword.get(opts, :valid_fn, &vintage_valid?/2)
    safe(fn -> fun.(ifname, config) end, false) == true
  end

  defp get(path, opts) do
    fun = Keyword.get(opts, :get_fn, &vintage_get/1)
    safe(fn -> fun.(path) end, nil)
  end

  defp configure(ifname, config, opts) do
    fun = Keyword.get(opts, :configure_fn, &vintage_configure/3)
    settled_call(ifname, opts, fn -> fun.(ifname, config, persist: false) end)
  end

  defp deconfigure(ifname, opts) do
    fun = Keyword.get(opts, :deconfigure_fn, &vintage_deconfigure/2)
    settled_call(ifname, opts, fn -> fun.(ifname, persist: false) end)
  end

  # See "Settling" in the moduledoc.
  defp settled_call(ifname, opts, call, attempt \\ 1) do
    await_settled(ifname, opts)

    case call_result(call) do
      {:exited, reason} ->
        if attempt < Keyword.get(opts, :configure_attempts, @configure_attempts) do
          Logger.warning("HaLow: VintageNet #{ifname} call exited (#{inspect(reason)}); retrying")
          sleep(Keyword.get(opts, :retry_delay_ms, @retry_delay_ms), opts)
          settled_call(ifname, opts, call, attempt + 1)
        else
          {:error, :unavailable}
        end

      result ->
        result
    end
  end

  defp call_result(call) do
    result(call.())
  rescue
    e ->
      Logger.warning("HaLow: VintageNet call raised: #{Exception.message(e)}")
      {:error, :unavailable}
  catch
    :exit, reason -> {:exited, reason}
  end

  defp await_settled(ifname, opts) do
    poll = Keyword.get(opts, :settle_poll_ms, @settle_poll_ms)
    tries = div(Keyword.get(opts, :settle_timeout_ms, @settle_timeout_ms), max(poll, 1))
    await_settled(ifname, opts, poll, tries)
  end

  defp await_settled(ifname, opts, poll, tries) do
    if tries > 0 and get(["interface", ifname, "state"], opts) == :reconfiguring do
      sleep(poll, opts)
      await_settled(ifname, opts, poll, tries - 1)
    else
      :ok
    end
  end

  defp sleep(ms, opts), do: Keyword.get(opts, :sleep_fn, &Process.sleep/1).(ms)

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

  defp vintage_valid?(ifname, config) do
    if Code.ensure_loaded?(VintageNet),
      do: apply(VintageNet, :configuration_valid?, [ifname, config]),
      else: true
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

  defp app_default_config(ifname) do
    case List.keyfind(Application.get_env(:vintage_net, :config, []), ifname, 0) do
      {^ifname, config} -> config
      nil -> nil
    end
  end
end
