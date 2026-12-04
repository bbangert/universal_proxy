defmodule UniversalProxy.LedStream.Wled do
  @moduledoc """
  The WLED JSON API face of the LED stream: just enough of WLED's
  `/json/info`, `/json/cfg` and `/json/state` for LED software to find
  this device (advertised as `_wled._tcp` by
  `UniversalProxy.LedStream.Advertiser`) and stream DDP to the UDP
  receivers. The JSON builders are pure; `device/1` gathers what they
  read.

  **Only while DDP runs** (`available?/1`: receivers enabled, DDP among
  their protocols). The WLED clients below always stream DDP to a device
  that reports a DDP-capable build, and nothing in WLED's API steers them
  to E1.31; a pre-DDP build makes LedFx pick WLED's own realtime UDP
  (port 21324), which isn't served. So with the receivers off, or E1.31
  alone, the face is down: not advertised, and every route answers 404,
  which those clients report rather than streaming into the void. An
  E1.31 sender is pointed at the device directly instead.

  **What reads what.**

    * LedFx (`ledfx/devices/__init__.py`, `ledfx/devices/wled.py`,
      `ledfx/utils.py`): `/json/info` `brand` (presence: "WLED
      compatible"), `name`, `leds.count`, `leds.rgbw` and `vid`. When
      the device is added, `vid >= 2110060` sets its sync mode to DDP
      (port 4048), anything older to UDP realtime; the user can change it
      later. `/json/cfg` is read (with that `vid`) and its `if.live.port`
      kept, but it doesn't pick the protocol. `/json/state` `on` and
      `seg` (`id`, `start`, `stop`: with "create segments" on, one
      virtual per segment). Its power and brightness writes POST
      `/json/state`, form-encoded.
    * xLights (`controllers/WLED.cpp`): discovery reads `/json/info`
      `brand`, `name`, `arch` and `ver` and always configures DDP; `vid`
      gates its config upload (POST `/json/cfg`), which has no route
      here and fails.
    * Hyperion (`LedDeviceWled.cpp`): `ver` (DDP from 0.11.0, segment
      streaming from 0.13.3), `seg` `id`/`len`. Its WLED device reads
      the full bare `/json` before streaming, which deliberately has no
      route (see below): use its plain DDP device instead.

  `ver`/`vid` claim the WLED 0.15.0 API. `udpport` is WLED's realtime UDP
  port (21324); nothing listens there.

  **No bare `/json`.** Home Assistant's WLED integration discovers
  `_wled._tcp` and reads the full `/json`; its 404 makes the integration
  give up, so the device isn't duplicated beside its ESPHome entry.

  **Read-only.** POST `/json/state` answers WLED's `{"success": true}`
  and applies nothing: the receivers are switched on and off in the
  app's settings, not by a stream client. Nothing here exposes more than
  WLED itself would: the node name, the MAC, the LED count, the version.

  Each mapped pixel (see `UniversalProxy.LedStream.PixelMap`; one when
  mirroring) is one LED and one one-LED segment.
  """

  alias UniversalProxy.Audio.Input.DeviceInfo
  alias UniversalProxy.LedStream.{PixelMap, Store}

  @ver "0.15.0"
  @vid 2_412_100
  @udp_port 21_324
  @arch "universal-proxy"
  @ports %{ddp: 4048, e131: 5568}
  # Discovery clients give up within a second or so (LedFx: 0.5 s).
  @read_timeout 500

  @typedoc "What the builders read: node name, WLED-style MAC (12 hex digits or \"\"), settings."
  @type device :: %{name: String.t(), mac: String.t(), settings: map()}

  @doc """
  The live device: the node name and MAC from `:config_fun` (default
  `identity/0`) and the Store settings, the defaults when the Store
  (`:store`) is down or doesn't answer within `:timeout` (500 ms).
  """
  @spec device(keyword()) :: device()
  def device(opts \\ []) do
    identity = Keyword.get(opts, :config_fun, &identity/0).()

    settings =
      case Store.fetch_settings(
             Keyword.get(opts, :store, Store),
             Keyword.get(opts, :timeout, @read_timeout)
           ) do
        {:ok, settings} -> settings
        {:error, _} -> Store.defaults()
      end

    %{
      name: Map.get(identity, :name) || "universal-proxy",
      mac: mac_hex(Map.get(identity, :mac)),
      settings: settings
    }
  end

  @doc "The device's ESPHome node name and MAC (each `nil` when unknown)."
  @spec identity() :: %{name: String.t() | nil, mac: String.t() | nil}
  def identity, do: %{name: DeviceInfo.node_name(), mac: DeviceInfo.mac_address()}

  @doc "Whether the face is up: the receivers enabled with DDP among their protocols."
  @spec available?(map()) :: boolean()
  def available?(settings),
    do: Map.get(settings, :enabled?) == true and :ddp in List.wrap(Map.get(settings, :protocols))

  @doc ~S|A MAC the way WLED writes it (`"aabbccddeeff"`), or `""` for none.|
  @spec mac_hex(String.t() | nil) :: String.t()
  def mac_hex(mac) when is_binary(mac), do: mac |> String.replace(":", "") |> String.downcase()
  def mac_hex(_none), do: ""

  @doc "The LED count clients see: the mapped pixels (1 when mirroring or unreadable)."
  @spec led_count(map()) :: pos_integer()
  def led_count(settings) do
    case PixelMap.new(Map.get(settings, :pixel_map)) do
      {:ok, map} -> PixelMap.pixel_count(map)
      {:error, _} -> 1
    end
  end

  @doc "`GET /json/info`."
  @spec info(device()) :: map()
  def info(%{name: name, mac: mac, settings: settings}) do
    count = led_count(settings)

    %{
      ver: @ver,
      vid: @vid,
      brand: "WLED",
      arch: @arch,
      name: name,
      mac: mac,
      udpport: @udp_port,
      leds: %{count: count, rgbw: false, maxseg: count}
    }
  end

  @doc "`GET /json/cfg`: the LED total and the realtime (live) input."
  @spec cfg(device()) :: map()
  def cfg(%{settings: settings}) do
    count = led_count(settings)
    protocol = if :ddp in List.wrap(Map.get(settings, :protocols)), do: :ddp, else: :e131

    %{
      hw: %{led: %{total: count, ins: [%{start: 0, len: count}]}},
      if: %{live: %{en: on?(settings), port: Map.fetch!(@ports, protocol)}}
    }
  end

  @doc "`GET /json/state`: on while the receivers are enabled, one segment per LED."
  @spec state(device()) :: map()
  def state(%{settings: settings}) do
    on = on?(settings)

    %{
      on: on,
      bri: 255,
      mainseg: 0,
      seg:
        for i <- 0..(led_count(settings) - 1) do
          %{id: i, start: i, stop: i + 1, len: 1, on: on, bri: 255}
        end
    }
  end

  @doc "The answer to a state write, which applies nothing."
  @spec state_written() :: map()
  def state_written, do: %{success: true}

  defp on?(settings), do: Map.get(settings, :enabled?) == true
end
