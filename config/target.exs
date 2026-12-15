import Config

config :universal_proxy, UniversalProxyWeb.Endpoint,
  # Code Reloader and watchers cannot be used on target
  code_reloader: false,
  watchers: [],
  # Start the HTTP server on Nerves targets (mix firmware uses MIX_ENV=dev,
  # so runtime.exs prod block doesn't run; we must enable the server here)
  server: true,
  # Bind to all interfaces so the web UI is accessible on the network
  http: [ip: {0, 0, 0, 0}, port: 80],
  # Accept the websocket Origin only when it matches the request's own
  # host, so LiveView works via universal_proxy.local, nerves-xxxx.local or
  # an IP while other sites can't hijack the socket.
  check_origin: :conn

# Use Ringlogger as the logger backend and remove :console.
# See https://hexdocs.pm/ring_logger/readme.html for more information on
# configuring ring_logger.
#
# Default to :info. Nerves firmware builds in MIX_ENV=dev, where the
# Logger level would otherwise default to :debug — capturing very chatty
# debug output (notably espex's per-advertisement logging) into the ring
# buffer by default. Bump to :debug at runtime when troubleshooting via
# `Logger.configure(level: :debug)` or `RingLogger`.
config :logger, level: :info, backends: [RingLogger]

# Use shoehorn to start the main application. See the shoehorn
# library documentation for more control in ordering how OTP
# applications are started and handling failures.

config :shoehorn, init: [:nerves_runtime, :nerves_pack]

# Nerves.Runtime.StartupGuard auto-calls validate_firmware/0 once the full
# supervision tree comes up, so the bootloader stops auto-reverting and
# nerves_heart stops rebooting the (otherwise pending-validation) firmware.
#
# This was DISABLED on rpi3 during Phase 0 Bluetooth bring-up (2026-05-22)
# because a half-working BT subsystem could validate a crash-looping
# firmware before the BT subtree fell over. Phase 0 is now green and BT is
# stable, so it's re-enabled for all targets. (While disabled, every fresh
# flash stayed unvalidated, so nerves_heart rebooted it ~every 10 min until
# manually validated via `Nerves.Runtime.validate_firmware/0`.)
#
# See the "StartupGuard" section of the nerves_runtime README:
# https://github.com/nerves-project/nerves_runtime#startupguard
config :nerves_runtime,
  startup_guard_enabled: true

# Erlinit can be configured without a rootfs_overlay. See
# https://github.com/nerves-project/erlinit/ for more information on
# configuring erlinit.

# Targets whose Pi HDMI output can show the TV UI (`UniversalProxy.Display`,
# rendered with Emerge). Keep in sync with `@display_targets` in mix.exs,
# which limits the `:emerge` dependency to the same targets.
display_targets = [:rpi0_2, :rpi3, :rpi4, :rpi5]
display_target? = Mix.target() in display_targets
# The A53 display boards, which get the smaller TV UI tiers.
small_display? = Mix.target() in [:rpi0_2, :rpi3]

# Advance the system clock on devices without real-time clocks.
#
# On the display targets, also turn off Mesa's on-disk shader cache so GL
# rendering never writes cache files to the SD card. (`env` is a repeatable
# erlinit option; this adds to the system's own `-e` lines.)
config :nerves,
       :erlinit,
       [update_clock: true] ++
         if(display_target?, do: [env: "MESA_SHADER_CACHE_DISABLE=true"], else: [])

# Configure the device for SSH IEx prompt access and firmware updates
#
# * See https://hexdocs.pm/nerves_ssh/readme.html for general SSH configuration
# * See https://hexdocs.pm/ssh_subsystem_fwup/readme.html for firmware updates

keys =
  System.user_home!()
  |> Path.join(".ssh/id_{rsa,ecdsa,ed25519}.pub")
  |> Path.wildcard()
  |> case do
    [] ->
      # Fallback: use keys from ssh-agent when ~/.ssh has no key files
      # (e.g. when SSH is proxied into a dev container via agent forwarding)
      case System.cmd("ssh-add", ["-L"], stderr_to_stdout: true) do
        {output, 0} ->
          output
          |> String.split("\n", trim: true)
          |> Enum.filter(
            &String.starts_with?(&1, ["ssh-rsa ", "ssh-ed25519 ", "ssh-ecdsa ", "ssh-dss "])
          )

        _ ->
          []
      end

    key_files ->
      Enum.map(key_files, &File.read!/1)
  end

if keys == [],
  do:
    Mix.raise("""
    No SSH public keys found in ~/.ssh or ssh-agent. An ssh authorized key is needed to
    log into the Nerves device and update firmware on it using ssh.
    See your project's config.exs for this error message.
    """)

config :nerves_ssh,
  authorized_keys: keys

# Configure the network using vintage_net
#
# Update regulatory_domain to your 2-letter country code E.g., "US"
#
# See https://github.com/nerves-networking/vintage_net for more information
config :vintage_net,
  regulatory_domain: "00",
  config: [
    {"usb0", %{type: VintageNetDirect}},
    {"eth0",
     %{
       type: VintageNetEthernet,
       ipv4: %{method: :dhcp}
     }},
    {"wlan0", %{type: VintageNetWiFi}}
  ]

config :mdns_lite,
  # The `hosts` key specifies what hostnames mdns_lite advertises.  `:hostname`
  # advertises the device's hostname.local. For the official Nerves systems, this
  # is "nerves-<4 digit serial#>.local".  The `"nerves"` host causes mdns_lite
  # to advertise "nerves.local" for convenience. If more than one Nerves device
  # is on the network, it is recommended to delete "nerves" from the list
  # because otherwise any of the devices may respond to nerves.local leading to
  # unpredictable behavior.

  # NOTE: at runtime `UniversalProxy.ESPHome.MdnsAdapter` re-sets this list
  # to also advertise the device's unique node name (e.g.
  # `universal-proxy-07507f.local`) — the MAC suffix isn't known at compile
  # time. `universal_proxy.local` stays as the documented single-device
  # convenience URL; with several proxies on one LAN any of them may answer
  # it, so the unique alias is the one to rely on.
  hosts: [:hostname, "universal_proxy"],
  ttl: 120,

  # Advertise the following services over mDNS.
  services: [
    %{
      protocol: "ssh",
      transport: "tcp",
      port: 22
    },
    %{
      protocol: "sftp-ssh",
      transport: "tcp",
      port: 22
    },
    %{
      protocol: "epmd",
      transport: "tcp",
      port: 4369
    },
    %{
      protocol: "http",
      transport: "tcp",
      port: 80
    }
    # ESPHome Native API mDNS service is registered dynamically by
    # `Espex.Mdns.MdnsLite` from the live device configuration.
  ]

# Bluetooth: the BlueZ migration (UniversalProxy.Bluez) drives the controller
# through the kernel (`hci0`) over D-Bus. blue_heron's raw mini-UART stack has
# been removed (it's no longer a dependency — see mix.exs): the two cannot
# coexist on one chip, and blue_heron crash-loops at boot without a transport.
# Hence no `:blue_heron` config here anymore.

# Audio enumerate: on target, union the local ALSA cards with connected A2DP
# headsets (via bluez-alsa) so a Bluetooth headset surfaces as a Sendspin
# output through the existing pipeline. Host/test stay on NullEnumerate
# (config/test.exs); host dev uses the bare ALSA Enumerate (default).
config :universal_proxy,
  audio_enumerate_module: UniversalProxy.Audio.Enumerate.Composite

# HDMI-CEC: the custom rpi0_2/rpi3/rpi4/rpi5 systems (>= v0.1.12) have the
# vc4 HDMI CEC driver. A target without it has no /dev/cecN, so the
# subsystem finds no adapters and starts nothing.
config :universal_proxy, UniversalProxy.Cec, enabled: true

# Wi-Fi HaLow: only the rpi3/rpi4 system images ship the `morse` kernel module
# and the *_s1g tools. Elsewhere the subtree returns `:ignore`.
config :universal_proxy, UniversalProxy.HaLow, enabled: Mix.target() in [:rpi3, :rpi4]

# TV UI on the Pi HDMI output (`UniversalProxy.Display`), display targets only.
# Every other target leaves the subsystem off (config.exs) and has no
# `:emerge` dependency, so `:emerge` is configured only where it exists.
if display_target? do
  # Emerge only knows stock Nerves systems; on our custom systems it would
  # default to a headless-only NIF, so pick the variant explicitly. CPU raster
  # is always compiled in, so `drm: [:raster, :opengl]` fetches the single
  # `drm_opengl` NIF, which serves both `renderer: [api: :raster]` (CPU KMS
  # dumb buffers) and `:opengl`/`:auto` (GLES2 via GBM/EGL, falling back to
  # raster if GL fails to start). It needs libgbm.so.1, which all four
  # display systems ship (Mesa on rpi0_2/rpi3 since systems v0.1.14).
  config :emerge, compiled_backends: [drm: [:raster, :opengl]]

  # `ui: true` turns the TV UI on (CEC key claims, the viewport, the HA
  # select); it goes together with `UniversalProxy.Audio.DisplayRoles`
  # `enabled: true` below, which feeds it.
  config :universal_proxy, UniversalProxy.Display,
    enabled: true,
    renderer: UniversalProxy.Display.Renderer.Emerge,
    ui: true,
    # MilkDrop visualizer. `UniversalProxy.MilkDrop.supported?/0` limits
    # it to rpi3/rpi4/rpi5, so it stays off on rpi0_2.
    milkdrop: true,
    # Visualizer redraw period: 20 Hz on the A53 boards, 30 Hz on rpi4/rpi5
    # (matching the DisplayRoles `viz_rate` below).
    viz_tick_ms: if(small_display?, do: 50, else: 33),
    # Images the renderer may load: the Sendspin artwork dir (tmpfs).
    image_dirs: ["/tmp/up_display", "/tmp/up_artwork"],
    # Emerge's paint-layer cache defaults to 640 MiB, far above the CMA
    # pool GL render targets come from; the 512 MB/1 GB boards get less.
    layer_cache_mb: if(small_display?, do: 48, else: 128),
    # Mode-selection hint (the closest advertised mode wins; the layout
    # scales to whatever mode the viewport reports): 720p on the A53
    # boards, where 1080p CPU raster is the frame-budget risk, and 1080p on
    # rpi4/rpi5, so a 4K TV doesn't get a 4K scanout buffer.
    preferred_size: if(small_display?, do: {1280, 720}, else: {1920, 1080})

  # Sendspin display roles on the HDMI output's player, which feed the TV
  # UI above (visualizer frames are forwarded only while the UI shows bars,
  # see `Audio.Player.viz_enable/2`). Artwork lives on tmpfs. Visualizer
  # tiers: 32 bars at 20 Hz on the A53 boards, 48 at 30 Hz on rpi4/rpi5.
  config :universal_proxy, UniversalProxy.Audio.DisplayRoles,
    enabled: true,
    artwork_root: "/tmp/up_artwork",
    viz_bins: if(small_display?, do: 32, else: 48),
    viz_rate: if(small_display?, do: 20, else: 30)
end

# Import target specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
# Uncomment to use target specific configurations

# import_config "#{Mix.target()}.exs"
