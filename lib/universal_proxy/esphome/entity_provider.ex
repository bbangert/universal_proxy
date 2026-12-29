defmodule UniversalProxy.ESPHome.EntityProvider do
  @moduledoc """
  Advertises Universal Proxy's own diagnostic/identity sensors plus
  Factory-reset and Reboot config buttons to Home Assistant over the
  ESPHome Native API (`Espex.EntityProvider` behaviour).

  A single poll timer (default 30 s) reads every source each tick and
  `Espex.push_state/2`s only the values that changed since the last tick
  (push is a silent no-op when no client is subscribed). Entity advertisements
  are frozen per-connection at accept time, so the set is static for the
  life of a connection; a reconnect picks up changes (e.g. a target that
  gains Bluetooth).

  ## Bluetooth gating

  The four BLE entities are advertised only when
  `UniversalProxy.Bluetooth.supported?()` is true. On non-BT targets the
  BT subtree doesn't exist, so advertising them would leave permanently
  unavailable entities and risk crashing the source reads.

  ## Missing state

  Numeric/text values that are unavailable (e.g. Wi-Fi RSSI on an
  Ethernet-only device, or a source that's momentarily down) are sent
  with `missing_state: true` rather than a bogus `0`, so HA shows them as
  unavailable.

  ## TV display mode select

  With the TV UI on (`UniversalProxy.Display.ui?/0`) a "TV display mode"
  select (`UniversalProxy.Display.Mode`) is advertised as a primary
  control. Its state follows `UniversalProxy.Display.mode/0`, pushed as
  soon as `UniversalProxy.Display.topic/0` reports a change rather than on
  the poll tick; a command is checked against the frozen options before
  it reaches `UniversalProxy.Display.set_mode/1`. With the UI off it is
  neither advertised nor polled, and commands for it are ignored.

  ## LED stream receiver switch

  On Bluetooth targets (where the LED stream runs) an "LED stream
  receiver" config switch reads and writes the stored `enabled?` setting
  (`UniversalProxy.LedStream.Store`), which starts and stops the UDP
  receivers. Its state is pushed as soon as the Store broadcasts a
  settings change (from here, the UI or anywhere else) rather than on the
  poll tick. While the Store can't be read the switch reports
  `missing_state` (HA shows it unavailable) and is read again on a
  backoff (1 s doubling to 30 s) until it can be: the Store starts after
  this provider and announces only writes. A command it couldn't write
  is logged and the switch's real state pushed again. It is privileged:
  it opens unauthenticated UDP listeners.

  ## Tuya mesh entities

  On Bluetooth targets the mesh's bulbs and groups are advertised too, as
  ESPHome sub-devices with entities (`UniversalProxy.TuyaMesh.Entities`),
  after the static ones. `UniversalProxy.ESPHome.EntityProvider.MeshSync`
  keeps that set current and Espex and Home Assistant in step with it
  (update the sub-devices, then reconnect HA, retried until both worked);
  this provider holds its state, forwards it the messages it doesn't
  handle itself, and adds its keys to the command lookup.
  `ESPHome.Supervisor` starts Espex with its sub-devices (`mesh_devices/0`),
  so a restarted Espex agrees with these entities. Mesh light commands go
  to `UniversalProxy.TuyaMesh.Commander` (a cast: this loop never waits on
  the mesh), with the light's `device_id` and the mesh settings.

  ## Testability

  Every data source is an injectable 0-arity fun (mirroring the
  `devices_fun`/`connections_fun` idiom in `Bluetooth.Stats`). The pure
  functions (`advertisements/2`, `read_values/2`, `state_responses/3`,
  `changed/2`) are unit-testable without starting the GenServer.
  """

  @behaviour Espex.EntityProvider
  use GenServer

  require Logger

  alias Espex.Proto

  alias UniversalProxy.{Audio, Bluetooth, Display, FirmwareUpdate, System}
  alias UniversalProxy.Bluetooth.{RadioMonitor, Stats}
  alias UniversalProxy.Display.Mode
  alias UniversalProxy.ESPHome.Clients
  alias UniversalProxy.ESPHome.EntityProvider.{MeshSync, Publication}
  alias UniversalProxy.FirmwareUpdate.ConfigStore
  alias UniversalProxy.LedStream.Store, as: LedStreamStore
  alias UniversalProxy.TuyaMesh
  alias UniversalProxy.TuyaMesh.{Commander, Entities, Store}
  alias UniversalProxy.USB.Command, as: USBCommand

  @mesh_opts [
    debounce_ms: :mesh_debounce_ms,
    retry_ms: :mesh_retry_ms,
    check_ms: :mesh_check_ms,
    defer_ms: :mesh_defer_ms,
    pubsub: :pubsub,
    update_device_config: :update_device_config,
    disconnect_clients: :disconnect_clients,
    espex_devices: :espex_devices,
    push: :mesh_push
  ]

  @default_tick_ms 30_000

  # The LED stream switch is read again while it can't be (the Store not
  # up yet at boot, or down), backing off to this.
  @led_retry_ms 1_000
  @max_led_retry_ms 30_000

  # Updater phases that mean "an install is running" for HA's progress bar.
  @in_progress_phases [:downloading, :installing]

  # `release_summary` is free-form in the proto, but the release body is
  # unbounded (GitHub auto-generated notes run to several KB) and it rides
  # every progress push. Cap it so a chatty install doesn't spam large frames.
  @summary_limit 1_500

  # ── Entity specifications ───────────────────────────────────────────
  # `key` (fixed32) is derived from `object_id` via crc32 so it is stable
  # across reboots (HA's unique_id dedupe requirement). `bt: true` marks
  # entities that are only advertised on Bluetooth-capable targets.

  @specs [
    # numeric sensors
    %{
      object_id: "cpu_temperature",
      type: :sensor,
      name: "CPU Temperature",
      device_class: "temperature",
      unit: "°C",
      decimals: 1
    },
    %{object_id: "memory_used", type: :sensor, name: "Memory Used", unit: "%", decimals: 0},
    %{object_id: "load_1min", type: :sensor, name: "Load (1 min)", decimals: 2},
    %{
      object_id: "data_storage_used",
      type: :sensor,
      name: "Data Storage Used",
      unit: "%",
      decimals: 0
    },
    %{
      object_id: "uptime",
      type: :sensor,
      name: "Uptime",
      device_class: "timestamp",
      decimals: 0,
      state_class: :STATE_CLASS_NONE
    },
    %{
      object_id: "wifi_signal",
      type: :sensor,
      name: "Wi-Fi Signal",
      device_class: "signal_strength",
      unit: "dBm",
      decimals: 0
    },
    %{object_id: "api_clients", type: :sensor, name: "Connected API Clients", decimals: 0},
    %{
      object_id: "ble_devices_15m",
      type: :sensor,
      name: "BLE Devices (15 min)",
      decimals: 0,
      bt: true
    },
    %{
      object_id: "ble_ads_per_sec",
      type: :sensor,
      name: "BLE Advertisements/s",
      unit: "1/s",
      decimals: 0,
      bt: true
    },
    %{
      object_id: "gatt_connections",
      type: :sensor,
      name: "Active GATT Connections",
      decimals: 0,
      bt: true
    },
    %{
      object_id: "audio_outputs_active",
      type: :sensor,
      name: "Active Audio Outputs",
      decimals: 0
    },
    # text sensors
    %{object_id: "firmware_version", type: :text_sensor, name: "Firmware Version"},
    %{object_id: "board_target", type: :text_sensor, name: "Board / Target"},
    %{object_id: "network_type", type: :text_sensor, name: "Network Type"},
    %{object_id: "ip_address", type: :text_sensor, name: "IP Address"},
    %{object_id: "wifi_ssid", type: :text_sensor, name: "Wi-Fi SSID"},
    # binary sensors
    %{
      object_id: "bluetooth_powered",
      type: :binary_sensor,
      name: "Bluetooth Adapter Powered",
      device_class: "connectivity",
      bt: true
    },
    %{
      object_id: "audio_streaming",
      type: :binary_sensor,
      name: "Audio Streaming",
      device_class: "running"
    },
    # config buttons
    %{
      object_id: "factory_reset",
      type: :button,
      name: "Factory Reset",
      category: :ENTITY_CATEGORY_CONFIG,
      disabled_by_default: true
    },
    %{
      object_id: "reboot",
      type: :button,
      name: "Reboot",
      category: :ENTITY_CATEGORY_CONFIG
    },
    # firmware update — renders in HA as a native `update.` entity with an
    # Install button, release notes and a progress bar, and feeds the
    # Settings → Updates panel.
    %{
      object_id: "firmware_update",
      type: :update,
      name: "Firmware Update",
      device_class: "firmware",
      category: :ENTITY_CATEGORY_CONFIG
    },
    # TV UI mode on the HDMI output (`display: true`: only while the TV UI
    # is on). object_id, name and options are frozen once HA adopts it.
    %{
      object_id: Mode.object_id(),
      type: :select,
      name: Mode.name(),
      options: Mode.options(),
      icon: "mdi:television",
      category: :ENTITY_CATEGORY_NONE,
      display: true
    },
    # Whether the LED stream's UDP receivers run (`LedStream.Store`).
    %{
      object_id: "led_stream_receiver",
      type: :switch,
      name: "LED stream receiver",
      icon: "mdi:led-strip-variant",
      category: :ENTITY_CATEGORY_CONFIG,
      bt: true
    }
  ]

  # ── Public API ──────────────────────────────────────────────────────

  @doc false
  @spec specs() :: [map()]
  def specs, do: @specs

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  # ── EntityProvider callbacks ────────────────────────────────────────

  # `:defer` while the Tuya mesh is unknown (MeshSync, "Never no mesh from
  # not knowing"): exiting here, in the connection's accept, refuses the
  # connection, so HA retries instead of deleting the mesh's entities.
  @impl Espex.EntityProvider
  def list_entities do
    case GenServer.call(__MODULE__, :list_entities) do
      :defer ->
        exit({:shutdown, :tuya_mesh_unknown})

      entities ->
        # Espex registers the accepting connection before reading config.
        # A refresh between that read and our reply invalidates the accept.
        receive do
          {:espex_disconnect, _} -> exit({:shutdown, :inventory_changed})
        after
          0 -> entities
        end
    end
  end

  @impl Espex.EntityProvider
  def initial_states, do: GenServer.call(__MODULE__, :initial_states)

  @impl Espex.EntityProvider
  def handle_command(command), do: GenServer.cast(__MODULE__, {:command, command})

  @doc """
  The Tuya mesh sub-devices the advertised entities belong to, `{:ok,
  devices}`; `{:error, :unknown}` while the mesh couldn't be read yet, and
  `:error` when this provider isn't running.
  """
  @spec mesh_devices(GenServer.server()) ::
          {:ok, [Espex.DeviceConfig.Device.t()]} | {:error, :unknown} | :error
  def mesh_devices(server \\ __MODULE__) do
    GenServer.call(server, :mesh_devices)
  catch
    :exit, _reason -> :error
  end

  # Entities whose commands can reboot, wipe or reflash the device, or
  # open unauthenticated listeners.
  @privileged_object_ids ~w(firmware_update factory_reset reboot led_stream_receiver)

  @doc """
  Command entry point that also gets the connection's security context.

  Espex prefers this over `handle_command/1` when exported. On a keyless
  server every connection is anonymous — the ESPHome protocol answers
  `AuthenticationRequest` unconditionally, so a Noise session is the only
  real credential — which means anything on the LAN can drive entity
  commands until Home Assistant provisions a PSK.

  That's tolerable for the diagnostic entities, which is why the whole
  surface isn't simply closed: the keyless window is how HA adopts the
  device in the first place. It isn't tolerable for Factory Reset, Reboot
  or Firmware Update, nor for the LED stream receiver switch (it opens
  unauthenticated UDP listeners), so **every** command on those entities
  is refused unless the connection is encrypted.

  Note that includes the update entity's Check, not just Install — the
  gate is per-entity, not per-command. That is deliberate: Check reaches
  `FirmwareUpdate.check/0`, which makes an outbound GitHub request with no
  debounce, so leaving it open would let an unauthenticated client drive
  the API into its secondary rate limits. Nothing legitimate is lost:
  the keyless window is pre-adoption, HA refreshes over an encrypted
  connection once it has provisioned a PSK, and the 24 h poller checks
  regardless.

  Refusals return `:ok`: the protocol has no "denied" reply for a command,
  and reporting an error would only surface as an adapter failure in the
  server's logs. The warning is the audit trail.
  """
  @impl Espex.EntityProvider
  def handle_command(command, context), do: handle_command(command, context, __MODULE__)

  @doc false
  # `handle_command/2` against the provider `server` (tests).
  @spec handle_command(struct(), map(), GenServer.server()) :: :ok
  def handle_command(%{__struct__: kind, device_id: id} = command, context, server)
      when kind in [Proto.SwitchCommandRequest, Proto.NumberCommandRequest] and id != 0 do
    GenServer.cast(server, {:usb_command, command, match?(%{encrypted?: true}, context)})
  end

  def handle_command(command, %{encrypted?: false} = _context, server) do
    case privileged_object_id(command) do
      nil ->
        GenServer.cast(server, {:command, command})

      object_id ->
        Logger.warning(
          "EntityProvider: refusing #{object_id} command from an unencrypted client — " <>
            "provision API encryption in Home Assistant to enable it"
        )

        :ok
    end
  end

  def handle_command(command, _context, server), do: GenServer.cast(server, {:command, command})

  @doc false
  @spec privileged_object_id(struct()) :: String.t() | nil
  def privileged_object_id(%{key: key}) do
    object_id = Map.get(key_lookup(), key)
    if object_id in @privileged_object_ids, do: object_id
  end

  def privileged_object_id(_command), do: nil

  # ── GenServer callbacks ─────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    supported? = Keyword.get(opts, :supported?, default_supported?())
    display? = Keyword.get(opts, :display?, Display.ui?())
    subscribe? = Keyword.get(opts, :subscribe, true)
    pubsub = Keyword.get(opts, :pubsub, UniversalProxy.PubSub)
    sources = build_sources(opts)

    # With the mesh, MeshSync holds the subscriptions through PubSub
    # restarts (the firmware-progress and display ones too, when they are on
    # the same PubSub). A subscription links this process to the registry,
    # whose restart would otherwise kill it, and Espex with it.
    if supported? and subscribe?, do: Process.flag(:trap_exit, true)

    {extra_topics, direct} =
      event_topics(supported? and subscribe?, subscribe?, supported?, display?, pubsub)

    state = %{
      server: Keyword.get(opts, :server, Espex.Server),
      tick_ms: Keyword.get(opts, :tick_ms, @default_tick_ms),
      supported?: supported?,
      display?: display?,
      sources: sources,
      keys: key_lookup(),
      last: %{},
      mesh: mesh_sync(opts, supported?, sources, extra_topics),
      mesh_command: Keyword.get(opts, :mesh_command, &Commander.command/1),
      # {token, delay_ms} while the LED stream switch is being read again.
      led_retry: nil
    }

    # Firmware-update progress and the TV display mode are event-driven, not
    # poll-driven: a 30 s tick would render HA's progress bar useless during
    # an install. Subscribing is best-effort — PubSub may not be up yet during
    # a supervised restart, and the poll tick still backstops the entities.
    Enum.each(direct, &subscribe_events/1)

    # Before any client can connect (Espex starts after this provider), and
    # without telling Espex: it is started with these sub-devices.
    state = put_mesh(state, MeshSync.start(state.mesh))

    # Seed `last` once at startup (before any client can connect) so
    # `initial_states/0` answers instantly off the connection-accept path
    # rather than reading every source synchronously inside that call.
    if Keyword.get(opts, :poll, true) do
      {:ok, state, {:continue, :poll}}
    else
      {:ok, state}
    end
  end

  @impl GenServer
  def handle_continue(:poll, state) do
    # Seed `last` WITHOUT pushing: at boot there are no subscribers yet and,
    # because this provider starts before Espex (rest_for_one), the Espex
    # registry may not exist — pushing would raise. The first scheduled tick
    # does the first real diff-push once Espex is up.
    new_state = watch_led_stream(%{state | last: read_all(state)})
    schedule(new_state.tick_ms)
    {:noreply, new_state}
  end

  @impl GenServer
  def handle_call(:list_entities, _from, %{mesh: %{pending: pending}} = state)
      when not is_nil(pending), do: {:reply, :defer, state}

  def handle_call(:list_entities, _from, state) do
    defer_usb =
      not state.mesh.usb_known and
        Elixir.System.monotonic_time(:millisecond) < state.mesh.defer_until

    case if(defer_usb, do: :defer, else: MeshSync.advertisements(state.mesh)) do
      :defer ->
        Logger.info("EntityProvider: Tuya mesh not read yet; refusing a connection")
        {:reply, :defer, state}

      mesh ->
        {:reply,
         advertisements(@specs, state.supported?, state.display?) ++ mesh ++ state.mesh.usb.ads,
         state}
    end
  end

  # Returns the last-polled values (seeded at startup) — no source reads on
  # the connection-accept path. Values may be up to one tick stale.
  def handle_call(:initial_states, _from, state) do
    {:reply,
     state_responses(@specs, state.last, state.supported?, state.display?) ++
       MeshSync.state_responses(state.mesh) ++ state.mesh.usb.states, state}
  end

  def handle_call(:mesh_devices, _from, state), do: {:reply, MeshSync.devices(state.mesh), state}

  # Exposed for tests that drive a tick deterministically (no reschedule).
  def handle_call(:poll_now, _from, state) do
    new_state = do_poll(state)
    {:reply, new_state.last, new_state}
  end

  @impl GenServer
  def handle_info(:poll, state) do
    new_state = do_poll(state)
    schedule(new_state.tick_ms)
    {:noreply, new_state}
  end

  # Live install progress. Re-read only the update entity (not every source)
  # and push when it actually changed, so HA's progress bar tracks the flash
  # instead of waiting for the next 30 s tick.
  def handle_info({:fw_update_progress, payload}, state) do
    # Mid-flash the Updater blocks its entire loop, so re-reading here would
    # park this provider for the full call timeout AND come back with
    # `pct: nil` — discarding the very percentage the event carries, which
    # is the whole reason we subscribe. Merge the payload instead, and only
    # re-read once it reports idle (where a freshly fetched release, and so
    # a new latest_version/notes, becomes visible). Same shape as the
    # LiveView handler in UniversalProxyWeb.SystemLive.
    value =
      if Map.get(payload, :phase) == :idle do
        read_update_value(state.sources)
      else
        apply_progress(Map.get(state.last, "firmware_update"), payload)
      end

    if Map.get(state.last, "firmware_update", :__unset__) == value do
      {:noreply, state}
    else
      case state_response_for(spec_for("firmware_update"), value) do
        nil -> :ok
        struct -> push(state.server, struct)
      end

      {:noreply, %{state | last: Map.put(state.last, "firmware_update", value)}}
    end
  end

  # TV display mode changes (remote, HA, persisted mode at boot): push the
  # select now instead of on the next tick.
  def handle_info({:display_mode, mode}, %{display?: true} = state) do
    {:noreply, push_value(state, Mode.object_id(), display_option(mode))}
  end

  # The LED stream settings changed (here, the UI, anywhere): push the
  # receiver switch now instead of on the next tick.
  def handle_info({:led_stream_store, :settings_changed}, %{supported?: true} = state),
    do: {:noreply, refresh_led_stream(state)}

  def handle_info({:led_stream_retry, token}, %{led_retry: {token, delay}} = state) do
    state = refresh_led_stream(%{state | led_retry: nil})

    if Map.get(state.last, "led_stream_receiver") == nil,
      do: {:noreply, arm_led_retry(state, min(delay * 2, @max_led_retry_ms))},
      else: {:noreply, state}
  end

  def handle_info({:led_stream_retry, _stale}, state), do: {:noreply, state}

  def handle_info({:usb_observe, key}, state) do
    republish_usb(state, key)
    if pid = Process.whereis(UniversalProxy.USB.Watcher), do: send(pid, :refresh)
    {:noreply, state}
  end

  def handle_info(msg, state) do
    case MeshSync.handle_info(msg, state.mesh) do
      {:ok, mesh} -> {:noreply, put_mesh(state, mesh)}
      :unhandled -> {:noreply, state}
    end
  end

  # Read every source, push only changed values, and return the new state.
  defp republish_usb(state, key) do
    for %{key: ^key} = response <- state.mesh.usb.states,
        do: state.mesh.push.(state.server, response)
  end

  defp do_poll(state) do
    values = read_all(state)

    for {object_id, value} <- changed(state.last, values) do
      case state_response_for(spec_for(object_id), value) do
        nil -> :ok
        struct -> push(state.server, struct)
      end
    end

    watch_led_stream(%{state | last: values})
  end

  defp read_all(state) do
    values = read_values(state.sources, state.supported?, state.last)

    if state.display?,
      do: Map.put(values, Mode.object_id(), read_display_mode(state.sources)),
      else: values
  end

  # Pushes one entity's value if it changed, and remembers it.
  defp push_value(state, object_id, value) do
    if Map.get(state.last, object_id, :__unset__) == value do
      state
    else
      case state_response_for(spec_for(object_id), value) do
        nil -> :ok
        struct -> push(state.server, struct)
      end

      %{state | last: Map.put(state.last, object_id, value)}
    end
  end

  # Tolerate the Espex registry being momentarily unavailable (e.g. during a
  # supervised restart) — `Registry.dispatch` raises if the registry isn't
  # started, and a failed push must never crash the poll loop.
  defp push(server, struct) do
    Espex.push_state(server, struct)
  rescue
    ArgumentError -> :ok
  end

  @impl GenServer
  def handle_cast({:usb_command, request, encrypted}, state) do
    controls = Map.get(state.mesh.usb, :controls, %{})

    case USBCommand.authorize(request, encrypted, controls) do
      {:ok, command} ->
        provider = self()

        Task.Supervisor.start_child(UniversalProxy.TaskSupervisor, fn ->
          USBCommand.execute(command)
          send(provider, {:usb_observe, request.key})
        end)

      :denied ->
        republish_usb(state, request.key)
    end

    {:noreply, state}
  end

  def handle_cast({:command, %Proto.ButtonCommandRequest{key: key}}, state) do
    case Map.get(state.keys, key) do
      "factory_reset" -> System.factory_reset()
      "reboot" -> System.reboot()
      other -> Logger.info("EntityProvider: ignoring button command for key #{inspect(other)}")
    end

    {:noreply, state}
  end

  # HA's update card maps Install -> UPDATE and its refresh -> CHECK. Both
  # return {:error, :host_mode} off-device; log rather than crash the provider.
  def handle_cast({:command, %Proto.UpdateCommandRequest{key: key, command: cmd}}, state) do
    case {Map.get(state.keys, key), cmd} do
      {"firmware_update", :UPDATE_COMMAND_UPDATE} -> run_fw(state, :fw_install, "install")
      {"firmware_update", :UPDATE_COMMAND_CHECK} -> run_fw(state, :fw_check, "check")
      other -> Logger.info("EntityProvider: ignoring update command #{inspect(other)}")
    end

    {:noreply, state}
  end

  def handle_cast({:command, %Proto.LightCommandRequest{key: key} = request}, state) do
    case Map.get(state.keys, key) do
      {:tuya_mesh, {kind, id, :light}} when kind in [:bulb, :group] ->
        mesh_light_command(state, {kind, id}, request)

      other ->
        Logger.debug("EntityProvider: ignoring light command for key #{inspect(other)}")
    end

    {:noreply, state}
  end

  def handle_cast({:command, %Proto.SelectCommandRequest{key: key, state: option}}, state) do
    object_id = Mode.object_id()

    case Map.get(state.keys, key) do
      ^object_id when state.display? ->
        {:noreply, set_display_mode(state, option)}

      other ->
        Logger.debug("EntityProvider: ignoring select command for key #{inspect(other)}")
        {:noreply, state}
    end
  end

  def handle_cast({:command, %Proto.SwitchCommandRequest{key: key, state: on?}}, state) do
    case Map.get(state.keys, key) do
      "led_stream_receiver" when state.supported? ->
        {:noreply, set_led_stream(state, on?)}

      other ->
        Logger.debug("EntityProvider: ignoring switch command for key #{inspect(other)}")
        {:noreply, state}
    end
  end

  def handle_cast({:command, other}, state) do
    Logger.debug("EntityProvider: ignoring unknown command #{inspect(other)}")
    {:noreply, state}
  end

  def handle_cast(other, state) do
    Logger.debug("EntityProvider: ignoring unexpected cast #{inspect(other)}")
    {:noreply, state}
  end

  # ── TV display mode ─────────────────────────────────────────────────

  # espex doesn't check a select command against the advertised options.
  # Echo the mode that holds afterwards, so HA always ends up showing the
  # real one (the PubSub push that follows is then a no-op).
  defp set_display_mode(state, option) do
    if option in Mode.options() do
      case safe(fn -> state.sources.display_set_mode.(option) end, {:error, :unavailable}) do
        :ok -> :ok
        error -> Logger.info("EntityProvider: TV display mode not set: #{inspect(error)}")
      end
    else
      Logger.warning("EntityProvider: ignoring invalid TV display mode #{inspect(option)}")
    end

    push_value(state, Mode.object_id(), read_display_mode(state.sources))
  end

  defp read_display_mode(sources), do: display_option(safe(sources.display_mode, nil))

  defp display_option(mode) do
    case Mode.parse(mode) do
      {:ok, mode} -> Mode.to_option(mode)
      :error -> nil
    end
  end

  # ── LED stream receiver ─────────────────────────────────────────────

  # Echoes the setting that holds afterwards, as the select does: the
  # Store's broadcast that follows a write is then a no-op.
  defp set_led_stream(state, on?) do
    case safe(fn -> state.sources.led_stream_set_enabled.(on?) end, {:error, :unavailable}) do
      :ok -> :ok
      error -> Logger.warning("EntityProvider: LED stream receiver not set: #{inspect(error)}")
    end

    refresh_led_stream(state)
  end

  defp refresh_led_stream(state) do
    state
    |> push_value("led_stream_receiver", read_led_stream(state.sources))
    |> watch_led_stream()
  end

  # While the switch can't be read (missing state), it is read again on a
  # backoff until it can: the Store notices only writes, so nothing else
  # would announce it coming up (at boot it starts after this provider).
  defp watch_led_stream(%{supported?: false} = state), do: state

  defp watch_led_stream(state) do
    case {Map.get(state.last, "led_stream_receiver"), state.led_retry} do
      {nil, nil} -> arm_led_retry(state, @led_retry_ms)
      {nil, _armed} -> state
      {_value, _retry} -> %{state | led_retry: nil}
    end
  end

  defp arm_led_retry(state, delay) do
    token = make_ref()
    Process.send_after(self(), {:led_stream_retry, token}, delay)
    %{state | led_retry: {token, delay}}
  end

  # `nil` (missing state) while the Store can't be read: never the default.
  defp read_led_stream(sources) do
    case safe(sources.led_stream_settings, {:error, :unavailable}) do
      {:ok, %{enabled?: enabled?}} when is_boolean(enabled?) -> enabled?
      _unreadable -> nil
    end
  end

  # ── Tuya mesh ───────────────────────────────────────────────────────

  @doc false
  # `Entities.build/3` options: mesh keys must not collide with ours.
  @spec mesh_build_opts() :: keyword()
  def mesh_build_opts,
    do: [
      reserved_keys: Map.keys(key_lookup()),
      on_collision: Application.get_env(:universal_proxy, :tuya_entity_collisions, :skip)
    ]

  # MeshSync option ← this provider's option.
  defp mesh_sync(opts, supported?, sources, extra_topics) do
    passed = for {key, opt} <- @mesh_opts, Keyword.has_key?(opts, opt), do: {key, opts[opt]}

    MeshSync.new(
      passed ++
        [
          usb_source:
            Keyword.get(
              opts,
              :usb_source,
              if(Keyword.get(opts, :name, __MODULE__) == __MODULE__, do: &Publication.snapshot/0)
            ),
          enabled?: supported?,
          subscribe?: Keyword.get(opts, :subscribe, true),
          extra_topics: extra_topics,
          server: Keyword.get(opts, :server, Espex.Server),
          sources:
            Map.take(sources, [
              :mesh_role,
              :mesh_inventory,
              :mesh_settings,
              :mesh_status,
              :mesh_device_ids,
              :mesh_light_states,
              :mesh_time_synced
            ])
        ] ++ mesh_build_opts()
    )
  end

  # Handed to the Commander, which sends it off this loop. A key outlives
  # its light (a new mesh reuses local group ids), so a request naming
  # another sub-device than the current entity's is for a light that is
  # gone; only the default 0 takes the current one.
  defp mesh_light_command(state, target, request) do
    case {MeshSync.entity(state.mesh, request.key), request.device_id} do
      {%{device_id: id}, requested} when requested in [0, id] ->
        route_light_command(state, target, request, id)

      {nil, requested} when requested != 0 ->
        route_light_command(state, target, request, requested)

      {_entity, requested} ->
        Logger.debug(
          "EntityProvider: Tuya mesh light command for sub-device #{requested} " <>
            "doesn't match #{inspect(target)}; dropped"
        )
    end
  end

  defp route_light_command(state, target, request, device_id) do
    state.mesh_command.(%{
      target: target,
      key: request.key,
      device_id: device_id,
      settings: MeshSync.settings(state.mesh),
      request: request
    })
  end

  defp put_mesh(state, mesh) do
    mesh_keys = Map.new(MeshSync.keys(mesh), fn {key, target} -> {key, {:tuya_mesh, target}} end)
    %{state | mesh: mesh, keys: Map.merge(mesh_keys, key_lookup())}
  end

  # Run the firmware command off this process. `install_latest/0` is a call
  # into a loop that deliberately blocks for the whole flash, so running it
  # inline would park the provider (and every other entity's state pushes)
  # for the full call timeout. Task.Supervisor per the project convention —
  # never bare Task.start — so a failure is supervised and visible.
  defp run_fw(state, source_key, label) do
    fun = Map.fetch!(state.sources, source_key)
    runner = Map.get(state.sources, :task_runner, &default_task_runner/1)

    runner.(fn ->
      case fun.() do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.info("EntityProvider: firmware #{label} rejected: #{inspect(reason)}")
      end
    end)
  end

  defp default_task_runner(fun) do
    Task.Supervisor.start_child(UniversalProxy.TaskSupervisor, fun)
  end

  # ── Pure: advertisements ────────────────────────────────────────────

  @doc """
  Build the `ListEntities*Response` advertisement structs for all specs,
  dropping Bluetooth entities when `supported?` is false and the TV UI's
  entities when `display?` is false.
  """
  @spec advertisements([map()], boolean(), boolean()) :: [struct()]
  def advertisements(specs, supported?, display? \\ false) do
    specs
    |> visible(supported?, display?)
    |> Enum.map(&advertisement/1)
  end

  defp advertisement(%{type: :sensor} = s) do
    %Proto.ListEntitiesSensorResponse{
      object_id: s.object_id,
      key: key_for(s.object_id),
      name: s.name,
      unit_of_measurement: Map.get(s, :unit, ""),
      accuracy_decimals: Map.get(s, :decimals, 0),
      device_class: Map.get(s, :device_class, ""),
      state_class: Map.get(s, :state_class, :STATE_CLASS_MEASUREMENT),
      entity_category: Map.get(s, :category, :ENTITY_CATEGORY_DIAGNOSTIC),
      disabled_by_default: Map.get(s, :disabled_by_default, false)
    }
  end

  defp advertisement(%{type: :text_sensor} = s) do
    %Proto.ListEntitiesTextSensorResponse{
      object_id: s.object_id,
      key: key_for(s.object_id),
      name: s.name,
      entity_category: Map.get(s, :category, :ENTITY_CATEGORY_DIAGNOSTIC),
      disabled_by_default: Map.get(s, :disabled_by_default, false)
    }
  end

  defp advertisement(%{type: :binary_sensor} = s) do
    %Proto.ListEntitiesBinarySensorResponse{
      object_id: s.object_id,
      key: key_for(s.object_id),
      name: s.name,
      device_class: Map.get(s, :device_class, ""),
      entity_category: Map.get(s, :category, :ENTITY_CATEGORY_DIAGNOSTIC),
      disabled_by_default: Map.get(s, :disabled_by_default, false)
    }
  end

  defp advertisement(%{type: :button} = s) do
    %Proto.ListEntitiesButtonResponse{
      object_id: s.object_id,
      key: key_for(s.object_id),
      name: s.name,
      entity_category: Map.get(s, :category, :ENTITY_CATEGORY_CONFIG),
      disabled_by_default: Map.get(s, :disabled_by_default, false)
    }
  end

  defp advertisement(%{type: :select} = s) do
    %Proto.ListEntitiesSelectResponse{
      object_id: s.object_id,
      key: key_for(s.object_id),
      name: s.name,
      icon: Map.get(s, :icon, ""),
      options: s.options,
      entity_category: Map.get(s, :category, :ENTITY_CATEGORY_NONE),
      disabled_by_default: Map.get(s, :disabled_by_default, false)
    }
  end

  defp advertisement(%{type: :switch} = s) do
    %Proto.ListEntitiesSwitchResponse{
      object_id: s.object_id,
      key: key_for(s.object_id),
      name: s.name,
      icon: Map.get(s, :icon, ""),
      entity_category: Map.get(s, :category, :ENTITY_CATEGORY_CONFIG),
      disabled_by_default: Map.get(s, :disabled_by_default, false)
    }
  end

  defp advertisement(%{type: :update} = s) do
    %Proto.ListEntitiesUpdateResponse{
      object_id: s.object_id,
      key: key_for(s.object_id),
      name: s.name,
      device_class: Map.get(s, :device_class, ""),
      entity_category: Map.get(s, :category, :ENTITY_CATEGORY_CONFIG),
      disabled_by_default: Map.get(s, :disabled_by_default, false)
    }
  end

  # ── Pure: state responses ───────────────────────────────────────────

  @doc """
  Build `*StateResponse` structs for every stateful (non-button) visible
  entity from a `%{object_id => value}` map. Used by `initial_states/0`.
  """
  @spec state_responses([map()], map(), boolean(), boolean()) :: [struct()]
  def state_responses(specs, values, supported?, display? \\ false) do
    specs
    |> visible(supported?, display?)
    |> Enum.reject(&(&1.type == :button))
    |> Enum.map(&state_response_for(&1, Map.get(values, &1.object_id)))
    |> Enum.reject(&is_nil/1)
  end

  defp state_response_for(%{type: :sensor} = s, value) do
    %Proto.SensorStateResponse{
      key: key_for(s.object_id),
      state: to_float(value),
      missing_state: is_nil(value)
    }
  end

  defp state_response_for(%{type: :text_sensor} = s, value) do
    %Proto.TextSensorStateResponse{
      key: key_for(s.object_id),
      state: value || "",
      missing_state: is_nil(value)
    }
  end

  defp state_response_for(%{type: :binary_sensor} = s, value) do
    %Proto.BinarySensorStateResponse{
      key: key_for(s.object_id),
      state: value == true,
      missing_state: false
    }
  end

  defp state_response_for(%{type: :update} = s, value) do
    v = value || %{}

    %Proto.UpdateStateResponse{
      key: key_for(s.object_id),
      missing_state: is_nil(value),
      in_progress: Map.get(v, :in_progress, false),
      has_progress: Map.get(v, :has_progress, false),
      progress: Map.get(v, :progress, 0.0),
      current_version: Map.get(v, :current_version, ""),
      latest_version: Map.get(v, :latest_version, ""),
      title: Map.get(v, :title, ""),
      release_summary: Map.get(v, :release_summary, ""),
      release_url: Map.get(v, :release_url, "")
    }
  end

  defp state_response_for(%{type: :select} = s, value) do
    %Proto.SelectStateResponse{
      key: key_for(s.object_id),
      state: value || "",
      missing_state: is_nil(value)
    }
  end

  defp state_response_for(%{type: :switch} = s, value) do
    %Proto.SwitchStateResponse{
      key: key_for(s.object_id),
      state: value == true,
      missing_state: is_nil(value)
    }
  end

  defp state_response_for(_other, _value), do: nil

  # ── Pure: read all sources into a value map ─────────────────────────

  @doc """
  Read every data source once into a `%{object_id => value | nil}` map.
  Bluetooth entries are included only when `supported?` is true. Each
  source read is wrapped so a down dependency yields `nil`/missing rather
  than crashing the poll loop.
  """
  @spec read_values(map(), boolean()) :: map()
  def read_values(sources, supported?), do: read_values(sources, supported?, %{})

  @doc """
  As `read_values/2`, but given the previous tick's values so the firmware
  entity can be carried over instead of re-read while an install runs.
  """
  @spec read_values(map(), boolean(), map()) :: map()
  def read_values(sources, supported?, previous) do
    metrics = safe(sources.metrics, %{})
    wifi = safe(sources.wifi, nil)
    firmware = safe(sources.firmware, %{})
    audio = safe(sources.audio, [])

    base = %{
      "cpu_temperature" => Map.get(metrics, :cpu_temp_c),
      "memory_used" => Map.get(metrics, :mem_used_pct),
      "load_1min" => Map.get(metrics, :load1),
      "data_storage_used" => Map.get(metrics, :data_used_pct),
      "uptime" => Map.get(metrics, :boot_time_unix),
      "wifi_signal" => wifi && Map.get(wifi, :rssi_dbm),
      "wifi_ssid" => wifi && Map.get(wifi, :ssid),
      "api_clients" => safe(sources.clients_count, nil),
      "audio_outputs_active" => count_connected(audio),
      "audio_streaming" => any_streaming?(audio),
      "firmware_version" => Map.get(firmware, :version),
      "board_target" => Map.get(firmware, :target),
      "network_type" => network_type_label(safe(sources.network_type, :disconnected)),
      "ip_address" => safe(sources.ip, nil),
      "firmware_update" => poll_update_value(sources, Map.get(previous, "firmware_update"))
    }

    if supported? do
      stats = safe(sources.bt_stats, %{})
      adapters = safe(sources.adapters, [])

      Map.merge(base, %{
        "ble_devices_15m" => Map.get(stats, :devices_15min),
        "ble_ads_per_sec" => Map.get(stats, :ads_per_s),
        "gatt_connections" => get_in(stats, [:connections, :used]),
        "bluetooth_powered" => any_powered?(adapters),
        "led_stream_receiver" => read_led_stream(sources)
      })
    else
      base
    end
  end

  # While an install runs, the Updater blocks its entire loop, so the 30 s
  # tick would wait out the full call timeout and get back a synthetic
  # snapshot with `pct: nil` and no release — clobbering the live values
  # the progress events maintain, and stalling every other entity's push
  # for 5 s each tick. Carry the cached value instead; the terminal `:idle`
  # progress event does the authoritative re-read.
  #
  # Gated on liveness (a registry lookup, never a call) so a crashed
  # Updater can't leave the entity pinned to a stale in-progress value.
  defp poll_update_value(sources, %{in_progress: true} = cached) do
    if safe(sources.fw_alive, false), do: cached, else: read_update_value(sources)
  end

  defp poll_update_value(sources, _cached), do: read_update_value(sources)

  @spec read_update_value(map()) :: map() | nil
  defp read_update_value(sources) do
    case safe(sources.fw_update, {:error, :unavailable}) do
      {:ok, fw_state} ->
        update_value(fw_state, safe(sources.fw_version, nil), safe(sources.fw_repo, nil))

      {:error, :unavailable} ->
        nil
    end
  end

  # Fold a `{:fw_update_progress, payload}` event into the cached update
  # value without touching the Updater.
  #
  # Only the progress-bar fields move; versions and release notes are
  # carried over from the last full read, since the payload doesn't carry
  # them. With no cached value there is nothing to merge into, so the
  # entity stays `missing_state` until the next full read.
  @spec apply_progress(map() | nil, map()) :: map() | nil
  defp apply_progress(nil, _payload), do: nil

  defp apply_progress(value, payload) when is_map(value) do
    pct = Map.get(payload, :pct)
    in_progress? = Map.get(payload, :phase) in @in_progress_phases

    %{
      value
      | in_progress: in_progress?,
        has_progress: in_progress? and is_number(pct),
        progress: (is_number(pct) && pct * 1.0) || 0.0
    }
  end

  @doc """
  Normalise an `UniversalProxy.FirmwareUpdate.state/0` snapshot into the
  flat value map backing the HA `update.` entity.

  `nil` (updater unavailable) yields `nil`, which renders as
  `missing_state` rather than a bogus "no update available".

  `latest_version` falls back to the current version when no release has
  been fetched yet — reporting an empty latest would make HA show a
  permanently-pending update before the first check runs.
  """
  @spec update_value(map() | nil, String.t() | nil, String.t() | nil) :: map() | nil
  def update_value(nil, _current_version, _repo), do: nil

  def update_value(fw_state, current_version, repo) when is_map(fw_state) do
    release = Map.get(fw_state, :last_release)
    pct = Map.get(fw_state, :pct)
    in_progress? = Map.get(fw_state, :phase) in @in_progress_phases
    tag = release && Map.get(release, :tag_name)
    current = current_version || ""

    %{
      current_version: current,
      latest_version: tag || current,
      title: (release && Map.get(release, :name)) || "",
      release_summary: summary(release),
      release_url: release_url(repo, tag),
      in_progress: in_progress?,
      has_progress: in_progress? and is_number(pct),
      progress: (is_number(pct) && pct * 1.0) || 0.0
    }
  end

  defp summary(nil), do: ""

  defp summary(release) do
    case Map.get(release, :body) do
      body when is_binary(body) -> String.slice(body, 0, @summary_limit)
      _ -> ""
    end
  end

  # The updater's cached release carries no html_url, so reconstruct the
  # canonical GitHub URL from the configured owner/repo + tag.
  defp release_url(repo, tag)
       when is_binary(repo) and is_binary(tag) and repo != "" and tag != "",
       do: "https://github.com/#{repo}/releases/tag/#{tag}"

  defp release_url(_repo, _tag), do: ""

  @doc """
  Return `{object_id, value}` pairs whose value differs from `last`.
  """
  @spec changed(map(), map()) :: [{String.t(), term()}]
  def changed(last, current) do
    Enum.filter(current, fn {object_id, value} ->
      Map.get(last, object_id, :__unset__) != value
    end)
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp visible(specs, supported?, display?) do
    Enum.reject(specs, fn spec ->
      (Map.get(spec, :bt, false) and not supported?) or
        (Map.get(spec, :display, false) and not display?)
    end)
  end

  defp spec_for(object_id), do: Enum.find(@specs, &(&1.object_id == object_id))

  @doc false
  @spec key_for(String.t()) :: non_neg_integer()
  def key_for(object_id), do: :erlang.crc32(object_id)

  defp key_lookup, do: Map.new(@specs, &{key_for(&1.object_id), &1.object_id})

  defp to_float(nil), do: 0.0
  defp to_float(v) when is_integer(v), do: v * 1.0
  defp to_float(v) when is_float(v), do: v
  defp to_float(_), do: 0.0

  defp count_connected(rows), do: Enum.count(rows, &(Map.get(&1, :connection) == :connected))
  defp any_streaming?(rows), do: Enum.any?(rows, &(Map.get(&1, :stream) != nil))
  defp any_powered?(adapters), do: Enum.any?(adapters, &(Map.get(&1, :powered) == true))

  defp network_type_label(:ethernet), do: "Ethernet"
  defp network_type_label(:wifi), do: "Wi-Fi"
  defp network_type_label(_), do: "Disconnected"

  # Call a 0-arity source fun, tolerating a down dependency. Failures are
  # logged (debug) rather than crashing the poll loop, but stay observable.
  defp safe(fun, fallback) do
    fun.()
  rescue
    e ->
      Logger.debug("EntityProvider source read raised: #{Exception.message(e)}")
      fallback
  catch
    :exit, reason ->
      Logger.debug("EntityProvider source read exited: #{inspect(reason)}")
      fallback
  end

  defp schedule(tick_ms), do: Process.send_after(self(), :poll, tick_ms)

  # The event topics this provider follows, split into those MeshSync holds
  # for it (`by_mesh?`: it runs the mesh, on the same PubSub) and those
  # subscribed directly, as `{pubsub, topic}`.
  defp event_topics(_by_mesh?, false = _subscribe?, _supported?, _display?, _pubsub),
    do: {[], []}

  defp event_topics(by_mesh?, true, supported?, display?, pubsub) do
    wanted =
      [{FirmwareUpdate.pubsub(), FirmwareUpdate.topic()}] ++
        if(display?, do: [{pubsub, Display.topic()}], else: []) ++
        if supported?, do: [{pubsub, LedStreamStore.topic()}], else: []

    {held, direct} = Enum.split_with(wanted, fn {on, _topic} -> by_mesh? and on == pubsub end)
    {Enum.map(held, &elem(&1, 1)), direct}
  end

  # Best-effort: Phoenix.PubSub.subscribe/2 delegates to Registry.register/3,
  # which RAISES ArgumentError when the registry isn't started (host tests, or
  # a supervised restart racing this provider) rather than exiting — so rescue
  # that specifically, per the project convention. Losing the subscription only
  # costs live updates, not correctness: the poll tick still refreshes the
  # entity. Anything else is a real bug and must not be swallowed here.
  defp subscribe_events({pubsub, topic}) do
    Phoenix.PubSub.subscribe(pubsub, topic)
  rescue
    e in ArgumentError ->
      Logger.debug("EntityProvider: #{topic} subscribe failed: #{Exception.message(e)}")
      :ok
  end

  defp default_supported?, do: Bluetooth.supported?()

  # Default source funs. Overridable per-key via opts for tests.
  defp build_sources(opts) do
    defaults = %{
      metrics: &System.metrics/0,
      wifi: &System.wifi_info/0,
      network_type: &System.network_type/0,
      firmware: &System.firmware_info/0,
      ip: &device_ip/0,
      clients_count: &client_count/0,
      audio: &Audio.Server.list_outputs/0,
      bt_stats: &Stats.current/0,
      adapters: &bt_adapters/0,
      # updater_state/0, not state/0: the entity needs to tell "Updater is
      # gone" (missing_state) apart from "Updater is idle", which state/0
      # deliberately flattens together for the LiveView.
      fw_update: &FirmwareUpdate.updater_state/0,
      fw_alive: &FirmwareUpdate.updater_alive?/0,
      fw_version: &FirmwareUpdate.current_version/0,
      fw_repo: &ConfigStore.get_repo/0,
      fw_check: &FirmwareUpdate.check/0,
      fw_install: &FirmwareUpdate.install_latest/0,
      mesh_role: &Entities.mesh_role/0,
      mesh_inventory: &Store.inventory_summary/0,
      mesh_settings: &Store.settings/0,
      mesh_status: &TuyaMesh.status/0,
      mesh_device_ids: &Store.device_ids/0,
      mesh_light_states: &Commander.light_states/0,
      mesh_time_synced: &MeshSync.time_synced?/0,
      display_mode: &Display.mode/0,
      display_set_mode: &Display.set_mode/1,
      led_stream_settings: &LedStreamStore.fetch_settings/0,
      led_stream_set_enabled: &LedStreamStore.put_settings(%{enabled?: &1})
    }

    Map.merge(defaults, Map.new(Keyword.get(opts, :sources, [])))
  end

  defp device_ip, do: System.device_summary().ip
  defp client_count, do: length(Clients.list())

  # Prefer the BlueZ Powered property; fall back to radio presence if the
  # D-Bus client isn't answering. The Tuya mesh radio is dropped either way:
  # it's dedicated to the mesh, so it must not read as a powered proxy.
  defp bt_adapters do
    adapters =
      case Bluez.Client.adapters_info() do
        [] ->
          Enum.map(
            RadioMonitor.list(),
            &%{address: Map.get(&1, :address), powered: Map.get(&1, :in_use?, false)}
          )

        infos ->
          infos
      end

    without_mesh_adapter(adapters, Bluetooth.roles().tuya_mesh)
  end

  @doc false
  @spec without_mesh_adapter([map()], String.t() | nil) :: [map()]
  def without_mesh_adapter(adapters, nil), do: adapters

  def without_mesh_adapter(adapters, mesh_mac),
    do: Enum.reject(adapters, &(Map.get(&1, :address) == mesh_mac))
end
