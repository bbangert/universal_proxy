defmodule UniversalProxy.HaLow.Server do
  @moduledoc """
  The single convergence path for the Wi-Fi HaLow adapter: module load
  and country, netdev discovery, failsafe detection, and the
  `hostapd_s1g` / `wpa_supplicant_s1g` daemon lifecycle.

  ## Convergence

  `converge/1` is driven by init, debounced hotplug uevents, a slow poll,
  daemon `:DOWN`, settings changes (`"halow:settings"`), and retry timers.
  Each pass, unless an external command is in flight:

    1. `Probe.scan/1`.
    2. Settings: cached from `Settings.get_unredacted/2` (short timeout)
       at the first pass and on every `"halow:settings"` broadcast. Never
       fetched yet and unreachable → the pass is skipped and everything
       stays as it is until the next one.
    3. Network shape (see below) — applied whether or not the adapter is
       plugged in, so plugging and unplugging it never moves the device's
       IP. A change runs as a job (the daemon is stopped first); the pass
       continues once it is in place.
    4. Adapter absent or mode `:off` → daemon stopped, nothing else.
    5. Module: not loaded → stop the daemon, `modprobe morse country=CC`;
       loaded with another country → stop the daemon, `rmmod` +
       `modprobe`. The module is left loaded when the mode goes `:off` or
       the adapter leaves — it is only ever reloaded for a country change.
       A module whose `country` parameter is unreadable counts as
       matching.
    6. Netdev (`morse_usb` driver): absent → wait (daemon `:stopped`),
       re-checking every `:netdev_retry_ms` up to `:netdev_retries` times,
       then the kernel log is read once: a probe the chip did not answer
       (see "Stalls") is reset like a stall; otherwise
       `{:error, :no_netdev}` (cleared by a hotplug event or a settings
       change). A module just (re)loaded with the country that still
       reports another is `{:error, {:module, {:country_mismatch, cc}}}`
       rather than another reload.
    7. Failsafe, once per module load: `dmesg` through the runner,
       `Probe.parse_failsafe/1`. A failsafe chip is still started, with
       `failsafe?: true` in the state.
    8. Regulatory domain (`UniversalProxy.HaLow.Regdom`): before every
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
    9. Daemon: the wanted daemon is identified by a fingerprint of
       `{mode, ifname, rendered settings}` (the AP's `bridge` included); a
       running daemon with another fingerprint is stopped and the new one
       started under `HaLow.DaemonSupervisor`, then monitored. The AP
       daemon starts only while `network` is `:bridged`. Every client
       start is preceded by a job that switches mac80211 power save off
       on the netdev (`UniversalProxy.HaLow.PowerSave`); the supplicant
       starts regardless. Failed, it is tried once more after the first
       status read that shows the supplicant answering (an interface hostapd
       left in AP type takes it only then); that failing too is one warning.

  ## Network shape

  The wanted shape comes from the settings and
  `UniversalProxy.WifiPolicy`'s mode: read once with a short timeout,
  then kept current by its `{:wifi_policy_mode, mode}` broadcasts (and
  re-read every `:policy_refresh_ms` while it is still `:deciding`), so a
  pass never waits on the policy.

    * AP, `topology: :bridged`, policy `:wired` → the Ethernet bridge
      (`HaLow.Network.enable_bridge/1`). hostapd runs with
      `bridge=br0` once the bridge is healthy: VintageNet reports it
      `present` within `:bridge_wait_ms`, and then — the first time
      after it was applied — connected (`Network.bridge_connected?/1`)
      within `:bridge_address_ms`. Until then `network: :waiting_bridge`.
    * A bridge that misses either deadline, or a bridge change that
      fails or times out, is **rolled back**: the disable path runs
      (which also re-applies the uplink's saved config), `network` is
      `{:error, :bridge_missing | :bridge_no_address | reason}`, no
      daemon, and the bridge is not tried again until a settings change,
      a WifiPolicy change or the next boot. Every boot of a device whose
      bridge never works therefore loses its uplink address for at most
      `:bridge_wait_ms` + `:bridge_address_ms` (20 s + 30 s by default)
      plus the rollback itself (seconds; bounded by `:job_timeout_ms`)
      and the uplink's own DHCP renewal, then is reachable on its uplink
      for the rest of the boot.
    * AP, bridged, policy `:wireless` → no bridge,
      `{:blocked, :needs_ethernet}`, no daemon. Policy `:deciding` (or
      unreachable) holds whatever is applied: an existing bridge is kept,
      otherwise the AP is blocked the same way.
    * AP, `topology: :routed` → not implemented:
      `{:blocked, :unsupported_topology}`, no daemon.
    * Anything else → no bridge (`HaLow.Network.disable_bridge/1`, a
      no-op when there is none; it runs once after start to undo a bridge
      a previous incarnation left behind).
    * Client: once `wpa_supplicant_s1g` runs, the netdev is configured as
      a `HaLow.StationTechnology` interface (`HaLow.Station`): DHCP
      (`network: :dhcp`, `client.ip` from VintageNet's addresses) when
      the policy is `:wireless`, IPv4 disabled otherwise
      (`{:link_only, :ethernet_preferred}`, or `:policy_deciding` before
      the policy has locked). It is deconfigured before the supplicant
      stops — leaving client mode, the adapter or netdev going, a module
      (re)load — and every station-typed interface is swept once after
      start.

  A failed bridge removal is `{:error, reason}` with no daemon, retried
  after `:retry_interval` or on a settings or policy change. A failed
  station change is kept apart from that and blocks nothing else: a
  failed sweep or deconfigure lets the AP/bridge convergence carry on,
  and a failed `station_up` leaves `wpa_supplicant_s1g` running
  (link only) with `network: {:error, reason}`. Either is retried after
  `:retry_interval`, or on a settings or policy change.

  The `network` payload is `:none | :bridged | :waiting_bridge | :dhcp |
  {:link_only, :ethernet_preferred | :policy_deciding} |
  {:blocked, :needs_ethernet | :unsupported_topology} | {:error, reason}`
  (`reason` includes `:bridge_missing` and `:bridge_no_address`).

  `modprobe`/`rmmod`/`dmesg` and the VintageNet changes run in a
  `Task.Supervisor.async_nolink/2` task under `HaLow.TaskSupervisor`
  (inside this subtree, so a job never outlives the server that started
  it), one at a time, so a slow module load never blocks `get_state/1`.
  A job that has not answered within `:job_timeout_ms` is killed and
  completes as `{:error, :timeout}`. Every job carries the generation it
  was started in; a settings change bumps the generation, and a result
  from an older generation is dropped (except what it did: a successful
  module load still resets the failsafe check, and a network change is
  still recorded as applied). Hotplug events do not: the jobs themselves
  cause them (`modprobe`/`rmmod` add and remove the netdev, the bridge
  is a netdev too), so an event only clears the netdev wait and triggers
  a pass once the job is done. A netdev that changed under the pass
  re-checks the regulatory domain. A pass always follows a job.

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

  ## Status

  While a daemon runs, its control socket is read every
  `:status_interval_ms` (first after `:status_first_ms`) by
  `UniversalProxy.HaLow.StatusPoll` in a task under the task supervisor
  (alongside, not in, the job slot), each command bounded by
  `:cli_timeout_ms`: `ap.stations` (AP) or the client's `state`, `bssid`,
  `rssi` and, without DHCP, the supplicant's `ip`. They stay `nil` until
  a read succeeds, go back to `nil` when one fails, and are dropped with
  any read in flight whenever the daemon stops or changes (mode, netdev,
  restart). `poll_status/2` reads now.

  ## Stalls

  A chip can stop answering over USB while everything above it looks
  fine (the daemon runs, the AP still lists its station). Each status
  read therefore also runs `dmesg` (the ring buffer only; no chip
  command), and `UniversalProxy.HaLow.Stall` judges the lines logged
  since the previous read of the same daemon — the first read after a
  daemon start is a baseline, so the `-19` burst of the server's own
  teardowns (mode changes, module unloads, which all stop the daemon
  first) is never judged. `:stall_threshold` evidence lines in one read,
  or evidence in two reads in a row, is a stall: one `Logger.warning`,
  then (`radio: :recovering`) the station is taken down if any, the
  daemon stopped, and the module unloaded and the adapter's hub port
  power-cycled (`UniversalProxy.HaLow.UsbPort`, `authorized` fallback).

  That reset runs under `UniversalProxy.TaskSupervisor` (`:recovery_supervisor`),
  outside this subtree, and is never killed: neither a crash of this
  server, nor a timeout, nor a settings or mode change can stop it between
  switching the port off and on. The server only waits for its message
  (and its `:DOWN`), and while it runs holds every pass short of the
  module: no load, no daemon, no station. A marker under the run
  directory names a port switched off and not yet back on; every pass
  without a reset in flight (and so a restarted server's first) switches
  such a port back on (`UsbPort.restore/2`).

  After the reset the ordinary hotplug and convergence paths load the
  module and start the daemon again — an AP's bridge is never touched.
  The daemon running again is a recovery; still not running
  `:recovery_deadline_ms` after the reset started, or a reset that failed
  (including the device not re-enumerating after two switch-ons), is
  `radio: {:error, :stalled}` with the daemon held stopped and the port on.

  A module load the chip does not answer is the same wedge, met at the
  probe: the netdev never appears and the kernel log of that load holds
  the probe timing out (`Stall.probe_failure/2`). When the netdev wait
  runs out with the adapter still on the bus, that signature (and no
  failsafe chip) is reset the same way; a load that fails the same way
  after its reset is just another stall against the same budget. Without the signature, an absent
  netdev stays `{:error, :no_netdev}`.

  At most `:stall_max_recoveries` resets per `:stall_window_ms`; the
  next stall is `{:error, :stalled}` straight away. A settings change or
  a replug (other than the server's own reset) clears it and the count.

  ## State broadcast

  `{:halow_state, payload}` on `"halow:state"`, only when the payload
  changes. The payload never contains a passphrase.

  ## Test seams (`start_link/1` options)

    * `:settings` — the `Settings` server; `:pubsub`.
    * `:probe` (module, default `Probe`) and `:probe_opts` (`sys_root:`).
    * `:runner` — the `Runner` for `modprobe`/`rmmod`/`dmesg`/`iw`;
      `:kmod_opts` extra `Kmod` options; `:dmesg` the binary;
      `:regdom_opts` extra `Regdom` options (its `:iw` is also
      `PowerSave`'s).
    * `:daemon_fun` — `(mode, config, opts -> {:ok, child_spec} |
      {:error, term})`; default renders via `Hostapd`/`Supplicant`.
      `:daemon_opts` are passed through (`:run_dir`, `:bin_dirs`, ...).
    * `:daemon_supervisor`, `:task_supervisor`.
    * `:now_fun` — monotonic milliseconds.
    * `:network_opts` — passed to every `HaLow.Network` call (its
      VintageNet seams); `:policy_mode_fun` — `(-> mode)`, default
      `WifiPolicy.mode/2` with `:call_timeout_ms`; `:bridge_wait_ms`,
      `:bridge_address_ms`, `:policy_refresh_ms`, `:job_timeout_ms`,
      `:call_timeout_ms` (settings and policy reads).
    * `:poll_interval`, `:fallback_poll_interval`, `:debounce_ms`,
      `:netdev_retries`, `:netdev_retry_ms`, `:retry_interval`,
      `:backoff_base_ms`, `:backoff_max_ms`, `:fast_failure_ms`,
      `:max_fast_failures`, `:log_lines`, `:regdom_flap_max`,
      `:regdom_flap_window_ms`, `:regdom_flap_backoff_ms`.
    * `:status_interval_ms`, `:status_first_ms`, `:cli_timeout_ms`.
    * `:stall_threshold`, `:stall_max_recoveries`, `:stall_window_ms`,
      `:recovery_deadline_ms`; `:usb_port_opts` for `UsbPort` (its
      `:sys_root` defaults to the probe's, `:sleep_fun`, `:off_ms`, ...);
      `:recovery_supervisor` (default `UniversalProxy.TaskSupervisor`).
    * `:subscribe_uevents?` — `false` skips the uevent subscription.
    * `:start_timer` — `false` disables the initial pass, the poll and the
      status reads; tests drive passes with `check_now/1` and reads with
      `poll_status/2`.
  """

  use GenServer

  require Logger

  alias UniversalProxy.HaLow.{
    Channels,
    Daemon,
    Hostapd,
    Kmod,
    Network,
    PowerSave,
    Probe,
    Regdom,
    Runner,
    Settings,
    Stall,
    Station,
    StatusPoll,
    Supplicant,
    UsbPort
  }

  alias UniversalProxy.WifiPolicy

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
  @bridge_wait_ms 20_000
  @bridge_address_ms 30_000
  @policy_refresh_ms 5_000
  @job_timeout_ms 60_000
  @call_timeout_ms 1_000
  # Status reads through the daemons' control sockets. Kept slow on
  # purpose: the adapter has wedged under frequent traffic.
  @status_interval_ms 15_000
  @status_first_ms 2_000
  @cli_timeout_ms 3_000
  # Evidence lines in one read that make a stall on their own; fewer need
  # evidence in the next read too (a single URB timeout prints ~3 lines).
  @stall_threshold 6
  @stall_max_recoveries 3
  @stall_window_ms 1_800_000
  @recovery_deadline_ms 120_000
  # How long after a reset left the adapter off the bus its reappearance in
  # the same slot still counts as that reset's own late re-enumeration.
  @away_ms 60_000
  # Switching power save off before a client start, and its one re-apply.
  @power_save_jobs [:power_save, :power_save_retry]

  @type daemon :: :stopped | :starting | :running | {:error, term()}

  @type network ::
          :none
          | :bridged
          | :waiting_bridge
          | {:blocked, :needs_ethernet | :unsupported_topology}
          | :dhcp
          | {:link_only, :ethernet_preferred | :policy_deciding}
          | {:error, term()}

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
          radio: :ok | :recovering | {:error, :stalled},
          network: network(),
          ap: map() | nil,
          client: map() | nil,
          last_log: [String.t()]
        }

  @derive {Inspect, except: [:fp_key, :config]}
  defstruct settings: Settings,
            pubsub: @pubsub,
            probe: Probe,
            probe_opts: [],
            runner: nil,
            kmod_opts: [],
            dmesg: "dmesg",
            regdom: %{opts: [], ok?: false, reloads: 0, reload?: false, flap: nil},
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
            network_opts: [],
            policy_mode_fun: nil,
            limits: %{
              bridge_wait_ms: @bridge_wait_ms,
              bridge_address_ms: @bridge_address_ms,
              policy_refresh_ms: @policy_refresh_ms,
              job_timeout_ms: @job_timeout_ms,
              call_timeout_ms: @call_timeout_ms
            },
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
            # The unredacted settings (passphrases included): never logged,
            # excluded from Inspect and redacted in format_status/1.
            config: nil,
            # A settings change whose read failed: `config` is the last good
            # settings and is re-read on every pass until a read succeeds.
            config_stale?: false,
            module_error: nil,
            retry_timer: nil,
            # Successful module (re)loads since the country last read right:
            # a mismatch after one is an error, not another reload.
            module_loads: 0,
            netdev_timer: nil,
            netdev_attempts: 0,
            netdev_error?: false,
            # Kernel-side checks around the netdev: failsafe (once per module
            # load); `{ifname, :ok | :retry}` from switching power save off
            # before the next client start (which consumes it), and
            # `{daemon pid, ifname}` for the one re-apply that start still
            # owes; whether the kernel log was read for a failed probe since
            # the netdev wait ran out.
            checks: %{failsafe: :unchecked, power_save: nil, power_retry: nil, probe?: false},
            network: :none,
            # Network-shape bookkeeping: the cached WifiPolicy mode, what is
            # applied (bridge; client station `{ifname, method}` and its
            # address), a failed change and its retry timer, the bridge wait.
            net: %{
              policy: nil,
              applied: :unknown,
              station: :unknown,
              client_ip: nil,
              error: nil,
              retry_timer: nil,
              # A failed station change and its retry timer.
              station_error: nil,
              station_timer: nil,
              bridge_timer: nil,
              # A bridge that failed or was rolled back (the reason): not
              # retried until a settings or policy change.
              bridge_failed: nil,
              # Healthy once since it was applied: later connection loss
              # is not a reason to roll back.
              bridge_healthy?: false,
              policy_timer: nil
            },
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
            # Daemon output: the live tail (tagged by token), and the lines
            # of the last exit.
            log: %{token: nil, tail: [], last: []},
            # The control-socket status poll (see "Status" in the moduledoc):
            # `key` is the `{daemon pid, mode, ifname}` it reads, `task` the
            # read in flight, `waiters` the `poll_status/2` callers.
            status: %{
              interval_ms: @status_interval_ms,
              first_ms: @status_first_ms,
              cli_timeout_ms: @cli_timeout_ms,
              key: nil,
              timer: nil,
              task: nil,
              waiters: [],
              link: nil,
              stations: nil,
              # Stall detection and recovery (see "Stalls"): the kernel-log
              # cursor and strikes of the current daemon; the phase, recent
              # recoveries and the recovery deadline outlive it.
              stall: %{
                threshold: @stall_threshold,
                max_recoveries: @stall_max_recoveries,
                window_ms: @stall_window_ms,
                deadline_ms: @recovery_deadline_ms,
                usb_opts: [],
                supervisor: UniversalProxy.TaskSupervisor,
                # The reset in flight: `%{token, ref, slot}` (`ref` its monitor).
                cycle: nil,
                cursor: nil,
                strikes: 0,
                phase: :ok,
                method: nil,
                recoveries: [],
                deadline: nil,
                # `{slot, at}`: the last reset left the adapter off the bus;
                # back in that slot within `@away_ms` is that reset's own
                # re-enumeration, not a replug.
                away: nil
              }
            }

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

  @doc """
  Read the running daemon's status now, outside the interval. Returns
  once the read is applied (`:ok`), `:not_running` when no daemon runs,
  or `:error` when the read's task could not be started. The read itself
  runs in a task, so the server stays responsive.
  """
  @spec poll_status(GenServer.server(), timeout()) :: :ok | :not_running | :error
  def poll_status(server \\ __MODULE__, timeout \\ 15_000),
    do: GenServer.call(server, :poll_status, timeout)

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
      radio: :ok,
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
      regdom: %{
        opts: Keyword.get(opts, :regdom_opts, []),
        ok?: false,
        reloads: 0,
        reload?: false,
        # Drift-reload flapping: limits, recent drift reloads and the last.
        flap: %{
          max: Keyword.get(opts, :regdom_flap_max, @regdom_flap_max),
          window_ms: Keyword.get(opts, :regdom_flap_window_ms, @regdom_flap_window_ms),
          backoff_ms: Keyword.get(opts, :regdom_flap_backoff_ms, @regdom_flap_backoff_ms),
          drifts: [],
          reload_at: nil,
          flapping?: false
        }
      },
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
      network_opts: Keyword.get(opts, :network_opts, []),
      policy_mode_fun: Keyword.get(opts, :policy_mode_fun),
      limits: %{
        bridge_wait_ms: Keyword.get(opts, :bridge_wait_ms, @bridge_wait_ms),
        bridge_address_ms: Keyword.get(opts, :bridge_address_ms, @bridge_address_ms),
        policy_refresh_ms: Keyword.get(opts, :policy_refresh_ms, @policy_refresh_ms),
        job_timeout_ms: Keyword.get(opts, :job_timeout_ms, @job_timeout_ms),
        call_timeout_ms: Keyword.get(opts, :call_timeout_ms, @call_timeout_ms)
      },
      supported?: Keyword.get(opts, :supported?, true),
      subscribe_uevents?: Keyword.get(opts, :subscribe_uevents?, true),
      auto?: Keyword.get(opts, :start_timer, true),
      fp_key: :crypto.strong_rand_bytes(32),
      status: %{
        %__MODULE__{}.status
        | interval_ms: Keyword.get(opts, :status_interval_ms, @status_interval_ms),
          first_ms: Keyword.get(opts, :status_first_ms, @status_first_ms),
          cli_timeout_ms: Keyword.get(opts, :cli_timeout_ms, @cli_timeout_ms),
          stall: %{
            %__MODULE__{}.status.stall
            | threshold: Keyword.get(opts, :stall_threshold, @stall_threshold),
              max_recoveries: Keyword.get(opts, :stall_max_recoveries, @stall_max_recoveries),
              window_ms: Keyword.get(opts, :stall_window_ms, @stall_window_ms),
              deadline_ms: Keyword.get(opts, :recovery_deadline_ms, @recovery_deadline_ms),
              supervisor: Keyword.get(opts, :recovery_supervisor, UniversalProxy.TaskSupervisor),
              usb_opts:
                Keyword.merge(
                  [
                    sys_root:
                      opts |> Keyword.get(:probe_opts, []) |> Keyword.get(:sys_root, "/sys")
                  ],
                  Keyword.get(opts, :usb_port_opts, [])
                )
          }
      }
    }

    timeout = state.limits.call_timeout_ms

    state = %{
      state
      | policy_mode_fun: state.policy_mode_fun || fn -> WifiPolicy.mode(WifiPolicy, timeout) end
    }

    subscribe_settings(state)
    remove_configs(state)
    sweep_port(state)
    Network.subscribe_bridge(state.network_opts)
    Network.subscribe_addresses(state.network_opts)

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
      %__MODULE__{} = state -> %{state | fp_key: :redacted, config: :redacted}
      other -> other
    end)
  end

  @impl true
  def handle_continue(:converge, state), do: {:noreply, converge(state)}

  @impl true
  def handle_call(:get_state, _from, state), do: {:reply, payload(state), state}
  def handle_call(:check_now, _from, state), do: {:reply, :ok, converge(state)}

  def handle_call(:poll_status, from, %{status: %{key: key}} = state) when key != nil do
    state = start_status_read(state)

    state = put_status(state, waiters: [from | state.status.waiters])

    # No read could be started (the one in flight was dropped for it):
    # nothing would ever answer the callers.
    if state.status.task do
      {:noreply, state}
    else
      for waiter <- state.status.waiters, do: GenServer.reply(waiter, :error)
      {:noreply, put_status(state, waiters: [])}
    end
  end

  def handle_call(:poll_status, _from, state), do: {:reply, :not_running, state}

  @impl true
  def handle_info({:halow_settings_changed, _redacted}, state) do
    next =
      state
      |> load_settings()
      |> bump()
      |> cancel_backoff()
      |> cancel_net_retry()
      |> cancel_bridge_timer()
      |> put_net(error: nil, bridge_failed: nil)
      |> clear_station_error()
      |> put_regdom(reloads: 0, reload?: false)
      |> Map.merge(%{crashloop?: false, fast_failures: 0, module_loads: 0})
      |> reset_stall()

    {:noreply, converge(next, payload(state))}
  end

  def handle_info({:wifi_policy_mode, mode}, state) do
    {:noreply, converge(policy_changed(state, mode), payload(state))}
  end

  def handle_info({:policy_refresh, token}, %{net: %{policy_timer: {_t, token}}} = state) do
    state = put_net(state, policy_timer: nil)

    case read_policy(state) do
      mode when mode == state.net.policy -> {:noreply, schedule_policy_refresh(state)}
      mode -> {:noreply, converge(policy_changed(state, mode), payload(state))}
    end
  end

  # The bridge's present/connection/addresses: re-check its health.
  def handle_info({VintageNet, ["interface", "br0", prop], _old, _new, _meta}, state)
      when prop in ["present", "connection", "addresses"] do
    {:noreply, converge(state)}
  end

  def handle_info({VintageNet, ["interface", ifname, "addresses"], _old, addrs, _meta}, state) do
    case state.net.station do
      {^ifname, :dhcp} ->
        next = put_net(state, client_ip: Station.ipv4(addrs))
        maybe_broadcast(next, payload(state))
        {:noreply, next}

      _ ->
        {:noreply, state}
    end
  end

  # A job in flight skips passes, so the bridge may have come up without
  # one noticing: the phase's condition is read again before failing.
  def handle_info({:bridge_timeout, token}, %{net: %{bridge_timer: {_t, token, phase}}} = state) do
    state = put_net(state, bridge_timer: nil)

    next =
      case bridge_phase_done(state, phase) do
        :healthy -> put_net(state, bridge_healthy?: true)
        :present -> state
        false -> bridge_failed(state, bridge_reason(phase))
      end

    {:noreply, converge(next, payload(state))}
  end

  def handle_info({:job_timeout, ref}, %{job: %{ref: ref} = job} = state) do
    Logger.error("HaLow: #{inspect(job_tag(job.kind))} job timed out; killing it")
    safe(fn -> Task.Supervisor.terminate_child(state.task_supervisor, job.pid) end, :terminate)
    Process.demonitor(ref, [:flush])
    {:noreply, finish_job(state, {job_tag(job.kind), {:error, :timeout}})}
  end

  def handle_info({:station_retry, token}, %{net: %{station_timer: {_t, token}}} = state) do
    {:noreply, converge(clear_station_error(state), payload(state))}
  end

  def handle_info({:net_retry, token}, %{net: %{retry_timer: {_t, token}}} = state) do
    {:noreply, converge(put_net(state, retry_timer: nil, error: nil), payload(state))}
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
    state = if state.daemon_pid, do: put_regdom(state, ok?: false), else: state
    {:noreply, converge(state)}
  end

  def handle_info({:netdev_retry, token}, %{netdev_timer: {_t, token}} = state) do
    attempts = state.netdev_attempts + 1

    next = %{
      put_checks(state, probe?: false)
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

  def handle_info({:halow_daemon_log, token, line}, %{log: %{token: token} = log} = state) do
    {:noreply, %{state | log: %{log | tail: Enum.take([line | log.tail], state.log_lines)}}}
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

  def handle_info(
        {:recovery_deadline, token},
        %{status: %{stall: %{deadline: {_t, token}}}} = state
      ) do
    state = put_stall(state, deadline: nil)

    # A reset still in flight counts even after a settings change cleared
    # the phase: it holds the daemon down until it ends.
    if state.status.stall.phase == :recovering or state.status.stall.cycle != nil do
      Logger.error(
        "HaLow: adapter did not come back after a reset; giving up until replug/settings"
      )

      {:noreply, converge(put_stall(state, phase: :stalled), payload(state))}
    else
      {:noreply, state}
    end
  end

  def handle_info(
        {:halow_port_reset, token, result},
        %{status: %{stall: %{cycle: %{token: token, ref: ref, slot: slot}}}} = state
      ) do
    Process.demonitor(ref, [:flush])
    {:noreply, reset_done(put_stall(state, cycle: nil), slot, result)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{status: %{stall: %{cycle: %{ref: ref, slot: slot}}}} = state
      ) do
    {:noreply, reset_done(put_stall(state, cycle: nil), slot, {:error, {:crashed, reason}})}
  end

  def handle_info({:status_poll, token}, %{status: %{timer: {_t, token}}} = state) do
    # A read still running a whole interval later has failed: what an
    # earlier one reported is no longer known.
    state = if state.status.task, do: status_failed(state), else: state
    {:noreply, state |> start_status_read() |> arm_status(state.status.interval_ms)}
  end

  def handle_info({ref, result}, %{status: %{task: %{ref: ref}}} = state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, status_done(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{status: %{task: %{ref: ref}}} = state) do
    Logger.warning("HaLow: status read crashed: #{inspect(reason)}")
    {:noreply, status_done(state, :failed)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # -- Convergence --

  # `before` is the payload to compare against for the broadcast: the
  # handler's state on entry, so a transition the handler made itself
  # (an error it recorded) is published even when the pass changes nothing.
  defp converge(state, before \\ nil) do
    before = before || payload(state)
    state = if state.job, do: state, else: do_converge(state)
    state = sync_status(state)
    maybe_broadcast(state, before)
    state
  end

  defp do_converge(state) do
    state = state |> sweep_port() |> absorb_scan(scan(state))

    state =
      if state.config != nil and not state.config_stale?, do: state, else: load_settings(state)

    case state.config do
      %{} = settings ->
        state = refresh_policy(state)

        case converge_network(state, settings) do
          {:halt, state} ->
            state

          {:cont, state} ->
            cond do
              state.scan.adapter == nil -> idle(state)
              settings.mode == :off -> idle(state)
              true -> converge_module(state, settings)
            end
        end

      nil ->
        state
    end
  end

  # A new or different adapter is a replug: it wipes the crash history,
  # sticky errors and the per-attempt reload guards, the same as a
  # settings change.
  defp absorb_scan(state, scan) do
    # A stall seen but its reset not started yet: the adapter gone meanwhile
    # is an unplug, which clears it like a replug.
    state =
      if scan.adapter == nil and state.status.stall.phase == :pending,
        do: reset_stall(state),
        else: state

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
        |> put_regdom(reloads: 0)
        |> replug_stall(scan.adapter)
      else
        state
      end

    state =
      if scan.module_loaded?,
        do: state,
        else: put_regdom(put_checks(state, failsafe: :unchecked), ok?: false)

    state =
      if scan.netdev != state.scan.netdev,
        do: put_regdom(put_checks(state, power_save: nil), ok?: false),
        else: state

    %{state | scan: scan}
  end

  defp idle(state) do
    state
    |> stop_daemon()
    |> cancel_backoff()
    |> cancel_netdev()
    |> put_regdom(ok?: false)
    |> put_checks(power_save: nil)
    |> Map.merge(%{daemon: :stopped, fast_failures: 0})
  end

  # -- Network shape --

  # Read once; after that broadcasts (and, while :deciding, the refresh
  # timer) keep the cache current, so a pass never waits on the policy and
  # a wedged policy can't make one read :deciding and tear the bridge down.
  defp refresh_policy(%{net: %{policy: nil}} = state),
    do: schedule_policy_refresh(put_net(state, policy: read_policy(state)))

  defp refresh_policy(state), do: state

  defp read_policy(state) do
    case safe(state.policy_mode_fun, :policy) do
      mode when mode in [:deciding, :wired, :wireless] -> mode
      _ -> :deciding
    end
  end

  defp schedule_policy_refresh(%{net: %{policy: :deciding, policy_timer: nil}} = state) do
    token = make_ref()
    ms = state.limits.policy_refresh_ms
    timer = Process.send_after(self(), {:policy_refresh, token}, ms)
    put_net(state, policy_timer: {timer, token})
  end

  defp schedule_policy_refresh(state), do: state

  # A new mode is a new chance for a bridge that failed.
  defp policy_changed(state, mode) do
    state =
      case state.net.policy_timer do
        {timer, _} ->
          Process.cancel_timer(timer)
          put_net(state, policy_timer: nil)

        nil ->
          state
      end

    state
    |> cancel_net_retry()
    |> clear_station_error()
    |> put_net(policy: mode, error: nil, bridge_failed: nil)
    |> schedule_policy_refresh()
  end

  # `{target, blocked}`: the shape to apply (`:bridge`, `:none`, or
  # `:hold` — keep what is applied) and the reason the AP can't run, if any.
  defp network_plan(%{mode: :ap, ap: %{topology: :routed}}, _policy, _applied),
    do: {:none, {:blocked, :unsupported_topology}}

  defp network_plan(%{mode: :ap}, :wired, _applied), do: {:bridge, nil}
  defp network_plan(%{mode: :ap}, :wireless, _applied), do: {:none, {:blocked, :needs_ethernet}}
  defp network_plan(%{mode: :ap}, _deciding, :bridge), do: {:bridge, nil}
  defp network_plan(%{mode: :ap}, _deciding, _applied), do: {:hold, {:blocked, :needs_ethernet}}
  defp network_plan(_settings, _policy, _applied), do: {:none, nil}

  defp converge_network(state, settings) do
    {target, blocked} =
      case network_plan(settings, state.net.policy, applied_hint(state)) do
        # Rolled back: stays off until a settings or policy change.
        {:bridge, _} when state.net.bridge_failed != nil ->
          {:none, {:error, state.net.bridge_failed}}

        plan ->
          plan
      end

    station_down = station_down(state, settings)

    cond do
      state.net.error != nil ->
        {:halt,
         state
         |> stop_daemon()
         |> Map.merge(%{network: {:error, state.net.error}, daemon: :stopped})}

      # Before anything stops wpa_supplicant or unloads the module.
      station_down != nil ->
        {:halt, start_job(state, {:net, station_down})}

      target != :hold and target != state.net.applied ->
        state = stop_daemon(state)
        daemon = if state.daemon == :running, do: :stopped, else: state.daemon
        network = if target == :bridge, do: :waiting_bridge, else: blocked || :none
        {:halt, start_job(%{state | daemon: daemon, network: network}, {:net, target})}

      true ->
        {:cont, bridge_status(state, blocked)}
    end
  end

  # The station must go when it is configured on anything but the netdev
  # client mode keeps (unknown after a start: sweep every station a
  # previous incarnation may have left, except the one being kept).
  # Nothing while a failed station change waits for its retry.
  defp station_down(%{net: %{station_error: error}}, _settings) when error != nil, do: nil

  defp station_down(state, settings) do
    keep = station_ifname(state, settings)

    case state.net.station do
      :unknown when keep == nil -> {:station_down, :all}
      :unknown -> {:station_down, {:all_except, keep}}
      {ifname, _method} when ifname != keep -> {:station_down, ifname}
      _ -> nil
    end
  end

  # The netdev a client-mode station stays configured on: none once the
  # mode changes, the adapter or netdev goes, or the module is about to be
  # (re)loaded.
  defp station_ifname(%{scan: scan} = state, %{mode: :client} = settings) do
    with %{ifname: ifname} <- scan.netdev,
         true <- scan.adapter != nil and scan.module_loaded? and state.module_error == nil,
         false <- state.regdom.reload?,
         false <- state.status.stall.phase in [:pending, :stalled],
         nil <- state.status.stall.cycle,
         false <- country_mismatch?(scan.country, settings.country) do
      ifname
    else
      _ -> nil
    end
  end

  defp station_ifname(_state, _settings), do: nil

  # Client addressing, once wpa_supplicant runs: DHCP when WifiPolicy is
  # :wireless, IPv4 disabled otherwise (Ethernet-preferred).
  defp converge_station(%{daemon_pid: nil} = state, _ifname), do: state

  # Addressing failed: the supplicant keeps the link; retried later.
  defp converge_station(%{net: %{station_error: error}} = state, _ifname) when error != nil,
    do: %{state | network: {:error, error}}

  defp converge_station(state, ifname) do
    method = Station.method_for(state.net.policy)

    if state.net.station == {ifname, method} do
      ip = if method == :dhcp, do: Network.ipv4_address(ifname, state.network_opts)
      %{put_net(state, client_ip: ip) | network: Station.network_status(method, state.net.policy)}
    else
      start_job(state, {:net, {:station_up, ifname, method}})
    end
  end

  # The status of a station already applied on `ifname`, without
  # touching it (nothing when none is).
  defp station_status(%{daemon_pid: pid} = state, %{mode: :client}, ifname) when pid != nil do
    method = Station.method_for(state.net.policy)

    cond do
      state.net.station_error != nil ->
        %{state | network: {:error, state.net.station_error}}

      state.net.station == {ifname, method} ->
        %{state | network: Station.network_status(method, state.net.policy)}

      true ->
        state
    end
  end

  defp station_status(state, _settings, _ifname), do: state

  # What is applied, for the `:deciding` hold: after a restart nothing is
  # known yet, so a bridge VintageNet still has counts as ours to keep.
  defp applied_hint(%{net: %{applied: :unknown, policy: mode}} = state)
       when mode not in [:wired, :wireless] do
    if Network.bridge_configured?(state.network_opts), do: :bridge, else: :unknown
  end

  defp applied_hint(state), do: state.net.applied

  # Healthy: present, and (until it first was) connected. Each wait has
  # its own deadline; missing one rolls the bridge back.
  defp bridge_status(%{net: %{applied: :bridge}} = state, _blocked) do
    opts = state.network_opts

    cond do
      not Network.bridge_present?(opts) ->
        %{arm_bridge_timer(state, :present) | network: :waiting_bridge}

      state.net.bridge_healthy? or Network.bridge_connected?(opts) ->
        %{put_net(cancel_bridge_timer(state), bridge_healthy?: true) | network: :bridged}

      true ->
        %{arm_bridge_timer(state, :address) | network: :waiting_bridge}
    end
  end

  defp bridge_status(state, blocked) do
    %{cancel_bridge_timer(state) | network: blocked || :none}
  end

  defp bridge_phase_done(state, phase) do
    opts = state.network_opts

    cond do
      not Network.bridge_present?(opts) -> false
      state.net.bridge_healthy? or Network.bridge_connected?(opts) -> :healthy
      phase == :present -> :present
      true -> false
    end
  end

  defp bridge_reason(:present), do: :bridge_missing
  defp bridge_reason(:address), do: :bridge_no_address

  defp arm_bridge_timer(%{net: %{bridge_timer: {_, _, phase}}} = state, phase), do: state

  defp arm_bridge_timer(state, phase) do
    state = cancel_bridge_timer(state)

    ms =
      if phase == :present, do: state.limits.bridge_wait_ms, else: state.limits.bridge_address_ms

    token = make_ref()
    timer = Process.send_after(self(), {:bridge_timeout, token}, ms)
    put_net(state, bridge_timer: {timer, token, phase})
  end

  # Roll back: the next pass plans no bridge (see converge_network/2), so
  # the disable path runs and restores the uplink.
  defp bridge_failed(state, reason) do
    Logger.error("HaLow: #{Network.bridge_ifname()} failed (#{inspect(reason)}); rolling back")

    state
    |> cancel_bridge_timer()
    |> put_net(bridge_failed: reason, bridge_healthy?: false)
    |> Map.merge(%{network: {:error, reason}, daemon: :stopped})
  end

  defp converge_module(%{scan: scan} = state, settings) do
    cond do
      # A wedged chip: daemon off, module out, port power-cycled. The
      # hotplug events and the passes after them load and start it again.
      state.status.stall.cycle != nil ->
        %{stop_daemon(state) | daemon: :stopped}

      state.status.stall.phase == :pending ->
        state |> stop_daemon() |> start_recovery(scan.adapter)

      state.status.stall.phase == :stalled ->
        %{stop_daemon(state) | daemon: :stopped}

      state.module_error != nil ->
        state |> stop_daemon() |> Map.put(:daemon, {:error, {:module, state.module_error}})

      not scan.module_loaded? ->
        state |> stop_daemon() |> start_job({:load, settings.country})

      state.regdom.reload? ->
        state
        |> put_regdom(reload?: false)
        |> stop_daemon()
        |> start_job({:reload, settings.country})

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
      # The wait ran out: a probe the chip did not answer gets its port reset.
      state.netdev_error? and not state.checks.probe? ->
        start_job(%{state | daemon: :stopped}, :probe_dmesg)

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
      state.checks.failsafe == :unchecked ->
        start_job(state, :dmesg)

      # A running client keeps its station through the check: report it.
      not state.regdom.ok? and daemon_startable?(state, settings) ->
        state
        |> start_job({:regdom, Map.get(netdev, :phy), settings.country})
        |> station_status(settings, ifname)

      true ->
        state = converge_daemon(state, settings, ifname)

        if settings.mode == :client,
          do: state |> converge_station(ifname) |> retry_power_save(ifname),
          else: state
    end
  end

  # Backoff and crashloop hold the daemon, and an AP waits for its bridge;
  # the domain is checked when the daemon may start again.
  defp daemon_startable?(state, settings) do
    not state.crashloop? and state.backoff_timer == nil and
      not ap_waiting_for_bridge?(state, settings)
  end

  defp ap_waiting_for_bridge?(%{network: network}, %{mode: :ap}), do: network != :bridged
  defp ap_waiting_for_bridge?(_state, _settings), do: false

  # The AP joins the bridge: no hostapd until it is there.
  defp converge_daemon(%{network: network} = state, %{mode: :ap}, _ifname)
       when network != :bridged do
    daemon = if network == :waiting_bridge, do: :starting, else: :stopped
    %{stop_daemon(state) | daemon: daemon}
  end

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

      settings.mode == :client and not match?({^ifname, _}, state.checks.power_save) ->
        state |> stop_daemon() |> start_job({:power_save, ifname})

      true ->
        retry? = state.checks.power_save == {ifname, :retry}

        state =
          state
          |> stop_daemon()
          |> put_checks(power_save: nil, power_retry: nil)
          |> start_daemon(settings.mode, config, ifname, fp)

        if retry? and state.daemon_pid,
          do: put_checks(state, power_retry: {state.daemon_pid, ifname}),
          else: state
    end
  end

  # Power save that did not switch off before the start (an interface still
  # of AP type after hostapd refuses it) is tried once more when a status
  # read shows the supplicant answering, i.e. with the interface its own.
  defp retry_power_save(%{job: nil, daemon_pid: pid, status: %{link: link}} = state, ifname)
       when pid != nil and link != nil do
    if state.checks.power_retry == {pid, ifname},
      do: state |> put_checks(power_retry: nil) |> start_job({:power_save_retry, ifname}),
      else: state
  end

  defp retry_power_save(state, _ifname), do: state

  # Only reached with `network: :bridged`.
  defp daemon_config(%{mode: :ap} = settings, ifname) do
    settings.ap
    |> Map.delete(:topology)
    |> Map.merge(%{
      country: settings.country,
      interface: ifname,
      bridge: Network.bridge_ifname()
    })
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
            log: %{state.log | token: token, tail: []},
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

    next =
      put_regdom(
        %{
          state
          | daemon_pid: nil,
            daemon_ref: nil,
            daemon_fp: nil,
            log: %{token: nil, tail: [], last: Enum.reverse(state.log.tail)}
        },
        ok?: false
      )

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
        log: %{state.log | token: nil},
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
    fun = job_fun(kind, state)

    # A network change, the failed-probe check, or a re-check under a
    # running daemon leaves the daemon status as it is.
    daemon =
      if state.daemon_pid || job_tag(kind) in [:net, :probe_dmesg],
        do: state.daemon,
        else: :starting

    case safe(fn -> Task.Supervisor.async_nolink(state.task_supervisor, fun) end, :task) do
      %Task{ref: ref, pid: pid} ->
        timer = Process.send_after(self(), {:job_timeout, ref}, state.limits.job_timeout_ms)
        job = %{ref: ref, pid: pid, timer: timer, kind: kind, gen: state.gen}
        %{state | job: job, daemon: daemon}

      _ ->
        if job_tag(kind) == :net,
          do: set_net_error(state, :task_supervisor_unavailable),
          else: set_module_error(state, :task_supervisor_unavailable)
    end
  end

  defp job_fun(kind, state) do
    kmod_opts = kmod_opts(state)
    runner = Runner.resolve(kmod_opts)
    dmesg = state.dmesg
    regdom_opts = Keyword.merge([runner: runner], state.regdom.opts)
    ps_opts = [runner: runner] ++ Keyword.take(state.regdom.opts, [:iw])
    net_opts = state.network_opts

    case kind do
      {:load, country} -> fn -> {:module, Kmod.load(country, kmod_opts)} end
      {:reload, country} -> fn -> {:module, Kmod.reload(country, kmod_opts)} end
      :dmesg -> fn -> {:dmesg, run_dmesg(runner, dmesg)} end
      :probe_dmesg -> fn -> {:probe_dmesg, run_dmesg(runner, dmesg)} end
      {:regdom, phy, country} -> fn -> {:regdom, Regdom.check(phy, country, regdom_opts)} end
      {ps, ifname} when ps in @power_save_jobs -> power_save_fun(ifname, ps_opts)
      {:net, op} -> net_job_fun(op, net_opts)
    end
  end

  defp power_save_fun(ifname, opts), do: fn -> {:power_save, PowerSave.disable(ifname, opts)} end

  defp net_job_fun(:bridge, net_opts), do: fn -> {:net, Network.enable_bridge(net_opts)} end
  defp net_job_fun(:none, net_opts), do: fn -> {:net, Network.disable_bridge(net_opts)} end

  defp net_job_fun({:station_up, ifname, method}, net_opts),
    do: fn -> {:net, Network.configure_station(ifname, method, net_opts)} end

  defp net_job_fun({:station_down, which}, net_opts),
    do: fn -> {:net, Network.deconfigure_station(which, net_opts)} end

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
  defp job_tag(:probe_dmesg), do: :probe_dmesg
  defp job_tag({:regdom, _, _}), do: :regdom
  defp job_tag({:power_save, _}), do: :power_save
  defp job_tag({:power_save_retry, _}), do: :power_save
  defp job_tag({:net, _}), do: :net

  defp finish_job(%{job: job} = state, result) do
    Process.cancel_timer(job.timer)
    before = payload(state)
    next = %{state | job: nil}

    next =
      if job.gen == next.gen,
        do: apply_result(next, job.kind, result),
        else: apply_stale(next, job.kind, result)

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
      if match?({:reload, _}, kind), do: put_regdom(state, reloads: 0), else: state

    set_module_error(state, reason)
  end

  defp apply_result(state, :dmesg, {:dmesg, {:ok, log}}) do
    case Probe.parse_failsafe(log) do
      :ok ->
        put_checks(state, failsafe: false)

      {:failsafe, reason} ->
        Logger.warning("HaLow: chip is in failsafe mode (#{inspect(reason)})")
        put_checks(state, failsafe: true)
    end
  end

  defp apply_result(state, :dmesg, {:dmesg, {:error, reason}}) do
    Logger.warning("HaLow: dmesg failed (#{inspect(reason)}); failsafe state unknown")
    put_checks(state, failsafe: false)
  end

  # No netdev after the wait: a probe the chip did not answer (and not a
  # failsafe chip) on an adapter still on the bus with still no netdev is a
  # stall, reset against the same budget; anything else stays `:no_netdev`.
  defp apply_result(state, :probe_dmesg, {:probe_dmesg, result}) do
    state = put_checks(state, probe?: true)
    slot = state.scan.adapter

    with {:ok, log} <- result,
         :ok <- Probe.parse_failsafe(log),
         {:probe_failed, sample} <- Stall.probe_failure(log, slot),
         %{adapter: ^slot, netdev: nil} when slot != nil <- scan(state),
         %{phase: phase, cycle: nil} when phase in [:ok, :recovering] <- state.status.stall do
      Logger.warning(
        "HaLow: adapter did not come up after the module load " <>
          "(kernel: #{String.slice(sample, 0, 160)})"
      )

      request_reset(state)
    else
      _ -> state
    end
  end

  defp apply_result(state, {:regdom, _phy, _country}, {:regdom, :ok}),
    do: state |> put_regdom(ok?: true, reloads: 0) |> prune_drifts()

  defp apply_result(state, {:regdom, phy, country}, {:regdom, {:mismatch, current}}) do
    state = prune_drifts(state)
    flap = state.regdom.flap

    cond do
      state.regdom.reloads >= 1 ->
        Logger.error("HaLow: #{phy} regulatory domain is #{inspect(current)} after a reload")
        state |> stop_daemon() |> set_module_error({:regdom_mismatch, current})

      flap.flapping? and state.daemon_pid != nil and drift_backoff?(flap, state) ->
        # Keeps drifting: serve on until the backed-off reload is due.
        Logger.warning(
          "HaLow: #{phy} regulatory domain keeps drifting (#{inspect(current)}); " <>
            "next reload in at most #{div(flap.backoff_ms, 1000)} s"
        )

        put_regdom(state, ok?: true)

      true ->
        Logger.warning(
          "HaLow: #{phy} regulatory domain is #{inspect(current)}, not #{country}; reloading morse"
        )

        state = record_drift(state, phy)

        # The reload itself waits for the next pass, which first takes any
        # station off the netdev the reload is about to remove.
        put_regdom(state, reloads: state.regdom.reloads + 1, reload?: true)
    end
  end

  defp apply_result(state, {:regdom, phy, _country}, {:regdom, {:error, reason}}) do
    Logger.warning("HaLow: cannot read #{inspect(phy)} regulatory domain: #{inspect(reason)}")
    put_regdom(state, ok?: true)
  end

  # Best effort: the supplicant starts either way. A failure here is tried
  # once more after the start; only that one failing is a warning.
  defp apply_result(state, {:power_save, ifname}, {:power_save, :ok}),
    do: put_checks(state, power_save: {ifname, :ok})

  defp apply_result(state, {:power_save, ifname}, {:power_save, {:error, reason}}) do
    Logger.info(
      "HaLow: power save on #{ifname} not off before the start (#{inspect(reason)}); " <>
        "retrying once the supplicant runs"
    )

    put_checks(state, power_save: {ifname, :retry})
  end

  defp apply_result(state, {:power_save_retry, ifname}, {:power_save, :ok}) do
    Logger.info("HaLow: power save on #{ifname} off after the supplicant started")
    state
  end

  defp apply_result(state, {:power_save_retry, ifname}, {:power_save, {:error, reason}}) do
    Logger.warning("HaLow: power save on #{ifname} not confirmed off: #{inspect(reason)}")
    state
  end

  defp apply_result(state, {:net, op}, {:net, :ok}), do: net_done(state, op)

  # A failed enable is rolled back, not retried (`Network.enable_bridge/1`
  # already restored the uplink; the disable path makes sure of it).
  defp apply_result(state, {:net, :bridge}, {:net, {:error, reason}}) do
    Logger.error("HaLow: network :bridge failed: #{inspect(reason)}")
    bridge_failed(net_unknown(state, :bridge), reason)
  end

  defp apply_result(state, {:net, {:station_down, _} = op}, {:net, {:error, reason}}) do
    Logger.error("HaLow: network #{inspect(op)} failed: #{inspect(reason)}")
    set_station_error(net_unknown(state, op), reason)
  end

  defp apply_result(state, {:net, {:station_up, _, _} = op}, {:net, {:error, reason}}) do
    Logger.error("HaLow: network #{inspect(op)} failed: #{inspect(reason)}")
    set_station_error(net_unknown(state, op), reason)
  end

  defp apply_result(state, {:net, op}, {:net, {:error, reason}}) do
    Logger.error("HaLow: network #{inspect(op)} failed: #{inspect(reason)}")
    set_net_error(net_unknown(state, op), reason)
  end

  # Superseded by a settings change; what the module did still happened.
  defp apply_stale(state, _kind, {:module, :ok}) do
    Logger.info("HaLow: morse module loaded (superseded)")
    put_regdom(put_checks(state, failsafe: :unchecked, power_save: nil), ok?: false)
  end

  defp apply_stale(state, _kind, {:module, {:error, reason}}) do
    Logger.warning("HaLow: superseded module change failed: #{inspect(reason)}")
    state
  end

  # A superseded network change still happened (or may have half-happened):
  # record it so the next pass starts from what is really applied.
  defp apply_stale(state, {:net, op}, {:net, :ok}), do: net_done(state, op)
  defp apply_stale(state, {:net, op}, {:net, _error}), do: net_unknown(state, op)
  defp apply_stale(state, _kind, _result), do: state

  defp net_done(state, :bridge) do
    state
    |> put_net(applied: :bridge, error: nil, bridge_healthy?: false)
    |> cancel_bridge_timer()
  end

  defp net_done(state, :none), do: put_net(state, applied: :none, error: nil)

  defp net_done(state, {:station_up, ifname, method}),
    do: put_net(state, station: {ifname, method}, error: nil)

  # The sweep that kept one station still owns it (method unknown), so a
  # later pass deconfigures it if client mode is gone by then.
  defp net_done(state, {:station_down, {:all_except, keep}}),
    do: put_net(state, station: {keep, :unknown}, client_ip: nil, error: nil)

  defp net_done(state, {:station_down, _which}),
    do: put_net(state, station: nil, client_ip: nil, error: nil)

  defp net_unknown(state, target) when target in [:bridge, :none],
    do: put_net(state, applied: :unknown)

  defp net_unknown(state, _station_op), do: put_net(state, station: :unknown, client_ip: nil)

  defp set_station_error(state, reason) do
    state = clear_station_error(state)
    token = make_ref()

    timer =
      if is_integer(state.retry_interval) and state.retry_interval > 0,
        do: Process.send_after(self(), {:station_retry, token}, state.retry_interval)

    put_net(state, station_error: reason, station_timer: timer && {timer, token})
  end

  defp clear_station_error(%{net: %{station_timer: {timer, _}}} = state) do
    Process.cancel_timer(timer)
    put_net(state, station_error: nil, station_timer: nil)
  end

  defp clear_station_error(state), do: put_net(state, station_error: nil, station_timer: nil)

  defp set_net_error(state, reason) do
    state = cancel_net_retry(state)
    token = make_ref()

    timer =
      if is_integer(state.retry_interval) and state.retry_interval > 0,
        do: Process.send_after(self(), {:net_retry, token}, state.retry_interval)

    %{
      put_net(state, error: reason, retry_timer: timer && {timer, token})
      | network: {:error, reason},
        daemon: :stopped
    }
  end

  defp module_loaded(state, _kind) do
    put_regdom(
      %{
        put_checks(state, failsafe: :unchecked, power_save: nil)
        | module_loads: state.module_loads + 1,
          netdev_attempts: 0,
          netdev_error?: false
      },
      ok?: false
    )
  end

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
    put_regdom(
      %{
        cancel_retry(state)
        | gen: state.gen + 1,
          module_error: nil,
          netdev_error?: false,
          netdev_attempts: 0
      },
      ok?: false
    )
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

  defp record_drift(state, phy) do
    flap = state.regdom.flap
    now = state.now_fun.()
    drifts = [now | flap.drifts]
    flapping? = length(drifts) > flap.max

    if flapping? and not flap.flapping?,
      do: Logger.error("HaLow: #{phy} regulatory domain is flapping; backing off reloads")

    put_regdom(state, flap: %{flap | drifts: drifts, reload_at: now, flapping?: flapping?})
  end

  # Drift reloads older than the window no longer count.
  defp prune_drifts(state) do
    flap = state.regdom.flap
    now = state.now_fun.()
    drifts = Enum.filter(flap.drifts, &(now - &1 < flap.window_ms))
    put_regdom(state, flap: %{flap | drifts: drifts, flapping?: length(drifts) > flap.max})
  end

  defp drift_backoff?(%{reload_at: nil}, _state), do: false
  defp drift_backoff?(flap, state), do: state.now_fun.() - flap.reload_at < flap.backoff_ms

  defp put_regdom(state, changes),
    do: %{state | regdom: Map.merge(state.regdom, Map.new(changes))}

  defp put_net(state, changes), do: %{state | net: Map.merge(state.net, Map.new(changes))}

  defp put_checks(state, changes),
    do: %{state | checks: Map.merge(state.checks, Map.new(changes))}

  defp cancel_net_retry(%{net: %{retry_timer: nil}} = state), do: state

  defp cancel_net_retry(%{net: %{retry_timer: {timer, _}}} = state) do
    Process.cancel_timer(timer)
    put_net(state, retry_timer: nil)
  end

  defp cancel_bridge_timer(%{net: %{bridge_timer: nil}} = state), do: state

  defp cancel_bridge_timer(%{net: %{bridge_timer: {timer, _, _}}} = state) do
    Process.cancel_timer(timer)
    put_net(state, bridge_timer: nil)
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
    Phoenix.PubSub.subscribe(state.pubsub, WifiPolicy.topic())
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

  # Keeps the previous settings when the store does not answer in time,
  # marked stale so the next pass asks again; without any yet, the pass is
  # skipped.
  defp load_settings(state) do
    config = Settings.get_unredacted(state.settings, state.limits.call_timeout_ms)
    %{state | config: config, config_stale?: false}
  catch
    :exit, _ ->
      Logger.warning("HaLow: settings unavailable; keeping the last ones")
      %{state | config_stale?: true}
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

  # -- Status --

  # The status read follows the daemon: a new `{pid, mode, ifname}` drops
  # the old data and any read in flight, and (with timers on) arms the
  # first read; no running daemon clears everything.
  defp sync_status(state) do
    key = status_key(state)

    cond do
      key == state.status.key ->
        state

      key == nil ->
        drop_status(state)

      true ->
        state = put_status(drop_status(state), key: key) |> recovered()
        if state.auto?, do: arm_status(state, state.status.first_ms), else: state
    end
  end

  defp status_key(%{daemon: :running, daemon_pid: pid, config: %{mode: mode}} = state)
       when is_pid(pid) and mode in [:ap, :client] do
    case state.scan.netdev do
      %{ifname: ifname} when is_binary(ifname) -> {pid, mode, ifname}
      _ -> nil
    end
  end

  defp status_key(_state), do: nil

  defp drop_status(state) do
    state = state |> cancel_status_timer() |> kill_status_read()
    for from <- state.status.waiters, do: GenServer.reply(from, :not_running)
    state = put_status(state, key: nil, waiters: [], link: nil, stations: nil)
    put_stall(state, cursor: nil, strikes: 0)
  end

  defp arm_status(state, ms) do
    state = cancel_status_timer(state)

    if is_integer(ms) and ms > 0 do
      token = make_ref()
      put_status(state, timer: {Process.send_after(self(), {:status_poll, token}, ms), token})
    else
      state
    end
  end

  defp cancel_status_timer(%{status: %{timer: {timer, _}}} = state) do
    Process.cancel_timer(timer)
    put_status(state, timer: nil)
  end

  defp cancel_status_timer(state), do: state

  # A read still running at the next tick is overdue (every command in it
  # has its own timeout): it is killed and a fresh one started.
  defp start_status_read(%{status: %{key: {_pid, mode, ifname} = key}} = state) do
    state = kill_status_read(state)
    opts = status_opts(state)
    fun = fn -> {key, StatusPoll.read(mode, ifname, opts)} end

    case safe(fn -> Task.Supervisor.async_nolink(state.task_supervisor, fun) end, :status) do
      %Task{ref: ref, pid: pid} -> put_status(state, task: %{ref: ref, pid: pid})
      _ -> status_failed(state)
    end
  end

  defp start_status_read(state), do: state

  defp kill_status_read(%{status: %{task: %{ref: ref, pid: pid}}} = state) do
    Process.demonitor(ref, [:flush])
    safe(fn -> Task.Supervisor.terminate_child(state.task_supervisor, pid) end, :terminate)
    put_status(state, task: nil)
  end

  defp kill_status_read(state), do: state

  defp status_opts(state) do
    [
      runner: Runner.resolve(kmod_opts(state)),
      daemon_opts: state.daemon_opts,
      cli_timeout_ms: state.status.cli_timeout_ms,
      dmesg: state.dmesg
    ]
  end

  # A read for another key (the daemon changed under it) is dropped.
  defp status_done(state, result) do
    before = payload(state)
    state = put_status(state, task: nil)

    state =
      case result do
        {key, %{mode: :ap, stations: stations}} when key == state.status.key ->
          put_status(state, stations: stations)

        {key, %{mode: :client, link: link}} when key == state.status.key ->
          put_status(state, link: link)

        :failed ->
          put_status(state, link: nil, stations: nil)

        _ ->
          state
      end

    state = check_stall(state, result)
    for from <- state.status.waiters, do: GenServer.reply(from, :ok)
    state = put_status(state, waiters: [])

    # A stall just detected, or a power-save re-apply now due, is acted on
    # by a pass.
    if state.status.stall.phase != :ok or power_retry_due?(state),
      do: converge(state, before),
      else: tap(state, &maybe_broadcast(&1, before))
  end

  defp power_retry_due?(%{daemon_pid: pid, status: %{link: link}} = state)
       when pid != nil and link != nil,
       do: match?({^pid, _}, state.checks.power_retry)

  defp power_retry_due?(_state), do: false

  # A read that could not even start is a failed read: what an earlier one
  # reported is no longer known.
  defp status_failed(state) do
    before = payload(state)
    state = put_status(state, link: nil, stations: nil)
    maybe_broadcast(state, before)
    state
  end

  defp put_status(state, changes),
    do: %{state | status: Map.merge(state.status, Map.new(changes))}

  # -- Stalls --

  # Only a read of the current daemon, with the radio meant to be up, is
  # judged; the first after each daemon start is the baseline.
  defp check_stall(
         %{status: %{key: key, stall: %{phase: :ok} = stall}} = state,
         {key, %{kernel_log: {:ok, log}}}
       )
       when key != nil do
    scan = Stall.scan(log, stall.cursor, state.scan.adapter)
    {verdict, strikes} = Stall.judge(scan.evidence, stall.strikes, stall.threshold)
    state = put_stall(state, cursor: scan.cursor, strikes: strikes)
    if verdict == :stall, do: stall_detected(state, scan.sample), else: state
  end

  defp check_stall(state, _result), do: state

  defp stall_detected(state, sample) do
    Logger.warning("HaLow: adapter stopped responding (kernel: #{String.slice(sample, 0, 160)})")
    request_reset(state)
  end

  # A reset against the budget: `:pending` (a pass starts it) or, with
  # `:stall_max_recoveries` resets in the window already, given up. A probe
  # that fails again after a reset lands here too, so it cannot loop.
  defp request_reset(state) do
    stall = state.status.stall
    now = state.now_fun.()
    recent = Enum.filter(stall.recoveries, &(now - &1 < stall.window_ms))

    if length(recent) >= stall.max_recoveries do
      Logger.error(
        "HaLow: #{length(recent)} adapter resets in #{div(stall.window_ms, 60_000)} min; " <>
          "giving up until replug/settings"
      )

      state |> cancel_deadline() |> put_stall(phase: :stalled, recoveries: recent)
    else
      put_stall(state, phase: :pending, recoveries: [now | recent])
    end
  end

  # The module out and the port cycled by a process outside this subtree
  # (see "Stalls"); the deadline runs from here.
  defp start_recovery(state, slot) do
    server = self()
    token = make_ref()
    kmod_opts = kmod_opts(state)
    usb_opts = [{:marker, port_marker(state)} | state.status.stall.usb_opts]

    fun = fn ->
      send(server, {:halow_port_reset, token, reset_port(slot, kmod_opts, usb_opts)})
    end

    case safe(fn -> Task.Supervisor.start_child(state.status.stall.supervisor, fun) end, :reset) do
      {:ok, pid} ->
        state =
          state
          |> put_stall(
            phase: :recovering,
            method: nil,
            cycle: %{token: token, ref: Process.monitor(pid), slot: slot}
          )
          |> arm_deadline()

        %{state | daemon: :stopped}

      # Failed like a reset that ran: given up, never retried by the very
      # pass that `reset_done/2` runs (a `:pending` phase would re-enter here).
      other ->
        reset_done(put_stall(state, phase: :recovering), slot, {:error, {:start, other}})
    end
  end

  # Unloading is best effort: the port power cycle is what resets the chip.
  defp reset_port(slot, kmod_opts, usb_opts) do
    if Probe.module_loaded?(Keyword.take(kmod_opts, [:sys_root])) do
      with {:error, reason} <- Kmod.unload(kmod_opts),
           do: Logger.warning("HaLow: rmmod before the adapter reset failed: #{inspect(reason)}")
    end

    UsbPort.power_cycle(slot, usb_opts)
  end

  # A reset that was superseded (settings change, give-up) changes nothing
  # but the pass it triggers.
  defp reset_done(state, slot, result) do
    before = payload(state)

    state =
      case {state.status.stall.phase, result} do
        {:recovering, {:ok, method}} ->
          put_stall(state, method: method)

        {:recovering, {:error, reason}} ->
          Logger.error(
            "HaLow: adapter reset failed (#{inspect(reason)}); giving up until replug/settings"
          )

          state |> cancel_deadline() |> put_stall(phase: :stalled)

        _ ->
          cancel_deadline(state)
      end

    # The adapter's own disappearance is absorbed here, so the next scan
    # does not read it as a replug; nor its coming back, if it is still away.
    adapter = scan(state).adapter
    state = %{state | scan: state.scan |> Map.put(:adapter, adapter) |> Map.delete(:removed?)}

    # Found in another slot: moved there during the reset, a replug.
    state =
      case adapter do
        nil -> put_stall(state, away: {slot, state.now_fun.()})
        ^slot -> put_stall(state, away: nil)
        _moved -> reset_stall(state)
      end

    converge(sweep_port(state), before)
  end

  defp port_marker(state), do: Path.join(Daemon.run_dir(state.daemon_opts), "usb_port_reset")

  # A port a reset switched off and never back on (its process killed, a
  # previous server's reset): switch it on. Never while a reset runs.
  defp sweep_port(%{status: %{stall: %{cycle: nil}}} = state) do
    case UsbPort.restore(port_marker(state), state.status.stall.usb_opts) do
      {:ok, attr} ->
        Logger.warning("HaLow: switched #{attr} back on after an interrupted reset")

      {:error, reason} ->
        Logger.error("HaLow: cannot restore a reset USB port: #{inspect(reason)}")

      :none ->
        :ok
    end

    state
  end

  defp sweep_port(state), do: state

  # The daemon runs again after a reset.
  defp recovered(%{status: %{stall: %{phase: :recovering} = stall}} = state) do
    how = if stall.method == :authorized, do: " (USB re-authorization fallback)", else: ""
    Logger.info("HaLow: adapter recovered after a reset#{how}")
    state |> cancel_deadline() |> put_stall(phase: :ok)
  end

  defp recovered(state), do: state

  # A settings change, or a replug that is not the server's own reset. A
  # reset in flight keeps (or regains) its deadline, so one that hangs is
  # still reported.
  defp reset_stall(state) do
    state = put_stall(state, phase: :ok, recoveries: [], strikes: 0, away: nil)

    case state.status.stall do
      %{cycle: nil} -> cancel_deadline(state)
      %{deadline: nil} -> arm_deadline(state)
      _ -> state
    end
  end

  # The adapter leaving and coming back under the server's own reset is
  # not a replug.
  defp replug_stall(%{status: %{stall: %{phase: :recovering}}} = state, _slot), do: state

  defp replug_stall(%{status: %{stall: %{cycle: cycle}}} = state, _slot) when cycle != nil,
    do: state

  # Back where the last reset left it off the bus: that reset's own late
  # re-enumeration. Plugged in anywhere else, it is a replug.
  defp replug_stall(%{status: %{stall: %{away: {slot, at}}}} = state, slot) do
    if state.now_fun.() - at < @away_ms,
      do: put_stall(state, away: nil),
      else: reset_stall(state)
  end

  defp replug_stall(state, _slot), do: reset_stall(state)

  defp arm_deadline(state) do
    state = cancel_deadline(state)
    token = make_ref()

    timer =
      Process.send_after(self(), {:recovery_deadline, token}, state.status.stall.deadline_ms)

    put_stall(state, deadline: {timer, token})
  end

  defp cancel_deadline(%{status: %{stall: %{deadline: {timer, _}}}} = state) do
    Process.cancel_timer(timer)
    put_stall(state, deadline: nil)
  end

  defp cancel_deadline(state), do: state

  defp put_stall(state, changes),
    do: put_status(state, stall: Map.merge(state.status.stall, Map.new(changes)))

  defp radio(:ok), do: :ok
  defp radio(:stalled), do: {:error, :stalled}
  defp radio(_pending_or_recovering), do: :recovering

  # -- Payload --

  defp payload(state) do
    view =
      if state.config,
        do: view(state.config),
        else: %{mode: :off, country: nil, ap: %{}, client: %{}}

    netdev = state.scan.netdev

    %{
      supported?: state.supported?,
      present?: state.scan.adapter != nil,
      slot_sub: state.scan.adapter,
      ifname: netdev && netdev.ifname,
      mac: netdev && netdev.mac,
      module: if(state.scan.module_loaded?, do: {:loaded, state.scan.country}, else: :unloaded),
      failsafe?: state.checks.failsafe == true,
      mode: view.mode,
      daemon: state.daemon,
      regdom_flapping?: state.regdom.flap.flapping?,
      radio: radio(state.status.stall.phase),
      network: state.network,
      ap: ap_payload(view, state.status.stations),
      client: client_payload(view, state.net.client_ip, state.status.link),
      last_log: state.log.last
    }
  end

  defp ap_payload(%{mode: :ap, country: country, ap: ap}, stations) do
    %{
      ssid: ap.ssid,
      channel: ap.channel,
      op_class: Channels.op_class(country, ap.width_mhz),
      width_mhz: ap.width_mhz,
      freq_mhz: Channels.center_freq_mhz(country, ap.channel),
      # nil until a status read succeeds (unlike [] for "none connected").
      stations: stations
    }
  end

  defp ap_payload(_view, _stations), do: nil

  # `ip`: VintageNet's address while DHCP runs, else the supplicant's.
  defp client_payload(%{mode: :client, client: client}, ip, link) do
    link = link || %{state: nil, bssid: nil, rssi: nil, ip: nil}

    %{
      ssid: client.ssid,
      state: link.state,
      bssid: link.bssid,
      rssi: link.rssi,
      ip: ip || link.ip
    }
  end

  defp client_payload(_view, _ip, _link), do: nil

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
