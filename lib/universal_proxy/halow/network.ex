defmodule UniversalProxy.HaLow.Network do
  # VintageNet is target-only: `apply/3` keeps the compiler and Dialyzer from
  # resolving it on host, where every call is gated by Code.ensure_loaded?/1.
  # credo:disable-for-this-file Credo.Check.Refactor.Apply
  @moduledoc """
  The VintageNet side of the HaLow network shape: the Ethernet bridge a
  bridged access point joins, and the client-mode station's addressing.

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

  Before 2 the uplink is let finish any configure still in progress
  (`{:error, :uplink_busy}` if it does not within `:settle_timeout_ms`),
  so VintageNet never cuts its up commands short. Between 2 and 3 the
  uplink is let finish going IPv4-disabled, so its down commands (address
  flush, link down) never run on a bridge port.

  If step 2 or 3 fails, the disable path below runs before the error is
  returned, so a failed enable never leaves the uplink without its
  address. `bridge_connected?/1` is the health check that follows:
  `HaLow.Server` rolls the bridge back when it never gets an address.

  hostapd is started afterwards with `bridge=br0` and adds the HaLow
  netdev itself; the netdev is never listed in the bridge's interfaces.

  `disable_bridge/1` deconfigures the bridge, waits for its ports to
  settle (see below) and re-applies the uplink's saved config. It also
  restores any Ethernet interface left with IPv4 disabled while its saved
  config is not (a crash between the two steps), so it is safe to run
  whenever no bridge is wanted. A bridge still running its up commands is
  let finish first: VintageNet interrupting them skips the down commands
  that delete the kernel bridge.

  ## Settling

  VintageNet 0.13.14's interface state machine has no clause for a
  `configure` call while it is `:reconfiguring` (running the previous
  config's down commands): the call crashes it, and it restarts applying
  the config that was already stored. An interface is `:reconfiguring`
  after our own configure — its `state` property says so before the call
  returns — and also, unprompted, while it acts on its netdev being
  reported gone. Removing the bridge causes exactly that on every port:
  the kernel announces a port leaving a bridge with an `AF_BRIDGE`
  `RTM_DELLINK`, which VintageNet's interface monitor reads as the netdev
  vanishing (`present` goes `nil`, then `true` again), and the port
  re-runs its config. A state read cannot see such an event while it is
  still on its way, so:

    * `disable_bridge/1` subscribes to each bridge port's `present`
      (ports: sysfs `master`) before it deconfigures the bridge, waits for
      the `nil`/`true` pair, then for the port to finish the re-run
      (`VintageNet.Interface.wait_until_configured/1`) — all bounded by
      `:release_timeout_ms` — and only then touches the port;
    * every configure/deconfigure first waits (bounded,
      `:settle_timeout_ms`) while the interface is `:reconfiguring`, or is
      still `:configured` although its netdev is gone (a removal it has
      yet to act on).

  A call that exits anyway is retried (`:configure_attempts`,
  `:retry_delay_ms` apart) — VintageNet answers a repeat of a config it
  already stored with `:ok`, which is the check that it took.

  The uplink is the `VintageNetEthernet`-typed interface with a carrier,
  never a name; its saved config is the persisted one
  (`VintageNet.Persistence`), else the application default from
  `config :vintage_net, config: [...]`, else DHCP.

  **Nothing here is persisted** (`persist: false` everywhere): a persisted
  "uplink IPv4 disabled" would survive a rollback to firmware without this
  module and leave the device unreachable. After a reboot the on-disk
  config brings the uplink up normally and `HaLow.Server` bridges again.

  ## Client addressing

  `configure_station/3` types the HaLow netdev as a
  `UniversalProxy.HaLow.StationTechnology` interface (see
  `UniversalProxy.HaLow.Station`) with DHCP or IPv4 disabled;
  `deconfigure_station/2` undoes it, for one interface or (`:all`) every
  station-typed interface left from an earlier run. Also `persist:
  false`: the netdev's name and existence depend on a USB adapter and a
  module this server loads.

  A station interface requires its netdev, so it is presence-bound like
  the uplink (see "Settling"): when the adapter goes, its state machine
  re-runs its config by itself, and a deconfigure waits until it has
  (`:retrying`) instead of racing it.

  ## Seams

  Every function takes `opts` with injectable VintageNet functions:
  `:get_fn` (property path), `:match_fn` (pattern), `:configure_fn`
  (`ifname, config, opts`), `:deconfigure_fn` (`ifname, opts`),
  `:load_persisted_fn` (`ifname -> config | nil`), `:default_config_fn`
  (`ifname -> config | nil`), `:valid_fn` (`ifname, config -> boolean`),
  `:subscribe_fn` / `:unsubscribe_fn` (property path; messages go to the
  caller), `:bridge_master_fn` (`ifname -> bridge name | nil`),
  `:wait_fn` (`ifname, timeout_ms -> :ok | {:error, term}`) and
  `:sleep_fn` (ms). The defaults call VintageNet (and sysfs) when
  VintageNet is loaded and do nothing otherwise.
  """

  require Logger

  alias UniversalProxy.HaLow.{BridgeCommands, BridgeTechnology, Station}

  @bridge "br0"
  @dhcp %{method: :dhcp}
  @disabled %{method: :disabled}
  @settle_timeout_ms 10_000
  @settle_poll_ms 100
  @configure_attempts 3
  @retry_delay_ms 500
  @release_timeout_ms 10_000

  # Technologies whose interface requires its own netdev (VintageNet
  # `required_ifnames: [ifname]`), so it reconfigures when that goes.
  @presence_bound [VintageNetEthernet, VintageNetWiFi, UniversalProxy.HaLow.StationTechnology]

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
        _ = teardown([uplink], opts)
        error
      end
    else
      {:error, :invalid_bridge_config}
    end
  end

  # A configure while the uplink is still running its up commands (a
  # static config at boot, or a restore that is still `:reconfiguring`
  # and will run them next) makes VintageNet kill them without their
  # cleanup, which can leave the address on the port. Let them finish.
  defp await_uplink(uplink, opts) do
    await(uplink, &busy?/2, opts)
    if busy?(uplink, opts), do: {:error, :uplink_busy}, else: :ok
  end

  defp configure_bridge(uplink, saved, config, opts) do
    with :ok <- await_uplink(uplink, opts),
         :ok <- configure(uplink, uplink_disabled(saved), opts) do
      await(uplink, &busy?/2, opts)
      configure(@bridge, config, opts)
    end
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

    teardown(bridge_uplinks, opts)
  end

  defp teardown(uplinks, opts) do
    candidates = Enum.uniq(uplinks ++ ethernet_ifnames(opts))

    with :ok <- remove_bridge(candidates, opts) do
      candidates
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

  # See "Settling" in the moduledoc.
  defp remove_bridge(candidates, opts) do
    if ours?(get(["interface", @bridge, "config"], opts)) do
      Logger.info("HaLow: removing #{@bridge}")
      # The bridge's up commands add its ports: let them finish first, or
      # a port about to join is missed and never waited for.
      await(@bridge, &busy?/2, opts)
      ports = Enum.filter(candidates, &(bridge_master(&1, opts) == @bridge))
      Enum.each(ports, &subscribe(present_path(&1), opts))

      try do
        with :ok <- deconfigure(@bridge, opts) do
          await_released(ports, opts)
          :ok
        end
      after
        Enum.each(ports, &unsubscribe(present_path(&1), opts))
        flush_presence(ports)
      end
    else
      :ok
    end
  end

  defp await_released([], _opts), do: :ok

  defp await_released(ports, opts) do
    budget = Keyword.get(opts, :release_timeout_ms, @release_timeout_ms)

    _left =
      Enum.reduce(ports, budget, fn port, budget ->
        with {:ok, budget} <- await_present(port, nil, budget, opts),
             {:ok, budget} <- await_present(port, true, budget, opts),
             :ok <- wait_configured(port, budget, opts) do
          budget
        else
          _ ->
            Logger.warning("HaLow: #{port} did not settle after leaving #{@bridge}")
            0
        end
      end)

    :ok
  end

  defp await_present(port, value, budget, opts) do
    receive do
      {VintageNet, ["interface", ^port, "present"], _old, ^value, _meta} -> {:ok, budget}
    after
      0 ->
        if budget > 0 do
          poll = poll_ms(opts)
          sleep(poll, opts)
          await_present(port, value, budget - poll, opts)
        else
          :timeout
        end
    end
  end

  defp wait_configured(port, budget, opts) do
    fun = Keyword.get(opts, :wait_fn, &vintage_wait/2)
    safe(fn -> fun.(port, max(budget, 0)) end, {:error, :unavailable})
  end

  defp flush_presence(ports), do: Enum.each(ports, &flush_port/1)

  defp flush_port(port) do
    receive do
      {VintageNet, ["interface", ^port, "present"], _old, _new, _meta} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  defp present_path(ifname), do: ["interface", ifname, "present"]

  @doc "Whether VintageNet has the bridge configured as ours (a property read)."
  @spec bridge_configured?(keyword()) :: boolean()
  def bridge_configured?(opts \\ []), do: ours?(get(["interface", @bridge, "config"], opts))

  @doc "Whether the bridge netdev exists (VintageNet's `present` property)."
  @spec bridge_present?(keyword()) :: boolean()
  def bridge_present?(opts \\ []), do: get(["interface", @bridge, "present"], opts) == true

  @doc """
  Whether the bridge has the connectivity the uplink would have had: for
  a static config, the bridge holds its address; otherwise VintageNet's
  `connection` is `:lan` or `:internet` AND the bridge holds a routable
  IPv4 address (VintageNet reports `:lan` from carrier alone, so a bridge
  that never got a lease would otherwise pass). A bridge with IPv4
  disabled has nothing to wait for.
  """
  @spec bridge_connected?(keyword()) :: boolean()
  def bridge_connected?(opts \\ []) do
    case get(["interface", @bridge, "config"], opts) do
      %{ipv4: %{method: :disabled}} ->
        true

      %{ipv4: %{method: :static, address: address}} ->
        has_address?(address, opts)

      _ ->
        connected?(opts) and has_ipv4?(opts)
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

  # -- Station --

  @doc "Configure `ifname` as the client-mode station (`Station.config/1`)."
  @spec configure_station(String.t(), Station.method(), keyword()) :: :ok | {:error, term()}
  def configure_station(ifname, method, opts \\ []) do
    Logger.info("HaLow: #{ifname} IPv4 #{method}")
    configure(ifname, Station.config(method), opts)
  end

  @doc """
  Deconfigure the station `ifname`; with `:all` every interface configured
  as a station, with `{:all_except, ifname}` every one but `ifname`. No
  calls when there is none.

  A station is recognised by its stored `config`, which VintageNet updates
  before acknowledging a configure (its `type` property can still be the
  old one). Each deconfigure returns once the interface has finished its
  down commands (bounded by `:settle_timeout_ms`), so nothing that follows
  races them.
  """
  @spec deconfigure_station(String.t() | :all | {:all_except, String.t()}, keyword()) ::
          :ok | {:error, term()}
  def deconfigure_station(:all, opts), do: deconfigure_stations(&Function.identity/1, opts)

  def deconfigure_station({:all_except, keep}, opts),
    do: deconfigure_stations(&Enum.reject(&1, fn ifname -> ifname == keep end), opts)

  def deconfigure_station(ifname, opts) when is_binary(ifname) do
    if station?(get(["interface", ifname, "config"], opts)) do
      Logger.info("HaLow: deconfiguring #{ifname}")

      with :ok <- deconfigure(ifname, opts) do
        wait_configured(ifname, Keyword.get(opts, :settle_timeout_ms, @settle_timeout_ms), opts)
      end
    else
      :ok
    end
  end

  defp deconfigure_stations(select, opts) do
    match = Keyword.get(opts, :match_fn, &vintage_match/1)

    stations =
      for {["interface", ifname, "config"], config} <-
            safe(fn -> match.(["interface", :_, "config"]) end, []) || [],
          station?(config),
          do: ifname

    stations
    |> select.()
    |> Enum.reduce_while(:ok, fn ifname, :ok ->
      case deconfigure_station(ifname, opts) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp station?(%{type: type}), do: type == Station.technology()
  defp station?(_config), do: false

  @doc "The first IPv4 address VintageNet reports for `ifname`, dotted, or nil."
  @spec ipv4_address(String.t(), keyword()) :: String.t() | nil
  def ipv4_address(ifname, opts \\ []),
    do: Station.ipv4(get(["interface", ifname, "addresses"], opts))

  @doc "Subscribe the caller to every interface's `addresses` property."
  @spec subscribe_addresses(keyword()) :: :ok
  def subscribe_addresses(opts \\ []) do
    fun = Keyword.get(opts, :subscribe_fn, &vintage_subscribe/1)
    _ = safe(fn -> fun.(["interface", :_, "addresses"]) end, :ok)
    :ok
  end

  # -- Pure --

  # The bridge's VintageNet config, with the uplink's `:hostname` (what DHCP
  # sends) when it has one.
  defp bridge_config(uplink, mac, ipv4, hostname) do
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

  # The Ethernet uplink: the `VintageNetEthernet`-typed interface with a
  # carrier, else the first one by name.
  defp find_uplink(opts) do
    ethernet = ethernet_ifnames(opts)

    case Enum.find(ethernet, &(get(["interface", &1, "lower_up"], opts) == true)) ||
           List.first(ethernet) do
      nil -> {:error, :no_uplink}
      ifname -> {:ok, ifname}
    end
  end

  # The config `ifname` returns to when the bridge goes: persisted, else the
  # application default, else DHCP Ethernet.
  defp saved_config(ifname, opts) do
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

  # Any IPv4 address but a link-local one.
  defp has_ipv4?(opts) do
    (get(["interface", @bridge, "addresses"], opts) || [])
    |> Enum.any?(fn
      %{family: :inet, address: {169, 254, _, _}} -> false
      %{family: :inet, address: {_, _, _, _}} -> true
      _ -> false
    end)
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
    await(ifname, &settling?/2, opts)

    case call_result(call) do
      {:exited, reason} ->
        if attempt < Keyword.get(opts, :configure_attempts, @configure_attempts) do
          Logger.info("HaLow: VintageNet #{ifname} call exited (#{exit_kind(reason)}); retrying")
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

  # The backstop's log line: VintageNet's own crash report has the detail.
  defp exit_kind({{kind, _}, _}) when is_atom(kind), do: inspect(kind)
  defp exit_kind({kind, _}) when is_atom(kind), do: inspect(kind)
  defp exit_kind(kind) when is_atom(kind), do: inspect(kind)
  defp exit_kind(_reason), do: "exit"

  # A configure would crash the state machine: it is running down
  # commands, or its netdev is gone and it has yet to act on that.
  defp settling?(ifname, opts) do
    case get(["interface", ifname, "state"], opts) do
      :reconfiguring -> true
      :configured -> awaits_removal?(ifname, opts)
      _ -> false
    end
  end

  defp awaits_removal?(ifname, opts) do
    get(["interface", ifname, "type"], opts) in @presence_bound and
      get(["interface", ifname, "present"], opts) != true
  end

  # Our own configure still running (it was accepted, so the state
  # property already moved).
  defp busy?(ifname, opts),
    do: get(["interface", ifname, "state"], opts) in [:reconfiguring, :configuring]

  defp await(ifname, pred, opts) do
    poll = poll_ms(opts)
    tries = div(Keyword.get(opts, :settle_timeout_ms, @settle_timeout_ms), poll)
    await(ifname, pred, opts, poll, tries)
  end

  defp await(ifname, pred, opts, poll, tries) do
    if tries > 0 and pred.(ifname, opts) do
      sleep(poll, opts)
      await(ifname, pred, opts, poll, tries - 1)
    else
      :ok
    end
  end

  defp poll_ms(opts), do: max(Keyword.get(opts, :settle_poll_ms, @settle_poll_ms), 1)

  defp subscribe(path, opts) do
    fun = Keyword.get(opts, :subscribe_fn, &vintage_subscribe/1)
    _ = safe(fn -> fun.(path) end, :ok)
    :ok
  end

  defp unsubscribe(path, opts) do
    fun = Keyword.get(opts, :unsubscribe_fn, &vintage_unsubscribe/1)
    _ = safe(fn -> fun.(path) end, :ok)
    :ok
  end

  defp bridge_master(ifname, opts) do
    fun = Keyword.get(opts, :bridge_master_fn, &vintage_bridge_master/1)
    safe(fn -> fun.(ifname) end, nil)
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

  defp vintage_unsubscribe(path) do
    if Code.ensure_loaded?(VintageNet), do: apply(VintageNet, :unsubscribe, [path]), else: :ok
  end

  # The bridge `ifname` is a port of, from sysfs.
  defp vintage_bridge_master(ifname) do
    with true <- Code.ensure_loaded?(VintageNet),
         true <- BridgeCommands.valid_ifname?(ifname),
         {:ok, target} <- File.read_link("/sys/class/net/#{ifname}/master") do
      Path.basename(target)
    else
      _ -> nil
    end
  end

  # `wait_until_configured/1` has no timeout of its own. It is a call the
  # state machine handles in every state, so it is also ordered after any
  # event already in its mailbox.
  defp vintage_wait(ifname, timeout) do
    if Code.ensure_loaded?(VintageNet.Interface) do
      task =
        Task.async(fn ->
          try do
            apply(VintageNet.Interface, :wait_until_configured, [ifname])
          catch
            :exit, reason -> {:error, {:exit, reason}}
          end
        end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> {:error, :timeout}
      end
    else
      :ok
    end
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
