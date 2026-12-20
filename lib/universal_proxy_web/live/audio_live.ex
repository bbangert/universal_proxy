defmodule UniversalProxyWeb.AudioLive do
  @moduledoc """
  Audio tab — per-output Sendspin player cards.

  Lists every ALSA output currently surfaced by
  `UniversalProxy.Audio.list_outputs/0` and exposes per-output controls
  for friendly name, volume, mute, and enable/disable. Connection /
  stream / error state from the supervised C++ binary lands here via
  the `"sendspin:state"` PubSub topic and patches the card in place
  without a full re-fetch.

  Subscribes to three topics in `mount/3` so the page stays current:

    * `"sendspin:output_added"`   — new hardware appeared (hotplug)
    * `"sendspin:output_removed"` — hardware went away
    * `"sendspin:state"`          — config change OR binary-emitted event

  The `{slot_sub, vid, pid}` tuple key is opaque in the DOM: encoded as
  URL-safe base64 of `:erlang.term_to_binary/1` and decoded via
  `UniversalProxyWeb.OpaqueKey` on the way back in. The shape is
  asserted post-decode so a malformed param surfaces as an ignored event,
  never as a crash.

  Renames open a confirm modal because every save re-advertises over
  mDNS, which momentarily disconnects any paired Sendspin server. The
  earlier inline-blur rename pattern made accidental clicks user-
  hostile; the modal forces an explicit commit step.

  ## Audio inputs

  Below the outputs grid, a read-only "Audio inputs" section lists
  every USB capture card surfaced by `UniversalProxy.Audio.Input.list_inputs/0`
  (the `source@v1` mirror of the outputs above). It subscribes to the
  three `"sendspin:input_*"` topics `Audio.Input.Server` owns, keyed by
  the same `{slot_sub, vid, pid}` tuple and the same base64 encode/decode
  helpers as the outputs above.

  Pairing requires an explicit local consent gesture: an "Allow pairing"
  button opens a 5-minute window on the source (`Audio.Input.allow_pairing/1`)
  before it will answer Music Assistant's pairing offer. Once pairing runs, the
  device DISPLAYS the derived PIN and the operator types it into Music
  Assistant — never the other way around. `:pairing` status therefore renders
  one of: the "Allow pairing" button (offer pending, no window), an active
  "waiting" state (window open), or the PIN (once derived). While the window
  is open, or a PIN shows, a "Cancel pairing" button closes the window and
  ends the code attempt, clearing the PIN (`Audio.Input.cancel_pairing/1`);
  if the input server does not answer, an error flash says so. After a
  failed attempt the "Allow pairing" button stays, with a note that Music
  Assistant has to start pairing again: each of its offers admits one
  attempt.

  Each input card's "Pairing" disclosure can reveal its Sendspin pairing
  token, read on demand through `Audio.Input.pairing_token/1` exactly like an
  output's: the operator pastes it into Music Assistant to pair over the
  Pairing PSK method, with no PIN or consent gesture. A revealed input token
  hides itself after a minute and when the disclosure closes. The disclosure
  also lists the servers the input is paired with (`server_id` short form and
  when), with "Unpair" per server, "Unpair all" and "Regenerate pairing
  token" (`Audio.Input.unpair/2`, `Audio.Input.regenerate_pairing_token/1`),
  each armed by a first click and confirmed by a second.

  Residual risk: the device UI is plain HTTP and unauthenticated, so a
  revealed token crosses the LAN in the clear in a LiveView diff, and anyone
  who can open this page can reveal it. Holding it lets a server pair with the
  input and stream its live audio. Revealing is deliberate and short-lived,
  the paired-server list makes an unexpected pairing visible, and Regenerate
  (plus Unpair) revokes a leaked token; gating the UI itself is separate work.

  ## HDMI-CEC

  An output whose ALSA card is paired with a CEC adapter
  (`UniversalProxy.Cec.list_adapters/0`) shows the receiver's status as a
  pill, kept current by `{:cec_adapters, adapters}` on
  `UniversalProxy.Cec.topic/0`, and an auto-wake toggle (the output's
  `cec_auto_wake` setting). A second row holds the "Control receiver
  volume" toggle (`cec_volume`) and, while it is on, the optional
  "Max volume" ceiling (`cec_volume_max`); a "Receiver" badge beside the
  volume number marks an output whose slider is currently driving the
  receiver (`volume_external`). Outputs on unpaired cards, and every
  output on a build without CEC, show none of this.

  ## Home Assistant pairing

  Each output card and each input card has a "Pair through Home Assistant"
  toggle that selects the one Sendspin client reported to Home Assistant
  (`UniversalProxy.Audio.HomeAssistantPairing`), so HA can hand its
  pairing token to Music Assistant. Turning it on for one card turns it
  off for any other, output or input; the selection follows
  `{:home_assistant_pairing, %{kind, key, name} | nil}` on
  `HomeAssistantPairing.topic/0`. A selected client that isn't present
  (unplugged, or plugged into another USB port, which gives it a new key)
  shows as a notice in its section, naming it, with a Clear button. The
  token itself never reaches this view through the toggle.

  ## MilkDrop visualizer

  While `UniversalProxy.MilkDrop.enabled?/0`, a "MilkDrop visualizer"
  section (`UniversalProxyWeb.MilkDropComponent`) sits below the outputs,
  and this LiveView subscribes to the MilkDrop settings, pack and preset
  index topics and forwards their messages to it. A boolean
  `:milkdrop_ui_override` app env overrides the flag, for host tests (the
  flag is compile-time false on the host; see
  `UniversalProxyWeb.Components.MilkDropUI.enabled?/0`).
  """

  use UniversalProxyWeb, :live_view

  defmodule RevealedToken do
    @moduledoc false
    # A pairing token the user chose to reveal. Wrapped so a LiveView
    # crash report (which inspects the socket assigns) cannot print it.
    @derive {Inspect, except: [:token]}
    @enforce_keys [:token]
    # `ref` tags an input token's auto-hide timer.
    defstruct [:token, :ref]

    @type t :: %__MODULE__{token: String.t(), ref: reference() | nil}
  end

  require Logger

  import UniversalProxyWeb.Components.UI
  import UniversalProxyWeb.Components.Icons
  import UniversalProxyWeb.Components.Audio

  alias UniversalProxy.Audio
  alias UniversalProxy.Audio.HomeAssistantPairing
  alias UniversalProxy.Audio.Input
  alias UniversalProxy.Bluetooth
  alias UniversalProxy.Bluetooth.AudioManager
  alias UniversalProxy.Cec
  alias UniversalProxy.MilkDrop
  alias UniversalProxyWeb.Components.MilkDropUI
  alias UniversalProxyWeb.MilkDropComponent
  alias UniversalProxyWeb.OpaqueKey

  # How long a Bluetooth output keeps a "Reconnecting" placeholder card
  # after its PCM vanishes (a BT disconnect removes the ALSA PCM, like a
  # USB unplug). If the headset reconnects within this window the real
  # card replaces the placeholder; otherwise the card disappears and the
  # device lives on as Disconnected on the Bluetooth tab (its durable
  # home — see the plan's Open decision #1).
  @bt_reconnect_grace_ms 20_000

  @line_sense_min -90
  @line_sense_max -20
  @line_sense_invalid "Threshold must be a whole number from −#{abs(@line_sense_min)} to −#{abs(@line_sense_max)} dBFS."

  # mDNS TXT record total size cap is 255 bytes; we use ~64 chars to
  # leave headroom for the `name=` prefix and any other TXT attrs the
  # binary advertises. Control chars (< 0x20, DEL 0x7F) would break the
  # TXT wire format and also have no business in a user-facing name.
  @friendly_name_max 64

  # How often a page mounted while the input subsystem was down asks again.
  @inputs_retry_ms 1_000

  @impl true
  def mount(_params, _session, socket) do
    outputs = Audio.list_outputs()
    # Synchronous GenServer read, same reasoning as `Audio.list_outputs/0`
    # above: this is a cheap in-memory lookup, not a DB query, so it needs
    # no `assign_async` — and `Audio.Input.fetch_inputs/0` degrades to
    # `:error` (via `catch :exit`) when the input subtree is down or still
    # starting; it is asked again until it answers (`:load_inputs`).
    {inputs, inputs_loaded?} =
      case Input.fetch_inputs() do
        {:ok, inputs} -> {inputs, true}
        :error -> {[], false}
      end

    milkdrop? = MilkDropUI.enabled?()

    if connected?(socket) do
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, "sendspin:output_added")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, "sendspin:output_removed")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, "sendspin:state")
      # Bluetooth connection events drive the brief "Reconnecting" card.
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, "bluetooth:audio")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, "sendspin:input_added")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, "sendspin:input_removed")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, "sendspin:input_state")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, Cec.topic())
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, HomeAssistantPairing.topic())

      unless inputs_loaded?, do: Process.send_after(self(), :load_inputs, @inputs_retry_ms)

      if milkdrop? do
        Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())
        Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.pack_topic())
        Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.Index.topic())
      end
    end

    {:ok,
     socket
     |> assign(:page_title, "Audio")
     |> assign(:milkdrop?, milkdrop?)
     |> assign(:friendly_name_max, @friendly_name_max)
     |> assign(:outputs, build_outputs_map(outputs))
     # mac → "hciN" for Bluetooth outputs (the bound-radio pill). Built by
     # joining AudioManager.list_headphones (mac→adapter) with the radio
     # list (adapter→hci); refreshed on output/BT-connection changes.
     |> assign(:bt_meta, build_bt_meta())
     # ALSA card index → CEC pill, for outputs whose card has an adapter.
     |> assign(:cec, cec_by_card(Cec.list_adapters()))
     # mac → %{name} placeholders shown while a dropped BT device is
     # reconnecting (keyed by device MAC). Empty on non-BT targets.
     |> assign(:reconnecting, %{})
     # Rename modal state. `rename_target` holds the DOM-encoded key of
     # the card whose name is being edited; `nil` means the modal is
     # closed. `rename_draft` mirrors the input value live (the modal
     # form uses `phx-change="rename_draft"` so every keystroke
     # updates the server-side draft; this drives the live char
     # counter and the save-disabled guard). Cheap enough for a
     # rename surface that isn't a high-throughput input.
     |> assign(:rename_target, nil)
     |> assign(:rename_draft, "")
     # Per-card "more" disclosure (footer chevron expands to show card
     # index + client_id). Tracking as a MapSet keyed on the same
     # encoded ids the cards use.
     |> assign(:more_open, MapSet.new())
     # Per-card Sendspin pairing token disclosure, keyed by the encoded
     # card id: a `RevealedToken` while shown, or the reason it could not
     # be read. Absent means hidden. The token is read on demand only and
     # dropped again on Hide / disclosure close / output removal.
     |> assign(:pairing_tokens, %{})
     # The same, for input cards (a separate map: an input and an output of one
     # USB device share a key).
     |> assign(:input_pairing_tokens, %{})
     # Input cards whose "Pairing" disclosure is open, and the one destructive
     # pairing action armed by a first click (`{id, action}`), if any.
     |> assign(:input_more_open, MapSet.new())
     |> assign(:input_armed, nil)
     # Per-input-card failure text from a revocation action that didn't land
     # (the input subsystem was down), so the operator can retry.
     |> assign(:input_action_errors, %{})
     # The output or input reported to Home Assistant (`%{kind, id, key,
     # name}`, `id` encoded like a card's), or nil. It needn't be a shown
     # card: a selected client that is unplugged stays selected.
     |> assign(:ha_pairing, encode_selection(audio_facade().home_assistant_pairing()))
     # Audio inputs (capture cards), keyed by the same base64-encoded
     # `{slot_sub, vid, pid}` id the outputs map above uses.
     |> assign(:inputs, build_inputs_map(inputs))
     # Whether the input subsystem has answered `fetch_inputs/0`: until it
     # has, an absent input is not known to be unplugged.
     |> assign(:inputs_loaded?, inputs_loaded?)}
  end

  @impl true
  def handle_event("open_rename", %{"id" => id}, socket) do
    case fetch_output(socket, id) do
      {:ok, output} ->
        {:noreply,
         socket
         |> assign(:rename_target, id)
         |> assign(:rename_draft, output.friendly_name)}

      {:error, :not_found} ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_rename", _params, socket) do
    {:noreply, close_rename(socket)}
  end

  def handle_event("rename_draft", %{"value" => raw}, socket) do
    {:noreply, assign(socket, :rename_draft, clean_friendly_name(raw))}
  end

  def handle_event("confirm_rename", _params, socket) do
    with id when is_binary(id) <- socket.assigns.rename_target,
         {:ok, key} <- decode_key(id),
         {:ok, output} <- fetch_output(socket, id),
         {:ok, name} <- sanitize_friendly_name(socket.assigns.rename_draft),
         true <- name != output.friendly_name do
      case Audio.update_config(key, %{friendly_name: name}) do
        :ok ->
          {:noreply, close_rename(socket)}

        {:error, reason} ->
          Logger.warning("Audio rename failed for #{inspect(key)}: #{inspect(reason)}")

          {:noreply,
           socket
           |> close_rename()
           |> put_flash(:error, "Rename failed: #{inspect(reason)}")}
      end
    else
      # `name == current name` returns `false` from the guard above —
      # treat as a soft cancel so the user isn't stuck.
      false ->
        {:noreply, close_rename(socket)}

      _ ->
        {:noreply, close_rename(socket)}
    end
  end

  def handle_event("set_volume", %{"key" => id, "value" => value}, socket) do
    with {:ok, key} <- decode_key(id),
         {volume, ""} <- Integer.parse(to_string(value)) do
      # Server-side `Store.clamp_volume/1` re-clamps anyway; this guard
      # just keeps the form from flooding the GenServer with values that
      # will always be clamped to 0 or 100.
      volume = volume |> max(0) |> min(100)

      case Audio.update_config(key, %{volume: volume}) do
        :ok ->
          {:noreply, socket}

        {:error, reason} ->
          Logger.warning("Audio set_volume failed for #{inspect(key)}: #{inspect(reason)}")
          {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_mute", %{"id" => id}, socket) do
    with {:ok, key} <- decode_key(id),
         {:ok, output} <- fetch_output(socket, id) do
      case Audio.update_config(key, %{muted: not output.muted}) do
        :ok -> {:noreply, socket}
        {:error, _} -> {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_enabled", %{"id" => id}, socket) do
    with {:ok, key} <- decode_key(id),
         {:ok, output} <- fetch_output(socket, id) do
      case Audio.set_enabled(key, not output.enabled) do
        :ok -> {:noreply, socket}
        {:error, _} -> {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_cec_auto_wake", %{"id" => id}, socket) do
    with {:ok, key} <- decode_key(id),
         {:ok, output} <- fetch_output(socket, id) do
      case Audio.update_config(key, %{cec_auto_wake: not Cec.auto_wake?(output)}) do
        :ok ->
          {:noreply, socket}

        {:error, reason} ->
          Logger.warning(
            "Audio CEC auto-wake toggle failed for #{inspect(key)}: #{inspect(reason)}"
          )

          {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_cec_volume", %{"id" => id}, socket) do
    with {:ok, key} <- decode_key(id),
         {:ok, output} <- fetch_output(socket, id) do
      case Audio.update_config(key, %{cec_volume: not Cec.volume_link?(output)}) do
        :ok ->
          {:noreply, socket}

        {:error, reason} ->
          Logger.warning(
            "Audio CEC volume-link toggle failed for #{inspect(key)}: #{inspect(reason)}"
          )

          {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  # Empty input clears the ceiling; anything unparseable is ignored; numbers
  # clamp to 1..100.
  def handle_event("set_cec_volume_max", %{"key" => id, "value" => value}, socket)
      when is_binary(id) and is_binary(value) do
    with {:ok, key} <- decode_key(id),
         {:ok, ceiling} <- parse_ceiling(value) do
      case Audio.update_config(key, %{cec_volume_max: ceiling}) do
        :ok ->
          {:noreply, socket}

        {:error, reason} ->
          Logger.warning(
            "Audio CEC volume ceiling update failed for #{inspect(key)}: #{inspect(reason)}"
          )

          {:noreply, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("set_cec_volume_max", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_more", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> update(:more_open, fn open ->
       if MapSet.member?(open, id) do
         MapSet.delete(open, id)
       else
         MapSet.put(open, id)
       end
     end)
     |> update(:pairing_tokens, &Map.delete(&1, id))}
  end

  def handle_event("show_pairing_token", %{"id" => id}, socket) do
    case read_pairing_token(socket, id) do
      {:ok, token} ->
        {:noreply, put_pairing_token(socket, id, %RevealedToken{token: token})}

      {:error, reason} when reason in [:not_ready, :unavailable] ->
        {:noreply, put_pairing_token(socket, id, reason)}

      {:error, :not_found} ->
        {:noreply, socket}
    end
  end

  def handle_event("hide_pairing_token", %{"id" => id}, socket) do
    {:noreply, update(socket, :pairing_tokens, &Map.delete(&1, id))}
  end

  def handle_event("toggle_input_more", %{"id" => id}, socket) do
    open = socket.assigns.input_more_open

    {:noreply,
     socket
     |> assign(:input_more_open, toggle_member(open, id))
     |> update(:input_pairing_tokens, &Map.delete(&1, id))
     |> update(:input_action_errors, &Map.delete(&1, id))
     |> disarm_input(id)}
  end

  def handle_event("arm_input_action", %{"id" => id, "action" => action} = params, socket) do
    armed =
      case action do
        "unpair" -> unpair_target(Map.get(params, "server"))
        "unpair_all" -> :unpair_all
        "regenerate" -> :regenerate
        _ -> nil
      end

    if armed && Map.has_key?(socket.assigns.inputs, id) do
      {:noreply,
       socket
       |> update(:input_action_errors, &Map.delete(&1, id))
       |> assign(:input_armed, {id, armed})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("disarm_input_action", _params, socket) do
    {:noreply, assign(socket, :input_armed, nil)}
  end

  def handle_event("confirm_input_action", %{"id" => id}, socket) do
    with {^id, action} <- socket.assigns.input_armed,
         true <- Map.has_key?(socket.assigns.inputs, id),
         {:ok, key} <- decode_key(id) do
      case run_input_action(key, action) do
        :ok ->
          socket =
            if action == :regenerate,
              do: update(socket, :input_pairing_tokens, &Map.delete(&1, id)),
              else: socket

          {:noreply,
           socket
           |> update(:input_action_errors, &Map.delete(&1, id))
           |> assign(:input_armed, nil)}

        {:error, _reason} ->
          {:noreply,
           update(
             socket,
             :input_action_errors,
             &Map.put(
               &1,
               id,
               "Couldn't complete that — the input service is unavailable. Try again."
             )
           )}
      end
    else
      _ -> {:noreply, assign(socket, :input_armed, nil)}
    end
  end

  def handle_event("show_input_pairing_token", %{"id" => id}, socket) do
    case read_input_pairing_token(socket, id) do
      {:ok, token} ->
        ref = make_ref()
        Process.send_after(self(), {:hide_input_pairing_token, id, ref}, input_token_reveal_ms())
        {:noreply, put_input_pairing_token(socket, id, %RevealedToken{token: token, ref: ref})}

      {:error, :unavailable} ->
        {:noreply, put_input_pairing_token(socket, id, :unavailable)}

      {:error, :not_found} ->
        {:noreply, socket}
    end
  end

  def handle_event("hide_input_pairing_token", %{"id" => id}, socket) do
    {:noreply, update(socket, :input_pairing_tokens, &Map.delete(&1, id))}
  end

  # Select vs. clear is decided by the selection's owner against the current
  # selection, not this page's copy (another page may have changed it); the
  # view then shows the current one. Only a shown card can be toggled.
  def handle_event("toggle_ha_pairing", %{"id" => id} = params, socket) do
    with {:ok, kind} <- ha_pairing_kind(params),
         true <- Map.has_key?(cards_of(socket, kind), id),
         {:ok, key} <- decode_key(id) do
      ha_pairing_result(socket, key, audio_facade().toggle_home_assistant_pairing(kind, key))
    else
      _ -> {:noreply, socket}
    end
  end

  # The stale notice's Clear, for a client that isn't shown: it clears only
  # while that client is still the one selected, so a click on a notice
  # another page has since replaced clears nothing.
  def handle_event("clear_ha_pairing", %{"id" => id} = params, socket) do
    with {:ok, kind} <- ha_pairing_kind(params),
         {:ok, key} <- decode_key(id) do
      ha_pairing_result(socket, key, audio_facade().clear_home_assistant_pairing(kind, key))
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("clear_ha_pairing", _params, socket), do: {:noreply, socket}

  # Operator consent gesture for pairing a capture card. Opens the source's
  # time-boxed "allow pairing" window; the source stays authoritative over what
  # happens next (it still requires MA to type the derived PIN).
  def handle_event("allow_pairing", %{"id" => id}, socket) do
    case decode_key(id) do
      {:ok, key} -> Input.allow_pairing(key)
      {:error, _} -> :ok
    end

    {:noreply, socket}
  end

  # Operator cancel gesture: closes the source's open window and ends a code
  # attempt. The card updates from the source's events; a server too busy to
  # answer may not have cancelled, so say so rather than look done.
  def handle_event("cancel_pairing", %{"id" => id}, socket) do
    with {:ok, key} <- decode_key(id),
         {:error, :timeout} <- input_facade().cancel_pairing(key) do
      {:noreply, put_flash(socket, :error, "Could not cancel pairing. Try again.")}
    else
      _ -> {:noreply, socket}
    end
  end

  # Line-sense (signal detection) controls. The card updates from the
  # `input_state` broadcast the save triggers, so nothing is applied here.
  def handle_event("toggle_line_sense", %{"id" => id}, socket) when is_binary(id) do
    with {:ok, key} <- decode_key(id),
         {:ok, input} <- Map.fetch(socket.assigns.inputs, id) do
      enabled = not input.line_sense.enabled

      case line_sense_result(key, %{enabled: enabled}) do
        :ok -> {:noreply, socket}
        {:error, message} -> {:noreply, put_flash(socket, :error, message)}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  # Both `change` (blur-debounced) and `submit` land here, so Enter can save
  # twice; the saves are idempotent, same as the CEC ceiling field.
  def handle_event("set_line_sense_threshold", %{"key" => id, "value" => value}, socket)
      when is_binary(id) and is_binary(value) do
    with {:ok, key} <- decode_key(id),
         true <- Map.has_key?(socket.assigns.inputs, id) do
      result =
        case parse_threshold(value) do
          {:ok, dbfs} -> line_sense_result(key, %{threshold_dbfs: dbfs})
          :error -> {:error, @line_sense_invalid}
        end

      case result do
        :ok ->
          {:noreply, socket}

        {:error, message} ->
          {:noreply, socket |> put_flash(:error, message) |> reset_threshold(id)}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_line_sense", _params, socket), do: {:noreply, socket}
  def handle_event("set_line_sense_threshold", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:sendspin_output_added, output}, socket) do
    card = build_card(output)

    socket =
      socket
      |> update(:outputs, &Map.put(&1, encode_key(output.key), card))
      |> assign(:bt_meta, build_bt_meta())

    # A reconnected headset replaces its placeholder (and cancels its timer).
    socket =
      case card.bt_mac do
        nil -> socket
        mac -> drop_reconnecting(socket, mac)
      end

    {:noreply, socket}
  end

  def handle_info({:sendspin_output_removed, %{key: key}}, socket) do
    id = encode_key(key)
    removed = Map.get(socket.assigns.outputs, id)

    socket =
      socket
      |> update(:outputs, &Map.delete(&1, id))
      |> update(:more_open, &MapSet.delete(&1, id))
      |> update(:pairing_tokens, &Map.delete(&1, id))
      |> maybe_start_reconnecting(key, removed)
      |> assign(:bt_meta, build_bt_meta())

    socket =
      if socket.assigns.rename_target == id, do: close_rename(socket), else: socket

    {:noreply, socket}
  end

  # A BT connection change can move a device in/out of the reconnecting
  # set and re-binds the hci map. The actual card add/remove arrives via
  # the sendspin output topics; here we just keep the hci pills fresh.
  def handle_info({:bt_audio, :connection, _mac, _status}, socket) do
    {:noreply, assign(socket, :bt_meta, build_bt_meta())}
  end

  def handle_info({:bt_audio, _kind, _mac, _payload}, socket), do: {:noreply, socket}

  def handle_info({:drop_reconnecting, mac, token}, socket) do
    # Ignore a stale timer: only prune when this is still the current grace
    # timer for that MAC (a drop→return→drop may have superseded it).
    case socket.assigns.reconnecting do
      %{^mac => %{token: ^token}} -> {:noreply, drop_reconnecting(socket, mac)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:sendspin_state, key, partial}, socket) do
    id = encode_key(key)

    case Map.fetch(socket.assigns.outputs, id) do
      {:ok, card} ->
        {:noreply,
         assign(socket, :outputs, Map.put(socket.assigns.outputs, id, merge_card(card, partial)))}

      :error ->
        # State for a key we don't know about — ignore. The next
        # `:sendspin_output_added` (if any) will repopulate.
        {:noreply, socket}
    end
  end

  # Assigning an equal map is a no-op for change tracking, so adapter
  # updates that don't change any pill (a receiver timestamp) cost nothing.
  def handle_info({:cec_adapters, adapters}, socket) when is_list(adapters) do
    {:noreply, assign(socket, :cec, cec_by_card(adapters))}
  end

  def handle_info({:home_assistant_pairing, target}, socket) do
    {:noreply, assign(socket, :ha_pairing, encode_selection(target))}
  end

  # Mounted while the input subsystem was down or starting. Cards added by
  # `input_added` meanwhile are newer than the list.
  def handle_info(:load_inputs, socket) do
    case Input.fetch_inputs() do
      {:ok, inputs} ->
        {:noreply,
         socket
         |> update(:inputs, &Map.merge(build_inputs_map(inputs), &1))
         |> assign(:inputs_loaded?, true)}

      :error ->
        Process.send_after(self(), :load_inputs, @inputs_retry_ms)
        {:noreply, socket}
    end
  end

  def handle_info({:sendspin_input_added, input}, socket) do
    {:noreply,
     update(socket, :inputs, &Map.put(&1, encode_key(input.key), build_input_card(input)))}
  end

  def handle_info({:sendspin_input_removed, %{key: key}}, socket) do
    id = encode_key(key)

    {:noreply,
     socket
     |> update(:inputs, &Map.delete(&1, id))
     |> update(:input_pairing_tokens, &Map.delete(&1, id))
     |> update(:input_more_open, &MapSet.delete(&1, id))
     |> disarm_input(id)}
  end

  # A revealed input token's auto-hide; a stale timer (the token was hidden
  # and shown again since) carries an old ref and is ignored.
  def handle_info({:hide_input_pairing_token, id, ref}, socket) do
    case Map.get(socket.assigns.input_pairing_tokens, id) do
      %RevealedToken{ref: ^ref} ->
        {:noreply, update(socket, :input_pairing_tokens, &Map.delete(&1, id))}

      _ ->
        {:noreply, socket}
    end
  end

  # `state_map` from `Audio.Input.Server` is always the FULL derived live
  # state (`status`/`connection`/`pin`/`port`/`last_error`), not a partial
  # patch — a straight `Map.merge/2` is correct here, unlike `merge_card/2`
  # above which has to interpret an `:event`-tagged partial.
  def handle_info({:input_state, key, state_map}, socket) do
    id = encode_key(key)

    case Map.fetch(socket.assigns.inputs, id) do
      {:ok, input} ->
        merged = Map.merge(input, state_map)
        {:noreply, assign(socket, :inputs, Map.put(socket.assigns.inputs, id, merged))}

      :error ->
        # State for a key we don't know about — ignore, same posture as
        # the output-side `:sendspin_state` handler.
        {:noreply, socket}
    end
  end

  # A LiveComponent can't subscribe: route MilkDrop settings, pack status
  # and index changes to it, re-rendering only the component.
  def handle_info({kind, _} = event, %{assigns: %{milkdrop?: true}} = socket)
      when kind in [
             :milkdrop_settings,
             :milkdrop_store,
             :milkdrop_pack,
             :milkdrop_pack_started,
             :milkdrop_index
           ] do
    Phoenix.LiveView.send_update(MilkDropComponent, id: "milkdrop", event: event)
    {:noreply, socket}
  end

  def handle_info(
        {:milkdrop_skipped, _version, _entries} = event,
        %{assigns: %{milkdrop?: true}} = socket
      ) do
    Phoenix.LiveView.send_update(MilkDropComponent, id: "milkdrop", event: event)
    {:noreply, socket}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="max-w-[960px] mx-auto">
      <.audio_header count={map_size(@outputs)} />

      <.ha_pairing_stale selection={stale_ha_pairing(@ha_pairing, :output, @outputs)} />

      <.empty_state :if={map_size(@outputs) == 0 and map_size(@reconnecting) == 0} />

      <div
        :if={map_size(@outputs) > 0 or map_size(@reconnecting) > 0}
        class="grid grid-cols-1 [grid-template-columns:repeat(auto-fit,minmax(420px,1fr))] gap-4"
      >
        <.output_card
          :for={{id, output} <- sorted_outputs(@outputs)}
          id={id}
          output={output}
          hci={get_in(@bt_meta, [output.bt_mac, :hci])}
          battery={get_in(@bt_meta, [output.bt_mac, :battery])}
          more_open?={MapSet.member?(@more_open, id)}
          pairing={Map.get(@pairing_tokens, id)}
          cec={Map.get(@cec, output.card_index)}
          ha_pairing?={ha_selected?(@ha_pairing, :output, id)}
        />
        <.reconnecting_card :for={{mac, info} <- active_reconnecting(@reconnecting, @outputs)} name={info.name} mac={mac} />
      </div>

      <.live_component :if={@milkdrop?} module={MilkDropComponent} id="milkdrop" />

      <section aria-label="Audio inputs" class="mt-10">
        <.input_header count={map_size(@inputs)} />

        <.ha_pairing_stale
          :if={@inputs_loaded?}
          selection={stale_ha_pairing(@ha_pairing, :input, @inputs)}
        />

        <.input_empty_state :if={map_size(@inputs) == 0} />

        <div
          :if={map_size(@inputs) > 0}
          class="grid grid-cols-1 [grid-template-columns:repeat(auto-fit,minmax(360px,1fr))] gap-4"
        >
          <.input_card
            :for={{id, input} <- sorted_inputs(@inputs)}
            id={id}
            input={input}
            pairing={Map.get(@input_pairing_tokens, id)}
            more_open?={MapSet.member?(@input_more_open, id)}
            armed={armed_for(@input_armed, id)}
            action_error={Map.get(@input_action_errors, id)}
            ha_pairing?={ha_selected?(@ha_pairing, :input, id)}
          />
        </div>
      </section>
    </div>

    <.rename_modal
      :if={@rename_target}
      target={@rename_target}
      draft={@rename_draft}
      current={current_name(@outputs, @rename_target)}
      max={@friendly_name_max}
    />
    """
  end

  attr(:count, :integer, required: true)

  defp audio_header(assigns) do
    ~H"""
    <div class="mb-5">
      <.eyebrow>Audio</.eyebrow>
      <h2 class="text-xl font-semibold mt-1 mb-1.5 text-fg-1 flex items-center gap-2.5">
        Sendspin players
        <span :if={@count > 0} class="text-sm font-medium text-fg-3">
          · {@count} {if @count == 1, do: "output", else: "outputs"}
        </span>
      </h2>
      <p class="text-base text-fg-2 m-0 max-w-[640px]">
        Each ALSA output is advertised as an independent Sendspin player on the LAN.
        Music Assistant (or any Sendspin server) can group them with players on other devices.
      </p>
    </div>
    """
  end

  defp empty_state(assigns) do
    ~H"""
    <.card padding={:lg} class="text-center !p-9">
      <div class="w-12 h-12 rounded-md bg-audio-soft text-audio mx-auto mb-3 flex items-center justify-center">
        <.speaker_glyph size={26} />
      </div>
      <div class="text-md font-semibold text-fg-1">No audio outputs detected</div>
      <p class="text-sm text-fg-2 mt-1.5 m-0">
        Connect a supported audio device, or check that <span class="font-mono">dtparam=audio=on</span>
        is set in the boot config. The list refreshes automatically.
      </p>
    </.card>
    """
  end

  attr(:count, :integer, required: true)

  defp input_header(assigns) do
    ~H"""
    <div class="mb-5">
      <.eyebrow>Inputs</.eyebrow>
      <h2 class="text-xl font-semibold mt-1 mb-1.5 text-fg-1 flex items-center gap-2.5">
        Audio inputs
        <span :if={@count > 0} class="text-sm font-medium text-fg-3">
          · {@count} {if @count == 1, do: "input", else: "inputs"}
        </span>
      </h2>
      <p class="text-base text-fg-2 m-0 max-w-[640px]">
        Each USB capture card is advertised as a Sendspin source. Add it as a
        Live Input in Music Assistant: start setup for it under Settings >
        Players, click Allow pairing here, then enter the PIN shown.
      </p>
    </div>
    """
  end

  defp input_empty_state(assigns) do
    ~H"""
    <.card padding={:lg} class="text-center !p-9">
      <div class="w-12 h-12 rounded-md bg-audio-soft text-audio mx-auto mb-3 flex items-center justify-center">
        <.icon name={:mic} size={26} />
      </div>
      <div class="text-md font-semibold text-fg-1">No audio inputs detected</div>
      <p class="text-sm text-fg-2 mt-1.5 m-0">
        Connect a USB capture card to advertise it as a Sendspin source for Music Assistant.
      </p>
    </.card>
    """
  end

  attr(:id, :string, required: true)
  attr(:input, :map, required: true)
  attr(:pairing, :any, default: nil)
  attr(:more_open?, :boolean, default: false)
  attr(:armed, :any, default: nil)
  attr(:action_error, :string, default: nil)
  attr(:ha_pairing?, :boolean, default: false)

  # Single input row/card. No volume, mute, or enable control —
  # unlike an output, a present capture card always gets a source (see
  # `Audio.Input.Server`'s moduledoc). The only interactive-looking content
  # is the PIN block, and even that isn't a form: the device DISPLAYS the
  # PIN, the operator types it into Music Assistant.
  defp input_card(assigns) do
    assigns =
      assigns
      |> assign(:status, input_status(assigns.input.status))
      |> assign(:pairing_window_active?, pairing_window_active?(assigns.input))
      |> assign(:error_message, input_error_message(assigns.input))

    ~H"""
    <.card id={"input-#{@id}"} padding={:none} class="relative flex flex-col overflow-hidden">
      <div
        class="absolute inset-y-0 left-0 w-[3px]"
        style={"background: #{@status.tint_var};"}
      >
      </div>

      <div class="pt-[18px] pr-5 pb-[18px] pl-[22px]">
        <div class="flex items-start gap-3.5">
          <div class="flex-none w-11 h-11 rounded-md bg-audio-soft text-audio flex items-center justify-center">
            <.icon name={:mic} size={22} />
          </div>
          <div class="flex-1 min-w-0">
            <div class="text-md font-semibold text-fg-1">
              {@input.friendly_name || @input.name}
            </div>
            <div class="text-xs text-fg-3 mt-1">
              <span class="font-mono">{@input.alsa_device}</span>
              <span class="mx-1.5">·</span>
              <span>{@input.name}</span>
            </div>
          </div>
          <.badge variant={@status.variant} dot>{@status.label}</.badge>
        </div>

        <div
          :if={@input.status == :pairing and @input.pin}
          id={"input-pin-#{@id}"}
          class="mt-4 px-3.5 py-3 rounded-md bg-accent-soft text-accent"
        >
          <div class="text-xs font-semibold mb-2">Enter this PIN in Music Assistant</div>
          <.pin_display pin={@input.pin} />
        </div>

        <%!-- Consent gesture: no PIN yet and no open window → offer the button;
             window open → show the active waiting state. --%>
        <button
          :if={@input.status == :pairing and is_nil(@input.pin) and not @pairing_window_active?}
          id={"input-allow-pairing-#{@id}"}
          type="button"
          phx-click="allow_pairing"
          phx-value-id={@id}
          class="mt-4 w-full px-3.5 py-2.5 rounded-md bg-accent text-white text-sm font-semibold
                 cursor-pointer border-none hover:opacity-90 transition-opacity"
        >
          Allow pairing
        </button>
        <p
          :if={
            @input.status == :pairing and is_nil(@input.pin) and not @pairing_window_active? and
              @input.awaiting_pairing_offer
          }
          id={"input-awaiting-offer-#{@id}"}
          class="mt-2 text-xs text-fg-3"
        >
          Waiting for Music Assistant to start pairing again.
        </p>

        <div
          :if={@input.status == :pairing and is_nil(@input.pin) and @pairing_window_active?}
          id={"input-pairing-waiting-#{@id}"}
          class="mt-4 px-3.5 py-3 rounded-md bg-accent-soft text-accent flex items-center gap-2.5"
        >
          <span class="w-3.5 h-3.5 rounded-full border-2 border-accent border-t-transparent bt-spin">
          </span>
          <div class="text-xs font-semibold">
            Pairing allowed — waiting for Music Assistant…
          </div>
        </div>

        <%!-- Pairing can be cancelled while a window is open (waiting for Music
             Assistant, after it left pairing, or with the PIN showing) and
             while a PIN shows after the window ran out: an attempt can outlive
             its window. --%>
        <button
          :if={@pairing_window_active? or (@input.status == :pairing and not is_nil(@input.pin))}
          id={"input-cancel-pairing-#{@id}"}
          type="button"
          phx-click="cancel_pairing"
          phx-value-id={@id}
          class="mt-2 text-fg-2 text-xs cursor-pointer bg-transparent border-none p-0
                 hover:text-fg-1"
        >
          Cancel pairing
        </button>
      </div>

      <%!-- Home Assistant pairing: at most one output or input at a time --%>
      <div class="flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px] border-t border-border-2 bg-sunken">
        <.toggle
          checked={@ha_pairing?}
          phx-click="toggle_ha_pairing"
          phx-value-id={@id}
          phx-value-kind="input"
          id={"ha-pairing-input-#{@id}"}
          aria-label="Let Home Assistant pair this input with Music Assistant"
        />
        <div class="min-w-0">
          <div class="text-sm text-fg-2">Pair through Home Assistant</div>
          <div
            :if={@ha_pairing?}
            id={"ha-pairing-input-hint-#{@id}"}
            class="text-[11px] text-fg-4"
          >
            Home Assistant hands this input's pairing token to Music Assistant
            (encrypted API connections only). One output or input at a time.
            Home Assistant can keep using the token after this is turned off:
            Regenerate it in the pairing details to revoke it.
          </div>
        </div>
      </div>

      <%!-- Signal detection: the badge follows the device's verdict and only
           shows while detection is on and the verdict is decided. --%>
      <div class="flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px] border-t border-border-2 bg-sunken">
        <.toggle
          checked={@input.line_sense.enabled}
          phx-click="toggle_line_sense"
          phx-value-id={@id}
          id={"input-line-sense-toggle-#{@id}"}
          aria-label="Detect signal on this input"
        />
        <div class="min-w-0">
          <div class="text-sm text-fg-2">Detect signal</div>
          <div class="text-[11px] text-fg-4">
            Music Assistant can start or stop this input when the signal appears or stops.
          </div>
        </div>
        <div class="flex-1"></div>
        <span id={"input-signal-status-#{@id}"} role="status">
          <span
            :if={@input.line_sense.enabled and @input.signal in [:present, :absent]}
            id={"input-signal-#{@id}"}
          >
            <.badge variant={if @input.signal == :present, do: :success, else: :neutral} dot>
              {if @input.signal == :present, do: "Signal", else: "No signal"}
            </.badge>
          </span>
        </span>
      </div>

      <form
        id={"input-line-sense-form-#{@id}"}
        phx-change="set_line_sense_threshold"
        phx-submit="set_line_sense_threshold"
        class="flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px] border-t border-border-2 bg-sunken"
      >
        <input type="hidden" name="key" value={@id} />
        <div class="min-w-0">
          <label for={"input-line-sense-threshold-#{@id}-#{@input.line_sense_nonce}"} class="text-sm text-fg-2">
            Signal threshold
          </label>
          <div class="text-[11px] text-fg-4">Audio quieter than this counts as no signal.</div>
        </div>
        <div class="flex-1"></div>
        <div
          id={"input-line-sense-field-#{@id}-#{@input.line_sense_nonce}"}
          class="flex items-center gap-3"
        >
          <input
            type="text"
            id={"input-line-sense-threshold-#{@id}-#{@input.line_sense_nonce}"}
            data-line-sense-threshold={@id}
            name="value"
            autocomplete="off"
            value={@input.line_sense.threshold_dbfs}
            disabled={not @input.line_sense.enabled}
            phx-debounce="blur"
            class="w-14 px-2 py-1 text-sm text-right font-mono tabular-nums text-fg-1 bg-surface
                   border border-border-1 rounded-sm focus:border-accent focus:outline-none
                   transition-colors"
          />
          <span class="text-sm text-fg-2">dBFS</span>
        </div>
      </form>

      <div class="flex items-center px-[22px] py-1.5 border-t border-border-2">
        <span class="text-xs text-fg-3">Pairing · {paired_label(@input)}</span>
        <div class="flex-1"></div>
        <button
          type="button"
          phx-click="toggle_input_more"
          phx-value-id={@id}
          aria-label="Show pairing details"
          aria-expanded={@more_open?}
          class="text-fg-3 hover:text-fg-2 p-1.5 rounded-sm flex items-center cursor-pointer bg-transparent border-none"
        >
          <.icon name={:more} size={16} />
        </button>
      </div>

      <%!-- Pairing token: read only on Show, so it is in the DOM only while
           revealed; Copy is client-side (falls back to selecting the token
           where the clipboard is blocked on the plain-HTTP device UI). --%>
      <div
        :if={@more_open?}
        class="px-[22px] pt-2.5 pb-3.5 border-t border-border-2 bg-sunken
               grid grid-cols-[auto_1fr_auto] gap-x-3 gap-y-1 items-center text-[11px] text-fg-3"
      >
        <span class="self-start">Pairing token</span>
        <span
          :if={match?(%RevealedToken{}, @pairing)}
          id={"input-pairing-token-#{@id}"}
          class="font-mono text-fg-2 break-all select-all"
        >
          {@pairing.token}
        </span>
        <span :if={@pairing == :unavailable} class="text-fg-3">— Unavailable</span>
        <span :if={is_nil(@pairing)} class="font-mono text-fg-3">••••••••</span>
        <div class="flex items-center gap-2.5 self-start">
          <button
            :if={match?(%RevealedToken{}, @pairing)}
            type="button"
            phx-click="hide_input_pairing_token"
            phx-value-id={@id}
            class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Hide
          </button>
          <button
            :if={not match?(%RevealedToken{}, @pairing)}
            type="button"
            phx-click="show_input_pairing_token"
            phx-value-id={@id}
            class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Show
          </button>
          <button
            :if={match?(%RevealedToken{}, @pairing)}
            type="button"
            phx-hook="CopyToClipboard"
            data-clipboard={@pairing.token}
            data-select-target={"input-pairing-token-#{@id}"}
            id={"copy-input-pairing-token-#{@id}"}
            class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Copy
          </button>
        </div>
        <span class="col-span-3 text-fg-4">
          For automated pairing by a client that supplies the token. Music Assistant pairs
          with the PIN instead: use Allow pairing above.
        </span>
        <span></span>
        <span></span>
        <button
          type="button"
          phx-click="arm_input_action"
          phx-value-id={@id}
          phx-value-action="regenerate"
          id={"regenerate-input-token-#{@id}"}
          class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
        >
          Regenerate
        </button>

        <span class="self-start">Paired with</span>
        <span :if={@input.pairings == []} class="col-span-2 text-fg-3">No servers</span>
        <%= for {pairing, index} <- Enum.with_index(@input.pairings) do %>
          <span :if={index > 0}></span>
          <span class="font-mono text-fg-2">
            {short_server_id(pairing.server_id)}
            <span class="text-fg-3">· {format_paired_at(pairing.paired_at)}</span>
          </span>
          <button
            type="button"
            phx-click="arm_input_action"
            phx-value-id={@id}
            phx-value-action="unpair"
            phx-value-server={pairing.server_id}
            class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Unpair
          </button>
        <% end %>
        <span :if={length(@input.pairings) > 1}></span>
        <span :if={length(@input.pairings) > 1}></span>
        <button
          :if={length(@input.pairings) > 1}
          type="button"
          phx-click="arm_input_action"
          phx-value-id={@id}
          phx-value-action="unpair_all"
          class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
        >
          Unpair all
        </button>

        <div
          :if={@armed}
          id={"input-armed-#{@id}"}
          class="col-span-3 flex items-center gap-2.5"
        >
          <span class="flex-1 text-danger">{armed_sentence(@armed)}</span>
          <button
            type="button"
            phx-click="disarm_input_action"
            class="text-fg-2 text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Cancel
          </button>
          <button
            type="button"
            phx-click="confirm_input_action"
            phx-value-id={@id}
            class="text-danger text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Confirm
          </button>
        </div>

        <div
          :if={@action_error}
          id={"input-action-error-#{@id}"}
          role="alert"
          class="col-span-3 text-danger"
        >
          {@action_error}
        </div>
      </div>

      <div
        :if={@error_message}
        class="px-[22px] py-2 border-t border-border-2 bg-danger-soft text-danger text-xs"
      >
        {@error_message}
      </div>
    </.card>
    """
  end

  # An open "allow pairing" window (Unix-second expiry still in the future).
  defp pairing_window_active?(%{pairing_window: expires}) when is_integer(expires),
    do: expires > System.system_time(:second)

  defp pairing_window_active?(_input), do: false

  # Map an input's error state to a FIXED display string. `last_error` can carry
  # peer-influenced text; HEEx escapes it (no XSS) but echoing it verbatim in a
  # trusted-looking banner is a social-engineering surface, so the UI shows a
  # curated message instead.
  defp input_error_message(%{status: :degraded}),
    do: "No capture device available (arecord missing)."

  defp input_error_message(%{last_error: err}) when is_binary(err),
    do: "The last connection attempt failed. Music Assistant will retry."

  defp input_error_message(_input), do: nil

  attr(:pin, :string, required: true)

  # Large, segmented digit display — the whole pairing UX on our side is
  # showing this clearly enough to type into another device's UI.
  defp pin_display(assigns) do
    ~H"""
    <div class="flex items-center gap-1.5" role="text" aria-label={"Pairing PIN #{@pin}"}>
      <span
        :for={digit <- String.graphemes(@pin)}
        class="w-8 h-10 rounded-md bg-surface border border-border-1 flex items-center
               justify-center text-xl font-mono font-semibold tabular-nums text-fg-1"
      >
        {digit}
      </span>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:output, :map, required: true)
  attr(:hci, :string, default: nil)
  attr(:battery, :integer, default: nil)
  attr(:more_open?, :boolean, required: true)
  attr(:pairing, :any, default: nil)
  attr(:cec, :map, default: nil)
  attr(:ha_pairing?, :boolean, default: false)

  # Single player card. Layout is a vertical flex with three logical
  # blocks:
  #
  #   1. Header (variable height — wraps when the ALSA path is long)
  #   2. Anchored middle block (stream banner + volume row) — pushes
  #      itself to the bottom via `mt-auto` so volume sliders stay
  #      horizontally aligned across a row of cards whose headers
  #      wrap to different heights.
  #   3. Footer (enable toggle + more disclosure) — stuck under the
  #      anchored block.
  #
  # A 3px left status spine runs the full card height for at-a-glance
  # state. The whole card fades to 70% opacity when the output is
  # disabled.
  defp output_card(assigns) do
    assigns =
      assigns
      |> assign(:status, audio_status(assigns.output))
      |> assign(:streaming?, audio_streaming?(assigns.output))
      |> assign(:connected?, audio_connected?(assigns.output))

    ~H"""
    <.card
      padding={:none}
      class={"relative flex flex-col overflow-hidden transition-opacity duration-200 #{if @output.enabled, do: "", else: "opacity-70"}"}
    >
      <%!-- Left status spine --%>
      <div
        class="absolute inset-y-0 left-0 w-[3px]"
        style={"background: #{@status.tint_var}; opacity: #{if @output.enabled, do: 1, else: 0.4};"}
      >
      </div>

      <%!-- Header --%>
      <div class="pt-[18px] pr-5 pb-0 pl-[22px]">
        <div class="flex items-start gap-3.5">
          <div class="relative flex-none w-11 h-11">
            <div class={[
              "w-11 h-11 rounded-md flex items-center justify-center",
              if(@output.enabled, do: "bg-audio-soft text-audio", else: "bg-sunken text-fg-4")
            ]}>
              <.speaker_glyph
                size={24}
                muted={@output.muted}
                level={speaker_level(@output.volume)}
              />
            </div>
            <.bt_corner_glyph :if={@output.bt?} class="absolute -right-1 -bottom-1" />
          </div>
          <div class="flex-1 min-w-0">
            <button
              type="button"
              phx-click="open_rename"
              phx-value-id={@id}
              aria-label={"Rename #{@output.friendly_name}"}
              class="group inline-flex items-center gap-1.5 -mx-2 -my-1 px-2 py-1 rounded-sm
                     border border-transparent hover:border-border-1
                     bg-transparent cursor-pointer transition-colors text-left"
            >
              <span class="text-md font-semibold text-fg-1">{@output.friendly_name}</span>
              <span class="text-fg-3 opacity-45 group-hover:opacity-100 transition-opacity inline-flex">
                <.icon name={:pencil} size={13} />
              </span>
            </button>
            <div class="text-xs text-fg-3 mt-1">
              <span class="font-mono">{@output.alsa_device}</span>
              <span class="mx-1.5">·</span>
              <span>{@output.card_name}</span>
            </div>
            <%!-- Bluetooth pills: codec (when streaming) + bound radio --%>
            <div :if={@output.bt?} class="flex items-center gap-1.5 mt-2 flex-wrap">
              <.badge :if={codec_label(@output)} variant={:neutral} class="!text-[10px] !px-1.5 !py-px">
                {codec_label(@output)}
              </.badge>
              <.badge :if={@hci} variant={:neutral} class="!text-[10px] !px-1.5 !py-px !font-mono">
                {@hci}
              </.badge>
              <.battery_pill :if={is_integer(@battery)} level={@battery} />
            </div>
            <div :if={@cec} class="flex items-center gap-1.5 mt-2 flex-wrap">
              <.cec_pill status={@cec} id={"cec-#{@id}"} />
            </div>
          </div>
          <.badge variant={@status.variant} dot>{@status.label}</.badge>
        </div>
      </div>

      <%!-- Anchored middle block: stream banner + volume row.
           `mt-auto` makes the block stick to the card's bottom edge
           above the footer, so volume sliders align across rows. --%>
      <div class="mt-auto pt-3.5 px-5 pb-3 pl-[22px]">
        <.stream_banner output={@output} streaming?={@streaming?} connected?={@connected?} />

        <div class="mt-4 flex items-center gap-3">
          <button
            type="button"
            phx-click="toggle_mute"
            phx-value-id={@id}
            disabled={not @output.enabled}
            title={if @output.muted, do: "Unmute", else: "Mute"}
            class={[
              "w-9 h-9 rounded-md border border-border-1 flex items-center justify-center flex-none",
              if(@output.muted,
                do: "bg-warning-soft text-warning",
                else: "bg-surface text-fg-2"
              ),
              if(@output.enabled, do: "cursor-pointer", else: "cursor-not-allowed")
            ]}
          >
            <.speaker_glyph
              size={18}
              muted={@output.muted}
              level={speaker_level(@output.volume)}
            />
          </button>
          <%!--
          `phx-change` here applies the volume immediately, so form
          recovery must not replay a stale slider value on reconnect.
          --%>
          <form
            id={"volume-form-#{@id}"}
            phx-change="set_volume"
            phx-auto-recover="ignore"
            class="flex-1 min-w-0"
          >
            <input type="hidden" name="key" value={@id} />
            <input
              type="range"
              name="value"
              min="0"
              max="100"
              value={@output.volume}
              phx-debounce="200"
              disabled={not @output.enabled or @output.muted}
              class="audio-volume"
              style={"--vol: #{@output.volume};"}
              aria-label={"Volume for #{@output.friendly_name}"}
            />
          </form>
          <span
            :if={@output.volume_external}
            id={"volume-external-#{@id}"}
            title="This slider controls the receiver's volume"
          >
            <.badge variant={:neutral} class="!text-[10px] !px-1.5 !py-px">Receiver</.badge>
          </span>
          <div class="text-md font-semibold font-mono tabular-nums text-fg-1 min-w-9 text-right">
            {@output.volume}
          </div>
        </div>
      </div>

      <%!-- Footer --%>
      <div class="flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px] border-t border-border-2 bg-sunken">
        <.toggle checked={@output.enabled} phx-click="toggle_enabled" phx-value-id={@id} />
        <span class="text-sm text-fg-2">
          {if @output.enabled, do: "Output enabled", else: "Output disabled"}
        </span>
        <div class="flex-1"></div>
        <button
          type="button"
          phx-click="toggle_more"
          phx-value-id={@id}
          aria-label="Show details"
          aria-expanded={@more_open?}
          class="text-fg-3 hover:text-fg-2 p-1.5 rounded-sm flex items-center cursor-pointer bg-transparent border-none"
        >
          <.icon name={:more} size={16} />
        </button>
      </div>

      <%!-- HDMI-CEC auto-wake: only on outputs paired with an adapter --%>
      <div
        :if={@cec}
        class="flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px] border-t border-border-2 bg-sunken"
      >
        <.toggle
          checked={Cec.auto_wake?(@output)}
          phx-click="toggle_cec_auto_wake"
          phx-value-id={@id}
          id={"cec-auto-wake-#{@id}"}
          aria-label="Wake the receiver when playback starts"
        />
        <span class="text-sm text-fg-2">Auto-wake receiver on playback</span>
      </div>

      <%!-- HDMI-CEC volume link, with an optional ceiling while it is on --%>
      <div
        :if={@cec}
        class="flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px] border-t border-border-2 bg-sunken"
      >
        <.toggle
          checked={Cec.volume_link?(@output)}
          phx-click="toggle_cec_volume"
          phx-value-id={@id}
          id={"cec-volume-#{@id}"}
          aria-label="Use the receiver's volume for this output"
        />
        <span class="text-sm text-fg-2">Control receiver volume</span>
        <div class="flex-1"></div>
        <form
          :if={Cec.volume_link?(@output)}
          id={"cec-volume-form-#{@id}"}
          phx-change="set_cec_volume_max"
          phx-submit="set_cec_volume_max"
          class="flex items-center gap-2"
        >
          <input type="hidden" name="key" value={@id} />
          <label for={"cec-volume-max-#{@id}"} class="text-sm text-fg-2">Max volume</label>
          <input
            type="number"
            id={"cec-volume-max-#{@id}"}
            name="value"
            min="1"
            max="100"
            value={@output.cec_volume_max}
            placeholder="None"
            phx-debounce="blur"
            class="w-14 px-2 py-1 text-sm text-right font-mono tabular-nums text-fg-1 bg-surface
                   border border-border-1 rounded-sm focus:border-accent focus:outline-none
                   transition-colors"
          />
        </form>
      </div>

      <%!-- Home Assistant pairing: at most one output or input at a time --%>
      <div class="flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px] border-t border-border-2 bg-sunken">
        <.toggle
          checked={@ha_pairing?}
          phx-click="toggle_ha_pairing"
          phx-value-id={@id}
          phx-value-kind="output"
          id={"ha-pairing-#{@id}"}
          aria-label="Let Home Assistant pair this output with Music Assistant"
        />
        <div class="min-w-0">
          <div class="text-sm text-fg-2">Pair through Home Assistant</div>
          <div :if={@ha_pairing?} id={"ha-pairing-hint-#{@id}"} class="text-[11px] text-fg-4">
            Home Assistant hands this output's pairing token to Music Assistant
            (encrypted API connections only). One output or input at a time.
          </div>
        </div>
      </div>

      <%!-- Disclosure: card index, client id and pairing token, each
           with a copy action --%>
      <div
        :if={@more_open?}
        class="px-[22px] pt-2.5 pb-3.5 border-t border-border-2 bg-sunken
               grid grid-cols-[auto_1fr_auto] gap-x-3 gap-y-1 items-center text-[11px] text-fg-3"
      >
        <span>Card</span>
        <span class="font-mono text-fg-2">{@output.card_index}</span>
        <span></span>
        <span>Client ID</span>
        <span class="font-mono text-fg-2 truncate">{@output.client_id || "—"}</span>
        <button
          :if={@output.client_id}
          type="button"
          phx-hook="CopyToClipboard"
          data-clipboard={@output.client_id}
          id={"copy-client-#{@id}"}
          class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
        >
          Copy
        </button>
        <span class="self-start">Pairing token</span>
        <span
          :if={match?(%RevealedToken{}, @pairing)}
          id={"pairing-token-#{@id}"}
          class="font-mono text-fg-2 break-all select-all"
        >
          {@pairing.token}
        </span>
        <span :if={@pairing in [:not_ready, :unavailable]} class="text-fg-3">
          — {pairing_token_hint(@pairing)}
        </span>
        <span :if={is_nil(@pairing)} class="font-mono text-fg-3">••••••••</span>
        <div class="flex items-center gap-2.5 self-start">
          <button
            :if={match?(%RevealedToken{}, @pairing)}
            type="button"
            phx-click="hide_pairing_token"
            phx-value-id={@id}
            class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Hide
          </button>
          <button
            :if={not match?(%RevealedToken{}, @pairing)}
            type="button"
            phx-click="show_pairing_token"
            phx-value-id={@id}
            class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Show
          </button>
          <%!-- Copy is offered only while revealed, so the token is in the
               DOM only after Show; the hook copies client-side and falls
               back to selecting the token where the clipboard is blocked
               (non-secure origins). --%>
          <button
            :if={match?(%RevealedToken{}, @pairing)}
            type="button"
            phx-hook="CopyToClipboard"
            data-clipboard={@pairing.token}
            data-select-target={"pairing-token-#{@id}"}
            id={"copy-pairing-token-#{@id}"}
            class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
          >
            Copy
          </button>
        </div>
        <span class="col-span-3 text-fg-4">
          Paste into Music Assistant's Sendspin "Pairing token" option to pair this output.
        </span>
      </div>

      <%!-- Last-error footnote (only when present) --%>
      <div
        :if={@output.last_error}
        class="px-[22px] py-2 border-t border-border-2 bg-danger-soft text-danger text-xs"
      >
        {@output.last_error}
      </div>
    </.card>
    """
  end

  attr(:selection, :map, default: nil)

  # The output or input selected for Home Assistant pairing while it isn't
  # present. HA keeps seeing its cached client id meanwhile, and a card in a
  # new USB port is a new client, so the selection is shown to be cleared.
  defp ha_pairing_stale(assigns) do
    ~H"""
    <.card
      :if={@selection}
      id={"ha-pairing-stale-#{@selection.kind}"}
      padding={:none}
      class="mb-4 flex items-center gap-3 pt-3 pr-5 pb-3 pl-[22px]"
    >
      <div class="flex-1 min-w-0">
        <div class="text-sm text-fg-2">
          Pair through Home Assistant: {ha_pairing_label(@selection)} isn't connected
        </div>
        <div class="text-[11px] text-fg-4">
          Home Assistant keeps this {@selection.kind} selected and can pair it once it is
          plugged back in. Plugged into a different USB port it shows up as a new {@selection.kind}:
          turn Pair through Home Assistant on there, or clear this selection.
        </div>
      </div>
      <button
        type="button"
        phx-click="clear_ha_pairing"
        phx-value-kind={@selection.kind}
        phx-value-id={@selection.id}
        id={"ha-pairing-clear-#{@selection.kind}"}
        class="text-accent text-[11px] cursor-pointer bg-transparent border-none p-0"
      >
        Clear
      </button>
    </.card>
    """
  end

  # Transient placeholder shown while a dropped Bluetooth device tries to
  # reconnect. After the grace window it disappears (the device's durable
  # surface is the Bluetooth tab). Structurally a slim player card so it
  # sits in the grid without jarring the layout.
  attr(:name, :string, required: true)
  attr(:mac, :string, required: true)

  defp reconnecting_card(assigns) do
    ~H"""
    <.card padding={:none} class="relative flex flex-col overflow-hidden opacity-90">
      <div class="absolute inset-y-0 left-0 w-[3px] bg-accent"></div>
      <div class="pt-[18px] pr-5 pb-[18px] pl-[22px]">
        <div class="flex items-start gap-3.5">
          <div class="relative flex-none w-11 h-11">
            <div class="w-11 h-11 rounded-md bg-sunken text-fg-4 flex items-center justify-center">
              <.speaker_glyph size={24} level={0} />
            </div>
            <.bt_corner_glyph class="absolute -right-1 -bottom-1" />
          </div>
          <div class="flex-1 min-w-0">
            <div class="text-md font-semibold text-fg-1 truncate">{@name}</div>
            <div class="text-xs text-fg-3 mt-1 font-mono">{@mac}</div>
          </div>
          <.badge variant={:accent} dot>Reconnecting</.badge>
        </div>
        <div class="mt-3.5 px-3 py-2.5 rounded-md bg-sunken flex items-center gap-2.5">
          <span class="w-3.5 h-3.5 rounded-full border-2 border-warning border-t-transparent bt-spin text-warning"></span>
          <div class="text-xs text-fg-2 font-medium">Reconnecting to {@name}…</div>
        </div>
      </div>
    </.card>
    """
  end

  # Stream banner: colored block under the header that summarizes the
  # player's connection state in plain language. Four states:
  #
  #   * Streaming (audio-tint-soft + animated EQ + codec/rate label)
  #   * Connected (accent-soft + pause icon + "paused on server")
  #   * Searching (sunken + static low EQ + "waiting for a server")
  #   * Disabled  (sunken + static low EQ + "won't advertise")
  attr(:output, :map, required: true)
  attr(:streaming?, :boolean, required: true)
  attr(:connected?, :boolean, required: true)

  defp stream_banner(assigns) do
    ~H"""
    <div class={[
      "px-3 py-2.5 rounded-md flex items-center gap-2.5",
      cond do
        @streaming? -> "bg-audio-soft text-audio"
        @connected? -> "bg-accent-soft text-accent"
        true -> "bg-sunken text-fg-2"
      end
    ]}>
      <%= cond do %>
        <% @streaming? -> %>
          <.eq_bars active={true} />
        <% @connected? -> %>
          <.icon name={:pause} size={14} stroke={2.0} />
        <% true -> %>
          <.eq_bars active={false} />
      <% end %>

      <div class={["text-xs flex-1", (@streaming? or @connected?) && "font-semibold"]}>
        <%= cond do %>
          <% @streaming? -> %>
            {stream_label(@output.stream)}
          <% @connected? -> %>
            Connected — paused on server
          <% @output.enabled -> %>
            Waiting for a Sendspin server on the LAN…
          <% true -> %>
            Output disabled — won't advertise on the network.
        <% end %>
      </div>

      <div
        :if={@output.group}
        class="text-[11px] text-fg-3 flex items-center gap-1.5 font-normal"
      >
        <span class="w-1.5 h-1.5 rounded-full bg-fg-3"></span>
        Group: <span class="text-fg-2 font-medium">{@output.group}</span>
      </div>
    </div>
    """
  end

  # Rename confirm modal. The form is owned by the LiveView — keystrokes
  # flow through `rename_draft` and the actual commit is `confirm_rename`.
  # Escape and the backdrop click both cancel via the existing modal
  # component's `on_close` behavior.
  attr(:target, :string, required: true)
  attr(:draft, :string, required: true)
  attr(:current, :string, required: true)
  attr(:max, :integer, required: true)

  defp rename_modal(assigns) do
    assigns =
      assigns
      |> assign(:cleaned, clean_friendly_name(assigns.draft))

    assigns =
      assign(
        assigns,
        :can_save?,
        String.length(assigns.cleaned) > 0 and assigns.cleaned != assigns.current
      )

    ~H"""
    <.modal open={true} on_close="cancel_rename" title="Rename player">
      <:footer>
        <.button variant={:ghost} size={:sm} phx-click="cancel_rename">Cancel</.button>
        <.button
          variant={:primary}
          size={:sm}
          phx-click="confirm_rename"
          disabled={not @can_save?}
        >
          Save & re-advertise
        </.button>
      </:footer>
      <p class="text-sm text-fg-2 mb-2 mt-0">
        Saving re-advertises the player over mDNS, which will momentarily disconnect
        any paired Sendspin server. Music Assistant will reconnect automatically.
      </p>
      <p class="text-xs text-fg-3 mb-4 mt-0">
        Music Assistant remembers the name it first paired this player under and won't
        update its display from this rename. To change the name there too, rename the
        player from inside Music Assistant's settings.
      </p>
      <form
        id="rename-form"
        phx-submit="confirm_rename"
        phx-change="rename_draft"
        class="space-y-2"
      >
        <div class="flex items-center justify-between text-xs">
          <label for="rename-input" class="font-medium text-fg-2">Friendly name</label>
          <span class="text-fg-3 font-mono tabular-nums">
            {String.length(@cleaned)} / {@max}
          </span>
        </div>
        <input
          id="rename-input"
          type="text"
          name="value"
          value={@draft}
          maxlength={@max}
          autocomplete="off"
          phx-hook="AutofocusSelect"
          class="w-full px-3 py-2 text-base text-fg-1 bg-surface border border-border-1 rounded-sm
                 focus:border-accent focus:outline-none transition-colors"
        />
      </form>
    </.modal>
    """
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  defp close_rename(socket) do
    socket
    |> assign(:rename_target, nil)
    |> assign(:rename_draft, "")
  end

  defp current_name(outputs, id) do
    case Map.fetch(outputs, id) do
      {:ok, %{friendly_name: name}} -> name
      _ -> ""
    end
  end

  defp build_outputs_map(outputs) do
    Map.new(outputs, fn output -> {encode_key(output.key), build_card(output)} end)
  end

  defp build_inputs_map(inputs) do
    Map.new(inputs, fn input -> {encode_key(input.key), build_input_card(input)} end)
  end

  # The card map is the LiveView's per-input view — see `build_card/1`
  # above for the output-side counterpart. `Audio.Input.list_inputs/0`
  # always carries the live-state fields (merged in server-side), but the
  # `:sendspin_input_added` broadcast payload does NOT (see
  # `Audio.Input.Server.refresh_inputs/1`'s `merged_adds`) — so every
  # live-state field defaults here to the same "just detected" values
  # `Audio.Input.Server`'s `@default_input_state` uses.
  defp build_input_card(input) do
    %{
      key: input.key,
      name: Map.get(input, :name),
      alsa_device: Map.get(input, :alsa_device),
      friendly_name: Map.get(input, :friendly_name) || Map.get(input, :name),
      status: Map.get(input, :status, :detected),
      connection: Map.get(input, :connection, :disconnected),
      pin: Map.get(input, :pin),
      pairing_window: Map.get(input, :pairing_window),
      awaiting_pairing_offer: Map.get(input, :awaiting_pairing_offer, false),
      pairings: Map.get(input, :pairings, []),
      last_error: Map.get(input, :last_error),
      line_sense: Map.get(input, :line_sense, %{enabled: true, threshold_dbfs: -60}),
      line_sense_nonce: 0,
      signal: Map.get(input, :signal, :unknown)
    }
  end

  # A Bluetooth output keys by `{mac, nil, nil}`; pull the MAC out. Only
  # call once the output is known to be Bluetooth (`bt_output?/1`) — the
  # key shape isn't unique to BT (onboard ALSA cards share it).
  defp bt_key_mac({mac, nil, nil}) when is_binary(mac), do: mac
  defp bt_key_mac(_), do: nil

  # mac → "hciN": join the paired-headset list (mac → bound adapter MAC)
  # with the radio list (adapter MAC → hci). Exit-safe via the public API.
  defp build_bt_meta do
    radios = Bluetooth.list_radios()
    hci_by_mac = Map.new(radios, fn r -> {r.address, Map.get(r, :hci)} end)

    AudioManager.list_headphones()
    |> Map.new(fn hp ->
      {hp.mac, %{hci: Map.get(hci_by_mac, hp.adapter), battery: Map.get(hp, :battery)}}
    end)
  end

  # When a connected, enabled BT output's PCM vanishes, hold a brief
  # "Reconnecting" placeholder so a quick drop/return doesn't flicker the
  # card away. Ignores ALSA removals and BT outputs that were disabled.
  #
  # Each grace timer carries a unique `token` stored on the entry: cancelling
  # the prior timer reduces mailbox churn, but `cancel_timer/1` can't unsend a
  # message that already fired, so the handler also drops only when the
  # message's token still matches the current entry — otherwise a rapid
  # drop→return→drop could let a stale timer prune the *fresh* placeholder.
  defp maybe_start_reconnecting(socket, _key, %{bt?: true, bt_mac: mac, enabled: true} = removed)
       when is_binary(mac) do
    cancel_reconnect_timer(socket, mac)
    token = make_ref()
    ref = Process.send_after(self(), {:drop_reconnecting, mac, token}, @bt_reconnect_grace_ms)

    update(
      socket,
      :reconnecting,
      &Map.put(&1, mac, %{name: removed.friendly_name, timer: ref, token: token})
    )
  end

  defp maybe_start_reconnecting(socket, _key, _removed), do: socket

  # Remove a reconnecting placeholder, cancelling its grace timer first.
  defp drop_reconnecting(socket, mac) do
    cancel_reconnect_timer(socket, mac)
    update(socket, :reconnecting, &Map.delete(&1, mac))
  end

  defp cancel_reconnect_timer(socket, mac) do
    case socket.assigns.reconnecting do
      %{^mac => %{timer: ref}} when is_reference(ref) -> Process.cancel_timer(ref)
      _ -> :ok
    end
  end

  # The card map is the LiveView's per-output view. It merges the
  # persisted/enumerated fields from `Audio.list_outputs/0` with
  # binary-emitted lifecycle data that arrives over PubSub. Connection
  # / stream / last_error are read from the output map when present so
  # late LiveView mounts (after the binary already emitted `connected`
  # / `stream_start`) immediately render the correct state instead of
  # waiting for the next event.
  defp build_card(output) do
    %{
      key: output.key,
      card_index: output.card_index,
      alsa_device: output.alsa_device,
      card_name: output.card_name,
      friendly_name: output.friendly_name,
      enabled: output.enabled,
      volume: output.volume,
      muted: output.muted,
      # The id Sendspin servers see, reported by the binary once its
      # listener is up; nil until then (see `Audio.Server`).
      client_id: Map.get(output, :sendspin_client_id),
      connection: Map.get(output, :connection, :unknown),
      stream: Map.get(output, :stream),
      group: nil,
      last_error: Map.get(output, :last_error),
      # Bluetooth (A2DP) outputs render with extra chrome (BT glyph,
      # codec/radio pills); detected by the `bluealsa:` device prefix
      # (the `{name, nil, nil}` key shape alone is NOT unique — onboard
      # ALSA cards key that way too).
      bt?: bt_output?(output),
      bt_mac: if(bt_output?(output), do: bt_key_mac(output.key), else: nil),
      cec_auto_wake: Map.get(output, :cec_auto_wake),
      cec_volume: Map.get(output, :cec_volume),
      cec_volume_max: Map.get(output, :cec_volume_max),
      volume_external: Map.get(output, :volume_external, false)
    }
  end

  # PubSub partial messages come in two flavors:
  #   1. Server-originated: keys are :friendly_name | :volume | :muted |
  #      :enabled | :sendspin_client_id
  #   2. Binary-originated: has an :event key plus event-specific payload
  # Both flow through this single merge function. Unknown keys fall
  # through untouched so a future binary event field doesn't crash the
  # LiveView.
  defp merge_card(card, partial) when is_map(partial) do
    Enum.reduce(partial, card, fn
      {:friendly_name, name}, acc when is_binary(name) ->
        %{acc | friendly_name: name}

      {:volume, v}, acc when is_integer(v) ->
        %{acc | volume: v}

      {:muted, m}, acc when is_boolean(m) ->
        %{acc | muted: m}

      {:enabled, e}, acc when is_boolean(e) ->
        %{acc | enabled: e}

      {:cec_auto_wake, v}, acc when is_boolean(v) or is_nil(v) ->
        %{acc | cec_auto_wake: v}

      {:cec_volume, v}, acc when is_boolean(v) or is_nil(v) ->
        %{acc | cec_volume: v}

      {:cec_volume_max, v}, acc when is_integer(v) or is_nil(v) ->
        %{acc | cec_volume_max: v}

      {:volume_external, v}, acc when is_boolean(v) ->
        %{acc | volume_external: v}

      {:sendspin_client_id, id}, acc when is_binary(id) ->
        %{acc | client_id: id}

      {:event, "connected"}, acc ->
        %{acc | connection: :connected, last_error: nil}

      {:event, "listening"}, acc ->
        case as_binary(Map.get(partial, :client_id)) do
          nil -> acc
          id -> %{acc | client_id: id}
        end

      {:event, "disconnected"}, acc ->
        %{acc | connection: :disconnected, stream: nil}

      {:event, "stream_start"}, acc ->
        %{acc | stream: stream_params_from(partial)}

      {:event, "stream_end"}, acc ->
        %{acc | stream: nil}

      {:event, "error"}, acc ->
        %{acc | last_error: as_binary(Map.get(partial, :msg)) || "error"}

      {:event, "shutdown"}, acc ->
        %{acc | connection: :disconnected, stream: nil}

      # A Sendspin server (Music Assistant) changed the player's volume/mute.
      {:event, "volume"}, acc ->
        case Map.get(partial, :value) do
          v when is_integer(v) -> %{acc | volume: v |> max(0) |> min(100)}
          _ -> acc
        end

      {:event, "mute"}, acc ->
        case Map.get(partial, :value) do
          m when is_boolean(m) -> %{acc | muted: m}
          _ -> acc
        end

      _other, acc ->
        acc
    end)
  end

  # Boundary coercion: the binary's JSON keys are statically defined in
  # `c_src/sendspin_player/src/main.cpp`, but a hypothetical bug there
  # could emit a float (e.g. `48000.0`) or a non-binary codec. `div/2`
  # below in `stream_label/1` raises on non-integers; type-guarding at
  # the boundary keeps a binary regression from crashing the LiveView
  # render.
  defp stream_params_from(partial) do
    %{
      codec: as_binary(Map.get(partial, :codec)),
      sample_rate: as_integer(Map.get(partial, :sample_rate)),
      channels: as_integer(Map.get(partial, :channels)),
      bit_depth: as_integer(Map.get(partial, :bit_depth))
    }
  end

  defp parse_ceiling(value) do
    case value |> to_string() |> String.trim() do
      "" ->
        {:ok, nil}

      trimmed ->
        case Integer.parse(trimmed) do
          {n, ""} -> {:ok, n |> max(1) |> min(100)}
          _ -> :error
        end
    end
  end

  defp line_sense_result(key, attrs) do
    case input_facade().set_line_sense(key, attrs) do
      :ok -> :ok
      {:error, :invalid_line_sense} -> {:error, @line_sense_invalid}
      {:error, _} -> {:error, "Could not save the signal setting. Try again."}
    end
  end

  # The threshold field is re-created (the input's own id and its wrapper's
  # change; LiveView reuses any element whose id is unchanged, even focused)
  # so the browser drops a rejected entry and shows the saved value again.
  defp reset_threshold(socket, id) do
    update(socket, :inputs, fn inputs ->
      Map.update!(inputs, id, &Map.update(&1, :line_sense_nonce, 1, fn n -> n + 1 end))
    end)
  end

  # Whole numbers only (ASCII or U+2212 minus); the API range is checked here
  # too so a bad value never reaches it.
  defp parse_threshold(value) do
    case value |> String.replace("\u2212", "-") |> String.trim() |> Integer.parse() do
      {n, ""} when n >= @line_sense_min and n <= @line_sense_max -> {:ok, n}
      _ -> :error
    end
  end

  defp as_integer(v) when is_integer(v), do: v
  defp as_integer(_), do: nil

  defp as_binary(v) when is_binary(v), do: v
  defp as_binary(_), do: nil

  defp sorted_outputs(outputs) do
    outputs
    |> Map.to_list()
    |> Enum.sort_by(fn {_id, %{friendly_name: name}} -> name end)
  end

  defp sorted_inputs(inputs) do
    inputs
    |> Map.to_list()
    |> Enum.sort_by(fn {_id, %{friendly_name: name}} -> name end)
  end

  # Badge copy + tint for an input's `:status`. Mirrors `audio_status/1`
  # in `Components.Audio` (same badge/tint-var contract) but keyed off the
  # input state machine's richer status set — `:detected` through
  # `:degraded` — rather than the output side's enabled/connection/stream
  # trio.
  @spec input_status(atom()) :: %{label: String.t(), variant: atom(), tint_var: String.t()}
  defp input_status(:detected),
    do: %{label: "Detected", variant: :neutral, tint_var: "var(--hs-fg-4)"}

  defp input_status(:waiting),
    do: %{label: "Waiting for Music Assistant", variant: :warning, tint_var: "var(--hs-warning)"}

  defp input_status(:pairing),
    do: %{label: "Pairing", variant: :accent, tint_var: "var(--hs-accent)"}

  defp input_status(:paired),
    do: %{label: "Paired", variant: :accent, tint_var: "var(--hs-accent)"}

  defp input_status(:streaming),
    do: %{label: "Streaming", variant: :success, tint_var: "var(--hs-success)"}

  defp input_status(:degraded),
    do: %{
      label: "No capture (arecord missing)",
      variant: :danger,
      tint_var: "var(--hs-danger)"
    }

  # Reconnecting placeholders for MACs that don't currently have a live
  # output card (a reconnected device's real card supersedes its
  # placeholder until the drop timer prunes the stale entry).
  defp active_reconnecting(reconnecting, outputs) do
    live_macs = for {_id, %{bt_mac: mac}} <- outputs, is_binary(mac), into: MapSet.new(), do: mac

    reconnecting
    |> Enum.reject(fn {mac, _info} -> MapSet.member?(live_macs, mac) end)
    |> Enum.sort_by(fn {_mac, %{name: name}} -> name end)
  end

  defp pairing_token_hint(:not_ready), do: "Available once the output has started"
  defp pairing_token_hint(:unavailable), do: "Unavailable"

  # Only for a card this view still shows: a stale event for a removed
  # output reads nothing.
  defp read_pairing_token(socket, id) do
    with {:ok, _output} <- fetch_output(socket, id),
         {:ok, key} <- decode_key(id) do
      audio_facade().pairing_token(key)
    else
      _ -> {:error, :not_found}
    end
  end

  defp put_pairing_token(socket, id, value) do
    update(socket, :pairing_tokens, &Map.put(&1, id, value))
  end

  defp toggle_member(set, id) do
    if MapSet.member?(set, id), do: MapSet.delete(set, id), else: MapSet.put(set, id)
  end

  defp disarm_input(socket, id) do
    case socket.assigns.input_armed do
      {^id, _action} -> assign(socket, :input_armed, nil)
      _ -> socket
    end
  end

  # Only a named server can be unpaired one at a time; anything else arms nothing.
  defp unpair_target(server_id) when is_binary(server_id) and server_id != "",
    do: {:unpair, server_id}

  defp unpair_target(_server_id), do: nil

  defp armed_for({id, action}, id), do: action
  defp armed_for(_armed, _id), do: nil

  defp run_input_action(key, {:unpair, server_id}) when is_binary(server_id),
    do: input_facade().unpair(key, server_id)

  defp run_input_action(key, :unpair_all), do: input_facade().unpair(key, :all)
  defp run_input_action(key, :regenerate), do: input_facade().regenerate_pairing_token(key)
  defp run_input_action(_key, _action), do: {:error, :invalid}

  defp armed_sentence({:unpair, server_id}),
    do: "Unpair #{short_server_id(server_id)}? It must pair again to stream this input."

  defp armed_sentence(:unpair_all),
    do: "Unpair every server? Each must pair again to stream this input."

  defp armed_sentence(:regenerate),
    do: "Regenerate the pairing token? The current token stops working; paired servers are kept."

  defp armed_sentence(_action), do: ""

  defp paired_label(%{pairings: [_ | _] = pairings}) do
    count = length(pairings)
    "paired with #{count} #{if count == 1, do: "server", else: "servers"}"
  end

  defp paired_label(_input), do: "not paired"

  # A server's id is its public key; the first characters identify it.
  defp short_server_id(server_id) when is_binary(server_id),
    do: String.slice(server_id, 0, 10) <> "…"

  defp short_server_id(_server_id), do: "—"

  defp format_paired_at(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d")
  defp format_paired_at(_at), do: "—"

  defp input_token_reveal_ms,
    do: Application.get_env(:universal_proxy, :input_token_reveal_ms, 60_000)

  # Only for an input this view still shows.
  defp read_input_pairing_token(socket, id) do
    with true <- Map.has_key?(socket.assigns.inputs, id),
         {:ok, key} <- decode_key(id) do
      input_facade().pairing_token(key)
    else
      _ -> {:error, :not_found}
    end
  end

  defp put_input_pairing_token(socket, id, value) do
    update(socket, :input_pairing_tokens, &Map.put(&1, id, value))
  end

  # Test seam, like `:audio_facade` above.
  defp input_facade, do: Application.get_env(:universal_proxy, :audio_input_facade, Input)

  # Test seam, like `OverviewLive`'s `:storage_facade`: the app-tree
  # `Audio.Server` runs with no outputs in test.
  defp audio_facade, do: Application.get_env(:universal_proxy, :audio_facade, Audio)

  defp fetch_output(socket, id) do
    case Map.fetch(socket.assigns.outputs, id) do
      {:ok, _} = ok -> ok
      :error -> {:error, :not_found}
    end
  end

  # The form passes `id` as a string; reconstitute the tuple via
  # `UniversalProxyWeb.OpaqueKey` (size cap, no compressed ETF, no new
  # atoms created, funs rejected). Existing atoms such as `nil` still
  # decode, so post-decode we assert the shape — only
  # `{binary, nil | integer, nil | integer}` is accepted.
  defp decode_key(id) do
    with {:ok, term} <- OpaqueKey.decode(id),
         true <- valid_key_shape?(term) do
      {:ok, term}
    else
      _ -> {:error, :invalid_key}
    end
  end

  defp valid_key_shape?({slot_sub, vid, pid})
       when is_binary(slot_sub) and (is_nil(vid) or is_integer(vid)) and
              (is_nil(pid) or is_integer(pid)),
       do: true

  defp valid_key_shape?(_), do: false

  defp encode_key(key), do: OpaqueKey.encode(key)

  defp encode_selection(%{kind: kind, key: {_, _, _} = key} = target)
       when kind in [:output, :input],
       do: %{kind: kind, key: key, id: encode_key(key), name: Map.get(target, :name)}

  defp encode_selection(_none), do: nil

  defp current_ha_pairing, do: encode_selection(audio_facade().home_assistant_pairing())

  defp ha_selected?(%{kind: kind, id: id}, kind, id), do: true
  defp ha_selected?(_selection, _kind, _id), do: false

  defp stale_ha_pairing(%{kind: kind, id: id} = selection, kind, cards),
    do: if(Map.has_key?(cards, id), do: nil, else: selection)

  defp stale_ha_pairing(_selection, _kind, _cards), do: nil

  defp ha_pairing_label(%{name: name}) when is_binary(name) and name != "", do: name
  defp ha_pairing_label(%{key: {slot_sub, _vid, _pid}}), do: slot_sub

  defp ha_pairing_kind(%{"kind" => "input"}), do: {:ok, :input}
  defp ha_pairing_kind(%{"kind" => "output"}), do: {:ok, :output}
  defp ha_pairing_kind(_params), do: :error

  defp cards_of(socket, :output), do: socket.assigns.outputs
  defp cards_of(socket, :input), do: socket.assigns.inputs

  # Shows the selection as it now is (the broadcast follows); a Clear whose
  # client is no longer selected changed nothing and isn't an error.
  defp ha_pairing_result(socket, key, result) do
    socket = assign(socket, :ha_pairing, current_ha_pairing())

    case result do
      {:error, :not_selected} ->
        {:noreply, socket}

      {:error, reason} ->
        Logger.warning(
          "Audio Home Assistant pairing change failed for #{inspect(key)}: #{inspect(reason)}"
        )

        {:noreply, put_flash(socket, :error, "Home Assistant pairing change failed")}

      _ok ->
        {:noreply, socket}
    end
  end

  # Strip control chars + trim + cap length. Used both in the modal's
  # live char counter and in the final commit path. Returns the raw
  # cleaned string (not wrapped in {:ok, _}) for use in templates.
  defp clean_friendly_name(raw) when is_binary(raw) do
    raw
    |> String.replace(~r/[[:cntrl:]]/u, "")
    |> String.trim()
    |> String.slice(0, @friendly_name_max)
  end

  defp clean_friendly_name(_), do: ""

  defp sanitize_friendly_name(raw) when is_binary(raw) do
    cleaned = clean_friendly_name(raw)
    if cleaned == "", do: {:error, :empty_name}, else: {:ok, cleaned}
  end

  defp sanitize_friendly_name(_), do: {:error, :empty_name}
end
