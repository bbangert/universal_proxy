defmodule UniversalProxyWeb.Components.HaLow do
  @moduledoc """
  Wi-Fi HaLow rendering for the Overview tab: the hardware-table row and
  the settings drawer.

  Everything here is a pure function of the `{:halow_state, payload}`
  payload (`UniversalProxy.HaLow.state/0`), the redacted settings and the
  drawer's draft (`UniversalProxyWeb.HaLowForm`). `OverviewLive` owns the
  façade calls and the assigns they produce. No passphrase ever reaches
  this module: the settings carry `passphrase_set?` only, and the
  passphrase inputs are client-owned (`phx-update="ignore"`), so a typed
  value is never rendered back.
  """

  use Phoenix.Component

  import UniversalProxyWeb.Components.Icons
  import UniversalProxyWeb.Components.UI

  alias Phoenix.LiveView.JS
  alias UniversalProxy.HaLow.Channels

  @row_label "Wi-Fi HaLow"

  # ── Row map ───────────────────────────────────────────────────────────

  @doc """
  Zero or one peripheral-row map for the hardware table.

  Nothing when the build does not run HaLow (`supported?: false`). One row
  when the adapter is attached, or when HaLow is configured to a mode
  other than `:off` — so a configured adapter that is unplugged still
  shows, as "Not connected". `slot_sub` is the adapter's USB bus path, so
  `OverviewLive.hardware_rows/3` promotes the row into the declared slot.
  """
  @spec halow_peripherals(map() | nil) :: [map()]
  def halow_peripherals(%{supported?: true} = payload) do
    if Map.get(payload, :present?) == true or Map.get(payload, :mode, :off) != :off,
      do: [row(payload)],
      else: []
  end

  def halow_peripherals(_payload), do: []

  @doc """
  The adapter as a `{bus_path, active?}` device for the Overview's slot
  summary: none unless it is attached at a known bus path; active while
  running (AP or client).
  """
  @spec halow_slot_devices(map() | nil) :: [{String.t(), boolean()}]
  def halow_slot_devices(%{supported?: true, present?: true, slot_sub: sub} = payload)
      when is_binary(sub),
      do: [{sub, status(payload).variant == :success}]

  def halow_slot_devices(_payload), do: []

  defp row(payload) do
    status = status(payload)
    running? = status.variant == :success

    %{
      kind: :halow,
      type_label: @row_label,
      slot: @row_label,
      slot_sub: payload.slot_sub,
      name: "Wi-Fi HaLow adapter",
      detail: row_detail(payload),
      sub: payload.slot_sub || "—",
      managed_by: mode_label(payload.mode),
      managed_accent?: running?,
      # HaLow rows open the HaLow drawer rather than routing to a tab.
      tab: nil,
      status: %{label: status.label, variant: status.variant},
      soft_class: "bg-accent-soft text-accent",
      dot_class: "bg-accent",
      fma120?: false,
      fma120_key: nil,
      btd700?: false,
      btd700_key: nil,
      storage?: false,
      halow?: true
    }
  end

  defp row_detail(payload) do
    case payload do
      %{present?: false} -> "Not connected"
      %{ifname: ifname} when is_binary(ifname) -> "Morse Micro MM8108 · #{ifname}"
      _ -> "Morse Micro MM8108"
    end
  end

  # ── Status ────────────────────────────────────────────────────────────

  @typedoc "A status: badge label + variant, a sentence, and an optional detail line."
  @type status :: %{
          label: String.t(),
          variant: :neutral | :success | :warning | :danger,
          text: String.t(),
          detail: String.t() | nil
        }

  @doc """
  The status derived from a state payload. Precedence: a stalled radio
  whose adapter is plugged in, a recovering one (the adapter drops off
  the bus while it is reset),
  adapter absent, off, daemon error, network error, failsafe, blocked, waiting for the
  bridge, starting/stopped, then running (AP or client).
  """
  @spec status(map()) :: status()
  def status(%{radio: {:error, :stalled}, present?: true}),
    do:
      status(
        "Not responding",
        :danger,
        "The HaLow adapter stopped responding. Unplug and replug it, or reboot."
      )

  def status(%{radio: :recovering}),
    do: status("Recovering", :warning, "The HaLow adapter stopped responding. Resetting it…")

  def status(%{present?: false}),
    do: status("Not connected", :neutral, "Adapter not connected")

  def status(%{mode: :off}), do: status("Off", :neutral, "Wi-Fi HaLow is off")

  def status(%{daemon: {:error, reason}}),
    do: status("Error", :danger, daemon_error_copy(reason))

  def status(%{network: {:error, reason}}),
    do: status("Error", :danger, network_error_copy(reason))

  def status(%{failsafe?: true}),
    do:
      status(
        "Failsafe",
        :danger,
        "Radio started without its board calibration file; do not use"
      )

  def status(%{network: {:blocked, :needs_ethernet}}),
    do:
      status(
        "Needs Ethernet",
        :warning,
        "Needs a wired Ethernet connection",
        "The access point bridges onto the wired network, so this device must be " <>
          "connected by Ethernet."
      )

  def status(%{network: {:blocked, :unsupported_topology}}),
    do: status("Unsupported", :warning, "Routed access points aren't supported yet")

  def status(%{network: {:blocked, _reason}}),
    do: status("Blocked", :warning, "Blocked by the device's network setup")

  def status(%{network: :waiting_bridge}),
    do: status("Starting", :neutral, "Waiting for network bridge")

  def status(%{daemon: :starting}), do: status("Starting", :neutral, "Starting…")
  def status(%{daemon: :stopped}), do: status("Stopped", :neutral, "Stopped")

  def status(%{daemon: :running, mode: :ap} = payload),
    do: status("AP running", :success, "Access point running", ap_detail(payload[:ap]))

  def status(%{daemon: :running, mode: :client} = payload), do: client_status(payload)

  def status(_payload), do: status("Unknown", :neutral, "Status unknown")

  defp status(label, variant, text, detail \\ nil),
    do: %{label: label, variant: variant, text: text, detail: detail}

  # `client.state` is the supplicant's link state once the server has read
  # it (`nil` before): a link that is not up is "Connecting" whatever the
  # addressing says.
  defp client_status(payload) do
    client = payload[:client] || %{}
    ssid = client[:ssid]
    ip = client[:ip]
    link = client_link(client)

    case {client[:state], payload[:network]} do
      {state, _network} when state not in [nil, :completed] ->
        status("Connecting", :neutral, connecting_text(ssid), link_state_label(state))

      {_state, :dhcp} when is_binary(ip) ->
        status(
          "Connected",
          :success,
          connected_text(ssid),
          join_detail([link, "IP address #{ip}"])
        )

      {_state, {:link_only, :ethernet_preferred}} ->
        status("Link only", :neutral, "Ethernet preferred — link only, no IP", link)

      {_state, {:link_only, :policy_deciding}} ->
        status("Link only", :neutral, "Waiting for the network policy — link only, no IP", link)

      # Associated, but no address yet: the link alone is not "Connected".
      _connecting ->
        detail = if link, do: "#{link} · waiting for an IP address"
        status("Connecting", :neutral, connecting_text(ssid), detail)
    end
  end

  @doc """
  The client's association as `"Connected to <bssid> · <rssi> dBm"`, or
  `nil` unless the supplicant reports a completed link.
  """
  @spec client_link(map() | nil) :: String.t() | nil
  def client_link(%{state: :completed} = client) do
    case {client[:bssid], client[:rssi]} do
      {bssid, rssi} when is_binary(bssid) and is_integer(rssi) ->
        "Connected to #{bssid} · #{rssi} dBm"

      {bssid, _rssi} when is_binary(bssid) ->
        "Connected to #{bssid}"

      _ ->
        "Connected"
    end
  end

  def client_link(_client), do: nil

  defp link_state_label(:disconnected), do: "Not connected"
  defp link_state_label(:inactive), do: "Not connected"
  defp link_state_label(:interface_disabled), do: "Interface disabled"
  defp link_state_label(:scanning), do: "Scanning for the network"
  defp link_state_label(state) when state in [:authenticating, :associating], do: "Joining"

  defp link_state_label(state) when state in [:associated, :four_way_handshake, :group_handshake],
    do: "Authenticating"

  defp link_state_label(_state), do: nil

  defp join_detail(parts) do
    case Enum.filter(parts, &is_binary/1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp connected_text(ssid) when is_binary(ssid), do: "Connected to #{ssid}"
  defp connected_text(_ssid), do: "Connected"

  defp connecting_text(ssid) when is_binary(ssid), do: "Connecting to #{ssid}…"
  defp connecting_text(_ssid), do: "Connecting…"

  # `SSID · Channel N · W MHz · F MHz`, skipping unknown parts; `nil` when nothing is known.
  defp ap_detail(ap) when is_map(ap) do
    parts =
      [
        ap[:ssid],
        ap[:channel] && "Channel #{ap[:channel]}",
        ap[:width_mhz] && "#{ap[:width_mhz]} MHz",
        freq_label(ap[:freq_mhz])
      ]
      |> Enum.filter(&is_binary/1)

    if parts == [], do: nil, else: Enum.join(parts, " · ")
  end

  defp ap_detail(_ap), do: nil

  # Copy for a daemon error reason.
  defp daemon_error_copy(:crashloop),
    do: "The HaLow radio keeps crashing. It retries after a settings change or a replug."

  defp daemon_error_copy(:no_netdev), do: "The adapter's network interface didn't appear."

  defp daemon_error_copy({:module, {:regdom_mismatch, _cc}}),
    do: "The radio's regulatory domain doesn't match the configured country."

  defp daemon_error_copy({:module, _reason}), do: "The HaLow driver failed to load."
  defp daemon_error_copy(_reason), do: "The HaLow radio stopped unexpectedly. Retrying."

  # Copy for a network error reason.
  defp network_error_copy(:bridge_missing), do: "The network bridge didn't come up."
  defp network_error_copy(_reason), do: "Couldn't set up networking for HaLow. Retrying."

  @doc "Label for a mode."
  @spec mode_label(term()) :: String.t()
  def mode_label(:ap), do: "Access point"
  def mode_label(:client), do: "Client"
  def mode_label(_mode), do: "Off"

  # A centre frequency in MHz as `"916.0 MHz"`, or `nil`.
  defp freq_label(mhz) when is_number(mhz),
    do: :erlang.float_to_binary(mhz / 1, decimals: 1) <> " MHz"

  defp freq_label(_mhz), do: nil

  @doc "Channel select options for `width` in `country`: `{\"28 — 916.0 MHz\", 28}`."
  @spec channel_options(String.t(), integer()) :: [{String.t(), pos_integer()}]
  def channel_options(country, width) do
    for channel <- Channels.channels(country, width) do
      case freq_label(Channels.center_freq_mhz(country, channel)) do
        nil -> {"#{channel}", channel}
        freq -> {"#{channel} — #{freq}", channel}
      end
    end
  end

  @doc """
  The stations to list as connected: those the AP has authorized (a
  station still authenticating, or failing its handshake, is not). `nil`
  (not reported) stays `nil`.
  """
  @spec connected_stations([map()] | nil) :: [map()] | nil
  def connected_stations(stations) when is_list(stations),
    do: Enum.filter(stations, &(&1[:authorized?] != false))

  def connected_stations(_stations), do: nil

  @doc "A station row's signal, tolerant of missing keys."
  @spec station_signal(map()) :: String.t()
  def station_signal(station) do
    case station[:signal_dbm] do
      dbm when is_integer(dbm) -> "#{dbm} dBm"
      _ -> "—"
    end
  end

  @doc "A station row's connected time, tolerant of missing keys."
  @spec station_connected(map()) :: String.t()
  def station_connected(station) do
    case station[:connected_secs] do
      secs when is_integer(secs) and secs >= 3600 ->
        "#{div(secs, 3600)}h #{div(rem(secs, 3600), 60)}m"

      secs when is_integer(secs) and secs >= 60 ->
        "#{div(secs, 60)}m #{rem(secs, 60)}s"

      secs when is_integer(secs) and secs >= 0 ->
        "#{secs}s"

      _ ->
        "—"
    end
  end

  # ── Drawer ────────────────────────────────────────────────────────────

  attr(:payload, :map, required: true)
  attr(:settings, :map, default: nil, doc: "redacted settings; nil while unavailable")
  attr(:draft, :map, default: nil)
  attr(:slot, :string, default: @row_label)
  attr(:errors, :map, default: %{}, doc: "field key => copy")
  attr(:can_save?, :boolean, default: false)
  attr(:dirty?, :boolean, default: false)
  attr(:confirm?, :boolean, default: false)
  attr(:bridge_change?, :boolean, default: false)
  attr(:pass_edit, :any, default: MapSet.new())
  attr(:rev, :integer, default: 0)

  def halow_drawer(assigns) do
    assigns =
      assigns
      |> assign(:status, status(assigns.payload))
      |> assign(:error?, status(assigns.payload).variant == :danger)

    # A modal dialog like `UI.modal/1`: on open (client side only) the
    # focused element is remembered and focus moves into the drawer; Tab
    # stays inside it; Escape closes it; on close focus goes back.
    ~H"""
    <div
      id="halow-drawer-overlay"
      phx-mounted={JS.push_focus() |> JS.focus_first(to: "#halow-drawer")}
      phx-remove={JS.pop_focus()}
      phx-window-keydown="close_halow_drawer"
      phx-key="escape"
      class="fixed inset-0 z-[90] flex justify-end animate-fade"
    >
      <div phx-click="close_halow_drawer" class="absolute inset-0 bg-overlay"></div>
      <.focus_wrap
        id="halow-drawer"
        role="dialog"
        aria-modal="true"
        aria-labelledby="halow-drawer-title"
        class="relative w-[440px] max-w-full bg-raised h-full shadow-lg overflow-auto animate-slide-in flex flex-col"
      >
        <%!-- Header --%>
        <div class="px-6 py-5 border-b border-border-1 flex items-start gap-3">
          <div class="w-10 h-10 rounded-md bg-accent-soft text-accent flex items-center justify-center flex-none">
            <.port_glyph kind={:halow} size={22} />
          </div>
          <div class="flex-1 min-w-0">
            <div class="text-xs font-bold text-fg-3 tracking-caps">{@slot}</div>
            <div id="halow-drawer-title" class="text-lg font-semibold tracking-tight mt-0.5">
              Wi-Fi HaLow
            </div>
            <div class="mt-2">
              <.badge variant={@status.variant} dot>{@status.label}</.badge>
            </div>
            <div id="halow-status" role="status" aria-live="polite" class="mt-2 text-sm text-fg-2">
              <div class={if @error?, do: "text-danger", else: "text-fg-1"}>{@status.text}</div>
              <div :if={@status.detail} class="text-fg-3 mt-0.5">{@status.detail}</div>
            </div>
          </div>
          <.button variant={:ghost} size={:sm} phx-click="close_halow_drawer" aria-label="Close">
            <.icon name={:x} size={16} />
          </.button>
        </div>

        <%!-- Last daemon output, collapsed, only alongside an error. --%>
        <div :if={@error? and @payload.last_log != []} class="px-6 py-3 border-b border-border-1">
          <details>
            <summary class="text-sm text-fg-2 cursor-pointer">Last log lines</summary>
            <pre class="mt-2 p-3 rounded-md bg-sunken text-[11px] font-mono text-fg-2 overflow-auto max-h-[200px] whitespace-pre-wrap">{Enum.join(@payload.last_log, "\n")}</pre>
          </details>
        </div>

        <%!-- Identity --%>
        <dl class="px-6 py-4 m-0 grid grid-cols-[120px_1fr] gap-x-4 gap-y-2.5 text-sm">
          <dt class="text-fg-3">Adapter</dt>
          <dd class="m-0 text-fg-1">Morse Micro MM8108</dd>
          <dt class="text-fg-3">Interface</dt>
          <dd class="m-0 text-fg-1 font-mono">{@payload.ifname || "—"}</dd>
          <dt class="text-fg-3">MAC</dt>
          <dd class="m-0 text-fg-1 font-mono">{@payload.mac || "—"}</dd>
          <dt class="text-fg-3">Country</dt>
          <dd class="m-0 text-fg-1">{(@settings && @settings.country) || "—"}</dd>
        </dl>

        <div :if={is_nil(@settings) or is_nil(@draft)} class="px-6 py-4 border-t border-border-1">
          <div class="flex items-start gap-2.5 px-3.5 py-3 rounded-md bg-sunken text-sm text-fg-2">
            <.icon name={:info} size={16} stroke={2.0} />
            <span>Wi-Fi HaLow settings are unavailable right now.</span>
          </div>
        </div>

        <.halow_form
          :if={@settings && @draft}
          payload={@payload}
          settings={@settings}
          draft={@draft}
          errors={@errors}
          can_save?={@can_save?}
          dirty?={@dirty?}
          confirm?={@confirm?}
          bridge_change?={@bridge_change?}
          pass_edit={@pass_edit}
          rev={@rev}
        />
      </.focus_wrap>
    </div>
    """
  end

  attr(:payload, :map, required: true)
  attr(:settings, :map, required: true)
  attr(:draft, :map, required: true)
  attr(:errors, :map, required: true)
  attr(:can_save?, :boolean, required: true)
  attr(:dirty?, :boolean, required: true)
  attr(:confirm?, :boolean, required: true)
  attr(:bridge_change?, :boolean, required: true)
  attr(:pass_edit, :any, required: true)
  attr(:rev, :integer, required: true)

  defp halow_form(assigns) do
    ~H"""
    <form
      id={"halow-form-#{@rev}"}
      phx-change="halow_change"
      phx-submit="halow_save"
      phx-auto-recover="ignore"
      class="flex flex-col flex-1"
    >
      <%!-- Mode (segmented) --%>
      <div class="px-6 py-4 border-t border-border-1">
        <div id="halow-mode-label" class="text-xs font-semibold text-fg-3 uppercase tracking-caps mb-2">
          Mode
        </div>
        <div role="group" aria-labelledby="halow-mode-label" class="flex gap-1.5">
          <.mode_button mode="off" current={@draft.mode} label="Off" />
          <.mode_button mode="ap" current={@draft.mode} label="Access point" />
          <.mode_button mode="client" current={@draft.mode} label="Client" />
        </div>
        <div :if={@errors[:mode]} class="text-xs text-danger mt-1.5">{@errors[:mode]}</div>
      </div>

      <div class="px-6 py-4 border-t border-border-1 flex flex-col gap-3.5">
        <.field label="Country" for="halow-country" error={@errors[:country]}>
          <select id="halow-country" name="country" class={select_class()}>
            <option :for={code <- Channels.countries()} value={code} selected={code == @draft.country}>
              {code}
            </option>
          </select>
        </.field>

        <%!-- Access point --%>
        <div :if={@draft.mode == :ap} class="flex flex-col gap-3.5">
          <.field label="Network name (SSID)" for="halow-ap-ssid" error={@errors[{:ap, :ssid}]}>
            <.text_input
              id="halow-ap-ssid"
              name="ap_ssid"
              value={@draft.ap.ssid}
              autocomplete="off"
              phx-debounce="300"
            />
          </.field>

          <.passphrase_field
            section="ap"
            stored?={get_in(@settings, [:ap, :passphrase_set?]) == true}
            editing?={MapSet.member?(@pass_edit, :ap)}
            error={@errors[{:ap, :passphrase}]}
            rev={@rev}
          />

          <div class="grid grid-cols-2 gap-3">
            <.field label="Channel width" for="halow-ap-width" error={@errors[{:ap, :width_mhz}]}>
              <select id="halow-ap-width" name="ap_width" class={select_class()}>
                <option
                  :for={width <- Channels.widths(@draft.country)}
                  value={width}
                  selected={width == @draft.ap.width_mhz}
                >
                  {width} MHz
                </option>
              </select>
            </.field>
            <.field label="Channel" for="halow-ap-channel" error={@errors[{:ap, :channel}]}>
              <select id="halow-ap-channel" name="ap_channel" class={select_class()}>
                <option
                  :for={{label, channel} <- channel_options(@draft.country, @draft.ap.width_mhz)}
                  value={channel}
                  selected={channel == @draft.ap.channel}
                >
                  {label}
                </option>
              </select>
            </.field>
          </div>

          <div class="flex items-start gap-2.5 px-3.5 py-3 rounded-md bg-sunken text-sm text-fg-2">
            <.icon name={:info} size={16} stroke={2.0} />
            <span>Clients join your Ethernet network (bridged).</span>
          </div>

          <.stations stations={connected_stations(get_in(@payload, [:ap, :stations]))} />
        </div>

        <%!-- Client --%>
        <div :if={@draft.mode == :client} class="flex flex-col gap-3.5">
          <.field label="Network name (SSID)" for="halow-client-ssid" error={@errors[{:client, :ssid}]}>
            <.text_input
              id="halow-client-ssid"
              name="client_ssid"
              value={@draft.client.ssid}
              autocomplete="off"
              phx-debounce="300"
            />
          </.field>

          <.passphrase_field
            section="client"
            stored?={get_in(@settings, [:client, :passphrase_set?]) == true}
            editing?={MapSet.member?(@pass_edit, :client)}
            error={@errors[{:client, :passphrase}]}
            rev={@rev}
          />

          <dl
            :if={@payload.mode == :client}
            class="m-0 grid grid-cols-[120px_1fr] gap-x-4 gap-y-2.5 text-sm"
          >
            <dt class="text-fg-3">Link</dt>
            <dd class="m-0 text-fg-1">
              {client_link(@payload[:client]) || status(@payload).text}
            </dd>
            <dt class="text-fg-3">IP address</dt>
            <dd class="m-0 text-fg-1 font-mono">{get_in(@payload, [:client, :ip]) || "—"}</dd>
          </dl>
        </div>
      </div>

      <%!-- Save (pinned to the bottom of the drawer) --%>
      <div class="mt-auto px-6 py-4 border-t border-border-1 flex flex-col gap-3">
        <div :if={@errors[:general]} id="halow-save-error" role="alert" class="text-sm text-danger">
          {@errors[:general]}
        </div>

        <div
          :if={@confirm?}
          id="halow-bridge-confirm"
          role="alert"
          class="flex items-start gap-2.5 px-3.5 py-3 rounded-md bg-warning-soft text-sm text-warning"
        >
          <.icon name={:alert} size={16} stroke={2.0} />
          <span :if={@draft.mode == :ap}>
            This moves the device's network connection onto a bridge. The connection will drop
            for a few seconds.
          </span>
          <span :if={@draft.mode != :ap}>
            This turns off the access point and moves the device's network connection off the
            bridge. Anything connected through the access point, including this page if it is,
            must reconnect through another network.
          </span>
        </div>

        <div class="flex items-center gap-2">
          <div :if={@bridge_change? and not @confirm? and @dirty?} class="flex-1 text-sm text-fg-3">
            {if @draft.mode == :ap,
              do: "Saving briefly interrupts the device's network connection.",
              else: "Saving turns off the access point."}
          </div>
          <div :if={not (@bridge_change? and not @confirm? and @dirty?)} class="flex-1"></div>
          <.button :if={@confirm?} variant={:ghost} size={:sm} phx-click="halow_cancel_confirm">
            Cancel
          </.button>
          <.button
            :if={@confirm?}
            id="halow-confirm-save"
            variant={:primary}
            size={:sm}
            type="submit"
            name="halow_confirm"
            value="true"
          >
            Save and reconnect
          </.button>
          <.button :if={@dirty? and not @confirm?} variant={:ghost} size={:sm} phx-click="halow_discard">
            Discard
          </.button>
          <.button
            :if={not @confirm?}
            id="halow-save"
            variant={:primary}
            size={:sm}
            type="submit"
            disabled={not @can_save?}
          >
            Save
          </.button>
        </div>
      </div>
    </form>
    """
  end

  attr(:mode, :string, required: true)
  attr(:current, :atom, required: true)
  attr(:label, :string, required: true)

  defp mode_button(assigns) do
    assigns = assign(assigns, :active?, to_string(assigns.current) == assigns.mode)

    ~H"""
    <.button
      variant={if @active?, do: :primary, else: :secondary}
      size={:sm}
      phx-click="halow_set_mode"
      phx-value-mode={@mode}
      aria-pressed={"#{@active?}"}
    >
      {@label}
    </.button>
    """
  end

  # A passphrase is write-only: with one stored the field reads "Passphrase
  # set" with a Change affordance and no input; the input is client-owned
  # (`phx-update="ignore"`, keyed by `rev` so a save or discard recreates
  # it empty) and never carries a value from the server.
  attr(:section, :string, required: true)
  attr(:stored?, :boolean, required: true)
  attr(:editing?, :boolean, required: true)
  attr(:error, :string, default: nil)
  attr(:rev, :integer, required: true)

  defp passphrase_field(assigns) do
    assigns = assign(assigns, :input_id, "halow-#{assigns.section}-passphrase-#{assigns.rev}")

    ~H"""
    <.field
      :if={@stored? and not @editing?}
      label="Passphrase"
      error={@error}
      help="Saved on the device. It can't be shown."
    >
      <div class="flex items-center gap-2">
        <div class="flex-1 flex items-center gap-2 h-9 px-3 rounded-md border border-border-1 bg-sunken text-sm text-fg-2">
          <.icon name={:lock} size={14} /> Passphrase set
        </div>
        <.button
          variant={:secondary}
          size={:sm}
          phx-click="halow_edit_passphrase"
          phx-value-section={@section}
        >
          Change
        </.button>
      </div>
    </.field>

    <.field
      :if={not @stored? or @editing?}
      label={if @stored?, do: "New passphrase", else: "Passphrase"}
      for={@input_id}
      error={@error}
      help="8–63 characters. WPA3 (SAE)."
    >
      <div class="flex items-center gap-2">
        <input
          type="password"
          id={@input_id}
          name={"#{@section}_passphrase"}
          autocomplete="new-password"
          phx-update="ignore"
          phx-debounce="300"
          class="h-9 px-3 w-full rounded-md text-base outline-none border border-border-strong bg-surface text-fg-1 transition-[border-color,box-shadow] duration-150 focus:border-accent focus:shadow-focus placeholder:text-fg-4"
        />
        <.button
          :if={@stored?}
          variant={:ghost}
          size={:sm}
          phx-click="halow_keep_passphrase"
          phx-value-section={@section}
        >
          Keep current
        </.button>
      </div>
    </.field>
    """
  end

  # `nil` is "not reported" (no status read has succeeded yet, or the AP
  # is not running), never a measured zero.
  attr(:stations, :any, required: true)

  defp stations(assigns) do
    ~H"""
    <div>
      <.eyebrow>Connected stations</.eyebrow>
      <div
        :if={not is_list(@stations)}
        class="mt-2 px-3.5 py-3 rounded-md border border-border-1 text-sm text-fg-3"
      >
        Connected stations aren't reported yet
      </div>
      <div
        :if={@stations == []}
        class="mt-2 px-3.5 py-3 rounded-md border border-border-1 text-sm text-fg-3"
      >
        No stations connected
      </div>
      <table :if={is_list(@stations) and @stations != []} class="mt-2 w-full border-collapse text-sm">
        <thead>
          <tr class="bg-sunken">
            <th class="text-left text-xs font-bold uppercase tracking-wide text-fg-1 px-3 py-2">MAC</th>
            <th class="text-left text-xs font-bold uppercase tracking-wide text-fg-1 px-3 py-2">Signal</th>
            <th class="text-left text-xs font-bold uppercase tracking-wide text-fg-1 px-3 py-2">Connected</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={station <- @stations} class="border-b border-border-2">
            <td class="px-3 py-2 font-mono text-fg-1">{station_mac(station)}</td>
            <td class="px-3 py-2 tabular-nums text-fg-1">{station_signal(station)}</td>
            <td class="px-3 py-2 tabular-nums text-fg-1">{station_connected(station)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp station_mac(station) when is_map(station) do
    case station[:mac] do
      mac when is_binary(mac) -> mac
      _ -> "—"
    end
  end

  # The same look as `UI.text_input/1`, for a select.
  defp select_class,
    do:
      "h-9 px-3 w-full rounded-md text-base outline-none border border-border-strong bg-surface " <>
        "text-fg-1 focus:border-accent focus:shadow-focus"
end
