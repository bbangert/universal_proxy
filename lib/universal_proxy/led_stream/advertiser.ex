defmodule UniversalProxy.LedStream.Advertiser do
  @moduledoc """
  Owns the `_wled._tcp` mDNS advertisement of the WLED face
  (`UniversalProxy.LedStream.Wled`): port 80 (the web UI's, which serves
  `/json/*`), TXT `mac=<12 hex digits>` as WLED's own, under the ESPHome
  node name. Registered only while the face is up (`Wled.check/1`: the
  settings readable, the receivers enabled with DDP among their
  protocols, the DDP receiver's socket bound), the same rule the
  controller answers 404 by. Last in
  `UniversalProxy.LedStream.Supervisor`, under a give-up of its own, so
  it can never restart or stop the Hub or the receivers.

  **Checks.** `Wled.check/1` (each call `:timeout`, 1 s, at most) runs
  at start, on every `{:led_stream_store, :settings_changed}`, and every
  `:recheck_ms` (5 s): that slow recheck is how the advertiser learns
  that the DDP receiver lost its socket or its supervisor gave up (no
  event says so), and how it comes back after either, or after the
  Store recovers. Unreadable settings are down at once, as in the
  controller (see `Wled`'s "Only while DDP runs"). A subscription that
  can't be made (PubSub not running) is retried every `:resubscribe_ms`
  (1 s), then checked again.
  Unlike the Manager this process traps exits (to say goodbye on
  shutdown), so the link a subscription makes to the PubSub registry
  doesn't take it down when the registry restarts: the `{:EXIT, ...}`
  drops the subscription, which is made again (and checked)
  the same way, without withdrawing the advertisement in between.

  **mDNS** (as `UniversalProxy.ESPHome.ZWaveProxy.Advertiser`, every call
  through `UniversalProxy.SafeMdns`): registering removes any entry under
  our id first (a predecessor killed before `terminate/2`; MdnsLite keeps
  whole maps in a set, so a differing one would duplicate), adds and
  announces; a failed add is retried with backoff (`:retry_ms` 5 s,
  doubling to `:max_retry_ms` 60 s). A first check that finds the face
  down withdraws once anyway, for the same predecessor. While registered
  the MdnsLite table owner is monitored: if it restarts, the dynamic
  service is gone, so it is registered again. It is watched from before
  the add: one gone or replaced by the time the add returns may have
  taken the service with it, so the registration is retried (as when the table
  is gone right after the add). Withdrawing says goodbye (TTL 0) BEFORE
  removing, since removing strips the service the goodbye is built from.
  `terminate/2` withdraws within `:withdraw_timeout_ms` (5 s) at most, so
  a wedged MdnsLite can't stall the subtree's shutdown; an entry left
  behind is removed by the next advertiser's first check.

  The node name is read at each registration: a rename shows at the next
  one (a toggle or a restart).

  Options: `:name`, `:store`, `:receivers` (the receivers' manager, see
  `Wled.check/1`), `:pubsub`, `:mdns_module` (default
  `MdnsLite`), `:config_fun` (yields `%{name: name | nil, mac: mac | nil}`,
  default `Wled.identity/0`), `:table_fun` (the pid holding MdnsLite's
  dynamic services, or nil), `:port` (80), `:send_after`
  (`(pid, message, ms) -> term`), and the intervals above.
  """

  # The supervisor's shutdown budget: a handler in flight can spend a
  # check (Store 1 s, receivers' manager 1 s and a receiver 1 s), the
  # identity read (ConfigStore 5 s) and three MdnsLite calls (remove, add,
  # announce: 15 s), then terminate/2 its bounded withdrawal (5 s): 28 s.
  use GenServer, shutdown: 30_000

  require Logger

  alias UniversalProxy.ESPHome.MdnsAdapter
  alias UniversalProxy.LedStream.Receivers.Manager
  alias UniversalProxy.LedStream.{Store, Wled}
  alias UniversalProxy.SafeMdns

  @service_id :led_stream_wled

  @doc "Starts the advertiser (see the moduledoc for `opts`)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "The mDNS service for `config` (`%{name:, mac:}`) on `port`."
  @spec service(map(), :inet.port_number()) :: map()
  def service(config, port) do
    mac = Wled.mac_hex(Map.get(config, :mac))

    %{
      id: @service_id,
      instance_name: MdnsAdapter.instance_name(Map.get(config, :name)),
      protocol: "wled",
      transport: "tcp",
      port: port,
      txt_payload: if(mac == "", do: [], else: ["mac=" <> mac])
    }
  end

  @doc false
  @spec table_pid() :: pid() | nil
  def table_pid do
    case Process.whereis(MdnsLite.TableServer) do
      pid when is_pid(pid) -> pid
      nil -> nil
    end
  end

  # -- Server --

  @impl GenServer
  def init(opts) do
    # So terminate/2 runs on a supervisor shutdown and can withdraw.
    Process.flag(:trap_exit, true)

    state = %{
      check_opts: [
        store: Keyword.get(opts, :store, Store),
        receivers: Keyword.get(opts, :receivers, Manager),
        timeout: Keyword.get(opts, :timeout, 1_000)
      ],
      pubsub: Keyword.get(opts, :pubsub, UniversalProxy.PubSub),
      mdns: Keyword.get(opts, :mdns_module, MdnsLite),
      config_fun: Keyword.get(opts, :config_fun, &Wled.identity/0),
      table_fun: Keyword.get(opts, :table_fun, &__MODULE__.table_pid/0),
      port: Keyword.get(opts, :port, 80),
      send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
      retry_ms: Keyword.get(opts, :retry_ms, 5_000),
      max_retry_ms: Keyword.get(opts, :max_retry_ms, 60_000),
      recheck_ms: Keyword.get(opts, :recheck_ms, 5_000),
      resubscribe_ms: Keyword.get(opts, :resubscribe_ms, 1_000),
      withdraw_timeout_ms: Keyword.get(opts, :withdraw_timeout_ms, 5_000),
      subscribed?: false,
      resubscribe_pending?: false,
      recheck: nil,
      last_down: nil,
      # nil until the first check, then whether the face is up.
      wanted?: nil,
      registered?: false,
      failures: 0,
      retry: nil,
      table_ref: nil,
      # The owner `table_ref` watches.
      table_pid: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state),
    do: {:noreply, state |> subscribe() |> check() |> schedule_recheck()}

  @impl GenServer
  def handle_info({:led_stream_store, :settings_changed}, state), do: {:noreply, check(state)}

  def handle_info({:recheck, ref}, %{recheck: ref} = state),
    do: {:noreply, state |> check() |> schedule_recheck()}

  def handle_info({:retry, ref}, %{retry: ref} = state),
    do: {:noreply, register(%{state | retry: nil})}

  def handle_info(:resubscribe, %{subscribed?: true} = state),
    do: {:noreply, %{state | resubscribe_pending?: false}}

  def handle_info(:resubscribe, state) do
    case subscribe(%{state | resubscribe_pending?: false}) do
      %{subscribed?: true} = state -> {:noreply, check(state)}
      state -> {:noreply, state}
    end
  end

  # The only link is the subscription's, to the PubSub registry (the
  # parent's exit is handled by GenServer itself).
  def handle_info({:EXIT, _pid, _reason}, state),
    do: {:noreply, schedule_resubscribe(%{state | subscribed?: false})}

  def handle_info({:DOWN, ref, :process, dead, reason}, %{table_ref: ref} = state) do
    Logger.debug("LedStream: mDNS table owner went down (#{inspect(reason)}); re-registering")
    state = %{state | table_ref: nil, table_pid: nil, registered?: false, failures: 0}

    # Only against a live replacement: the lookup may still name the dead
    # owner (or nothing), and registering then would spin.
    case safe_table_pid(state.table_fun) do
      pid when is_pid(pid) and pid != dead ->
        if Process.alive?(pid), do: {:noreply, register(state)}, else: {:noreply, backoff(state)}

      _ ->
        {:noreply, backoff(state)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(reason, state) do
    if crash?(reason) do
      Logger.error(
        "LedStream.Advertiser crashed (#{inspect(reason, limit: 10)}); it is restarted " <>
          "up to 3 times a minute, then stays off until the LED stream subtree restarts"
      )
    end

    if withdraw?(state) do
      task = Task.async(fn -> withdraw(state.mdns) end)
      _ = Task.yield(task, state.withdraw_timeout_ms) || Task.shutdown(task, :brutal_kill)
    end

    :ok
  end

  # -- Checks --

  defp check(state) do
    case Wled.check(state.check_opts) do
      {:ok, _settings} ->
        apply_wanted(%{state | last_down: nil}, true)

      {:down, why} ->
        if why != state.last_down,
          do:
            Logger.log(
              if(why == :unreadable, do: :warning, else: :debug),
              "LedStream.Advertiser: WLED face down (#{why})"
            )

        apply_wanted(%{state | last_down: why}, false)
    end
  end

  defp schedule_recheck(state) do
    ref = make_ref()
    state.send_after.(self(), {:recheck, ref}, state.recheck_ms)
    %{state | recheck: ref}
  end

  defp apply_wanted(%{wanted?: wanted} = state, wanted), do: state
  defp apply_wanted(state, true), do: register(%{state | wanted?: true})
  defp apply_wanted(state, false), do: unregister(state)

  # PubSub's registry raises ArgumentError when it isn't running.
  defp subscribe(state) do
    :ok = Phoenix.PubSub.subscribe(state.pubsub, Store.topic())
    %{state | subscribed?: true}
  rescue
    ArgumentError -> schedule_resubscribe(state)
  end

  defp schedule_resubscribe(%{resubscribe_pending?: true} = state), do: state

  defp schedule_resubscribe(state) do
    state.send_after.(self(), :resubscribe, state.resubscribe_ms)
    %{state | resubscribe_pending?: true}
  end

  # -- mDNS --

  # The table owner is watched from before the add, so one replaced
  # meanwhile isn't mistaken for the one holding the service.
  defp register(%{wanted?: true} = state) do
    state = state |> demonitor_table() |> Map.put(:retry, nil) |> monitor_table()
    mdns = state.mdns
    _ = SafeMdns.call(mdns, & &1.remove_mdns_service(@service_id))

    with {:ok, service} <- build_service(state),
         :ok <- SafeMdns.call(mdns, & &1.add_mdns_service(service)) do
      # Announce so passive peers see it now rather than at their next poll.
      _ = SafeMdns.call(mdns, & &1.announce_all())
      registered(state)
    else
      other -> backoff(demonitor_table(state), other)
    end
  end

  defp register(state), do: state

  defp backoff(state, reason \\ nil) do
    if reason,
      do:
        Logger.log(
          if(state.failures == 0, do: :warning, else: :debug),
          "LedStream _wled._tcp registration failed (#{inspect(reason)}); retrying"
        )

    delay = min(state.max_retry_ms, state.retry_ms * Integer.pow(2, min(state.failures, 16)))
    ref = make_ref()
    state.send_after.(self(), {:retry, ref}, delay)
    %{state | registered?: false, failures: state.failures + 1, retry: ref}
  end

  # The first read finding the face down withdraws too (`wanted?` nil):
  # a predecessor killed before terminate/2 may have left the service.
  defp unregister(state) do
    state = demonitor_table(state)
    if withdraw?(state) or state.wanted? == nil, do: withdraw(state.mdns)
    %{state | wanted?: false, registered?: false, failures: 0, retry: nil}
  end

  # A failed add may still have landed (a call timeout), so a pending
  # retry also warrants the goodbye and remove.
  defp withdraw?(state), do: state.registered? or state.failures > 0

  defp withdraw(mdns) do
    _ = SafeMdns.call(mdns, & &1.goodbye_service(@service_id))
    _ = SafeMdns.call(mdns, & &1.remove_mdns_service(@service_id))
    :ok
  end

  defp build_service(state) do
    {:ok, service(state.config_fun.(), state.port)}
  rescue
    e -> {:error, {:config_unavailable, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:config_unavailable, reason}}
  end

  defp monitor_table(state) do
    case safe_table_pid(state.table_fun) do
      pid when is_pid(pid) -> %{state | table_ref: Process.monitor(pid), table_pid: pid}
      _ -> state
    end
  end

  # Registered only if the owner watched since before the add is still
  # the live one. No table, or one replaced (or gone) since: the service
  # may be lost with the old owner, so register again later.
  defp registered(state) do
    owner = state.table_pid
    now = safe_table_pid(state.table_fun)

    cond do
      state.table_ref == nil or now == nil ->
        backoff(demonitor_table(state), :no_table)

      now != owner or not Process.alive?(owner) ->
        backoff(demonitor_table(state), :table_replaced)

      true ->
        %{state | registered?: true, failures: 0}
    end
  end

  defp demonitor_table(%{table_ref: nil} = state), do: state

  defp demonitor_table(state) do
    Process.demonitor(state.table_ref, [:flush])
    %{state | table_ref: nil, table_pid: nil}
  end

  defp safe_table_pid(fun) do
    fun.()
  rescue
    _ -> nil
  end

  defp crash?(:normal), do: false
  defp crash?(:shutdown), do: false
  defp crash?({:shutdown, _}), do: false
  defp crash?(_reason), do: true
end
