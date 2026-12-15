defmodule UniversalProxy.HaLow.Server do
  @moduledoc """
  The single convergence path for the Wi-Fi HaLow adapter: module load
  and country, netdev discovery, failsafe detection, and the
  `hostapd_s1g` / `wpa_supplicant_s1g` daemon lifecycle.

  ## Convergence

  `converge/1` is driven by init, debounced hotplug uevents, a slow poll,
  daemon `:DOWN`, settings changes (`"halow:settings"`), and retry timers.
  Each pass, unless an external command is in flight:

    1. `Probe.scan/1`. Adapter absent → daemon stopped, nothing else.
    2. Settings (`Settings.get_unredacted/1`). Unreachable → the pass is
       skipped and everything stays as it is until the next one. Mode
       `:off` → daemon stopped.
    3. Module: not loaded → stop the daemon, `modprobe morse country=CC`;
       loaded with another country → stop the daemon, `rmmod` +
       `modprobe`. The module is left loaded when the mode goes `:off` or
       the adapter leaves — it is only ever reloaded for a country change.
       A module whose `country` parameter is unreadable counts as
       matching.
    4. Netdev (`morse_usb` driver): absent → wait (daemon `:stopped`),
       re-checking every `:netdev_retry_ms` up to `:netdev_retries` times,
       then `{:error, :no_netdev}` (cleared by a hotplug event or a settings
       change). A module just (re)loaded with the country that still
       reports another is `{:error, {:module, {:country_mismatch, cc}}}`
       rather than another reload.
    5. Failsafe, once per module load: `dmesg` through the runner,
       `Probe.parse_failsafe/1`. A failsafe chip is still started, with
       `failsafe?: true` in the state.
    6. Regulatory domain (`UniversalProxy.HaLow.Regdom`): before every
       daemon start, and on each poll while the daemon runs, the radio's
       domain is read. One that drifted from the country (a global user
       hint such as VintageNet's `country=00`) stops the daemon and
       reloads the module, once; still wrong after that reload is
       `{:error, {:module, {:regdom_mismatch, cc}}}`. Like every module
       error it is re-checked after `:retry_interval` (the domain is read
       again, without another reload) and cleared by a settings change or
       a replug. An unreadable domain is logged and does not hold the
       daemon. A radio that keeps drifting — more than
       `:regdom_flap_max` reloads within `:regdom_flap_window_ms` — is
       reported as `regdom_flapping?: true`, and from then on reloaded at
       most once per `:regdom_flap_backoff_ms`; the daemon keeps running
       in between.
    7. Network shape (`apply_network/2`) — a no-op until bridging and
       client addressing land; it runs before the daemon starts.
    8. Daemon: the wanted daemon is identified by a fingerprint of
       `{mode, ifname, rendered settings}`; a running daemon with another
       fingerprint is stopped and the new one started under
       `HaLow.DaemonSupervisor`, then monitored.

  `modprobe`/`rmmod`/`dmesg`/`iw` run in a `Task.Supervisor.async_nolink/2`
  task under `HaLow.TaskSupervisor` (inside this subtree, so a job never
  outlives the server that started it), one at a time, so a slow module load never blocks `get_state/1`.
  Every job carries the generation it was started in; a settings change
  bumps the generation, and a result from an older generation is dropped
  (only a successful module load still resets the failsafe check,
  because the module did get loaded). Hotplug events do not: the jobs
  themselves cause them (`modprobe`/`rmmod` add and remove the netdev),
  so an event only clears the netdev wait and triggers a pass once the
  job is done. A netdev that changed under the pass re-checks the
  regulatory domain. A pass always follows a job.

  ## Daemon crashes

  Daemons are `restart: :temporary`; this server restarts them. A daemon
  that dies while the adapter and netdev are still there counts as a
  failure: restart after `backoff_base_ms * 2^(n-1)` (capped at
  `:backoff_max_ms`) via a tokenised timer. A run shorter than
  `:fast_failure_ms` is a fast failure; `:max_fast_failures` in a row is
  `{:error, :crashloop}` — no more retries until the settings change or
  the adapter is replugged. A daemon that dies because the adapter left
  is not a failure.

  `last_log` in the state is the last lines a daemon printed before it
  last exited (lines are kept live but published only at exit, so log
  output never drives broadcasts).

  The rendered config holds the passphrase, so it only exists while its
  daemon does: it is deleted whenever the daemon stops or exits (every
  start renders it again), and stale ones are deleted at start.

  ## State broadcast

  `{:halow_state, payload}` on `"halow:state"`, only when the payload
  changes. The payload never contains a passphrase.

  ## Test seams (`start_link/1` options)

    * `:settings` — the `Settings` server; `:pubsub`.
    * `:probe` (module, default `Probe`) and `:probe_opts` (`sys_root:`).
    * `:runner` — the `Runner` for `modprobe`/`rmmod`/`dmesg`/`iw`;
      `:kmod_opts` extra `Kmod` options; `:dmesg` the binary;
      `:regdom_opts` extra `Regdom` options.
    * `:daemon_fun` — `(mode, config, opts -> {:ok, child_spec} |
      {:error, term})`; default renders via `Hostapd`/`Supplicant`.
      `:daemon_opts` are passed through (`:run_dir`, `:bin_dirs`, ...).
    * `:daemon_supervisor`, `:task_supervisor`.
    * `:now_fun` — monotonic milliseconds.
    * `:poll_interval`, `:fallback_poll_interval`, `:debounce_ms`,
      `:netdev_retries`, `:netdev_retry_ms`, `:retry_interval`,
      `:backoff_base_ms`, `:backoff_max_ms`, `:fast_failure_ms`,
      `:max_fast_failures`, `:log_lines`, `:regdom_flap_max`,
      `:regdom_flap_window_ms`, `:regdom_flap_backoff_ms`.
    * `:subscribe_uevents?` — `false` skips the uevent subscription.
    * `:start_timer` — `false` disables the initial pass and the poll;
      tests drive passes with `check_now/1`.
  """

  use GenServer

  require Logger

  alias UniversalProxy.HaLow.{
    Channels,
    Daemon,
    Hostapd,
    Kmod,
    Probe,
    Regdom,
    Runner,
    Settings,
    Supplicant
  }

  @topic "halow:state"
  @pubsub UniversalProxy.PubSub

  @poll_interval 30_000
  @fallback_poll_interval 5_000
  @debounce_ms 1_000
  @netdev_retries 30
  @netdev_retry_ms 1_000
  @retry_interval 30_000
  @backoff_base_ms 1_000
  @backoff_max_ms 30_000
  @fast_failure_ms 30_000
  @max_fast_failures 5
  @log_lines 20
  @regdom_flap_max 3
  @regdom_flap_window_ms 600_000
  @regdom_flap_backoff_ms 300_000

  @type daemon :: :stopped | :starting | :running | {:error, term()}

  @type payload :: %{
          supported?: boolean(),
          present?: boolean(),
          slot_sub: String.t() | nil,
          ifname: String.t() | nil,
          mac: String.t() | nil,
          module: :unloaded | {:loaded, String.t() | nil},
          failsafe?: boolean(),
          mode: Settings.mode(),
          daemon: daemon(),
          regdom_flapping?: boolean(),
          network: :none,
          ap: map() | nil,
          client: map() | nil,
          last_log: [String.t()]
        }

  @derive {Inspect, except: [:fp_key]}
  defstruct settings: Settings,
            pubsub: @pubsub,
            probe: Probe,
            probe_opts: [],
            runner: nil,
            kmod_opts: [],
            dmesg: "dmesg",
            regdom_opts: [],
            daemon_fun: nil,
            daemon_opts: [],
            daemon_supervisor: UniversalProxy.HaLow.DaemonSupervisor,
            task_supervisor: UniversalProxy.HaLow.TaskSupervisor,
            now_fun: nil,
            poll_interval: @poll_interval,
            fallback_poll_interval: @fallback_poll_interval,
            debounce_ms: @debounce_ms,
            netdev_retries: @netdev_retries,
            netdev_retry_ms: @netdev_retry_ms,
            retry_interval: @retry_interval,
            backoff_base_ms: @backoff_base_ms,
            backoff_max_ms: @backoff_max_ms,
            fast_failure_ms: @fast_failure_ms,
            max_fast_failures: @max_fast_failures,
            log_lines: @log_lines,
            supported?: true,
            subscribe_uevents?: true,
            auto?: true,
            # Per-process key for daemon fingerprints, so the fingerprint
            # (which covers the passphrase) can't be brute-forced from a
            # state dump.
            fp_key: nil,
            gen: 0,
            job: nil,
            hotplug_pending: false,
            # `removed?`: the adapter's USB node was reported gone since this
            # scan; a fresh scan never carries it.
            scan: %{adapter: nil, netdev: nil, module_loaded?: false, country: nil},
            view: nil,
            module_error: nil,
            retry_timer: nil,
            # Successful module (re)loads since the country last read right:
            # a mismatch after one is an error, not another reload.
            module_loads: 0,
            netdev_timer: nil,
            netdev_attempts: 0,
            netdev_error?: false,
            failsafe_checked?: false,
            failsafe?: false,
            regdom_ok?: false,
            # Drift reloads: since the domain last read right (`reloads`),
            # flapping limits, monotonic times of recent ones and the last.
            flap: %{
              reloads: 0,
              max: @regdom_flap_max,
              window_ms: @regdom_flap_window_ms,
              backoff_ms: @regdom_flap_backoff_ms,
              drifts: [],
              reload_at: nil,
              flapping?: false
            },
            network: :none,
            daemon: :stopped,
            daemon_pid: nil,
            daemon_ref: nil,
            daemon_fp: nil,
            daemon_started_at: nil,
            # Whether the daemon supervisor still needs a sweep for
            # children this server lost track of (once after start, and
            # after a start_child that failed oddly).
            sweep?: true,
            backoff_timer: nil,
            fast_failures: 0,
            crashloop?: false,
            log_token: nil,
            log_tail: [],
            last_log: []

  # -- Client API --

  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "The current state payload (see the moduledoc)."
  @spec get_state(GenServer.server()) :: payload()
  def get_state(server \\ __MODULE__), do: GenServer.call(server, :get_state)

  @doc "Run a convergence pass now. Tests use this instead of timers."
  @spec check_now(GenServer.server()) :: :ok
  def check_now(server \\ __MODULE__), do: GenServer.call(server, :check_now)

  @doc "The PubSub topic the payload is broadcast on."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "The payload for a subsystem that is not running."
  @spec default_payload(boolean()) :: payload()
  def default_payload(supported?) do
    %{
      supported?: supported?,
      present?: false,
      slot_sub: nil,
      ifname: nil,
      mac: nil,
      module: :unloaded,
      failsafe?: false,
      mode: :off,
      daemon: :stopped,
      regdom_flapping?: false,
      network: :none,
      ap: nil,
      client: nil,
      last_log: []
    }
  end

  # -- Server callbacks --

  @impl true
  def init(opts) do
    state = %__MODULE__{
      settings: Keyword.get(opts, :settings, Settings),
      pubsub: Keyword.get(opts, :pubsub, @pubsub),
      probe: Keyword.get(opts, :probe, Probe),
      probe_opts: Keyword.get(opts, :probe_opts, []),
      runner: Keyword.get(opts, :runner),
      kmod_opts: Keyword.get(opts, :kmod_opts, []),
      dmesg: Keyword.get(opts, :dmesg, "dmesg"),
      regdom_opts: Keyword.get(opts, :regdom_opts, []),
      daemon_fun: Keyword.get(opts, :daemon_fun, &__MODULE__.default_daemon/3),
      daemon_opts: Keyword.get(opts, :daemon_opts, []),
      daemon_supervisor:
        Keyword.get(opts, :daemon_supervisor, UniversalProxy.HaLow.DaemonSupervisor),
      task_supervisor: Keyword.get(opts, :task_supervisor, UniversalProxy.HaLow.TaskSupervisor),
      now_fun: Keyword.get(opts, :now_fun, fn -> System.monotonic_time(:millisecond) end),
      poll_interval: Keyword.get(opts, :poll_interval, @poll_interval),
      fallback_poll_interval: Keyword.get(opts, :fallback_poll_interval, @fallback_poll_interval),
      debounce_ms: Keyword.get(opts, :debounce_ms, @debounce_ms),
      netdev_retries: Keyword.get(opts, :netdev_retries, @netdev_retries),
      netdev_retry_ms: Keyword.get(opts, :netdev_retry_ms, @netdev_retry_ms),
      retry_interval: Keyword.get(opts, :retry_interval, @retry_interval),
      backoff_base_ms: Keyword.get(opts, :backoff_base_ms, @backoff_base_ms),
      backoff_max_ms: Keyword.get(opts, :backoff_max_ms, @backoff_max_ms),
      fast_failure_ms: Keyword.get(opts, :fast_failure_ms, @fast_failure_ms),
      max_fast_failures: Keyword.get(opts, :max_fast_failures, @max_fast_failures),
      log_lines: Keyword.get(opts, :log_lines, @log_lines),
      flap: %{
        reloads: 0,
        max: Keyword.get(opts, :regdom_flap_max, @regdom_flap_max),
        window_ms: Keyword.get(opts, :regdom_flap_window_ms, @regdom_flap_window_ms),
        backoff_ms: Keyword.get(opts, :regdom_flap_backoff_ms, @regdom_flap_backoff_ms),
        drifts: [],
        reload_at: nil,
        flapping?: false
      },
      supported?: Keyword.get(opts, :supported?, true),
      subscribe_uevents?: Keyword.get(opts, :subscribe_uevents?, true),
      auto?: Keyword.get(opts, :start_timer, true),
      fp_key: :crypto.strong_rand_bytes(32)
    }

    subscribe_settings(state)
    remove_configs(state)

    if state.auto? do
      interval =
        if state.subscribe_uevents? and subscribe_uevents(),
          do: state.poll_interval,
          else: state.fallback_poll_interval

      if is_integer(interval) and interval > 0,
        do: :timer.send_interval(interval, self(), :poll)

      {:ok, state, {:continue, :converge}}
    else
      {:ok, state}
    end
  end

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, fn
      %__MODULE__{} = state -> %{state | fp_key: :redacted}
      other -> other
    end)
  end

  @impl true
  def handle_continue(:converge, state), do: {:noreply, converge(state)}

  @impl true
  def handle_call(:get_state, _from, state), do: {:reply, payload(state), state}
  def handle_call(:check_now, _from, state), do: {:reply, :ok, converge(state)}

  @impl true
  def handle_info({:halow_settings_changed, _redacted}, state) do
    next =
      state
      |> bump()
      |> cancel_backoff()
      |> Map.merge(%{crashloop?: false, fast_failures: 0, module_loads: 0})
      |> then(&%{&1 | flap: %{&1.flap | reloads: 0}})

    {:noreply, converge(next, payload(state))}
  end

  # Kernel uevent (NervesUEvent's PropertyTable, keyed by the sysfs devpath).
  # Anything under a USB root hub (`.../usb1/1-1/1-1.3/...`) or a `net`
  # device can change the adapter or its netdev; everything else is ignored.
  # The adapter's own USB node going away is remembered, so an unplug and
  # replug into the same port inside the debounce still counts as a replug
  # (a netdev removal, which module loads cause, does not).
  def handle_info(%PropertyTable.Event{property: path, value: value}, state)
      when is_list(path) do
    cond do
      not Enum.any?(path, &hotplug_segment?/1) ->
        {:noreply, state}

      value == nil and List.last(path) == state.scan.adapter ->
        {:noreply, schedule_hotplug(%{state | scan: Map.put(state.scan, :removed?, true)})}

      true ->
        {:noreply, schedule_hotplug(state)}
    end
  end

  # No generation bump: an in-flight job's result stays valid (the job
  # itself is the likely source of the event), and the pass runs after it.
  def handle_info(:check_hotplug, state) do
    next = %{state | hotplug_pending: false, netdev_error?: false, netdev_attempts: 0}
    {:noreply, converge(next, payload(state))}
  end

  # A poll also re-verifies the regulatory domain under a running daemon.
  def handle_info(:poll, state) do
    state = if state.daemon_pid, do: %{state | regdom_ok?: false}, else: state
    {:noreply, converge(state)}
  end

  def handle_info({:netdev_retry, token}, %{netdev_timer: {_t, token}} = state) do
    attempts = state.netdev_attempts + 1

    next = %{
      state
      | netdev_timer: nil,
        netdev_attempts: attempts,
        netdev_error?: attempts >= state.netdev_retries
    }

    {:noreply, converge(next, payload(state))}
  end

  def handle_info({:module_retry, token}, %{retry_timer: {_t, token}} = state) do
    {:noreply, converge(%{state | retry_timer: nil, module_error: nil}, payload(state))}
  end

  def handle_info({:daemon_retry, token}, %{backoff_timer: {_t, token}} = state) do
    {:noreply, converge(%{state | backoff_timer: nil}, payload(state))}
  end

  def handle_info({:halow_daemon_log, token, line}, %{log_token: token} = state) do
    {:noreply, %{state | log_tail: Enum.take([line | state.log_tail], state.log_lines)}}
  end

  def handle_info({ref, result}, %{job: %{ref: ref}} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_job(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{job: %{ref: ref}} = state) do
    {:noreply, finish_job(state, {job_tag(state.job.kind), {:error, {:crashed, reason}}})}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, %{daemon_ref: ref} = state) do
    Logger.warning("HaLow: daemon #{inspect(pid)} exited: #{inspect(reason)}")
    {:noreply, daemon_down(state, reason)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # -- Convergence --

  # `before` is the payload to compare against for the broadcast: the
  # handler's state on entry, so a transition the handler made itself
  # (an error it recorded) is published even when the pass changes nothing.
  defp converge(state, before \\ nil) do
    before = before || payload(state)
    state = if state.job, do: state, else: do_converge(state)
    maybe_broadcast(state, before)
    state
  end

  defp do_converge(state) do
    state = absorb_scan(state, scan(state))

    case fetch_settings(state) do
      {:ok, settings} ->
        state = %{state | view: view(settings)}

        cond do
          state.scan.adapter == nil -> idle(state)
          settings.mode == :off -> idle(state)
          true -> converge_module(state, settings)
        end

      :error ->
        state
    end
  end

  # A new or different adapter is a replug: it wipes the crash history,
  # sticky errors and the per-attempt reload guards, the same as a
  # settings change.
  defp absorb_scan(state, scan) do
    state =
      if scan.adapter != nil and
           (scan.adapter != state.scan.adapter or Map.get(state.scan, :removed?, false)) do
        state
        |> cancel_backoff()
        |> cancel_retry()
        |> Map.merge(%{
          crashloop?: false,
          fast_failures: 0,
          netdev_error?: false,
          netdev_attempts: 0,
          module_error: nil,
          module_loads: 0
        })
        |> then(&%{&1 | flap: %{&1.flap | reloads: 0}})
      else
        state
      end

    state =
      if scan.module_loaded?,
        do: state,
        else: %{state | failsafe_checked?: false, failsafe?: false, regdom_ok?: false}

    state = if scan.netdev != state.scan.netdev, do: %{state | regdom_ok?: false}, else: state

    %{state | scan: scan}
  end

  defp idle(state) do
    state
    |> stop_daemon()
    |> cancel_backoff()
    |> cancel_netdev()
    |> Map.merge(%{daemon: :stopped, fast_failures: 0, network: :none, regdom_ok?: false})
  end

  defp converge_module(%{scan: scan} = state, settings) do
    cond do
      state.module_error != nil ->
        state |> stop_daemon() |> Map.put(:daemon, {:error, {:module, state.module_error}})

      not scan.module_loaded? ->
        state |> stop_daemon() |> start_job({:load, settings.country})

      country_mismatch?(scan.country, settings.country) and state.module_loads > 0 ->
        # Loaded with this country since it last read right, and it still
        # reads differently: reloading again would loop.
        Logger.error(
          "HaLow: morse loaded with country=#{settings.country} reports #{scan.country}"
        )

        state
        |> stop_daemon()
        |> set_module_error({:country_mismatch, scan.country})

      country_mismatch?(scan.country, settings.country) ->
        Logger.info("HaLow: morse country #{scan.country} -> #{settings.country}; reloading")
        state |> stop_daemon() |> start_job({:reload, settings.country})

      true ->
        converge_netdev(%{state | module_loads: 0}, settings)
    end
  end

  defp country_mismatch?(nil, _wanted), do: false
  defp country_mismatch?(loaded, wanted), do: String.upcase(loaded) != wanted

  defp converge_netdev(%{scan: %{netdev: nil}} = state, _settings) do
    state = stop_daemon(state)

    cond do
      state.netdev_error? ->
        %{state | daemon: {:error, :no_netdev}}

      state.netdev_timer == nil ->
        token = make_ref()
        timer = Process.send_after(self(), {:netdev_retry, token}, state.netdev_retry_ms)
        %{state | netdev_timer: {timer, token}, daemon: :stopped}

      true ->
        %{state | daemon: :stopped}
    end
  end

  defp converge_netdev(%{scan: %{netdev: %{ifname: ifname} = netdev}} = state, settings) do
    state = %{cancel_netdev(state) | netdev_attempts: 0, netdev_error?: false}

    cond do
      not state.failsafe_checked? ->
        start_job(state, :dmesg)

      not state.regdom_ok? and daemon_startable?(state) ->
        start_job(state, {:regdom, Map.get(netdev, :phy), settings.country})

      true ->
        converge_daemon(state, settings, ifname)
    end
  end

  # Backoff and crashloop hold the daemon; the domain is checked when the
  # daemon may start again.
  defp daemon_startable?(state), do: not state.crashloop? and state.backoff_timer == nil

  defp converge_daemon(state, settings, ifname) do
    config = daemon_config(settings, ifname)
    fp = fingerprint(state, settings.mode, ifname, config)

    cond do
      state.daemon_pid != nil and state.daemon_fp == fp ->
        state

      state.crashloop? ->
        %{stop_daemon(state) | daemon: {:error, :crashloop}}

      state.backoff_timer != nil ->
        stop_daemon(state)

      true ->
        state
        |> stop_daemon()
        |> apply_network(settings)
        |> start_daemon(settings.mode, config, ifname, fp)
    end
  end

  # Where the desired network shape (bridge membership for an AP, client
  # addressing) will be applied, before the daemon that needs it starts.
  # Nothing yet: the AP runs unbridged and the client gets no address.
  defp apply_network(state, _settings), do: %{state | network: :none}

  defp daemon_config(%{mode: :ap} = settings, ifname) do
    settings.ap
    |> Map.delete(:topology)
    |> Map.merge(%{country: settings.country, interface: ifname})
  end

  defp daemon_config(%{mode: :client} = settings, _ifname) do
    Map.put(settings.client, :country, settings.country)
  end

  defp fingerprint(state, mode, ifname, config) do
    :crypto.mac(:hmac, :sha256, state.fp_key, :erlang.term_to_binary({mode, ifname, config}))
  end

  # -- Daemon --

  defp start_daemon(state, mode, config, ifname, fp) do
    server = self()
    token = make_ref()

    opts =
      state.daemon_opts ++
        [
          ifname: ifname,
          redact: [Map.get(config, :passphrase)],
          log_fun: fn line -> send(server, {:halow_daemon_log, token, line}) end
        ]

    result =
      with {:ok, spec} <- safe(fn -> state.daemon_fun.(mode, config, opts) end, :daemon_fun) do
        start_child(state, spec)
      end

    case result do
      {:ok, pid} ->
        Logger.info("HaLow: #{daemon_name(mode)} started on #{ifname}")

        %{
          state
          | daemon_pid: pid,
            daemon_ref: Process.monitor(pid),
            daemon_fp: fp,
            daemon_started_at: state.now_fun.(),
            log_token: token,
            log_tail: [],
            daemon: :running
        }

      {:error, reason} ->
        Logger.error("HaLow: #{daemon_name(mode)} failed to start: #{inspect(reason)}")
        # A start that failed half-way may have left a child behind.
        record_failure(%{state | daemon_started_at: nil, sweep?: true}, reason)
    end
  end

  defp start_child(state, spec) do
    case safe(fn -> DynamicSupervisor.start_child(state.daemon_supervisor, spec) end, :start) do
      {:ok, pid} -> {:ok, pid}
      {:ok, pid, _info} -> {:ok, pid}
      {:error, reason} -> {:error, {:start_child, reason}}
      :ignore -> {:error, {:start_child, :ignore}}
    end
  end

  defp daemon_down(state, reason) do
    before = payload(state)

    next = %{
      state
      | daemon_pid: nil,
        daemon_ref: nil,
        daemon_fp: nil,
        regdom_ok?: false,
        log_token: nil,
        last_log: Enum.reverse(state.log_tail)
    }

    remove_configs(next)

    scan = scan(next)

    # Gone with the adapter (or its netdev): not the daemon's fault, and
    # the pass that follows lands on stopped/waiting.
    next =
      if scan.adapter == nil or scan.netdev == nil,
        do: %{next | daemon: :stopped},
        else: record_failure(next, {:exited, reason})

    converge(next, before)
  end

  defp record_failure(state, reason) do
    ran =
      case state.daemon_started_at do
        nil -> 0
        started -> state.now_fun.() - started
      end

    fast = if ran < state.fast_failure_ms, do: state.fast_failures + 1, else: 1
    state = %{cancel_backoff(state) | fast_failures: fast, daemon_started_at: nil}

    if fast >= state.max_fast_failures do
      Logger.error("HaLow: daemon failed #{fast} times in a row; giving up until replug/settings")
      %{state | crashloop?: true, daemon: {:error, :crashloop}}
    else
      delay = min(state.backoff_base_ms * Integer.pow(2, fast - 1), state.backoff_max_ms)
      token = make_ref()
      timer = Process.send_after(self(), {:daemon_retry, token}, delay)
      %{state | backoff_timer: {timer, token}, daemon: {:error, reason}}
    end
  end

  # The monitored child first, then anything else left under the daemon
  # supervisor: nothing else runs there, so a survivor is a daemon this
  # server lost track of.
  # Supervisor calls only when there is something to stop.
  defp stop_daemon(%{daemon_pid: nil, sweep?: false} = state), do: state

  defp stop_daemon(state) do
    if state.daemon_ref, do: Process.demonitor(state.daemon_ref, [:flush])

    if state.daemon_pid do
      safe(
        fn -> DynamicSupervisor.terminate_child(state.daemon_supervisor, state.daemon_pid) end,
        :terminate
      )

      Logger.info("HaLow: daemon stopped")
    end

    sweep_daemons(state)
    remove_configs(state)

    %{
      state
      | daemon_pid: nil,
        daemon_ref: nil,
        daemon_fp: nil,
        daemon_started_at: nil,
        log_token: nil,
        sweep?: false
    }
  end

  # The rendered configs hold the passphrase; every start renders its own.
  defp remove_configs(state) do
    for path <- [Hostapd.conf_path(state.daemon_opts), Supplicant.conf_path(state.daemon_opts)],
        do: File.rm(path)

    :ok
  end

  defp sweep_daemons(state) do
    children =
      case safe(fn -> DynamicSupervisor.which_children(state.daemon_supervisor) end, :which) do
        list when is_list(list) -> list
        _ -> []
      end

    for {_, pid, _, _} <- children, is_pid(pid) do
      safe(fn -> DynamicSupervisor.terminate_child(state.daemon_supervisor, pid) end, :sweep)
    end

    :ok
  end

  @doc false
  # The production `:daemon_fun`: render the config and build the spec.
  @spec default_daemon(:ap | :client, map(), keyword()) ::
          {:ok, Supervisor.child_spec()} | {:error, term()}
  def default_daemon(:ap, config, opts) do
    cond do
      not Hostapd.available?(opts) ->
        {:error, {:missing_binary, "hostapd_s1g"}}

      Daemon.find("morse_cli", opts) == nil ->
        {:error, {:missing_binary, "morse_cli"}}

      true ->
        with {:ok, _conf} <- Hostapd.prepare_runtime(config, opts),
             do: {:ok, Hostapd.child_spec(opts)}
    end
  end

  def default_daemon(:client, config, opts) do
    if Supplicant.available?(opts) do
      with {:ok, _conf} <- Supplicant.prepare_runtime(config, opts),
           do: {:ok, Supplicant.child_spec(opts)}
    else
      {:error, {:missing_binary, "wpa_supplicant_s1g"}}
    end
  end

  defp daemon_name(:ap), do: "hostapd_s1g"
  defp daemon_name(:client), do: "wpa_supplicant_s1g"

  # -- Jobs --

  defp start_job(state, kind) do
    kmod_opts = kmod_opts(state)
    runner = Runner.resolve(kmod_opts)
    dmesg = state.dmesg
    regdom_opts = Keyword.merge([runner: runner], state.regdom_opts)

    fun =
      case kind do
        {:load, country} -> fn -> {:module, Kmod.load(country, kmod_opts)} end
        {:reload, country} -> fn -> {:module, Kmod.reload(country, kmod_opts)} end
        :dmesg -> fn -> {:dmesg, run_dmesg(runner, dmesg)} end
        {:regdom, phy, country} -> fn -> {:regdom, Regdom.check(phy, country, regdom_opts)} end
      end

    # A re-check under a running daemon leaves it reported as running.
    daemon = if state.daemon_pid, do: state.daemon, else: :starting

    case safe(fn -> Task.Supervisor.async_nolink(state.task_supervisor, fun) end, :task) do
      %Task{ref: ref} ->
        %{state | job: %{ref: ref, kind: kind, gen: state.gen}, daemon: daemon}

      _ ->
        set_module_error(state, :task_supervisor_unavailable)
    end
  end

  defp kmod_opts(state) do
    base = [sys_root: Keyword.get(state.probe_opts, :sys_root, "/sys")]
    base = if state.runner, do: [{:runner, state.runner} | base], else: base
    Keyword.merge(base, state.kmod_opts)
  end

  defp run_dmesg(runner, dmesg) do
    case runner.cmd(dmesg, [], timeout: 10_000) do
      {out, 0} -> {:ok, out}
      {out, status} -> {:error, {status, String.slice(out, 0, 200)}}
    end
  end

  defp job_tag({:load, _}), do: :module
  defp job_tag({:reload, _}), do: :module
  defp job_tag(:dmesg), do: :dmesg
  defp job_tag({:regdom, _, _}), do: :regdom

  defp finish_job(%{job: job} = state, result) do
    before = payload(state)
    next = %{state | job: nil}

    next =
      if job.gen == next.gen,
        do: apply_result(next, job.kind, result),
        else: apply_stale(next, result)

    converge(next, before)
  end

  defp apply_result(state, kind, {:module, :ok}) do
    Logger.info("HaLow: morse module loaded (#{inspect(kind)})")
    module_loaded(state, kind)
  end

  # A reload that failed did not reset the domain, so it does not use up
  # the one corrective reload a drift gets.
  defp apply_result(state, kind, {:module, {:error, reason}}) do
    Logger.error("HaLow: #{inspect(kind)} failed: #{inspect(reason)}")

    state =
      if match?({:reload, _}, kind), do: %{state | flap: %{state.flap | reloads: 0}}, else: state

    set_module_error(state, reason)
  end

  defp apply_result(state, :dmesg, {:dmesg, {:ok, log}}) do
    case Probe.parse_failsafe(log) do
      :ok ->
        %{state | failsafe_checked?: true, failsafe?: false}

      {:failsafe, reason} ->
        Logger.warning("HaLow: chip is in failsafe mode (#{inspect(reason)})")
        %{state | failsafe_checked?: true, failsafe?: true}
    end
  end

  defp apply_result(state, :dmesg, {:dmesg, {:error, reason}}) do
    Logger.warning("HaLow: dmesg failed (#{inspect(reason)}); failsafe state unknown")
    %{state | failsafe_checked?: true, failsafe?: false}
  end

  defp apply_result(state, {:regdom, _phy, _country}, {:regdom, :ok}),
    do: prune_drifts(%{state | regdom_ok?: true, flap: %{state.flap | reloads: 0}})

  defp apply_result(state, {:regdom, phy, country}, {:regdom, {:mismatch, current}}) do
    state = prune_drifts(state)

    cond do
      state.flap.reloads >= 1 ->
        Logger.error("HaLow: #{phy} regulatory domain is #{inspect(current)} after a reload")
        state |> stop_daemon() |> set_module_error({:regdom_mismatch, current})

      state.flap.flapping? and state.daemon_pid != nil and drift_backoff?(state.flap, state) ->
        # Keeps drifting: serve on until the backed-off reload is due.
        Logger.warning(
          "HaLow: #{phy} regulatory domain keeps drifting (#{inspect(current)}); " <>
            "next reload in at most #{div(state.flap.backoff_ms, 1000)} s"
        )

        %{state | regdom_ok?: true}

      true ->
        Logger.warning(
          "HaLow: #{phy} regulatory domain is #{inspect(current)}, not #{country}; reloading morse"
        )

        now = state.now_fun.()
        drifts = [now | state.flap.drifts]
        flapping? = length(drifts) > state.flap.max

        if flapping? and not state.flap.flapping?,
          do: Logger.error("HaLow: #{phy} regulatory domain is flapping; backing off reloads")

        flap = %{
          state.flap
          | reloads: state.flap.reloads + 1,
            drifts: drifts,
            reload_at: now,
            flapping?: flapping?
        }

        %{state | flap: flap}
        |> stop_daemon()
        |> start_job({:reload, country})
    end
  end

  defp apply_result(state, {:regdom, phy, _country}, {:regdom, {:error, reason}}) do
    Logger.warning("HaLow: cannot read #{inspect(phy)} regulatory domain: #{inspect(reason)}")
    %{state | regdom_ok?: true}
  end

  # Superseded by a settings change; what the module did still happened.
  defp apply_stale(state, {:module, :ok}) do
    Logger.info("HaLow: morse module loaded (superseded)")
    %{state | failsafe_checked?: false, failsafe?: false, regdom_ok?: false}
  end

  defp apply_stale(state, {:module, {:error, reason}}) do
    Logger.warning("HaLow: superseded module change failed: #{inspect(reason)}")
    state
  end

  defp apply_stale(state, _result), do: state

  defp module_loaded(state, _kind) do
    %{
      state
      | failsafe_checked?: false,
        failsafe?: false,
        regdom_ok?: false,
        module_loads: state.module_loads + 1,
        netdev_attempts: 0,
        netdev_error?: false
    }
  end

  # Drift reloads older than the window no longer count.
  defp prune_drifts(%{flap: flap} = state) do
    now = state.now_fun.()
    drifts = Enum.filter(flap.drifts, &(now - &1 < flap.window_ms))
    %{state | flap: %{flap | drifts: drifts, flapping?: length(drifts) > flap.max}}
  end

  defp drift_backoff?(%{reload_at: nil}, _state), do: false
  defp drift_backoff?(flap, state), do: state.now_fun.() - flap.reload_at < flap.backoff_ms

  defp set_module_error(state, reason) do
    state = cancel_retry(state)
    token = make_ref()

    timer =
      if is_integer(state.retry_interval) and state.retry_interval > 0,
        do: Process.send_after(self(), {:module_retry, token}, state.retry_interval)

    %{
      state
      | module_error: reason,
        retry_timer: timer && {timer, token},
        daemon: {:error, {:module, reason}}
    }
  end

  # -- Timers and events --

  defp bump(state) do
    %{
      cancel_retry(state)
      | gen: state.gen + 1,
        regdom_ok?: false,
        module_error: nil,
        netdev_error?: false,
        netdev_attempts: 0
    }
  end

  defp hotplug_segment?("net"), do: true
  defp hotplug_segment?("usb" <> _), do: true
  defp hotplug_segment?(_), do: false

  defp schedule_hotplug(%{hotplug_pending: true} = state), do: state

  defp schedule_hotplug(state) do
    Process.send_after(self(), :check_hotplug, state.debounce_ms)
    %{state | hotplug_pending: true}
  end

  defp cancel_backoff(%{backoff_timer: nil} = state), do: state

  defp cancel_backoff(%{backoff_timer: {timer, _}} = state) do
    Process.cancel_timer(timer)
    %{state | backoff_timer: nil}
  end

  defp cancel_netdev(%{netdev_timer: nil} = state), do: state

  defp cancel_netdev(%{netdev_timer: {timer, _}} = state) do
    Process.cancel_timer(timer)
    %{state | netdev_timer: nil}
  end

  defp cancel_retry(%{retry_timer: nil} = state), do: state

  defp cancel_retry(%{retry_timer: {timer, _}} = state) do
    Process.cancel_timer(timer)
    %{state | retry_timer: nil}
  end

  # The subscribe call is the readiness check: an unstarted PropertyTable
  # raises `ArgumentError`, a process dying mid-call exits.
  defp subscribe_uevents do
    NervesUEvent.subscribe(["devices"])
    true
  rescue
    ArgumentError -> false
  catch
    :exit, _ -> false
  end

  defp subscribe_settings(state) do
    Phoenix.PubSub.subscribe(state.pubsub, Settings.topic())
  rescue
    ArgumentError -> :ok
  end

  # -- Probing and settings --

  defp scan(state) do
    default = %{adapter: nil, netdev: nil, module_loaded?: false, country: nil}

    case safe(fn -> state.probe.scan(state.probe_opts) end, :probe) do
      %{} = scan -> Map.merge(default, scan)
      _ -> default
    end
  end

  defp fetch_settings(state) do
    {:ok, Settings.get_unredacted(state.settings)}
  catch
    :exit, _ -> :error
  end

  # The non-secret slice of the settings the payload reports.
  defp view(settings) do
    %{
      mode: settings.mode,
      country: settings.country,
      ap: Map.take(settings.ap, [:ssid, :channel, :width_mhz]),
      client: Map.take(settings.client, [:ssid])
    }
  end

  # -- Payload --

  defp payload(state) do
    view = state.view || %{mode: :off, country: nil, ap: %{}, client: %{}}
    netdev = state.scan.netdev

    %{
      supported?: state.supported?,
      present?: state.scan.adapter != nil,
      slot_sub: state.scan.adapter,
      ifname: netdev && netdev.ifname,
      mac: netdev && netdev.mac,
      module: if(state.scan.module_loaded?, do: {:loaded, state.scan.country}, else: :unloaded),
      failsafe?: state.failsafe?,
      mode: view.mode,
      daemon: state.daemon,
      regdom_flapping?: state.flap.flapping?,
      network: state.network,
      ap: ap_payload(view),
      client: client_payload(view),
      last_log: state.last_log
    }
  end

  defp ap_payload(%{mode: :ap, country: country, ap: ap}) do
    %{
      ssid: ap.ssid,
      channel: ap.channel,
      op_class: Channels.op_class(country, ap.width_mhz),
      width_mhz: ap.width_mhz,
      freq_mhz: Channels.center_freq_mhz(country, ap.channel),
      # Not reported yet (nil, unlike [] for "none connected").
      stations: nil
    }
  end

  defp ap_payload(_view), do: nil

  defp client_payload(%{mode: :client, client: client}) do
    %{ssid: client.ssid, state: nil, bssid: nil, rssi: nil, ip: nil}
  end

  defp client_payload(_view), do: nil

  defp maybe_broadcast(state, before) do
    after_payload = payload(state)

    if after_payload != before do
      safe(
        fn ->
          Phoenix.PubSub.broadcast(state.pubsub, @topic, {:halow_state, after_payload})
        end,
        :broadcast
      )
    end

    :ok
  end

  # Side-effect seams must not crash the convergence loop.
  defp safe(fun, what) do
    fun.()
  rescue
    e ->
      Logger.error("HaLow: #{what} raised: #{Exception.message(e)}")
      {:error, {what, :raised}}
  catch
    :exit, reason ->
      Logger.error("HaLow: #{what} exited: #{inspect(reason)}")
      {:error, {what, :exited}}
  end
end
