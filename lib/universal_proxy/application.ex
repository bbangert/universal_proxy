defmodule UniversalProxy.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Drop a known-harmless kernel Bluetooth line (see the module doc).
    # Harmless on host: no `$kmsg` events exist there.
    UniversalProxy.KmsgFilter.install()

    children =
      [
        # Start the Telemetry supervisor
        UniversalProxyWeb.Telemetry,
        # Start the PubSub system
        {Phoenix.PubSub, name: UniversalProxy.PubSub},
        # Start the Endpoint (http/https)
        UniversalProxyWeb.Endpoint,
        # Task supervisor for fire-and-forget work (e.g. async ESPHome restarts)
        {Task.Supervisor, name: UniversalProxy.TaskSupervisor},
        # ESPHome device identity store (DETS). Started here, before the
        # subsystems that read the device name/MAC through it (audio players
        # and input sources, the Storage server's NetBIOS name). It used to
        # start after them, so their first convergence could race it and fall
        # back to generic defaults. It depends on nothing started after it.
        UniversalProxy.ESPHome.ConfigStore,
        # SSH access key: generates the device's ed25519 keypair on first boot,
        # authorizes the public half for ssh login, and serves the private half
        # to the Security tab for download. No-op authorize on host.
        UniversalProxy.SSHAccess,
        # Ethernet-preferred Wi-Fi: while any Ethernet interface has
        # connectivity, suspends (runtime-only) every Wi-Fi interface that
        # has a persisted config, and restores from disk when Ethernet
        # drops. No-op on host (VintageNet absent).
        UniversalProxy.WifiPolicy,
        # Wi-Fi HaLow settings (DETS, 0600: holds the AP/client passphrases).
        # Top level, outside HaLow.Supervisor, so a crash in that subtree
        # never closes the DETS file (the Storage.Settings rationale). Started
        # on every target, host included, so the settings API works wherever
        # the UI runs; it does nothing on its own.
        UniversalProxy.HaLow.Settings,
        # Wi-Fi HaLow subsystem (:one_for_all DaemonSupervisor + Server):
        # loads the `morse` module and runs hostapd_s1g / wpa_supplicant_s1g
        # for a Morse Micro USB adapter. Returns `:ignore` unless
        # `UniversalProxy.HaLow` has `enabled: true` (rpi3/rpi4 firmware), so
        # host/test never run modprobe.
        UniversalProxy.HaLow.Supervisor,
        # Start the UART subsystem (DynamicSupervisor + registry server)
        UniversalProxy.UART.Supervisor,
        # Audio (Sendspin) subsystem — enumerates ALSA outputs, persists
        # per-output config, broadcasts lifecycle events. Phase 1 holds
        # an empty PlayerSupervisor; Phase 3 adds player children.
        UniversalProxy.Audio.Supervisor,
        # Audio input (Sendspin `source@v1`) subsystem — enumerates ALSA
        # capture cards, runs one websocket listener per card for Music
        # Assistant to dial into, persists pairing state. A sibling of
        # Audio.Supervisor, not a branch of it, so a crash on one side can't
        # take the other down. Ungated for the same reason the output side
        # is: it works on host (empty enumeration) and a target without
        # `arecord` degrades at runtime — the source stays discoverable and
        # pairable, it just can't capture.
        #
        # AFTER Audio.Supervisor: Audio.Server's boot-time pre-emptive
        # `goodbye_for_type("_sendspin._tcp")` is type-wide, so it has to run
        # before any source service is registered.
        UniversalProxy.Audio.Input.Supervisor,
        # HDMI-CEC: one native Circuits.CEC.Adapter per /dev/cecN, for
        # receiver wake/select/volume over the HDMI link. AFTER
        # Audio.Supervisor: it subscribes to the Sendspin state topic and
        # runs One Touch Play on `stream_start` for HDMI outputs. Returns
        # `:ignore` unless `UniversalProxy.Cec` has `enabled: true`
        # (targets only), so host/test never open a CEC device.
        UniversalProxy.Cec.Supervisor,
        # MilkDrop visualizer settings store (DETS) and preset-pack manager.
        # BEFORE Display.Supervisor, whose State will start the renderer
        # with the pack dir and settings these hold. Returns `:ignore`
        # unless `UniversalProxy.MilkDrop.enabled?/0` (rpi3/rpi4/rpi5 with
        # the Display `:milkdrop` flag on).
        UniversalProxy.MilkDrop.Supervisor,
        # TV UI on the Pi HDMI output (State + the viewport's
        # DynamicSupervisor). AFTER Audio and Cec, whose state it will follow.
        # Returns `:ignore` unless `UniversalProxy.Display` has
        # `enabled: true` (Pi HDMI targets only), so host/test never touch DRM.
        UniversalProxy.Display.Supervisor,
        # USB backup storage settings (DETS): per-drive share opt-in and the
        # generated Samba credentials. Top level, outside Storage.Supervisor,
        # so a crash in that subtree never closes the DETS file — the same
        # rationale as FMA120.Store below. Immediately before the subtree that
        # reads it, so a drive attached at boot converges with its real opt-in.
        UniversalProxy.Storage.Settings,
        # USB backup storage subsystem (:one_for_all DaemonSupervisor +
        # Server): detects USB drives, mounts the first data partition at
        # /run/usb-backup, and runs `smbd` only while a drive's share is
        # opted in. Ungated for the same reason the audio subsystems are —
        # `Smbd.available?/1` degrades a target without the binary at
        # runtime, so there is no target list to maintain. No-op on host
        # (no external drives enumerate).
        UniversalProxy.Storage.Supervisor,
        # FlooGoo FMA120 control channel (DETS prefs store + supervised
        # worker subtree). AFTER Audio.Supervisor so its hotplug events
        # (`sendspin:output_added`) flow. No-op when no FMA120 is attached
        # (empty inventory); works on host.
        UniversalProxy.FMA120.Store,
        # Sennheiser BTD 700 control channel (DETS prefs store). Same
        # rationale as FMA120.Store above: sits at the top level, outside
        # the future BTD700 `:one_for_all` subtree, so a subtree crash
        # never closes the DETS file.
        UniversalProxy.BTD700.Store,
        UniversalProxy.FMA120.Supervisor,
        # Sennheiser BTD 700 control channel (:one_for_all WorkerSupervisor +
        # Server). AFTER Audio.Supervisor so its hotplug events flow, same
        # rationale as FMA120.Supervisor above. No-op when no BTD 700 is
        # attached (empty inventory); works on host.
        UniversalProxy.BTD700.Supervisor,
        # ESPHome Noise PSK store (DETS). Sits beside ConfigStore at the
        # top level so a restart/0 of the ESPHome subtree never closes its
        # DETS file. Holds the HA-provisioned API encryption key.
        UniversalProxy.ESPHome.PskStore,
        # UART per-port line-settings store (DETS). Sits beside
        # ConfigStore/PskStore at the top level so a restart/0 of the
        # ESPHome subtree never closes its DETS file, since the writer
        # (the ESPHome serial-proxy adapter) lives there. Remembers the
        # last settings each port was successfully opened with, served
        # back through the serial-proxy adapter's default_open_opts/1 so a
        # client resuming after a restart without CONFIGURE gets the
        # right baud rate instead of the espex 9600-8-N-1 fallback, and
        # through Hardware.list_ports/0 for the Overview drawer display.
        UniversalProxy.UART.SettingsStore,
        # Firmware update flow (ConfigStore + library Supervisor, wired
        # together so the snapshot lands before the library starts).
        UniversalProxy.FirmwareUpdate,
        # Tuya Beacon Mesh inventory store (DETS, 0600: holds the mesh keys).
        # Top level, before Bluetooth: the mesh's Lights controller reads and
        # persists through it from inside the Bluez subtree, which restarts
        # far more often than this store should close its file. BT targets
        # only (`start_link/1` returns `:ignore` elsewhere).
        UniversalProxy.TuyaMesh.Store,
        {UniversalProxy.USB.Store, path: Application.get_env(:universal_proxy, :usb_store_path)},
        UniversalProxy.USB.Inventory,
        {UniversalProxy.USB.Watcher,
         enabled: Application.get_env(:universal_proxy, :usb_discovery, true)},
        # Bluetooth subtree (registry, settings store, Bluez lifecycle).
        # BEFORE the ESPHome supervisor: its bluetooth_opts/0 reads the
        # persisted Bluetooth settings at espex boot. child_spec returns
        # `:ignore` outside BT-capable targets, so this is a no-op on host
        # (see UniversalProxy.Bluetooth @moduledoc).
        UniversalProxy.Bluetooth,
        # Espex-backed ESPHome Native API server with our hardware adapters
        UniversalProxy.ESPHome.Supervisor,
        # LED stream (Store, Hub, receivers): AFTER ESPHome.Supervisor, so
        # the mesh Commander is up for a boot-time restore of an unfinished
        # stream and for HA overrides. Outside the mesh subtree, which
        # restarts far more often. BT targets only (`:ignore` elsewhere).
        UniversalProxy.LedStream.Supervisor,
        # Starts the LED stream subtree again, after a backoff, if it ever
        # gives up (it is `:temporary`). After it: `:ignore` when it isn't
        # running, and stopped first on shutdown.
        UniversalProxy.LedStream.Guard
      ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: UniversalProxy.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    UniversalProxyWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
