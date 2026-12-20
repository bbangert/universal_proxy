defmodule UniversalProxyWeb.AudioLiveTest do
  @moduledoc """
  Exercises the `/audio` LiveView via PubSub-driven state mutation.

  The app-tree `Audio.Server` runs under `NullEnumerate` in test env
  (see `config/test.exs`) so `Audio.list_outputs/0` is always `[]` at
  mount time. We feed cards into the LiveView by broadcasting the same
  PubSub events `Audio.Server` would emit, which is exactly the
  contract the LiveView consumes in production.
  """

  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  import Phoenix.ConnTest
  import UniversalProxy.AudioFixtures

  @endpoint UniversalProxyWeb.Endpoint
  @pubsub UniversalProxy.PubSub

  @hp_key UniversalProxy.AudioFixtures.hp_key()
  @input_key UniversalProxy.AudioFixtures.input_key()

  setup do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  defp encode(key), do: key |> :erlang.term_to_binary() |> Base.url_encode64(padding: false)

  test "renders the empty state when no outputs are present", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/audio")
    assert html =~ "Sendspin players"
    assert html =~ "No audio outputs detected"
  end

  test "renders the empty state when no inputs are present", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/audio")
    assert html =~ "Audio inputs"
    assert html =~ "click Allow pairing here, then enter the PIN shown"
    refute html =~ "pair it with its pairing token"
    assert html =~ "No audio inputs detected"
  end

  test "renders an input row when a :sendspin_input_added event arrives", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input()}
    )

    html = render(view)
    assert html =~ "USB Capture Card (1-1.3)"
    assert html =~ "plughw:1,0"
    assert html =~ "Detected"
    refute html =~ "No audio inputs detected"
  end

  test "removes the input row when :sendspin_input_removed arrives", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input()}
    )

    assert render(view) =~ "USB Capture Card (1-1.3)"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_removed",
      {:sendspin_input_removed, %{key: @input_key}}
    )

    html = render(view)
    refute html =~ "USB Capture Card (1-1.3)"
    assert html =~ "No audio inputs detected"
  end

  test "an :input_state event flips the input status badge through its states", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input()}
    )

    assert render(view) =~ "Detected"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{status: :waiting, connection: :disconnected, pin: nil, port: 9_928, last_error: nil}}
    )

    html = render(view)
    assert html =~ "Waiting for Music Assistant"
    refute html =~ ">Detected<"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{status: :streaming, connection: :connected, pin: nil, port: 9_928, last_error: nil}}
    )

    assert render(view) =~ "Streaming"
  end

  test "a :degraded input_state renders the no-capture badge and last_error", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input()}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{
         status: :degraded,
         connection: :connected,
         pin: nil,
         port: 9_928,
         last_error: "capture binary missing"
       }}
    )

    html = render(view)
    assert html =~ "No capture (arecord missing)"
    # The banner shows a FIXED message, never the peer-influenced `last_error`
    # string (social-engineering surface).
    assert html =~ "No capture device available"
    refute html =~ "capture binary missing"
  end

  test "the PIN block renders only while pairing with a pin present", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input()}
    )

    # Pairing offered, no PIN derived yet: badge shows "Pairing" but no PIN
    # block — matches `Audio.Input.Server`'s `{:pairing_required, _}` →
    # `{:pairing_pin, pin}` sequencing (PIN lands a beat later).
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{status: :pairing, connection: :connected, pin: nil, port: 9_928, last_error: nil}}
    )

    html = render(view)
    assert html =~ "Pairing"
    refute html =~ "Enter this PIN in Music Assistant"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{status: :pairing, connection: :connected, pin: "482915", port: 9_928, last_error: nil}}
    )

    html = render(view)
    assert html =~ "Enter this PIN in Music Assistant"
    # Each digit renders in its own segmented `<span>` (whitespace around
    # the HEEx interpolation, hence the regex rather than a literal match).
    for digit <- ~w(4 8 2 9 1 5) do
      assert Regex.match?(~r/>\s*#{digit}\s*<\/span>/, html), "expected digit #{digit} in #{html}"
    end

    # Once paired the PIN block disappears even if a stale pin lingered in
    # the assign (the Server itself always clears `pin` on `:paired`, but
    # the LiveView's own guard — `status == :pairing` — is what's under
    # test here).
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{status: :paired, connection: :connected, pin: nil, port: 9_928, last_error: nil}}
    )

    html = render(view)
    assert html =~ "Paired"
    refute html =~ "Enter this PIN in Music Assistant"
  end

  test "the allow-pairing button shows without a window and yields to the active state", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input()}
    )

    # Pairing offered, no PIN and no consent window yet: offer the button.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{
         status: :pairing,
         connection: :connected,
         pin: nil,
         port: 9_928,
         last_error: nil,
         pairing_window: nil
       }}
    )

    html = render(view)
    assert has_element?(view, "button[phx-click=allow_pairing]", "Allow pairing")
    refute html =~ "waiting for Music Assistant"

    # Consent window open (expiry in the future): active waiting state, no button.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{
         status: :pairing,
         connection: :connected,
         pin: nil,
         port: 9_928,
         last_error: nil,
         pairing_window: System.system_time(:second) + 120
       }}
    )

    html = render(view)
    refute has_element?(view, "button[phx-click=allow_pairing]")
    assert html =~ "Pairing allowed"
  end

  test "after a failed attempt the card says it waits for Music Assistant to retry", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/audio")
    id = encode(@input_key)
    note = "#input-awaiting-offer-#{id}"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input()}
    )

    failed = %{
      status: :pairing,
      connection: :connected,
      pin: nil,
      port: 9_928,
      last_error: "{:peer_abort, :user_cancelled}",
      pairing_window: nil,
      awaiting_pairing_offer: true
    }

    # A held offer: the button alone.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key, %{failed | last_error: nil, awaiting_pairing_offer: false}}
    )

    _ = render(view)
    assert has_element?(view, "button[phx-click=allow_pairing]", "Allow pairing")
    refute has_element?(view, note)

    # The attempt failed and no new offer has arrived: the button stays (it
    # still opens the window) and the card says what happens next.
    Phoenix.PubSub.broadcast(@pubsub, "sendspin:input_state", {:input_state, @input_key, failed})

    _ = render(view)
    assert has_element?(view, "button[phx-click=allow_pairing]", "Allow pairing")
    assert has_element?(view, note, "Waiting for Music Assistant to start pairing again.")

    # Clicking it still opens the window; once open, the active waiting state
    # replaces both.
    view |> element("button[phx-click=allow_pairing]") |> render_click()

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key, %{failed | pairing_window: System.system_time(:second) + 120}}
    )

    assert render(view) =~ "Pairing allowed"
    refute has_element?(view, note)
    refute has_element?(view, "button[phx-click=allow_pairing]")
  end

  test "a paired input row never renders secret fields", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_added",
      {:sendspin_input_added, sample_input(%{paired: true})}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:input_state",
      {:input_state, @input_key,
       %{status: :paired, connection: :connected, pin: nil, port: 9_928, last_error: nil}}
    )

    html = render(view)
    assert html =~ "Paired"
    # The merged row this LiveView ever sees has no `psk`/`psk_id`/
    # `client_keypair` fields (`Audio.Input.Server` never includes them —
    # see its moduledoc), and the rendered markup mustn't invent them.
    refute html =~ "psk"
    refute html =~ "client_keypair"
  end

  test "renders a card when a :sendspin_output_added event arrives", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    html = render(view)
    assert html =~ "Headphones"
    assert html =~ "plughw:0,0"
    assert html =~ "bcm2835 Headphones"
    # Default volume 50 should be in the readout next to the slider.
    assert html =~ ~s|name="value"|
    refute html =~ "No audio outputs detected"
  end

  test "removes the card when :sendspin_output_removed arrives", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    assert render(view) =~ "Headphones"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_removed",
      {:sendspin_output_removed, %{key: @hp_key}}
    )

    html = render(view)
    refute html =~ "Headphones"
    assert html =~ "No audio outputs detected"
  end

  test ":sendspin_state with stream_start updates the stream label", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    # The redesigned card surfaces the codec/rate/depth label inside the
    # stream banner — which only renders the codec text when both
    # `:connected` AND a stream snapshot are present. The real binary
    # always emits `connected` before `stream_start`, so we mirror that
    # ordering here.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "connected"}}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key,
       %{event: "stream_start", codec: "opus", sample_rate: 48_000, bit_depth: 16, channels: 2}}
    )

    html = render(view)
    assert html =~ ~r/\bOPUS\b/
    assert html =~ "48 kHz"
    assert html =~ "16-bit"
  end

  test ":sendspin_state with friendly_name renames the card in place", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{friendly_name: "Living Room"}}
    )

    html = render(view)
    assert html =~ "Living Room"
    # The card_name sub-line ("bcm2835 Headphones") still contains the
    # substring "Headphones" — that's the underlying ALSA card name,
    # which a rename doesn't change. Assert specifically that the
    # friendly_name button no longer renders the old value.
    refute html =~ ">Headphones<"
  end

  test ":sendspin_state events flip the status badge through its states", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    # Initial state: enabled + no event yet → "Searching". The redesign
    # collapses the original "Idle vs Stopped" split between
    # AudioLive and OverviewLive into one shared vocabulary
    # (Streaming / Connected / Searching / Disabled).
    assert render(view) =~ "Searching"

    # `connected` alone — WebSocket is up but the server hasn't pushed a
    # stream yet. Badge reads "Connected", NOT "Streaming". The
    # Sendspin client holds the socket open between songs, so this is
    # the long-lived idle-but-attached state.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "connected"}}
    )

    html = render(view)
    assert html =~ "Connected"
    refute html =~ ">Streaming<"

    # `stream_start` flips to "Streaming".
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key,
       %{event: "stream_start", codec: "opus", sample_rate: 48_000, bit_depth: 16, channels: 2}}
    )

    assert render(view) =~ "Streaming"

    # `stream_end` while still connected drops back to "Connected", not
    # "Streaming" — the bug PR fixes. Server is still reachable, just
    # not pushing audio.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "stream_end"}}
    )

    html = render(view)
    assert html =~ "Connected"
    refute html =~ ">Streaming<"

    # Then `disconnected` — server reachability lost.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "disconnected"}}
    )

    assert render(view) =~ "Searching"
  end

  test "confirm_rename with empty draft is a soft cancel — no flash, no dispatch", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    id = encode(@hp_key)

    # Open the modal, then submit an all-whitespace draft. The
    # post-clean string is empty, so `confirm_rename` short-circuits to
    # close without calling `Audio.update_config` or putting a flash.
    _ = render_hook(view, "open_rename", %{"id" => id})
    _ = render_hook(view, "rename_draft", %{"value" => "   "})
    html = render_hook(view, "confirm_rename", %{})

    refute html =~ "Rename failed"
    # Card header still shows the original name (it's a button now —
    # no `value="…"` to check for).
    assert html =~ "Headphones"
  end

  test "open_rename event with invalid key id is silently ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    # Garbage id → handler can't find the card → no-op, no crash.
    html = render_hook(view, "open_rename", %{"id" => "not-a-real-key"})
    refute html =~ "Rename failed"
    assert html =~ "No audio outputs detected"
  end

  test "set_volume with a malformed value does not crash", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    id = encode(@hp_key)

    # Non-integer "value" — handler falls through to :noreply.
    html = render_hook(view, "set_volume", %{"key" => id, "value" => "not-a-number"})
    assert html =~ "Headphones"
  end

  test ":sendspin_state with stream_end clears the stream label", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    # Stream banner only surfaces the codec text when both `connected`
    # AND a stream snapshot are present. The real binary always emits
    # `connected` before `stream_start`, so we mirror that here.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "connected"}}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key,
       %{event: "stream_start", codec: "opus", sample_rate: 48_000, bit_depth: 16, channels: 2}}
    )

    assert render(view) =~ ~r/\bOPUS\b/

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "stream_end"}}
    )

    html = render(view)
    refute html =~ ~r/\bOPUS\b/
    refute html =~ "48 kHz"
  end

  test ":sendspin_state with error event renders last_error in the card", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "error", msg: "ALSA open failed"}}
    )

    assert render(view) =~ "ALSA open failed"
  end

  test "details disclosure shows the client_id the binary reports, not the Store's",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    id = encode(@hp_key)
    html = render_hook(view, "toggle_more", %{"id" => id})

    # Before `listening`: no id yet, and the Store's per-output token
    # (which only names the state dir) is never shown as the client id.
    assert html =~ "Client ID"
    refute html =~ "test-client-id"
    refute html =~ "copy-client-"

    sendspin_id = "E8oqWSUo4DZKok0mgH32tIvrxxyc_Fzn-YfXfYm_mBM"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "listening", port: 8928, client_id: sendspin_id}}
    )

    html = render(view)
    assert html =~ sendspin_id
    assert html =~ ~s(data-clipboard="#{sendspin_id}")
  end

  test "shows the client_id re-published after a listening event that beat the card",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")
    sendspin_id = "Zp3lQb0d7d0b3Q2vYk1mAqk9R4e2Hc8xN6uT5wJ0sLo"

    # Hotplug order: the player's one-shot `listening` lands before the
    # card exists and is dropped; `Audio.Server` then re-publishes the id.
    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "listening", port: 8928, client_id: sendspin_id}}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    html = render_hook(view, "toggle_more", %{"id" => encode(@hp_key)})
    refute html =~ sendspin_id

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{sendspin_client_id: sendspin_id}}
    )

    assert render(view) =~ ~s(data-clipboard="#{sendspin_id}")
  end

  test ":sendspin_state with shutdown event clears connection and stream", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "connected"}}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key,
       %{event: "stream_start", codec: "opus", sample_rate: 48_000, bit_depth: 16, channels: 2}}
    )

    assert render(view) =~ "Streaming"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:state",
      {:sendspin_state, @hp_key, %{event: "shutdown"}}
    )

    html = render(view)
    refute html =~ "Streaming"
    refute html =~ ~r/\bOPUS\b/
    assert html =~ "Searching"
  end

  test "binary volume and mute events move the slider live", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    assert render(view) =~ "--vol: 50;"

    broadcast_state = fn partial ->
      Phoenix.PubSub.broadcast(@pubsub, "sendspin:state", {:sendspin_state, @hp_key, partial})
    end

    broadcast_state.(%{event: "volume", value: 73})
    html = render(view)
    assert html =~ "--vol: 73;"
    assert html =~ ~s|title="Mute"|

    # Out-of-range values are clamped; malformed ones are ignored.
    broadcast_state.(%{event: "volume", value: 150})
    assert render(view) =~ "--vol: 100;"
    broadcast_state.(%{event: "volume", value: "loud"})
    assert render(view) =~ "--vol: 100;"

    broadcast_state.(%{event: "mute", value: true})
    assert render(view) =~ ~s|title="Unmute"|
    broadcast_state.(%{event: "mute", value: false})
    assert render(view) =~ ~s|title="Mute"|
  end

  test "renders the Disabled badge when an output is not enabled", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output(%{enabled: false})}
    )

    html = render(view)
    assert html =~ "Disabled"
    refute html =~ ">Streaming<"
    refute html =~ ">Idle<"
  end

  test "confirm_rename with all-control-chars draft is silently dropped",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    id = encode(@hp_key)

    # Open the modal, then push an all-control-chars draft. `clean_friendly_name/1`
    # strips controls and trims — the result is "" — so `confirm_rename`
    # treats this as a soft cancel: no `Audio.update_config` call, no
    # flash, modal just closes.
    _ = render_hook(view, "open_rename", %{"id" => id})
    _ = render_hook(view, "rename_draft", %{"value" => "\t\n\v\r"})
    html = render_hook(view, "confirm_rename", %{})

    refute html =~ "Rename failed"
    # Card header still shows the original name.
    assert html =~ "Headphones"
  end

  test "open_rename rejects correctly-encoded but wrong-shape keys", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    # A valid base64 of a valid Erlang term that isn't a 3-tuple. Even
    # if a tampered DOM param survived `Base.url_decode64`, `open_rename`
    # only succeeds when the id is present in the cached outputs map —
    # which a wrong-shape key never can be. No crash, no modal opens.
    bad_id = :not_a_key |> :erlang.term_to_binary() |> Base.url_encode64(padding: false)

    html = render_hook(view, "open_rename", %{"id" => bad_id})

    refute html =~ "Rename failed"
    assert html =~ "No audio outputs detected"
  end

  test "sorts output cards by friendly_name", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added,
       sample_output(%{key: {"vc4-hdmi", nil, nil}, friendly_name: "HDMI", card_name: "vc4-hdmi"})}
    )

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output(%{friendly_name: "Aux"})}
    )

    html = render(view)
    # "Aux" should appear before "HDMI" in the document order. Use the
    # byte offset as the ordering check.
    aux_pos = :binary.match(html, "Aux") |> elem(0)
    hdmi_pos = :binary.match(html, "HDMI") |> elem(0)
    assert aux_pos < hdmi_pos
  end

  # A Bluetooth output keys by {mac, nil, nil} and opens a `bluealsa:` PCM.
  defp bt_output(overrides \\ %{}) do
    sample_output(
      Map.merge(
        %{
          key: {"AA:BB:CC:DD:EE:FF", nil, nil},
          card_index: nil,
          alsa_device: "bluealsa:DEV=AA:BB:CC:DD:EE:FF,PROFILE=a2dp",
          card_name: "Bluetooth A2DP",
          friendly_name: "Sony WH-1000XM5",
          connection: :connected,
          stream: %{codec: "sbc", sample_rate: 44_100, bit_depth: 16, channels: 2}
        },
        overrides
      )
    )
  end

  test "a Bluetooth output renders the BT card variant (path + codec pill)", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, bt_output()}
    )

    html = render(view)
    assert html =~ "Sony WH-1000XM5"
    assert html =~ "bluealsa:DEV=AA:BB:CC:DD:EE:FF"
    # Codec pill comes from the live stream snapshot.
    assert html =~ "SBC"
  end

  test "a dropped Bluetooth output shows a brief Reconnecting card", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, bt_output()}
    )

    assert render(view) =~ "Sony WH-1000XM5"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_removed",
      {:sendspin_output_removed, %{key: {"AA:BB:CC:DD:EE:FF", nil, nil}}}
    )

    html = render(view)
    # The card is gone but a transient Reconnecting placeholder remains.
    assert html =~ "Reconnecting"
    assert html =~ "Sony WH-1000XM5"
    refute html =~ "No audio outputs detected"
  end

  test "a stale drop_reconnecting timer (token mismatch) doesn't prune the placeholder",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, bt_output()}
    )

    assert render(view) =~ "Sony WH-1000XM5"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_removed",
      {:sendspin_output_removed, %{key: {"AA:BB:CC:DD:EE:FF", nil, nil}}}
    )

    assert render(view) =~ "Reconnecting"

    # A grace timer that already fired but was superseded (drop→return→drop)
    # carries an old token; the handler must ignore it, not prune the fresh
    # placeholder.
    send(view.pid, {:drop_reconnecting, "AA:BB:CC:DD:EE:FF", make_ref()})
    assert render(view) =~ "Reconnecting"
  end

  test "an ALSA removal does not leave a Reconnecting placeholder", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/audio")

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_added",
      {:sendspin_output_added, sample_output()}
    )

    assert render(view) =~ "Headphones"

    Phoenix.PubSub.broadcast(
      @pubsub,
      "sendspin:output_removed",
      {:sendspin_output_removed, %{key: @hp_key}}
    )

    html = render(view)
    refute html =~ "Reconnecting"
    assert html =~ "No audio outputs detected"
  end

  describe "pairing token disclosure" do
    @token "SP:0" <> String.duplicate("PAIRTOKEN", 12)

    defmodule PairingTokenFacade do
      @moduledoc false
      # Stands in for `UniversalProxy.Audio` (see AudioLive's
      # `:audio_facade` seam); the result is set per test.
      def pairing_token(key) do
        send(Application.get_env(:universal_proxy, :pairing_token_test_pid), {:read, key})
        Application.get_env(:universal_proxy, :pairing_token_result)
      end

      def home_assistant_pairing, do: nil
    end

    setup do
      Application.put_env(:universal_proxy, :audio_facade, PairingTokenFacade)
      Application.put_env(:universal_proxy, :pairing_token_test_pid, self())
      Application.put_env(:universal_proxy, :pairing_token_result, {:ok, @token})

      on_exit(fn ->
        Application.delete_env(:universal_proxy, :audio_facade)
        Application.delete_env(:universal_proxy, :pairing_token_test_pid)
        Application.delete_env(:universal_proxy, :pairing_token_result)
      end)
    end

    defp open_disclosure(conn) do
      {:ok, view, _html} = live(conn, "/audio")

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:output_added",
        {:sendspin_output_added, sample_output()}
      )

      id = encode(@hp_key)
      html = render_hook(view, "toggle_more", %{"id" => id})
      {view, id, html}
    end

    test "is hidden until Show, and hidden again after Hide", %{conn: conn} do
      {view, id, html} = open_disclosure(conn)

      assert html =~ "Pairing token"
      assert html =~ "Pairing token&quot; option"
      refute html =~ @token
      # Nothing is read until the user asks.
      refute_received {:read, _}

      html = view |> element("button[phx-click=show_pairing_token]") |> render_click()
      assert_received {:read, @hp_key}
      assert html =~ @token

      html = view |> element("button[phx-click=hide_pairing_token]") |> render_click()
      refute html =~ @token

      # Closing the disclosure drops a revealed token too.
      render_hook(view, "show_pairing_token", %{"id" => id})
      assert render(view) =~ @token
      render_hook(view, "toggle_more", %{"id" => id})
      html = render_hook(view, "toggle_more", %{"id" => id})
      refute html =~ @token
    end

    test "Copy is offered only while the token is revealed", %{conn: conn} do
      {view, id, html} = open_disclosure(conn)
      copy = "#copy-pairing-token-#{id}"

      refute html =~ @token
      refute has_element?(view, copy)

      view |> element("button[phx-click=show_pairing_token]") |> render_click()

      assert has_element?(view, "#pairing-token-#{id}", @token)

      assert has_element?(
               view,
               ~s(#{copy}[phx-hook="CopyToClipboard"][data-clipboard="#{@token}"]) <>
                 ~s([data-select-target="pairing-token-#{id}"])
             )

      html = view |> element("button[phx-click=hide_pairing_token]") |> render_click()
      refute html =~ @token
      refute has_element?(view, copy)
      refute has_element?(view, "#pairing-token-#{id}")
    end

    test "shows a hint instead when the token is not ready", %{conn: conn} do
      Application.put_env(:universal_proxy, :pairing_token_result, {:error, :not_ready})
      {view, id, _html} = open_disclosure(conn)

      html = view |> element("button[phx-click=show_pairing_token]") |> render_click()
      assert html =~ "Available once the output has started"
      refute has_element?(view, "#copy-pairing-token-#{id}")
    end

    test "ignores events for an output that is gone", %{conn: conn} do
      {view, id, _html} = open_disclosure(conn)
      render_hook(view, "show_pairing_token", %{"id" => id})
      assert render(view) =~ @token

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:output_removed",
        {:sendspin_output_removed, %{key: @hp_key}}
      )

      refute render(view) =~ @token
      assert_received {:read, @hp_key}

      render_hook(view, "show_pairing_token", %{"id" => id})
      render_hook(view, "show_pairing_token", %{"id" => "garbage"})
      refute_received {:read, _}
      refute render(view) =~ @token
    end
  end

  describe "input pairing token disclosure" do
    @input_token "SP:0" <> String.duplicate("INPUTTOKEN", 10)

    defmodule InputPairingTokenFacade do
      @moduledoc false
      # Stands in for `UniversalProxy.Audio.Input` (AudioLive's
      # `:audio_input_facade` seam); the result is set per test.
      def pairing_token(key) do
        send(Application.get_env(:universal_proxy, :input_token_test_pid), {:input_read, key})
        Application.get_env(:universal_proxy, :input_token_result)
      end

      def unpair(key, which) do
        send(Application.get_env(:universal_proxy, :input_token_test_pid), {:unpair, key, which})
        Application.get_env(:universal_proxy, :input_action_result, :ok)
      end

      def regenerate_pairing_token(key) do
        send(Application.get_env(:universal_proxy, :input_token_test_pid), {:regenerate, key})
        Application.get_env(:universal_proxy, :input_action_result, :ok)
      end

      def cancel_pairing(key) do
        send(Application.get_env(:universal_proxy, :input_token_test_pid), {:cancel_pairing, key})
        Application.get_env(:universal_proxy, :input_cancel_result, :ok)
      end
    end

    setup do
      Application.put_env(:universal_proxy, :audio_input_facade, InputPairingTokenFacade)
      Application.put_env(:universal_proxy, :input_token_test_pid, self())
      Application.put_env(:universal_proxy, :input_token_result, {:ok, @input_token})

      on_exit(fn ->
        Application.delete_env(:universal_proxy, :audio_input_facade)
        Application.delete_env(:universal_proxy, :input_token_test_pid)
        Application.delete_env(:universal_proxy, :input_token_result)
        Application.delete_env(:universal_proxy, :input_action_result)
        Application.delete_env(:universal_proxy, :input_cancel_result)
      end)
    end

    # Mount with one input and open its "Pairing" disclosure.
    defp mount_with_input(conn, input \\ sample_input()) do
      {:ok, view, _html} = live(conn, "/audio")
      Phoenix.PubSub.broadcast(@pubsub, "sendspin:input_added", {:sendspin_input_added, input})
      id = encode(@input_key)
      html = render_hook(view, "toggle_input_more", %{"id" => id})
      {view, id, html}
    end

    @server_a "AAAAAAAAAAserverA" <> String.duplicate("a", 26)
    @server_b "BBBBBBBBBBserverB" <> String.duplicate("b", 26)

    defp paired_input do
      sample_input(%{
        paired: true,
        pairings: [
          %{server_id: @server_a, paired_at: ~U[2026-11-01 10:00:00Z]},
          %{server_id: @server_b, paired_at: ~U[2026-10-01 10:00:00Z]}
        ]
      })
    end

    # Mount with one input and put its card in a pairing state.
    defp mount_pairing_input(conn, patch) do
      {:ok, view, _html} = live(conn, "/audio")

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_added",
        {:sendspin_input_added, sample_input()}
      )

      state =
        Map.merge(
          %{
            status: :pairing,
            connection: :connected,
            pin: nil,
            port: 9_928,
            last_error: nil,
            pairing_window: nil,
            awaiting_pairing_offer: false
          },
          patch
        )

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_state",
        {:input_state, @input_key, state}
      )

      id = encode(@input_key)
      _ = render(view)
      {view, id}
    end

    defp open_window, do: System.system_time(:second) + 300
    defp expired_window, do: System.system_time(:second) - 1

    test "an offer held with no window offers Allow pairing, not Cancel", %{conn: conn} do
      {view, id} = mount_pairing_input(conn, %{})
      assert has_element?(view, "#input-allow-pairing-#{id}")
      refute has_element?(view, "#input-cancel-pairing-#{id}")
    end

    test "an open window waiting for Music Assistant offers Cancel", %{conn: conn} do
      {view, id} = mount_pairing_input(conn, %{pairing_window: open_window()})
      assert has_element?(view, "#input-pairing-waiting-#{id}")
      assert has_element?(view, "#input-cancel-pairing-#{id}")
      refute has_element?(view, "#input-allow-pairing-#{id}")
    end

    test "a PIN showing offers Cancel, and the click carries the input key", %{conn: conn} do
      {view, id} = mount_pairing_input(conn, %{pairing_window: open_window(), pin: "482915"})
      assert has_element?(view, "#input-pin-#{id}")

      view |> element("#input-cancel-pairing-#{id}") |> render_click()
      assert_received {:cancel_pairing, @input_key}
      refute has_element?(view, "#flash-error")
    end

    test "a failed attempt with the window still open keeps Cancel", %{conn: conn} do
      {view, id} =
        mount_pairing_input(conn, %{pairing_window: open_window(), awaiting_pairing_offer: true})

      refute has_element?(view, "#input-pin-#{id}")
      assert has_element?(view, "#input-pairing-waiting-#{id}")
      assert has_element?(view, "#input-cancel-pairing-#{id}")
    end

    test "an expired window with no attempt offers Allow pairing, not Cancel", %{conn: conn} do
      {view, id} = mount_pairing_input(conn, %{pairing_window: expired_window()})
      assert has_element?(view, "#input-allow-pairing-#{id}")
      refute has_element?(view, "#input-cancel-pairing-#{id}")
    end

    test "an attempt still running after its window expired offers Cancel", %{conn: conn} do
      {view, id} =
        mount_pairing_input(conn, %{pairing_window: expired_window(), pin: "482915"})

      assert has_element?(view, "#input-pin-#{id}")
      assert has_element?(view, "#input-cancel-pairing-#{id}")

      view |> element("#input-cancel-pairing-#{id}") |> render_click()
      assert_received {:cancel_pairing, @input_key}
    end

    test "a cancel the input server did not answer says so", %{conn: conn} do
      Application.put_env(:universal_proxy, :input_cancel_result, {:error, :timeout})
      {view, id} = mount_pairing_input(conn, %{pairing_window: open_window(), pin: "482915"})

      view |> element("#input-cancel-pairing-#{id}") |> render_click()
      assert_received {:cancel_pairing, @input_key}
      assert has_element?(view, "#flash-error", "Could not cancel pairing. Try again.")
      assert has_element?(view, "#input-pin-#{id}")
    end

    test "the disclosure starts closed and closing it drops a revealed token", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_added",
        {:sendspin_input_added, sample_input()}
      )

      html = render(view)
      assert html =~ "Pairing · not paired"
      refute has_element?(view, "button[phx-click=show_input_pairing_token]")

      id = encode(@input_key)
      render_hook(view, "toggle_input_more", %{"id" => id})
      view |> element("button[phx-click=show_input_pairing_token]") |> render_click()
      assert render(view) =~ @input_token

      html = render_hook(view, "toggle_input_more", %{"id" => id})
      refute html =~ @input_token
      html = render_hook(view, "toggle_input_more", %{"id" => id})
      refute html =~ @input_token
    end

    test "a revealed token hides itself after the reveal window", %{conn: conn} do
      Application.put_env(:universal_proxy, :input_token_reveal_ms, 50)
      on_exit(fn -> Application.delete_env(:universal_proxy, :input_token_reveal_ms) end)
      {view, id, _html} = mount_with_input(conn)

      view |> element("button[phx-click=show_input_pairing_token]") |> render_click()
      assert has_element?(view, "#input-pairing-token-#{id}")
      Process.sleep(120)
      refute render(view) =~ @input_token
      refute has_element?(view, "#input-pairing-token-#{id}")
    end

    test "lists paired servers by short id and date", %{conn: conn} do
      {view, _id, html} = mount_with_input(conn, paired_input())

      assert html =~ "Pairing · paired with 2 servers"
      assert html =~ String.slice(@server_a, 0, 10) <> "…"
      assert html =~ "2026-11-01"
      assert has_element?(view, "button[phx-click=arm_input_action][phx-value-action=unpair_all]")
    end

    test "Unpair is armed by the first click and runs on Confirm", %{conn: conn} do
      {view, id, _html} = mount_with_input(conn, paired_input())

      view
      |> element(~s(button[phx-value-action=unpair][phx-value-server="#{@server_b}"]))
      |> render_click()

      refute_received {:unpair, _, _}
      assert has_element?(view, "#input-armed-#{id}", "Unpair " <> String.slice(@server_b, 0, 10))

      view |> element("button[phx-click=confirm_input_action]") |> render_click()
      assert_received {:unpair, @input_key, @server_b}
      refute has_element?(view, "#input-armed-#{id}")
    end

    test "Cancel disarms without acting; Unpair all unpairs everything", %{conn: conn} do
      {view, _id, _html} = mount_with_input(conn, paired_input())

      view |> element("button[phx-value-action=unpair_all]") |> render_click()
      view |> element("button[phx-click=disarm_input_action]") |> render_click()
      refute_received {:unpair, _, _}

      view |> element("button[phx-value-action=unpair_all]") |> render_click()
      view |> element("button[phx-click=confirm_input_action]") |> render_click()
      assert_received {:unpair, @input_key, :all}
    end

    test "Regenerate asks first, then mints a new token and hides the old one", %{conn: conn} do
      {view, id, _html} = mount_with_input(conn)
      view |> element("button[phx-click=show_input_pairing_token]") |> render_click()

      view |> element("#regenerate-input-token-#{id}") |> render_click()
      assert has_element?(view, "#input-armed-#{id}", "Regenerate the pairing token?")
      refute_received {:regenerate, _}

      html = view |> element("button[phx-click=confirm_input_action]") |> render_click()
      assert_received {:regenerate, @input_key}
      refute html =~ @input_token
    end

    test "a failed Unpair keeps the prompt armed and shows an error; a retry can succeed",
         %{conn: conn} do
      Application.put_env(:universal_proxy, :input_action_result, {:error, :unavailable})
      {view, id, _html} = mount_with_input(conn, paired_input())

      view |> element("button[phx-value-action=unpair_all]") |> render_click()
      view |> element("button[phx-click=confirm_input_action]") |> render_click()

      assert_received {:unpair, @input_key, :all}
      assert has_element?(view, "#input-armed-#{id}")
      assert has_element?(view, "#input-action-error-#{id}")

      Application.put_env(:universal_proxy, :input_action_result, :ok)
      view |> element("button[phx-click=confirm_input_action]") |> render_click()
      refute has_element?(view, "#input-armed-#{id}")
      refute has_element?(view, "#input-action-error-#{id}")
    end

    test "a failed Unpair of one server keeps the prompt armed and shows an error",
         %{conn: conn} do
      Application.put_env(:universal_proxy, :input_action_result, {:error, :unavailable})
      {view, id, _html} = mount_with_input(conn, paired_input())

      view
      |> element(~s(button[phx-value-action=unpair][phx-value-server="#{@server_a}"]))
      |> render_click()

      view |> element("button[phx-click=confirm_input_action]") |> render_click()
      assert_received {:unpair, @input_key, @server_a}
      assert has_element?(view, "#input-armed-#{id}", "Unpair " <> String.slice(@server_a, 0, 10))
      assert has_element?(view, "#input-action-error-#{id}")

      view |> element("button[phx-click=disarm_input_action]") |> render_click()
      refute has_element?(view, "#input-armed-#{id}")
    end

    test "a failed Regenerate keeps the prompt and the displayed token", %{conn: conn} do
      Application.put_env(:universal_proxy, :input_action_result, {:error, :unavailable})
      {view, id, _html} = mount_with_input(conn)
      view |> element("button[phx-click=show_input_pairing_token]") |> render_click()

      view |> element("#regenerate-input-token-#{id}") |> render_click()
      html = view |> element("button[phx-click=confirm_input_action]") |> render_click()

      assert_received {:regenerate, @input_key}
      assert html =~ @input_token
      assert has_element?(view, "#input-armed-#{id}", "Regenerate the pairing token?")
      assert has_element?(view, "#input-action-error-#{id}")
    end

    test "a pairings update from input_state re-renders the list", %{conn: conn} do
      {view, _id, _html} = mount_with_input(conn, paired_input())

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_state",
        {:input_state, @input_key,
         %{
           status: :waiting,
           connection: :disconnected,
           pin: nil,
           port: 9_928,
           last_error: nil,
           pairings: [%{server_id: @server_a, paired_at: ~U[2026-11-01 10:00:00Z]}]
         }}
      )

      html = render(view)
      assert html =~ "paired with 1 server"
      refute html =~ String.slice(@server_b, 0, 10)
    end

    test "an unpair without a server arms nothing and doesn't crash", %{conn: conn} do
      {view, id, _html} = mount_with_input(conn)
      render_hook(view, "arm_input_action", %{"id" => id, "action" => "unpair"})
      render_hook(view, "confirm_input_action", %{"id" => id})
      assert render(view) =~ "Pairing token"
      refute_received {:unpair, _, _}
    end

    test "actions for an unknown input do nothing", %{conn: conn} do
      {view, _id, _html} = mount_with_input(conn)
      render_hook(view, "arm_input_action", %{"id" => "garbage", "action" => "unpair_all"})
      render_hook(view, "confirm_input_action", %{"id" => "garbage"})
      refute_received {:unpair, _, _}
    end

    test "is not in the rendered HTML until Show, and gone again after Hide", %{conn: conn} do
      {view, id, html} = mount_with_input(conn)

      assert html =~ "Pairing token"
      assert html =~ "For automated pairing by a client that supplies the token"
      assert html =~ "use Allow pairing above"
      refute html =~ "to pair this input"
      refute html =~ @input_token
      refute has_element?(view, "#input-pairing-token-#{id}")
      # Nothing is read until the operator asks.
      refute_received {:input_read, _}

      html = view |> element("button[phx-click=show_input_pairing_token]") |> render_click()
      assert_received {:input_read, @input_key}
      assert html =~ @input_token
      assert has_element?(view, "#input-pairing-token-#{id}", @input_token)

      html = view |> element("button[phx-click=hide_input_pairing_token]") |> render_click()
      refute html =~ @input_token
      refute has_element?(view, "#input-pairing-token-#{id}")
    end

    test "Copy is offered only while revealed, client-side with the select fallback",
         %{conn: conn} do
      {view, id, _html} = mount_with_input(conn)
      copy = "#copy-input-pairing-token-#{id}"

      refute has_element?(view, copy)
      view |> element("button[phx-click=show_input_pairing_token]") |> render_click()

      assert has_element?(
               view,
               ~s(#{copy}[phx-hook="CopyToClipboard"][data-clipboard="#{@input_token}"]) <>
                 ~s([data-select-target="input-pairing-token-#{id}"])
             )

      view |> element("button[phx-click=hide_input_pairing_token]") |> render_click()
      refute has_element?(view, copy)
    end

    test "a store failure shows Unavailable and no token", %{conn: conn} do
      Application.put_env(:universal_proxy, :input_token_result, {:error, :unavailable})
      {view, id, _html} = mount_with_input(conn)

      html = view |> element("button[phx-click=show_input_pairing_token]") |> render_click()
      assert html =~ "Unavailable"
      refute has_element?(view, "#copy-input-pairing-token-#{id}")
    end

    test "is dropped when the input goes away, and ignores events for unknown inputs",
         %{conn: conn} do
      {view, id, _html} = mount_with_input(conn)
      render_hook(view, "show_input_pairing_token", %{"id" => id})
      assert render(view) =~ @input_token
      assert_received {:input_read, @input_key}

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_removed",
        {:sendspin_input_removed, %{key: @input_key}}
      )

      refute render(view) =~ @input_token

      render_hook(view, "show_input_pairing_token", %{"id" => id})
      render_hook(view, "show_input_pairing_token", %{"id" => "garbage"})
      refute_received {:input_read, _}
      refute render(view) =~ @input_token
    end

    test "an output's token controls never read an input's token", %{conn: conn} do
      {view, _id, _html} = mount_with_input(conn)
      refute has_element?(view, "button[phx-click=show_pairing_token]")
      refute_received {:input_read, _}
    end
  end

  describe "Home Assistant pairing toggle" do
    @usb_key {"USB Audio", 0x1D6B, 0x0104}

    defmodule HAPairingFacade do
      @moduledoc false
      # Stands in for `UniversalProxy.Audio` (the `:audio_facade` seam):
      # records the calls and, like `HomeAssistantPairing`, decides them
      # against the current selection (`:ha_pairing_selected`), which it
      # updates without broadcasting. A scripted `:ha_pairing_result` error
      # is answered instead, changing nothing.
      def home_assistant_pairing, do: Application.get_env(:universal_proxy, :ha_pairing_selected)

      def toggle_home_assistant_pairing(kind, key) do
        notify({:toggle, kind, key})

        scripted(fn ->
          case home_assistant_pairing() do
            %{kind: ^kind, key: ^key} -> store(nil, {:ok, :cleared})
            _other -> store(%{kind: kind, key: key, name: nil}, {:ok, :selected})
          end
        end)
      end

      def clear_home_assistant_pairing(kind, key) do
        notify({:clear, kind, key})

        scripted(fn ->
          case home_assistant_pairing() do
            %{kind: ^kind, key: ^key} -> store(nil, :ok)
            _other -> {:error, :not_selected}
          end
        end)
      end

      def pairing_token(_key), do: {:error, :not_ready}

      defp notify(call),
        do: send(Application.get_env(:universal_proxy, :ha_pairing_test_pid), call)

      defp scripted(fun) do
        case Application.get_env(:universal_proxy, :ha_pairing_result) do
          nil -> fun.()
          result -> result
        end
      end

      defp store(selection, reply) do
        Application.put_env(:universal_proxy, :ha_pairing_selected, selection)
        reply
      end
    end

    setup do
      Application.put_env(:universal_proxy, :audio_facade, HAPairingFacade)
      Application.put_env(:universal_proxy, :ha_pairing_test_pid, self())

      on_exit(fn ->
        for key <- [:audio_facade, :ha_pairing_test_pid, :ha_pairing_selected, :ha_pairing_result],
            do: Application.delete_env(:universal_proxy, key)
      end)
    end

    defp mount_with_outputs(conn) do
      {:ok, view, _html} = live(conn, "/audio")

      for output <- [
            sample_output(),
            sample_output(%{key: @usb_key, card_index: 1, friendly_name: "USB DAC"})
          ] do
        Phoenix.PubSub.broadcast(
          @pubsub,
          "sendspin:output_added",
          {:sendspin_output_added, output}
        )
      end

      render(view)
      view
    end

    # An input with the USB output's key: one device that is both.
    defp add_input(view) do
      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_added",
        {:sendspin_input_added, sample_input(%{key: @usb_key, friendly_name: "Line in"})}
      )

      render(view)
      view
    end

    defp checked?(view, key),
      do: has_element?(view, ~s(#ha-pairing-#{encode(key)}[aria-checked="true"]))

    defp input_checked?(view, key),
      do: has_element?(view, ~s(#ha-pairing-input-#{encode(key)}[aria-checked="true"]))

    defp target(kind, key, name \\ nil), do: %{kind: kind, key: key, name: name}

    # The selection changes on the server, which broadcasts it.
    defp broadcast_selection(target) do
      Application.put_env(:universal_proxy, :ha_pairing_selected, target)

      Phoenix.PubSub.broadcast(
        @pubsub,
        UniversalProxy.Audio.HomeAssistantPairing.topic(),
        {:home_assistant_pairing, target}
      )
    end

    test "every output offers it, off by default", %{conn: conn} do
      view = mount_with_outputs(conn)

      assert has_element?(view, "#ha-pairing-#{encode(@hp_key)}")
      assert has_element?(view, "#ha-pairing-#{encode(@usb_key)}")
      refute checked?(view, @hp_key)
      refute checked?(view, @usb_key)
      assert render(view) =~ "Pair through Home Assistant"
      refute has_element?(view, "#ha-pairing-hint-#{encode(@hp_key)}")
    end

    test "shows the persisted selection at mount", %{conn: conn} do
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:output, @usb_key))
      view = mount_with_outputs(conn)

      assert checked?(view, @usb_key)
      refute checked?(view, @hp_key)
      assert has_element?(view, "#ha-pairing-hint-#{encode(@usb_key)}")
      refute has_element?(view, "#ha-pairing-stale-output")
    end

    test "selects an output, and follows the broadcast selection", %{conn: conn} do
      view = mount_with_outputs(conn)

      view |> element("#ha-pairing-#{encode(@hp_key)}") |> render_click()
      assert_received {:toggle, :output, @hp_key}

      broadcast_selection(target(:output, @hp_key))
      assert checked?(view, @hp_key)
      refute checked?(view, @usb_key)

      # Selecting another output moves it.
      view |> element("#ha-pairing-#{encode(@usb_key)}") |> render_click()
      assert_received {:toggle, :output, @usb_key}
      broadcast_selection(target(:output, @usb_key))
      assert checked?(view, @usb_key)
      refute checked?(view, @hp_key)
    end

    test "every input offers it too, and the selection moves across kinds", %{conn: conn} do
      view = conn |> mount_with_outputs() |> add_input()

      assert has_element?(view, "#ha-pairing-input-#{encode(@usb_key)}")
      refute input_checked?(view, @usb_key)

      view |> element("#ha-pairing-input-#{encode(@usb_key)}") |> render_click()
      assert_received {:toggle, :input, @usb_key}

      # The input, not the output with the same key.
      broadcast_selection(target(:input, @usb_key, "Line in"))
      assert input_checked?(view, @usb_key)
      refute checked?(view, @usb_key)
      assert has_element?(view, "#ha-pairing-input-hint-#{encode(@usb_key)}")

      # Turning it on for the output selects the output.
      view |> element("#ha-pairing-#{encode(@usb_key)}") |> render_click()
      assert_received {:toggle, :output, @usb_key}
      broadcast_selection(target(:output, @usb_key))
      assert checked?(view, @usb_key)
      refute input_checked?(view, @usb_key)

      # Clicking the selected input clears it.
      broadcast_selection(target(:input, @usb_key, "Line in"))
      view |> element("#ha-pairing-input-#{encode(@usb_key)}") |> render_click()
      assert_received {:toggle, :input, @usb_key}
      assert Application.get_env(:universal_proxy, :ha_pairing_selected) == nil
      refute input_checked?(view, @usb_key)
    end

    test "clicking the selected output clears it", %{conn: conn} do
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:output, @hp_key))
      view = mount_with_outputs(conn)

      view |> element("#ha-pairing-#{encode(@hp_key)}") |> render_click()
      assert_received {:toggle, :output, @hp_key}
      assert Application.get_env(:universal_proxy, :ha_pairing_selected) == nil

      broadcast_selection(nil)
      refute checked?(view, @hp_key)
    end

    test "a selected output that isn't present is shown, and can be cleared", %{conn: conn} do
      gone = {"1-1.4", 0x1D6B, 0x0104}

      Application.put_env(
        :universal_proxy,
        :ha_pairing_selected,
        target(:output, gone, "Old DAC")
      )

      view = mount_with_outputs(conn)

      assert has_element?(view, "#ha-pairing-stale-output", "Old DAC isn't connected")
      refute has_element?(view, "#ha-pairing-stale-input")
      refute checked?(view, @hp_key)

      view |> element("#ha-pairing-clear-output") |> render_click()
      assert_received {:clear, :output, ^gone}

      broadcast_selection(nil)
      refute has_element?(view, "#ha-pairing-stale-output")
    end

    test "a selected input shows as away once unplugged, and not once back", %{conn: conn} do
      Application.put_env(
        :universal_proxy,
        :ha_pairing_selected,
        target(:input, @usb_key, "Line in")
      )

      view = conn |> mount_with_outputs() |> add_input()

      assert input_checked?(view, @usb_key)
      refute has_element?(view, "#ha-pairing-stale-input")

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_removed",
        {:sendspin_input_removed, %{key: @usb_key}}
      )

      assert has_element?(view, "#ha-pairing-stale-input", "Line in isn't connected")
      # The output with the same key is present, but it isn't the selection.
      refute has_element?(view, "#ha-pairing-stale-output")
      refute checked?(view, @usb_key)

      add_input(view)
      refute has_element?(view, "#ha-pairing-stale-input")
      assert input_checked?(view, @usb_key)
    end

    test "a stale selection without a name is shown by its slot", %{conn: conn} do
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:input, {"1-1.2", 1, 2}))
      {:ok, view, _html} = live(conn, "/audio")

      assert has_element?(view, "#ha-pairing-stale-input", "1-1.2 isn't connected")
      refute has_element?(view, "#ha-pairing-stale-output")
    end

    test "a stale output selection without a name is shown by its slot", %{conn: conn} do
      Application.put_env(
        :universal_proxy,
        :ha_pairing_selected,
        target(:output, {"1-1.3", 1, 2})
      )

      {:ok, view, _html} = live(conn, "/audio")

      assert has_element?(view, "#ha-pairing-stale-output", "1-1.3 isn't connected")
      refute has_element?(view, "#ha-pairing-stale-input")
    end

    test "a selected input that isn't present can be cleared", %{conn: conn} do
      gone = {"1-1.2", 1, 2}
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:input, gone, "Mic"))
      view = mount_with_outputs(conn)

      view |> element("#ha-pairing-clear-input") |> render_click()
      assert_received {:clear, :input, ^gone}
      assert Application.get_env(:universal_proxy, :ha_pairing_selected) == nil

      broadcast_selection(nil)
      refute has_element?(view, "#ha-pairing-stale-input")
    end

    test "a failed clear flashes an error and keeps the notice", %{conn: conn} do
      gone = {"1-1.2", 1, 2}
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:input, gone, "Mic"))
      Application.put_env(:universal_proxy, :ha_pairing_result, {:error, :unavailable})
      view = mount_with_outputs(conn)

      html = view |> element("#ha-pairing-clear-input") |> render_click()
      assert_received {:clear, :input, ^gone}
      assert html =~ "Home Assistant pairing change failed"
      assert has_element?(view, "#ha-pairing-stale-input", "Mic isn't connected")
    end

    test "a Clear for a selection another page has replaced clears nothing", %{conn: conn} do
      gone = {"1-1.2", 1, 2}
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:input, gone, "Mic"))
      view = mount_with_outputs(conn)

      # Selected elsewhere; this page hasn't had the broadcast yet.
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:output, @hp_key))

      # The Clear names the input it showed: the owner keeps the output,
      # and the page shows it, with no error.
      html = view |> element("#ha-pairing-clear-input") |> render_click()
      assert_received {:clear, :input, ^gone}

      assert Application.get_env(:universal_proxy, :ha_pairing_selected) ==
               target(:output, @hp_key)

      refute html =~ "Home Assistant pairing change failed"
      refute has_element?(view, "#ha-pairing-stale-input")
      assert checked?(view, @hp_key)
    end

    test "a toggle acts on the current selection, not the page's copy", %{conn: conn} do
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:output, @hp_key))
      view = mount_with_outputs(conn)
      assert checked?(view, @hp_key)

      # Cleared elsewhere; this page hasn't had the broadcast yet.
      Application.put_env(:universal_proxy, :ha_pairing_selected, nil)

      # The owner decides: nothing is selected, so the click selects.
      view |> element("#ha-pairing-#{encode(@hp_key)}") |> render_click()
      assert_received {:toggle, :output, @hp_key}

      assert %{kind: :output, key: @hp_key} =
               Application.get_env(:universal_proxy, :ha_pairing_selected)

      assert checked?(view, @hp_key)

      # And the reverse: selected elsewhere, so a click on this page clears it.
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:output, @usb_key))
      view |> element("#ha-pairing-#{encode(@usb_key)}") |> render_click()
      assert_received {:toggle, :output, @usb_key}
      assert Application.get_env(:universal_proxy, :ha_pairing_selected) == nil
      refute checked?(view, @usb_key)
      refute checked?(view, @hp_key)
    end

    test "an input selection isn't shown as away until the inputs have loaded", %{conn: conn} do
      gone = {"1-1.2", 1, 2}
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:input, gone, "Mic"))

      root = UniversalProxy.Supervisor
      inputs = UniversalProxy.Audio.Input.Supervisor
      :ok = Supervisor.terminate_child(root, inputs)
      on_exit(fn -> Supervisor.restart_child(root, inputs) end)

      {:ok, view, _html} = live(conn, "/audio")
      refute has_element?(view, "#ha-pairing-stale-input")

      # Still down: asked again later, and still not shown.
      send(view.pid, :load_inputs)
      refute has_element?(view, "#ha-pairing-stale-input")

      {:ok, _pid} = Supervisor.restart_child(root, inputs)
      send(view.pid, :load_inputs)
      assert has_element?(view, "#ha-pairing-stale-input", "Mic isn't connected")
    end

    test "a failed change flashes an error and keeps the selection", %{conn: conn} do
      Application.put_env(:universal_proxy, :ha_pairing_result, {:error, :not_found})
      view = mount_with_outputs(conn)

      html = view |> element("#ha-pairing-#{encode(@hp_key)}") |> render_click()
      assert html =~ "Home Assistant pairing change failed"
      refute checked?(view, @hp_key)
    end

    test "an event for a client the page doesn't show is ignored", %{conn: conn} do
      view = mount_with_outputs(conn)

      for params <- [
            %{"id" => encode({"Gone", nil, nil}), "kind" => "output"},
            %{"id" => "not-a-key", "kind" => "output"},
            # The output is shown, but no input with its key.
            %{"id" => encode(@hp_key), "kind" => "input"},
            %{"id" => encode(@hp_key), "kind" => "speaker"},
            %{"id" => encode(@hp_key)}
          ] do
        render_hook(view, "toggle_ha_pairing", params)
      end

      render_hook(view, "clear_ha_pairing", %{})
      refute_received {:toggle, _, _}
      refute_received {:clear, _, _}
    end

    test "an event for a client the page doesn't show leaves a selection alone",
         %{conn: conn} do
      Application.put_env(:universal_proxy, :ha_pairing_selected, target(:output, @hp_key))
      view = mount_with_outputs(conn)

      for params <- [
            %{"id" => encode({"Gone", nil, nil}), "kind" => "output"},
            %{"id" => "not-a-key", "kind" => "output"},
            %{"id" => encode(@hp_key), "kind" => "input"},
            %{"id" => encode(@hp_key), "kind" => "speaker"},
            %{"id" => encode(@hp_key)}
          ] do
        render_hook(view, "toggle_ha_pairing", params)
        render_hook(view, "clear_ha_pairing", params)
      end

      render_hook(view, "clear_ha_pairing", %{})
      refute_received {:toggle, _, _}
      # A Clear naming another client reaches the owner, which keeps the
      # selection.
      assert_received {:clear, :output, {"Gone", nil, nil}}
      assert_received {:clear, :input, @hp_key}
      refute_received {:clear, _, _}

      assert Application.get_env(:universal_proxy, :ha_pairing_selected) ==
               target(:output, @hp_key)

      assert checked?(view, @hp_key)
    end
  end

  describe "line sense (signal detection)" do
    defmodule LineSenseFacade do
      @moduledoc false
      # Stands in for `UniversalProxy.Audio.Input` (AudioLive's
      # `:audio_input_facade` seam).
      def set_line_sense(key, attrs) do
        send(
          Application.get_env(:universal_proxy, :line_sense_test_pid),
          {:set_line_sense, key, attrs}
        )

        Application.get_env(:universal_proxy, :line_sense_result, :ok)
      end
    end

    setup do
      Application.put_env(:universal_proxy, :audio_input_facade, LineSenseFacade)
      Application.put_env(:universal_proxy, :line_sense_test_pid, self())

      on_exit(fn ->
        Application.delete_env(:universal_proxy, :audio_input_facade)
        Application.delete_env(:universal_proxy, :line_sense_test_pid)
        Application.delete_env(:universal_proxy, :line_sense_result)
      end)
    end

    defp mount_sensing(conn, patch \\ %{}) do
      {:ok, view, _html} = live(conn, "/audio")

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_added",
        {:sendspin_input_added, sample_input()}
      )

      id = encode(@input_key)
      _ = render(view)
      if patch != %{}, do: broadcast_sense(view, patch)
      {view, id}
    end

    defp broadcast_sense(view, patch) do
      state =
        Map.merge(
          %{
            status: :streaming,
            connection: :connected,
            line_sense: %{enabled: true, threshold_dbfs: -60},
            signal: :unknown
          },
          patch
        )

      Phoenix.PubSub.broadcast(@pubsub, "sendspin:input_state", {:input_state, @input_key, state})
      _ = render(view)
    end

    defp signal_text(view, id) do
      view
      |> element("#input-signal-#{id}")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.text()
      |> String.trim()
    end

    test "badge shows Signal and No signal and follows broadcasts", %{conn: conn} do
      {view, id} = mount_sensing(conn, %{signal: :present})
      assert signal_text(view, id) == "Signal"

      broadcast_sense(view, %{signal: :absent})
      assert signal_text(view, id) == "No signal"

      broadcast_sense(view, %{signal: :present})
      assert signal_text(view, id) == "Signal"
    end

    test "the status live region is always rendered, with or without a badge", %{conn: conn} do
      {view, id} = mount_sensing(conn, %{signal: :unknown})
      assert has_element?(view, "#input-signal-status-#{id}[role=status]")
      refute has_element?(view, "#input-signal-#{id}")

      broadcast_sense(view, %{signal: :present})
      assert has_element?(view, "#input-signal-status-#{id}[role=status] #input-signal-#{id}")
    end

    test "badge is absent while unknown or while sensing is disabled", %{conn: conn} do
      {view, id} = mount_sensing(conn, %{signal: :unknown})
      refute has_element?(view, "#input-signal-#{id}")

      broadcast_sense(view, %{signal: :present})
      assert has_element?(view, "#input-signal-#{id}")

      broadcast_sense(view, %{
        signal: :present,
        line_sense: %{enabled: false, threshold_dbfs: -60}
      })

      refute has_element?(view, "#input-signal-#{id}")
    end

    @other_key {"1-1.4", 0x1D6B, 0x0105}
    @threshold_error "Threshold must be a whole number from −90 to −20 dBFS."

    defp add_other_input(view) do
      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_added",
        {:sendspin_input_added,
         sample_input(%{key: @other_key, usb_port: "1-1.4", friendly_name: "Other (1-1.4)"})}
      )

      _ = render(view)
      encode(@other_key)
    end

    defp threshold_form(id), do: "#input-line-sense-form-#{id}"

    # The input's id carries a reset nonce, so select it by its stable attribute.
    defp threshold_input(id), do: ~s([data-line-sense-threshold="#{id}"])

    defp threshold_input_id(view, id) do
      view
      |> element(threshold_input(id))
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("id")
      |> hd()
    end

    test "toggle reflects state and sends the opposite boolean", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      sel = "#input-line-sense-toggle-#{id}"
      assert has_element?(view, sel <> "[aria-checked=true]")

      view |> element(sel) |> render_click()
      assert_received {:set_line_sense, @input_key, %{enabled: false}}

      broadcast_sense(view, %{line_sense: %{enabled: false, threshold_dbfs: -60}})
      assert has_element?(view, sel <> "[aria-checked=false]")

      view |> element(sel) |> render_click()
      assert_received {:set_line_sense, @input_key, %{enabled: true}}
    end

    test "each card's controls reach the API with that card's key", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      other = add_other_input(view)

      view |> element("#input-line-sense-toggle-#{other}") |> render_click()
      assert_received {:set_line_sense, @other_key, %{enabled: false}}
      refute_received {:set_line_sense, _, _}

      view |> element("#input-line-sense-toggle-#{id}") |> render_click()
      assert_received {:set_line_sense, @input_key, %{enabled: false}}
      refute_received {:set_line_sense, _, _}

      view |> element(threshold_form(other)) |> render_change(%{"key" => other, "value" => "-40"})
      assert_received {:set_line_sense, @other_key, %{threshold_dbfs: -40}}
      refute_received {:set_line_sense, _, _}

      view |> element(threshold_form(id)) |> render_submit(%{"key" => id, "value" => "-30"})
      assert_received {:set_line_sense, @input_key, %{threshold_dbfs: -30}}
      refute_received {:set_line_sense, _, _}
    end

    test "a valid threshold is saved without an error", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      form = threshold_form(id)
      view |> element(form) |> render_change(%{"key" => id, "value" => "-45"})
      assert_received {:set_line_sense, @input_key, %{threshold_dbfs: -45}}
      refute has_element?(view, "#flash-error")

      view |> element(form) |> render_submit(%{"key" => id, "value" => " -90 "})
      assert_received {:set_line_sense, @input_key, %{threshold_dbfs: -90}}

      view |> element(form) |> render_submit(%{"key" => id, "value" => "-20"})
      assert_received {:set_line_sense, @input_key, %{threshold_dbfs: -20}}
      refute has_element?(view, "#flash-error")
    end

    test "a threshold typed with the Unicode minus is accepted", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      view |> element(threshold_form(id)) |> render_change(%{"key" => id, "value" => "−60"})
      assert_received {:set_line_sense, @input_key, %{threshold_dbfs: -60}}
      refute has_element?(view, "#flash-error")
    end

    for bad <- ["-91", "-19", "abc", "", "-60.5", "-60.0", "-45abc", "+30"] do
      for event <- [:render_change, :render_submit] do
        test "invalid threshold #{inspect(bad)} via #{event} errors and makes no API call", %{
          conn: conn
        } do
          {view, id} = mount_sensing(conn)
          refute has_element?(view, "#flash-error")

          apply(Phoenix.LiveViewTest, unquote(event), [
            element(view, threshold_form(id)),
            %{"key" => id, "value" => unquote(bad)}
          ])

          assert has_element?(view, "#flash-error", @threshold_error)
          refute_received {:set_line_sense, _, _}
        end
      end
    end

    test "an invalid entry re-creates the field so it shows the saved value", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      assert has_element?(view, "#input-line-sense-field-#{id}-0")
      old_id = threshold_input_id(view, id)

      view |> element(threshold_form(id)) |> render_change(%{"key" => id, "value" => "-100"})

      refute has_element?(view, "#input-line-sense-field-#{id}-0")
      assert has_element?(view, "#input-line-sense-field-#{id}-1")
      new_id = threshold_input_id(view, id)
      assert new_id != old_id
      refute has_element?(view, "#" <> old_id)
      assert has_element?(view, "#" <> new_id <> "[value=\"-60\"]")
      assert has_element?(view, ~s(label[for="#{new_id}"]))
    end

    test "a valid save keeps the field's id so focus is not lost", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      old_id = threshold_input_id(view, id)

      view |> element(threshold_form(id)) |> render_change(%{"key" => id, "value" => "-45"})

      assert threshold_input_id(view, id) == old_id
    end

    test "crafted or stale events are ignored without crashing", %{conn: conn} do
      {view, id} = mount_sensing(conn)

      for {event, params} <- [
            {"toggle_line_sense", %{}},
            {"toggle_line_sense", %{"id" => %{"a" => 1}}},
            {"toggle_line_sense", %{"id" => "not-an-id!!"}},
            {"toggle_line_sense", %{"id" => "AAAA"}},
            {"toggle_line_sense", %{"id" => encode(@other_key)}},
            {"set_line_sense_threshold", %{}},
            {"set_line_sense_threshold", %{"value" => "-40"}},
            {"set_line_sense_threshold", %{"key" => id}},
            {"set_line_sense_threshold", %{"key" => id, "value" => ["-40"]}},
            {"set_line_sense_threshold", %{"key" => id, "value" => %{"a" => "b"}}},
            {"set_line_sense_threshold", %{"key" => %{"a" => 1}, "value" => "-40"}},
            {"set_line_sense_threshold", %{"key" => "not-an-id!!", "value" => "-40"}},
            {"set_line_sense_threshold", %{"key" => "AAAA", "value" => "-40"}},
            {"set_line_sense_threshold", %{"key" => encode(@other_key), "value" => "-40"}}
          ] do
        render_hook(view, event, params)
        assert render(view) =~ "Detect signal"
        refute has_element?(view, "#flash-error")
      end

      refute_received {:set_line_sense, _, _}
    end

    test "events for an input that has disappeared are ignored", %{conn: conn} do
      {view, id} = mount_sensing(conn)

      Phoenix.PubSub.broadcast(
        @pubsub,
        "sendspin:input_removed",
        {:sendspin_input_removed, %{key: @input_key}}
      )

      _ = render(view)
      refute has_element?(view, "#input-line-sense-toggle-#{id}")

      render_hook(view, "toggle_line_sense", %{"id" => id})
      render_hook(view, "set_line_sense_threshold", %{"key" => id, "value" => "-40"})
      assert render(view) =~ "Inputs"
      refute_received {:set_line_sense, _, _}
    end

    test "a malformed CEC ceiling event is ignored without crashing", %{conn: conn} do
      {view, _id} = mount_sensing(conn)
      render_hook(view, "set_cec_volume_max", %{})
      render_hook(view, "set_cec_volume_max", %{"key" => "x", "value" => ["1"]})
      assert render(view) =~ "Detect signal"
    end

    test "threshold field is a plain text input without native range validation", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      sel = threshold_input(id)
      assert has_element?(view, sel <> "[type=\"text\"]")
      refute has_element?(view, sel <> "[min]")
      refute has_element?(view, sel <> "[max]")
      refute has_element?(view, sel <> "[step]")
    end

    test "threshold field is disabled while sensing is off", %{conn: conn} do
      {view, id} = mount_sensing(conn)
      sel = threshold_input(id)
      refute has_element?(view, sel <> "[disabled]")

      broadcast_sense(view, %{line_sense: %{enabled: false, threshold_dbfs: -50}})
      assert has_element?(view, sel <> "[disabled][value=\"-50\"]")
      assert has_element?(view, "#input-line-sense-toggle-#{id}")
      assert has_element?(view, threshold_form(id))
    end

    test ":unavailable flashes a save error, :invalid_line_sense the validation text", %{
      conn: conn
    } do
      {view, id} = mount_sensing(conn)
      unavailable = "Could not save the signal setting. Try again."
      Application.put_env(:universal_proxy, :line_sense_result, {:error, :unavailable})

      view |> element("#input-line-sense-toggle-#{id}") |> render_click()
      assert has_element?(view, "#flash-error", unavailable)

      Application.put_env(:universal_proxy, :line_sense_result, {:error, :invalid_line_sense})
      render_click(view, "lv:clear-flash", %{"key" => "error"})
      refute has_element?(view, "#flash-error")

      view |> element(threshold_form(id)) |> render_change(%{"key" => id, "value" => "-30"})
      assert has_element?(view, "#flash-error", @threshold_error)
      refute has_element?(view, "#flash-error", unavailable)
    end
  end
end
