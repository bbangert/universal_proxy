defmodule UniversalProxy.Audio.Input.Source do
  @moduledoc """
  One capture card's Sendspin `source@v1` client: a websocket listener plus
  the connection FSM that speaks the protocol over whatever Music Assistant
  dials into it.

  ## Direction

  We are the Sendspin **client** but we **host** the socket: MA discovers our
  `_sendspin._tcp` mDNS advertisement and connects in
  (`aiosendspin`'s `SendspinConnection.attach_websocket`, ground truth §2).
  The protocol roles are unaffected by that — we still send `client/init`
  first, and MA is still the Noise **initiator** while we are the responder.

  ## Listener

  `init/1` starts a per-source `Plug.Cowboy` listener under ranch (via
  `Plug.Cowboy.http/3` with a unique `:ref`), serving only
  `#{inspect(__MODULE__)}.default_path/0` through
  `UniversalProxy.Audio.Input.Source.Listener`. The listener is *not* linked
  to us — ranch supervises it — so `terminate/2` shuts it down explicitly
  with `Plug.Cowboy.shutdown/1`.

  Passing `port: 0` (the default) lets the OS allocate; the actually-bound
  port is read back from `:ranch.get_port/1` and reported to the owner as
  `{:listener_bound, port}` **before** any connection can arrive. That
  notification is the mDNS-deferral contract: the owner (P4-T2) must not
  advertise the service until it fires, mirroring how `Audio.Player` defers
  registration until the C++ binary's `listening` event (registering into
  the spawn-to-bind gap makes MA burn its one-shot discovery connect).

  ## Connection FSM

      :listening            no MA connection; the listener is up
      :awaiting_server_init sent client/init, waiting for server/init
      :awaiting_handshake   waiting for Noise message 1
      :awaiting_server_hello sent Noise message 2, transport mode is up
      :awaiting_activate    sent client/hello; the `client/time` clock-sync
                            loop runs from the first server/activate on, for
                            the rest of the connection
      :pairing_required     an unpaired session was offered the pairing
                            activity; we are holding a code offer for operator
                            consent, or an attempt is running or waiting to be
                            re-offered
      :awaiting_rehandshake pairing completed; waiting for the server to
                            re-run the Noise handshake in band
      :syncing              source@v1 active; sends its initial client/state
                            once the (already-running) clock filter has a
                            measurement, i.e. after the first valid burst
      :ready                initial client/state sent (available); not
                            streaming
      :streaming            capture running, audio frames going out
      :degraded             connected and active, but capture cannot start
                            (no arecord binary / spawn failure); every start
                            is declined (until line sensing is turned on,
                            after a spawn failure)

  Exactly one MA connection at a time. A second inbound connection
  **replaces** the first (see "Protocol decisions" below).

  ## Keys and activation

  Noise message 1 names the PSK the server keys the session with (`psk_id`)
  and the category it uses it as (`psk_category`): our **long-term** PSK from
  a completed pairing, our **pairing PSK** (the secret behind the input's
  pairing token, `Store.pairing_token/2`), or the public **Sentinel**. A
  `psk_id` we do not hold under that category falls back to the Sentinel in
  the initial handshake (`connection.md` "Sentinel Fallback") and fails a
  re-handshake. We advertise `unpaired_access: false`, so only a long-term
  session may activate `source@v1` (internally: trust `user`); an unpaired one
  that asks for playback or roles is closed with `client/goodbye`
  `pairing_required`, and a long-term one offered pairing with
  `unauthorized`.

  ## Pairing

  Pairing follows Sendspin 1.0.0-rc2 `pairing.md`, as served by aiosendspin
  14.0.0. We offer two methods (`client/hello` `supported_pair_methods`):

    * **Pairing PSK** — the operator pastes the input's pairing token into
      Music Assistant, which (re-)handshakes to the pairing PSK and offers
      `pairing_psk`. Holding the token is the authorization, so the attempt
      opens at once: `client/pair-init` + `client/pair-finalize
      {long_term_psk}`.
    * **Dynamic pairing code** (`digits`, shown on the Audio tab). Every
      attempt is gesture-gated by a **pairing window** (`allow_pairing/1`, a
      button on the Audio tab — a surface no server can drive). A peer-sent
      offer on its own does **not** open an attempt: we **hold** it in
      `:pairing_required` and tell the server so with `client/pair-pending`,
      surfacing the "Allow pairing" affordance. Only once the operator opens
      a time-boxed (5-minute) window do we send `client/pair-init` and drive
      `UniversalProxy.Sendspin.Pairing` through the CPace exchange; the code
      only ever appears inside such an attempt. If the operator never
      consents, a consent-wait timeout (also 5 minutes) sends `pair/abort`
      and returns the connection to idle — an un-consented offer never pairs.
      Mistyped codes retry in further rounds up to the 20-round limit per
      window; a window at the limit is exhausted and answers the next offer
      with `client/pair-pending` until the operator opens a new one. On top
      of that, attempts are capped at 3 per connection with a backoff
      between them. The operator can close an open window early
      (`cancel_pairing/1`); a code attempt, running, queued or held, ends
      with `pair/abort` `user_cancelled` unless it has already sent
      `client/pair-finalize`. A source has no server-driven
      output, so the spec's out-channel hold has nothing to suspend.

  Either method stores a **pairing record** for the server (up to 8 per
  input, `Store.save_pairing/4`): it replaces that server's earlier record or
  is added beside the others, so pairing a second server never evicts the
  first unless storage is full. A paired server may drop its record with
  `server/unpair` (we remove ours, say `client/goodbye` `unpaired` and close);
  the operator can do the same per server from the Audio tab, or regenerate the
  pairing token (`pairings_changed/1` closes a session whose record or pairing
  PSK is gone).

  **We derive and display the code** — the operator types it into Music
  Assistant, not the other way round. It surfaces as `{:pairing_pin, pin}`
  once `server/pair-init` reveals the server's nonce.

  A completed attempt persists the minted PSK via `Store.save_pairing/4` and
  the server then re-runs the Noise handshake **in band**: two
  `noise/handshake` messages carried as ordinary encrypted JSON, prologued
  with the *previous* handshake's hash, our message 2 still encrypted under the
  old session. The server's next message is a fresh `server/activate` (no
  hellos are replayed), and until it arrives we send nothing else. Connection
  state — the FSM, an open stream, the clock filter — persists across it; only
  the keys, the matched PSK and the pairing counter change.

  An attempt that fails — a `pair/abort` from the server, our round limit, or
  our own 120 s attempt timeout — leaves the connection up and the FSM back in
  `:pairing_required`, because the server retries by sending another pairing
  `server/activate` and each one increments `pairing_index`. Each activation
  admits one attempt, so a failed one is never reopened. When the server then
  leaves pairing (an activation without it, or a re-handshake) the FSM returns
  to `:awaiting_activate`. After our own `pair/abort`, server pairing messages
  still in flight are dropped until the next `server/activate` or
  re-handshake; any other server pairing message outside an attempt is a
  protocol error and closes the connection.

  ## Streaming lifecycle

  `source@v1` streaming is *server-commanded*: the default after a handshake
  is stopped, and a server MUST NOT be sent audio until it asks
  (`roles/source/v1.md` "Default streaming behavior"; a `client-stream/start`
  without a preceding `server/command.source.command = "start"` is a protocol
  error). So `client-stream/start` is sent only on that command, and `stop`
  closes the stream again with a `client-stream/end`; without line sensing
  the capture is spawned and stopped with it (see "Line-sense capture"). Both
  directions are idempotent. Every `client/state` an active source sends
  carries the (full) `source` object, and the first one waits for a clock
  measurement (and, with line sensing, a settled signal; see "Signal").

  A `start` is acted on only while `playback` is among the connection's
  `server/activate` activities (MA declares it around each stream); an
  activation that drops `playback` or the role ends the stream. A `start` we
  cannot serve — capture missing or failing, or `pcm` not among
  `server/hello`'s `source@v1_support` codecs (a hello without that object
  offers none: the server does not support the role) — is declined with a
  `client-stream/end` that opens no stream. While the role is inactive its
  `server/command` object is ignored unvalidated.

  The `source` object rides one `client/state` per activation that adds (or
  re-adds) the role; an activation keeping it — a re-affirm, or the one after
  a re-handshake — needs none. Between a re-handshake's Noise message 1 and
  the following `server/activate` a `start` is ignored (the server may not
  send one, and we could neither open nor decline it), and a start authorized
  earlier whose capture was still being released is held until that
  activation.

  Audio frames are stamped in the **server's** clock domain:
  `ClockFilter.server_time/2` maps our local capture time forward. Both the
  `client/time` exchange and `Capture`'s frame stamps use
  `System.monotonic_time/1`, so the filter sees one consistent local basis
  with no clock conversion — monotonic never jumps or slews on an NTP sync,
  which a `System.os_time/1` capture stamp could.

  ## Line-sense capture

  With line sensing enabled for the input (`:line_sense`, updated live by
  `set_line_sense/2`), the capture runs for as long as `source@v1` is active
  on the paired session rather than only while streaming. It is spawned when
  the role activates (`:syncing`; only a trust-`user` session gets there, and
  the trust check in front of every spawn still applies) and survives
  `stop`/`start`: a `stop` only sends `client-stream/end`, and a `start` with
  the capture running opens the stream at once. That stream carries only
  audio read after it opened: the `start` asks the capture for a sync
  boundary (`Capture.sync/2`) and every frame before its
  `{:capture_synced, pid, ref}` reply is dropped, whether it was queued
  here or still inside the capture process (see "Sync boundary" in
  `Capture`'s moduledoc, which also bounds the audio the boundary cannot
  cover: what was in the ALSA buffer and the pipe, normally 60–80 ms). A
  reply from another capture or for another `start` is ignored; a `stop`,
  or losing the capture, before it arrives clears the wait. A capture
  spawned for the stream has nothing older to drop and is not synced.
  Frames reaching us outside `:streaming` are dropped, as before. Every
  path that leaves the active session
  (connection close, goodbye, a role removal, a re-key below trust `user`,
  shutdown) stops it.

  A line-sense capture is started with `peak: true`. One that fails to spawn
  or exits is respawned after a backoff: 1 s, doubling to 30 s, and back to
  1 s only once a capture has delivered 250 frames (5 s of audio). One that
  exits mid-stream ends the stream as without sensing (a warning and an
  `{:error, {:capture_exit, status}}` every time), and is then respawned the
  same way. A capture process that dies without reporting an exit (killed, or
  crashed) is handled the same, reported as `{:error, {:capture_crashed,
  kind}}` (`kind` being the exit reason's atom or exception module). A
  `start` while no capture runs (a respawn pending) tries a spawn at once; if
  that fails the start is declined and the source stays `:ready`, the
  respawn still armed. The failures of one streak, the run of spawn failures
  and exits up to that backoff reset (or until the session ends or sensing is
  turned off), are reported once: the first is logged as a warning or error
  and sent to the owner as an `{:error, _}`, and the rest are logged at debug
  only. A missing `arecord` binary is reported (`{:capture_missing, path}`)
  at each activation that tries to start the capture and is never retried.

  Turning sensing off while idle stops the capture; mid-stream the stream is
  left alone and the capture stops when it ends (the failure streak and
  backoff reset either way). Turning it on while idle
  starts the capture; mid-stream the stream's capture (started without
  `peak`, which a running capture cannot change) is replaced by a
  `peak: true` one when the stream ends. Turning it on while `:degraded`
  after a spawn failure returns the source to `:ready` and starts the
  capture like any line-sense spawn (a failure counts toward a streak and
  arms the respawn); `:degraded` for a missing binary stays as it is.

  ## Signal

  The `source` object's `signal` says whether the input has audio to offer.
  Without line sensing it is always `present`. With it, every peak a
  line-sense capture delivers while the role is active feeds an
  `Audio.Input.LineSense` detector, whether or not the frame is sent (idle,
  before a stream's sync reply, while re-keying), and `signal` is the
  detector's verdict. Peaks never leave this process; only the verdict does.

    * The initial `client/state` of an activation waits for the clock
      measurement and a settled verdict, so the first value a server sees
      (which Music Assistant records without acting on it) is a real one. A
      capture known to be unavailable (a spawn failure, a missing binary, an
      exit before the detector settled) makes the verdict `absent` at once,
      and a capture that delivers nothing within 2 s of the activation makes
      it `absent` then. So does turning sensing on while `:degraded` by a
      missing binary or a trust below `user`, where no capture can start.
    * After that, each change of the verdict goes out as a full
      `client/state`, compared against the value last sent, so none is
      repeated or skipped. Losing the capture resets the detector and makes
      the verdict `absent`; a respawned capture's first decision corrects it.
    * While re-keying nothing is sent; the activation that ends the window
      sends the verdict if it then differs from the value last sent. A
      re-key that drops below trust `user` resets the signal at once.
    * Turning sensing off reports `present`; turning it on leaves the value
      last sent on the wire until the new detector decides (the owner sees
      `:unknown` meanwhile). A threshold change applies to the running
      detector without resetting it.

  Every activation starts afresh: nothing sent, the detector undecided.

  ## Owner notifications

  Every event is `{:source_event, key, event}` sent to the `:owner` pid:

      {:listener_bound, port}     listener is bound; safe to advertise mDNS
      :connected                  MA opened a websocket, client/init sent
      :activated                  server/activate granted source@v1
      {:pairing_required, params} activate withheld source@v1 and offered
                                  pairing; `params` is the activate message's
                                  `pairing` object (or `nil`). Awaiting the
                                  operator's `allow_pairing/1` gesture.
      {:pairing_window, expires}  the consent window opened (`expires` = Unix
                                  second) or closed (`nil`: completed,
                                  expired or cancelled)
      :pairing_started            client/pair-init sent, attempt running
      {:pairing_pin, pin}         show this PIN; the user types it into MA
      :unpaired                   the server unpaired us (`server/unpair`);
                                  its record is removed
      :paired                     PSK minted and persisted; awaiting the
                                  post-pairing re-handshake
      :pairing_declined           a held offer expired without the operator's
                                  consent; we sent `pair/abort` and are back
                                  connected-and-idle
      {:pairing_failed, reason}   attempt abandoned; MA may offer another.
                                  `:user_cancelled` when the operator
                                  cancelled it (`cancel_pairing/1`)
      :pairing_left               the server left pairing (an activation
                                  without it, or a re-handshake) or withdrew
                                  a held offer: no offer is pending and we
                                  are back connected-and-idle
      :streaming                  capture up, client-stream/start sent
      :stopped                    streaming ended (server stop or capture exit)
      {:signal, signal}           the input's current verdict changed:
                                  `:present` or `:absent` while the role is
                                  active at trust `user` and decided,
                                  `:unknown` otherwise;
                                  ahead of the wire, which a re-key holds
      :disconnected               connection gone; the listener stays up
      {:capture_missing, path}    no arecord binary — FSM is :degraded
      {:error, reason}            protocol/crypto/capture failure

  PubSub is the owner's job (P4-T2); this module only messages a pid.

  ## Protocol decisions where the ground truth is silent

    * **Second inbound connection: replace only an un-authenticated incumbent.**
      Neither the spec nor aiosendspin says what a client listener does with a
      second server connection. Rejecting outright risks a permanent lockout: a
      half-open TCP connection (Pi sleeps, MA container restarts) would keep the
      old socket "alive" from our side forever while MA redials into a refusal.
      So an incumbent that has *not* authenticated (trust `none`, still
      handshaking) is replaced — self-healing. But a trust-`user` incumbent
      (paired, possibly streaming) is **not** evicted for a peer that has proven
      nothing: the challenger is parked, the incumbent is probed for liveness
      (a `client/time` round trip), and the challenger is promoted only if the
      incumbent fails that probe. Accepts are also rate-limited per source.
      A displaced incumbent whose activities include `pairing` is sent
      `pair/abort` `concurrent_attempt` before the close; a pairing attempt in
      progress is never displaced. A parked or refused challenger is closed
      without a message: it has no Noise session to carry one.
    * **No outbound fragmentation.** Every message we send is far below the
      65535-byte Noise transport limit (a 20 ms PCM frame is 3,849 bytes), so
      we only *decode* fragments (type 1, via `Wire.Reassembler`), never emit
      them.
    * **Capture frames are dropped across a re-handshake.** Between Noise
      message 1 and the next `server/activate` the client may send nothing but
      the handshake, so frames captured in that window are discarded rather
      than queued; the stream itself stays open and resumes, or is ended with
      `client-stream/end`, depending on what that activation keeps.
  """

  # `:temporary` — the owner (`Audio.Input.Server`, P4-T2) holds the per-card
  # state needed to spawn a replacement (port, key, alsa device) and drives
  # respawn from its convergence pass, exactly as `Audio.Server` does for
  # `Audio.Player`.
  use GenServer, restart: :temporary

  require Logger

  alias UniversalProxy.Audio.Input.Capture
  alias UniversalProxy.Audio.Input.DeviceInfo
  alias UniversalProxy.Audio.Input.LineSense
  alias UniversalProxy.Audio.Input.Source.Listener
  alias UniversalProxy.Audio.Input.Store
  alias UniversalProxy.Sendspin.ClockFilter
  alias UniversalProxy.Sendspin.Noise
  alias UniversalProxy.Sendspin.Pairing
  alias UniversalProxy.Sendspin.Wire

  # `API_PATH` in aiosendspin, "Fixed by protocol". The mDNS TXT `path` key
  # must match it (and must start with "/" or MA ignores the service).
  @ws_path "/sendspin"
  @protocol_version 1
  @default_suite "25519_ChaChaPoly_SHA256"
  @source_role "source@v1"

  # Our capture format. MA resamples everything to 48k/16/2 internally, so
  # matching it just avoids a resample (ground truth §7.5).
  @codec :pcm
  @sample_rate 48_000
  @channels 2
  @bit_depth 16

  # `messaging.md` "Clock synchronization": `client/time` goes out in bursts,
  # each message only after the reply to the previous one. A burst of
  # `@time_burst_size` answered messages is valid and feeds the filter its
  # lowest-`max_error` measurement; a reply that times out ends the burst with
  # nothing fed. Bursts start at most 10 s apart. Values as sendspin-cpp's
  # defaults: a burst every 9 s and a 1 s wait per reply (9 s / (8 + 1)), so
  # even a burst whose every reply takes the full wait ends before the next is
  # due. After a burst that is not valid the next starts after the retry delay
  # if that is sooner: one reply wait, doubling per further invalid burst up to
  # the interval, and back to one wait after a valid burst.
  @time_burst_size 8
  @time_burst_ms 9_000
  @time_reply_timeout_ms 1_000

  # Cowboy's websocket idle timeout (fires if we *receive* nothing for this
  # long). Our `client/time` loop runs for the whole life of the connection —
  # from `:awaiting_activate` on, not just while streaming — so the server's
  # `server/time` replies keep inbound traffic flowing and this never trips on a
  # live-but-idle (e.g. connected-yet-unpaired) session. Bursts start at most
  # 9 s apart, so an actual timeout here means a peer that has genuinely gone
  # silent.
  @ws_timeout_ms 60_000

  # `connection.md` "Multiple servers": a provisional connection that has not
  # sent `server/activate` within 30 seconds is dropped. Counted from the
  # accept, so it also bounds the cleartext and Noise handshake phases
  # ("Failure handling" asks for a timeout there), which websocket pings from
  # the server would otherwise keep open forever.
  @bring_up_timeout_ms 30_000

  # Cap the accepted inbound websocket frame size. Each inbound binary frame
  # carries exactly one Noise transport message (its AEAD ciphertext), which
  # the Noise spec bounds at 65535 bytes — larger Sendspin app messages
  # fragment at the Sendspin layer (types 2/3) into separate ≤64 KiB Noise
  # messages, each its own WS frame. So no legitimate frame exceeds this, and
  # WebSockAdapter's 10 MB default would otherwise let a sentinel-PSK LAN peer
  # force repeated multi-MB allocations + crypto (the reassembler's 1 MB cap
  # only kicks in *after* a full frame is received and decrypted).
  @max_ws_frame_bytes 65_535

  # Noise message 2's inner plaintext is the literal two bytes `{}` — an empty
  # payload is rejected by aiosendspin's `_validate_msg2_payload`.
  @noise_msg2_payload "{}"

  @sentinel_psk_id Pairing.psk_id_for(Noise.sentinel_psk())

  # Server-sent pairing messages, in flow order. `pair/abort` is deliberately
  # not one of them: `Wire` has already turned its reason into an atom, so it
  # is handled here instead of round-tripping through `Pairing`.
  @server_pairing_tags [
    :server_pair_init,
    :server_pair_auth,
    :server_pair_confirm,
    :server_pair_finalize
  ]

  # Client-to-server messages `Wire` recognizes; a server never sends them.
  @client_sent_tags [
    :client_init,
    :client_hello,
    :client_time,
    :client_state,
    :client_stream_start,
    :client_stream_end,
    :client_command,
    :client_leave,
    :client_goodbye,
    :client_pair_pending,
    :client_pair_init,
    :client_pair_retry,
    :client_pair_auth,
    :client_pair_confirm,
    :client_pair_finalize
  ]

  # The `source@v1` states, in which the role is active on this connection.
  @active_states [:syncing, :ready, :streaming, :degraded]

  # Shown by the server while we hold a code offer for the operator's gesture
  # (`client/pair-pending`, at most 200 bytes in UTF-8).
  @pair_pending_message "Open the Audio tab on the device and click Allow pairing."

  # In-band re-handshakes an unpaired session may drive per connection. Each of
  # the `@max_pairing_attempts` (3) attempts a server may run costs at most two:
  # into the pairing PSK and, if it is cancelled, back to its record (or the
  # post-pairing re-key to the new record on success). Two more cover a key
  # rotation and a retry after a dropped re-key. The cap bounds a
  # Sentinel-keyed peer looping handshakes for the X25519 work.
  @max_unpaired_rehandshakes 8

  # Code pairing is gated on an explicit local operator gesture
  # (`allow_pairing/1`): a peer-sent pairing `server/activate` never opens a
  # code attempt on its own. The window is time-boxed (`pairing.md` recommends
  # 5 minutes, which aiosendspin's own client uses too), at most three attempts
  # run per connection, each retry backs off, and the code rounds within one
  # window are capped at the spec's round limit — bounding an online code
  # brute force.
  @max_pairing_attempts 3
  # Overridable per source (`:pairing_backoff_ms`) only as a test seam: the
  # `Audio.Input.Server` never passes it.
  @pairing_backoff_ms 300
  @pairing_window_ms 300_000

  # How many un-consented pairing offers a source may HOLD within `@hold_window_ms`
  # before we stop re-arming the "Allow pairing" prompt and decline outright. The
  # budget is tracked in `hold_times` (monotonic-ms stamps) which SURVIVES a
  # teardown, so it bounds a peer that lets each hold lapse and immediately
  # re-offers — including across reconnects — rather than per-connection (a
  # per-connection counter zeroed at teardown was defeatable by replacing the
  # held connection every `pairing_window_ms`). The window spans five
  # `@pairing_window_ms` hold cycles, so a peer that lets each hold lapse and
  # re-offers still trips the budget, while a handful of genuine offers get
  # through.
  #
  # Residual: the `/audio` UI that shows the prompt is itself unauthenticated, so
  # bounding the hold is the mitigation; gating that UI is separate, larger work.
  @max_holds 3
  @hold_window_ms 5 * @pairing_window_ms

  # A per-source accept rate limit, sized only to catch pathological churn (a
  # peer wedged in a tight connect/disconnect loop). It is a secondary backstop:
  # the real protection against a live session being flapped lives in the
  # eviction rules below (a trust-`user` incumbent is never evicted for an
  # un-authenticated challenger). Kept generous so MA's normal reconnect and
  # operator-initiated pairing-dial cadence is never refused.
  @max_accepts 30
  @accept_window_ms 60_000

  # How long the incumbent has to prove liveness before a parked challenger is
  # promoted. A live trust-`user` or actively-pairing session answers a
  # `client/time` (or sends a pairing frame) inside this. Overridable per source
  # (`:incumbent_probe_ms`) as a test seam.
  @incumbent_probe_ms 5_000

  # The outbound audio path is bounded: if the socket process falls this far
  # behind (a stalled MA peer), frames are dropped rather than queued, so a
  # slow consumer can't grow the connection's mailbox without limit. Dropping
  # audio is the correct failure for a real-time capture path.
  @max_outbound_backlog 32

  # A line-sense capture that fails while the role is active is respawned after
  # a delay that doubles per failure, up to the cap; a capture that has
  # delivered `@capture_healthy_frames` frames (5 s of 20 ms frames) resets it.
  @capture_respawn_ms 1_000
  @capture_respawn_max_ms 30_000
  @capture_healthy_frames 250

  # How long an activation's initial `client/state` waits for the line-sense
  # detector's first decision before it goes out as `absent`.
  @signal_settle_ms 2_000

  # Ranch per-listener connection cap. One MA connection at a time plus a
  # little slack for a parked challenger and reconnect races.
  @max_connections 8

  # Attacker-controlled text (server_id, peer-chosen abort reasons) is bounded
  # before it reaches the log so a peer can't flood RingLogger.
  @log_reason_max 200

  # Per-connection bookkeeping (see the `conn` field).
  @conn_defaults %{
    rekeying: false,
    unpaired_rehandshakes: 0,
    pairing_attempts: 0,
    record_id: nil,
    stream_end_pending: false,
    activities: [],
    source_codecs: nil,
    activated: false,
    bring_up: nil,
    pairing_discard: false,
    degraded_by: nil
  }

  @derive {Inspect, except: [:keypair]}
  defstruct [
    :key,
    :alsa_device,
    :name,
    :store,
    :owner,
    :path,
    :requested_port,
    :listener_ref,
    :bound_port,
    :suite,
    :capture_opts,
    :device_info,
    :pair_methods,
    :time_burst_ms,
    :time_reply_timeout_ms,
    :socket,
    :socket_monitor,
    :client_init,
    :server_init,
    :server_id,
    :remote_static,
    :client_id,
    :keypair,
    :noise,
    :handshake_hash,
    :psk_category,
    :capture,
    :stopping_capture,
    :pairing,
    :pairing_timer,
    :listen_ip,
    :parked_socket,
    :parked_monitor,
    :liveness_timer,
    :last_pairing_params,
    :pairing_attempt_timer,
    :consent_wait_timer,
    :consent_wait_gen,
    :pairing_timer_gen,
    :liveness_gen,
    # Pairing durations, in ms: `window` (the consent window, and how long a
    # held offer waits for it), `attempt_timeout` and the per-retry `backoff`.
    :pairing_timing,
    :incumbent_probe_ms,
    fsm: :listening,
    trust: :none,
    # Per-connection bookkeeping, reset at teardown: `rekeying` holds between
    # Noise message 1 of an in-band re-handshake and the next
    # `server/activate` (nothing but the handshake may be sent), with a
    # `client-stream/end` due at that activation in `stream_end_pending`; the
    # two counters bound unpaired re-handshakes and pairing attempts; and
    # `record_id` is the `psk_id` of the pairing record (or pairing PSK) keying
    # the session, `nil` under the Sentinel; `activities` are the latest
    # `server/activate`'s; `source_codecs` is `server/hello`'s
    # `source@v1_support.supported_codecs` (`nil` when it sent no such
    # object, i.e. the server does not support the role); `activated` is set
    # by the first `server/activate`, before which the server may send
    # nothing else; `bring_up` is the `{timer, gen}` that drops the connection
    # if that activation does not arrive in time; `pairing_discard` holds from
    # our own `pair/abort` to the next `server/activate` or re-handshake,
    # while server pairing messages still in flight are dropped instead of
    # closing the connection; `degraded_by` is why the FSM is `:degraded`
    # (`:spawn_failed`, `:binary_missing` or `:untrusted`), `nil` otherwise.
    conn: @conn_defaults,
    # The operator's open "allow pairing" consent window (`pairing.md`
    # "Pairing window"), `nil` when closed: its timer, the timer's `gen`
    # (see `timer_gen`) and the code rounds emitted under it. The round limit
    # counts per window, so a new window starts at zero, and one at the limit
    # is exhausted.
    pairing_window: nil,
    reassembler: nil,
    filter: nil,
    # Clock sync: `timer` is the next burst's `:time_tick` or the pending
    # message's reply timeout; `burst` the burst running (`nil` between bursts):
    # when it started (monotonic ms), how many replies it has had, the
    # `client_transmitted` of the message awaiting a reply, and its best
    # `{measurement, max_error, t4}`; `retry_ms` the delay before the next
    # burst after one that was not valid.
    time_sync: nil,
    # When the frame being handled reached the socket process
    # (`Socket.handle_in/2`), in monotonic µs: the T4 of a `server/time`.
    received_us: nil,
    start_requested: false,
    pairing_index: 0,
    accepts: [],
    frames_dropped: 0,
    # A monotonic counter stamped into every cross-connection-risky timer
    # message (`:consent_wait_timeout`, `:pairing_timeout`,
    # `:incumbent_liveness_timeout`, `:bring_up_timeout`,
    # `:pairing_window_timeout`, `:open_pairing_attempt`).
    # `Process.cancel_timer/1` cannot retract an already-queued message, so a
    # teardown+reconnect can leave a stale timeout from an old connection in
    # the mailbox; the handlers drop any whose gen no longer matches the armed
    # timer's gen. Never reset (monotonic across connections keeps every gen
    # unique).
    timer_gen: 0,
    # Monotonic-ms timestamps of the un-consented pairing offers this source has
    # HELD, within a sliding `@hold_window_ms`. Deliberately NOT reset on
    # teardown (like `accepts`): a per-connection counter would let an unpaired
    # peer zero the budget by replacing its held connection every `pairing_window_ms`,
    # keeping the "Allow pairing" prompt showable forever. Bounding across
    # reconnects is the point.
    hold_times: [],
    # Line sensing (see "Line-sense capture" in the moduledoc): the input's
    # `enabled` and `threshold_dbfs` setting; `peak`, whether the running
    # capture was started with `peak: true`; `frames`, how many frames it has
    # delivered (counted up to `@capture_healthy_frames`); `respawn`, the
    # `{timer, gen}` of a pending respawn after a capture failure, and
    # `backoff_ms`, the delay the next one will use; `failing`, whether a
    # failure streak has already been reported; `sync_ref`, the ref of the
    # `Capture.sync/2` a stream opened on an already-running capture is
    # waiting for (no frame is sent until its reply), or nil; `send_after`,
    # the timer function (a test seam). The signal (see "Signal" in the
    # moduledoc): `detector`, the `LineSense` fed from the current capture's
    # peaks (`nil` while sensing is off), built with `detector_opts` (a test
    # seam) and the threshold; `verdict`, the signal reported while sensing is
    # on, `nil` until decided in this activation; `sent`, the signal of the
    # last `client/state` sent in this activation, `nil` before the initial
    # one; `settle`, the `{timer, gen}` bounding the initial state's wait for
    # a decision; `notified`, the signal last reported to the owner.
    sense: nil
  ]

  @type key :: Store.input_key()

  @type event ::
          {:listener_bound, :inet.port_number()}
          | :connected
          | :activated
          | {:pairing_required, map() | nil}
          | :pairing_started
          | {:pairing_pin, String.t()}
          | :paired
          | :unpaired
          | {:pairing_failed, term()}
          | :pairing_declined
          | :pairing_left
          | :streaming
          | :stopped
          | {:signal, LineSense.signal()}
          | :disconnected
          | {:capture_missing, String.t()}
          | {:error, term()}

  # -- Client API --

  @doc """
  The websocket path we serve, and therefore the value the mDNS TXT `path`
  key must carry.
  """
  @spec default_path() :: String.t()
  def default_path, do: @ws_path

  @doc """
  Start a source for one capture card.

  Options:

    * `:key` (required) — `{slot_sub, vid, pid}`, as `Audio.Input.Enumerate`
      produces.
    * `:alsa_device` (required) — e.g. `"plughw:1,0"`.
    * `:name` — the `client/hello.name` MA renders in its source list;
      defaults to the key's `slot_sub`.
    * `:owner` — pid receiving `{:source_event, key, event}`; defaults to the
      caller.
    * `:store` — `Audio.Input.Store` server reference.
    * `:port` — listener port; `0` (default) lets the OS allocate.
    * `:path` — websocket path; defaults to `#{@ws_path}`.
    * `:suite` — Noise cipher suite; defaults to `#{@default_suite}`.
    * `:capture_opts` — extra options merged into `Capture.start_link/1`
      (test seam for `:arecord_path` / `:args` / `:frame_bytes`).
    * `:device_info` — `client/hello.device_info` map; defaults to the same
      product/manufacturer/version/mac `Audio.Player` reports.
    * `:time_burst_ms` — milliseconds from the start of one `client/time`
      burst to the start of the next (default #{@time_burst_ms}).
    * `:time_reply_timeout_ms` — how long each `client/time` waits for its
      reply before its burst is dropped (default #{@time_reply_timeout_ms}).
    * `:pairing_timeout_ms` — how long one pairing attempt may take before we
      send `pair/abort` with `attempt_timeout` (default
      `Sendspin.Pairing.attempt_timeout_ms/0`, 120 s).
    * `:pairing_window_ms` — the consent window: both how long a held pairing
      offer waits for the operator's `allow_pairing/1` gesture and how long an
      opened window stays open (default #{@pairing_window_ms}, 5 minutes).
    * `:line_sense` — the input's resolved `%{enabled, threshold_dbfs}`
      setting (default `Store.default_line_sense/0`).
    * `:send_after` — test seam: the `Process.send_after/3`-shaped function
      that arms the line-sense capture respawn timer and the initial signal
      wait (`{:signal_settle_timeout, gen}`).
    * `:line_sense_detector` — test seam: extra `LineSense.new/1` options
      (`:present_frames`, `:absent_frames`) for the signal detector.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name_registration))
  end

  @doc "The port the listener actually bound."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(server), do: GenServer.call(server, :port)

  @doc "The current FSM state — see the moduledoc for the full list."
  @spec status(GenServer.server()) :: atom()
  def status(server), do: GenServer.call(server, :status)

  @doc """
  Open a time-boxed local "allow pairing" window (the operator consent
  gesture). Until this is called, a peer-sent pairing `server/activate` is
  **held** (not aborted) until the consent-wait timeout. If an offer is already
  pending on the live connection, opening the window proceeds straight to
  `client/pair-init`; otherwise it pre-authorizes the next offer.
  """
  @spec allow_pairing(GenServer.server()) :: :ok
  def allow_pairing(server), do: GenServer.cast(server, :allow_pairing)

  @doc """
  The operator's cancel gesture (`pairing.md` "Pairing window"): close an open
  "allow pairing" window early. A dynamic-code attempt on the live connection
  — exchanging, queued behind the retry backoff, or held for an exhausted
  window — ends with `pair/abort` `user_cancelled`, and the server pairing
  messages still in flight are dropped as after any abort of ours. A code
  attempt still exchanging after its window expired is ended the same way.

  Left to finish: an attempt that has already sent `client/pair-finalize`
  (the server may have stored the pairing), and a Pairing PSK (token)
  attempt, which no window gates. A held offer with no window open is left
  held. A later `allow_pairing/1` opens a fresh window.
  """
  @spec cancel_pairing(GenServer.server()) :: :ok
  def cancel_pairing(server), do: GenServer.cast(server, :cancel_pairing)

  @doc """
  The input's pairing records or pairing PSK changed outside this process (an
  operator unpaired a server or regenerated the token). A live session keyed
  by a record or pairing PSK that is gone is closed; the server can re-pair.
  """
  @spec pairings_changed(GenServer.server()) :: :ok
  def pairings_changed(server), do: GenServer.cast(server, :pairings_changed)

  @doc """
  The input's line-sense setting changed (`%{enabled, threshold_dbfs}`,
  resolved). Applied to the running source without restarting it; see "Line-sense
  capture" in the moduledoc.
  """
  @spec set_line_sense(GenServer.server(), Store.line_sense()) :: :ok
  def set_line_sense(server, line_sense),
    do: GenServer.cast(server, {:set_line_sense, line_sense})

  # -- Server callbacks --

  @impl GenServer
  def init(opts) do
    # Trap exits so `terminate/2` runs on a supervisor shutdown (the ranch
    # listener is not linked to us and would otherwise leak its port), and so
    # a linked `Capture` exiting never takes the FSM down with it.
    Process.flag(:trap_exit, true)

    {slot_sub, _vid, _pid} = key = Keyword.fetch!(opts, :key)
    reply_timeout = Keyword.get(opts, :time_reply_timeout_ms, @time_reply_timeout_ms)

    state = %__MODULE__{
      key: key,
      alsa_device: Keyword.fetch!(opts, :alsa_device),
      name: Keyword.get(opts, :name, slot_sub),
      store: Keyword.get(opts, :store, Store),
      owner: Keyword.get(opts, :owner, self()),
      path: Keyword.get(opts, :path, @ws_path),
      requested_port: Keyword.get(opts, :port, 0),
      suite: Keyword.get(opts, :suite, @default_suite),
      capture_opts: Keyword.get(opts, :capture_opts, []),
      device_info: Keyword.get_lazy(opts, :device_info, &default_device_info/0),
      pair_methods: Keyword.get(opts, :supported_pair_methods, default_pair_methods()),
      time_burst_ms: Keyword.get(opts, :time_burst_ms, @time_burst_ms),
      time_reply_timeout_ms: reply_timeout,
      time_sync: new_time_sync(reply_timeout),
      pairing_timing: %{
        window: Keyword.get(opts, :pairing_window_ms, @pairing_window_ms),
        attempt_timeout: Keyword.get(opts, :pairing_timeout_ms, Pairing.attempt_timeout_ms()),
        backoff: Keyword.get(opts, :pairing_backoff_ms, @pairing_backoff_ms)
      },
      incumbent_probe_ms: Keyword.get(opts, :incumbent_probe_ms, @incumbent_probe_ms),
      listen_ip: Keyword.get(opts, :listen_ip, :any),
      reassembler: Wire.Reassembler.new(),
      filter: ClockFilter.new(),
      sense:
        new_sense(
          Keyword.get(opts, :line_sense, Store.default_line_sense()),
          Keyword.get(opts, :send_after, &Process.send_after/3),
          Keyword.get(opts, :line_sense_detector, [])
        )
    }

    case start_listener(state) do
      {:ok, state} ->
        notify(state, {:listener_bound, state.bound_port})
        {:ok, state}

      {:error, reason} ->
        Logger.error(
          "Audio.Input.Source #{inspect(key)} could not bind a websocket listener: " <>
            inspect(reason)
        )

        {:stop, {:listener_failed, reason}}
    end
  end

  @impl GenServer
  def handle_call(:port, _from, state), do: {:reply, state.bound_port, state}
  def handle_call(:status, _from, state), do: {:reply, state.fsm, state}

  @impl GenServer
  def handle_cast(:allow_pairing, state) do
    {:noreply, open_pairing_window(state)}
  end

  def handle_cast(:cancel_pairing, state) do
    {:noreply, cancel_by_operator(state)}
  end

  def handle_cast(:pairings_changed, state) do
    if session_key_revoked?(state) do
      Logger.info(
        "Audio.Input.Source #{inspect(state.key)} closing a session whose pairing was revoked"
      )

      # No `client/goodbye`: the server's next dial lands in the Sentinel
      # Fallback, which tells it our record is gone and offers re-pairing.
      state = teardown_connection(state, :pairing_revoked)
      notify(state, :disconnected)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_cast(
        {:set_line_sense, %{enabled: enabled, threshold_dbfs: threshold}},
        state
      )
      when is_boolean(enabled) and is_integer(threshold) and threshold <= 0 do
    was_enabled = state.sense.enabled
    state = %{state | sense: %{state.sense | enabled: enabled, threshold_dbfs: threshold}}

    state =
      state
      |> apply_detector_toggle(was_enabled, enabled)
      |> apply_sense_toggle(was_enabled, enabled)

    {:noreply, settle_signal(state)}
  end

  def handle_cast({:set_line_sense, _malformed}, state) do
    Logger.warning(
      "Audio.Input.Source #{inspect(state.key)} ignoring a malformed line-sense setting"
    )

    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:sendspin_ws_open, pid}, state) do
    cond do
      not accept_allowed?(state) ->
        Logger.warning(
          "Audio.Input.Source #{inspect(state.key)} accept rate limit exceeded; " <>
            "refusing new connection"
        )

        send(pid, {:sendspin_ws_close, :rate_limited})
        {:noreply, state}

      is_nil(state.socket) ->
        {:noreply, adopt_socket(record_accept(state), pid)}

      # A trust-`user` (paired) session is authenticated; do not evict it for a
      # peer that has proven nothing. Park the challenger and probe the
      # incumbent — it only yields if it fails a liveness check (half-open TCP).
      state.trust == :user ->
        {:noreply, park_socket(record_accept(state), pid)}

      # A CONSENTED pairing exchange is mid-flight on the incumbent (a live CPace
      # attempt or the post-pairing re-handshake). It is still trust `none`, but
      # tearing it down for a concurrent MA connection — MA opens several during
      # interactive PIN pairing — would discard the in-progress exchange the
      # operator is actively completing. A merely HELD, pre-consent offer is NOT
      # covered (see `pairing_in_progress?/1`): it carries no consented state and
      # falls through to the un-authenticated self-heal replace below. Park the
      # challenger, but WITHOUT the promote-on-silence liveness probe: the
      # exchange is legitimately silent while the operator reads and types the PIN
      # (routinely longer than the probe window), so probing would mistake a slow
      # human for a dead incumbent and tear the live pairing down. The exchange
      # bounds itself (pairing timeout / socket close); once it resolves,
      # `maybe_probe_parked/1` re-probes any still-parked challenger.
      pairing_in_progress?(state) ->
        {:noreply, park_socket(record_accept(state), pid)}

      true ->
        # The incumbent is still un-authenticated (mid-handshake): most likely
        # a half-open TCP left by a peer that vanished during setup. Replacing
        # it is self-healing and can't cost an authenticated session.
        Logger.info(
          "Audio.Input.Source #{inspect(state.key)} replacing an un-authenticated connection"
        )

        state =
          state
          |> displace_incumbent(:replaced)
          |> tap(&notify(&1, :disconnected))

        {:noreply, adopt_socket(record_accept(state), pid)}
    end
  end

  def handle_info({:sendspin_ws_in, pid, opcode, data, received_us}, %{socket: pid} = state) do
    # Any inbound frame from the incumbent proves it is alive, so a parked
    # challenger loses the liveness race and is dropped.
    state = incumbent_alive(%{state | received_us: received_us})

    # Whatever the frame changed (an activation, a re-key ending, a start
    # whose capture failed), the signal is brought up to date after it.
    case handle_frame(state, opcode, data) do
      {:ok, state} -> {:noreply, settle_signal(state)}
      {:error, reason, state} -> {:noreply, fail(state, reason)}
    end
  end

  # A frame from a socket we already replaced, parked, or tore down.
  def handle_info({:sendspin_ws_in, _stale, _opcode, _data, _received_us}, state),
    do: {:noreply, state}

  # The connection did not reach its first `server/activate` in time. The spec
  # makes this an ordinary drop, not a protocol error: no error event, so the
  # input card does not show one while the server redials. A challenger parked
  # behind it (never probed, see `probe_incumbent/1`) takes the slot.
  def handle_info({:bring_up_timeout, gen}, %{conn: %{bring_up: {_timer, gen}}} = state) do
    Logger.info(
      "Audio.Input.Source #{inspect(state.key)} dropping a connection that sent no " <>
        "server/activate within #{@bring_up_timeout_ms}ms"
    )

    {parked, state} = take_parked(state)

    state =
      state
      |> teardown_connection(:bring_up_timeout)
      |> tap(&notify(&1, :disconnected))

    {:noreply, if(parked, do: adopt_socket(state, parked), else: state)}
  end

  def handle_info({:bring_up_timeout, _gen}, state), do: {:noreply, state}

  # The parked challenger died before it could be promoted — just forget it.
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{parked_monitor: monitor} = state) do
    {:noreply, %{cancel_liveness_timer(state) | parked_socket: nil, parked_monitor: nil}}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{socket_monitor: monitor} = state) do
    state = teardown_connection(state, :peer_closed)
    notify(state, :disconnected)
    {:noreply, state}
  end

  # The incumbent never answered the liveness probe: treat it as a dead
  # half-open connection and promote the parked challenger. Guarded on the timer
  # gen so a stale probe timeout from an old connection can't promote an
  # unrelated later challenger before its own probe elapses.
  def handle_info(
        {:incumbent_liveness_timeout, gen},
        %{liveness_gen: gen, parked_socket: pid} = state
      )
      when not is_nil(gen) and is_pid(pid) do
    if pairing_in_progress?(state) do
      # Never displace a pairing attempt in progress. Its own pair-init cancels
      # the probe, so this is defensive: drop the expired timer so the
      # challenger is re-probed once the attempt resolves (`maybe_probe_parked/1`).
      {:noreply, cancel_liveness_timer(state)}
    else
      Logger.info(
        "Audio.Input.Source #{inspect(state.key)} incumbent failed liveness probe; " <>
          "promoting the parked connection"
      )

      {^pid, state} = take_parked(state)

      state =
        state
        |> displace_incumbent(:liveness_failed)
        |> tap(&notify(&1, :disconnected))

      {:noreply, adopt_socket(state, pid)}
    end
  end

  # Stale or superseded probe timeout, or one with no challenger still parked:
  # drop it without touching the current timer.
  def handle_info({:incumbent_liveness_timeout, _gen}, state) do
    {:noreply, state}
  end

  def handle_info({:pairing_window_timeout, gen}, %{pairing_window: %{gen: gen}} = state) do
    {:noreply, close_pairing_window(state)}
  end

  # A window that was cancelled, completed or replaced by a new gesture:
  # `Process.cancel_timer/1` cannot retract a timeout already queued, and it
  # must not close the window open now.
  def handle_info({:pairing_window_timeout, _gen}, state), do: {:noreply, state}

  # The held pairing offer expired without an `allow_pairing/1` gesture. Only act
  # when the gen still matches the armed timer (else this is a stale timeout from
  # an old connection or a superseded arm — see `timer_gen`) and we are still
  # genuinely holding (no attempt opened, socket up).
  def handle_info(
        {:consent_wait_timeout, gen},
        %{consent_wait_gen: gen, fsm: :pairing_required, pairing: nil, socket: socket} = state
      )
      when not is_nil(gen) and not is_nil(socket) do
    {:noreply, decline_held_offer(state)}
  end

  # A stale or superseded consent-wait timeout: drop it without touching the
  # current timer (which, if set, belongs to a live hold we must not cancel).
  def handle_info({:consent_wait_timeout, _gen}, state) do
    {:noreply, state}
  end

  # Only the retry armed now may open: every path that ends an attempt or its
  # offer (`discard_pairing/1`) clears `pairing_attempt_timer`, so a retry that
  # fired before it could be cancelled, from a withdrawn offer or an earlier
  # connection, finds no matching gen and is dropped.
  def handle_info(
        {:open_pairing_attempt, gen, params},
        %{pairing_attempt_timer: {_timer, gen}} = state
      ) do
    if can_open_pairing?(state, params) do
      case open_pairing_now(%{state | pairing_attempt_timer: nil}, params) do
        {:ok, state} -> {:noreply, state}
        {:error, reason, state} -> {:noreply, fail(state, reason)}
      end
    else
      {:noreply, %{state | pairing_attempt_timer: nil}}
    end
  end

  def handle_info({:open_pairing_attempt, _gen, _params}, state), do: {:noreply, state}

  # While a pairing attempt is actively exchanging (`pairing != nil`, i.e. from
  # `client/pair-init` until the attempt resolves), MA drives a strict sequential
  # `_receive_pairing`: any interleaved non-pairing frame — a `client/time`
  # keepalive included — is treated as a malformed message and aborts pairing.
  # So keep the loop armed (preserving the ClockFilter, which must not re-converge
  # afterwards) but skip the send until the exchange ends. The consent HOLD
  # (`pairing == nil` in `:pairing_required`) is unaffected, so a held offer still
  # keeps the connection alive.
  def handle_info(:time_tick, %{pairing: %Pairing{}} = state) do
    {:noreply, schedule_time_tick(state, state.time_burst_ms)}
  end

  def handle_info(:time_tick, state), do: {:noreply, start_time_burst(state)}

  # A reply lost while a pairing exchange is live says nothing about the
  # server's time replies: no `client/time` may go out until the exchange ends
  # anyway, so the burst is dropped without counting against the retry delay.
  def handle_info(
        {:time_reply_timeout, transmitted},
        %{pairing: %Pairing{}, time_sync: %{burst: %{pending: transmitted}}} = state
      ) do
    {:noreply, state |> drop_time_burst() |> schedule_time_tick(state.time_burst_ms)}
  end

  def handle_info(
        {:time_reply_timeout, transmitted},
        %{time_sync: %{burst: %{pending: transmitted}}} = state
      ) do
    {:noreply, abandon_time_burst(state)}
  end

  # The reply arrived, or its burst already ended, before this fired.
  def handle_info({:time_reply_timeout, _transmitted}, state), do: {:noreply, state}

  def handle_info({:pairing_timeout, gen}, %{pairing_timer_gen: gen, pairing: %Pairing{}} = state)
      when not is_nil(gen) do
    state.pairing
    |> Pairing.abort(:attempt_timeout)
    |> apply_pairing_step(state)
    |> resolve_pairing_step()
  end

  # Stale (old-connection or superseded) or fired-after-resolve pairing timeout.
  def handle_info({:pairing_timeout, _gen}, state), do: {:noreply, state}

  # A line-sense capture's frames carry their peak, which feeds the detector
  # whether or not the frame itself is sent.
  def handle_info({:capture_frame, ts_us, frame, peak}, state) do
    state = state |> count_frame() |> sense_peak(peak) |> settle_signal()
    {:noreply, capture_frame(state, ts_us, frame)}
  end

  def handle_info({:capture_frame, ts_us, frame}, state),
    do: {:noreply, capture_frame(count_frame(state), ts_us, frame)}

  def handle_info({:capture_exit, pid, status}, %{capture: pid} = state) when is_pid(pid) do
    state = lose_capture(state, "exited with status #{status}", {:capture_exit, status})
    {:noreply, settle_signal(state)}
  end

  # From a capture that is no longer the current one — one we already asked to
  # stop, or one since replaced. Its exit is no news and must not end the
  # current stream or cancel a start deferred behind it.
  def handle_info({:capture_exit, pid, status}, state) do
    Logger.debug(
      "Audio.Input.Source #{inspect(state.key)} stale capture #{inspect(pid)} exited " <>
        "with status #{status}"
    )

    {:noreply, state}
  end

  # `Capture` is linked and stops itself after reporting `:capture_exit`, which
  # clears `capture`, so that exit signal lands in a clause below. One from the
  # current capture means it died without reporting (killed, or crashed): a
  # loss like any other. Only a bounded summary of the reason is reported.
  def handle_info({:EXIT, pid, reason}, %{capture: pid} = state) do
    kind = exit_kind(reason)
    state = lose_capture(state, "crashed (#{inspect(kind)})", {:capture_crashed, kind})
    {:noreply, settle_signal(state)}
  end

  # The capture we asked to stop (asynchronously, see `stop_capture/1`) has
  # finally terminated, so the ALSA device is only now released. Any deferred
  # `start` is safe to open here — `start_requested` is the pending-start
  # intent (a `stop`/teardown clears it, cancelling the deferral). A line-sense
  # capture waiting on the device starts here too.
  def handle_info({:EXIT, pid, _reason}, %{stopping_capture: pid} = state) do
    case maybe_start_streaming(%{state | stopping_capture: nil}) do
      {:ok, state} -> {:noreply, state |> ensure_sense_capture() |> settle_signal()}
      {:error, reason, state} -> {:noreply, fail(state, reason)}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:capture_respawn, gen}, %{sense: %{respawn: {_timer, gen}}} = state) do
    state = ensure_sense_capture(put_in(state.sense.respawn, nil))
    {:noreply, settle_signal(state)}
  end

  # From a respawn cancelled since: by a teardown, a stream start that spawned
  # the capture itself, or sensing turned off.
  def handle_info({:capture_respawn, _gen}, state), do: {:noreply, state}

  # The sync boundary a stream opened on a running capture waits for: every
  # frame read before the stream opened has now arrived (and been dropped).
  def handle_info({:capture_synced, pid, ref}, %{capture: pid, sense: %{sync_ref: ref}} = state)
      when is_reference(ref) do
    {:noreply, put_in(state.sense.sync_ref, nil)}
  end

  # A reply for a wait already cleared (a stop, a lost capture or a later
  # start), or from a capture that is no longer the current one.
  def handle_info({:capture_synced, _pid, _ref}, state), do: {:noreply, state}

  # The capture delivered no decision within the wait: the initial state goes
  # out (once the clock is measured) as `absent`, corrected later by the
  # detector's first decision if it ever comes.
  def handle_info({:signal_settle_timeout, gen}, %{sense: %{settle: {_timer, gen}}} = state) do
    state = put_in(state.sense.settle, nil)

    state =
      if is_nil(state.sense.verdict),
        do: put_in(state.sense.verdict, :absent),
        else: state

    {:noreply, settle_signal(state)}
  end

  # From a wait that ended since: the initial state went out, the activation
  # ended or sensing was turned off.
  def handle_info({:signal_settle_timeout, _gen}, state), do: {:noreply, state}

  def handle_info(message, state) do
    Logger.debug("Audio.Input.Source #{inspect(state.key)} ignoring #{inspect(message)}")
    {:noreply, state}
  end

  @impl GenServer
  def terminate(reason, state) do
    Logger.info("Audio.Input.Source #{inspect(state.key)} terminating (#{inspect(reason)})")

    _ = teardown_connection(state, :shutdown)
    stop_listener(state)
    :ok
  end

  defp session_key_revoked?(%__MODULE__{socket: nil}), do: false

  defp session_key_revoked?(%__MODULE__{psk_category: :long_term} = state) do
    not Enum.any?(Store.pairings(stored_pairing(state)), &(&1.psk_id == state.conn.record_id))
  end

  defp session_key_revoked?(%__MODULE__{psk_category: :pairing} = state) do
    case stored_pairing(state) do
      %{pairing_psk: <<_::256>> = psk} -> Pairing.psk_id_for(psk) != state.conn.record_id
      _other -> true
    end
  end

  defp session_key_revoked?(_state), do: false

  # -- Capture frames --

  # Any frame reaching us while a capture is current is from that capture: a
  # stopped one's frames all precede its `{:EXIT, _}`, and no new capture
  # starts before that arrives. A capture that has delivered a sustained run
  # of frames is healthy: the respawn backoff starts afresh and the failure
  # streak, if any, is over.
  defp count_frame(%__MODULE__{capture: pid, sense: %{frames: frames}} = state)
       when is_pid(pid) and frames < @capture_healthy_frames - 1,
       do: put_in(state.sense.frames, frames + 1)

  defp count_frame(%__MODULE__{capture: pid, sense: %{frames: frames} = sense} = state)
       when is_pid(pid) and frames == @capture_healthy_frames - 1 do
    %{
      state
      | sense: %{
          sense
          | frames: @capture_healthy_frames,
            backoff_ms: @capture_respawn_ms,
            failing: false
        }
    }
  end

  defp count_frame(state), do: state

  # The current capture's peak feeds the detector (by the same reasoning as
  # `count_frame/1`, a frame arriving while `capture` is set is from it). A
  # decision of the detector becomes the verdict. Total on `peak`: the message
  # also carries the frame, so nothing here may raise; a peak that is not a
  # magnitude is dropped (and never logged).
  defp sense_peak(%__MODULE__{capture: nil} = state, _peak), do: state
  defp sense_peak(%__MODULE__{sense: %{detector: nil}} = state, _peak), do: state

  defp sense_peak(state, peak) when not (is_integer(peak) and peak >= 0) do
    Logger.debug("Audio.Input.Source #{inspect(state.key)} ignoring a malformed frame peak")
    state
  end

  defp sense_peak(%__MODULE__{sense: sense} = state, peak) do
    case LineSense.feed(sense.detector, peak) do
      {detector, :unchanged} -> %{state | sense: %{sense | detector: detector}}
      {detector, signal} -> %{state | sense: %{sense | detector: detector, verdict: signal}}
    end
  end

  # A stream opened on an already-running capture: every frame before the
  # capture's sync reply was read before the stream opened and is not sent.
  defp capture_frame(%__MODULE__{sense: %{sync_ref: ref}} = state, _ts_us, _frame)
       when is_reference(ref),
       do: state

  defp capture_frame(
         %__MODULE__{fsm: :streaming, conn: %{rekeying: false}} = state,
         ts_us,
         frame
       ) do
    if outbound_congested?(state) do
      drop_frame(state)
    else
      server_us = ClockFilter.server_time(state.filter, ts_us)

      case Noise.encrypt(state.noise, Wire.encode_audio_frame(server_us, frame)) do
        {:ok, ciphertext} ->
          push(state, {:binary, ciphertext})
          state

        {:error, reason} ->
          fail(state, reason)
      end
    end
  end

  # Frames that raced a `stop`, arrived while idle (a line-sense capture) or
  # degraded, or were captured during a re-handshake are dropped: the server
  # MUST NOT receive chunks outside an open stream, and nothing but the
  # handshake may go out while re-keying.
  defp capture_frame(state, _ts_us, _frame), do: state

  # -- Listener --

  defp start_listener(state) do
    # Ranch refs must be unique process-wide; the unique integer keeps a
    # restarted source from colliding with a listener that is still winding
    # down under the same key.
    ref = {__MODULE__, state.key, System.unique_integer([:positive])}

    plug_opts = [
      path: state.path,
      source: self(),
      websock_opts: [timeout: @ws_timeout_ms, max_frame_size: @max_ws_frame_bytes]
    ]

    # `:listen_ip` defaults to `:any` (the listener has to be reachable on
    # whatever interface mDNS advertised the card on); a deployment that wants
    # to keep the capture listener off AP-mode/cellular interfaces can pin it
    # to a specific LAN address. `max_connections` bounds concurrent sockets.
    cowboy_opts = [
      ref: ref,
      port: state.requested_port,
      ip: state.listen_ip,
      transport_options: [num_acceptors: 2, max_connections: @max_connections]
    ]

    case Plug.Cowboy.http(Listener, plug_opts, cowboy_opts) do
      {:ok, _pid} -> {:ok, %{state | listener_ref: ref, bound_port: :ranch.get_port(ref)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stop_listener(%__MODULE__{listener_ref: nil}), do: :ok

  defp stop_listener(%__MODULE__{listener_ref: ref}) do
    Plug.Cowboy.shutdown(ref)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # -- Connection acceptance & eviction --

  # Adopt a socket as the active connection and open the protocol (client/init
  # first, per ground truth §2, even though MA dialed us).
  defp adopt_socket(state, pid) do
    state = %{
      state
      | socket: pid,
        socket_monitor: Process.monitor(pid),
        fsm: :awaiting_server_init
    }

    state = arm_bring_up_timer(state)
    notify(state, :connected)

    case send_client_init(state) do
      {:ok, state} -> state
      {:error, reason} -> fail(state, reason)
    end
  end

  # Tear down an incumbent that a challenger displaces. One whose activities
  # include `pairing` is told `pair/abort` `concurrent_attempt` first
  # (`connection.md` "Multiple servers"; the sender closes after it). Only an
  # activated, non-rekeying session may carry it: before its first
  # `server/activate`, and between a re-handshake and the activation that
  # follows it, the client sends nothing but the handshake. A pairing attempt
  # in progress never reaches here (`pairing_in_progress?/1`).
  #
  # The test is the declared activity, not a live offer, as in aiosendspin's
  # client (`is_pairing`): an abort for an attempt the server already ended,
  # or after our own abort, has no effect (`pairing.md` `pair/abort`).
  defp displace_incumbent(state, reason) do
    if displaced_pairing?(state.conn) do
      case send_json(state, Wire.encode_pair_abort(:concurrent_attempt, state.pairing_index)) do
        :ok ->
          :ok

        {:error, error} ->
          Logger.debug(
            "Audio.Input.Source #{inspect(state.key)} could not send pair/abort " <>
              "concurrent_attempt to a displaced connection: #{inspect(error)}"
          )
      end
    end

    teardown_connection(state, reason)
  end

  defp displaced_pairing?(%{activated: true, rekeying: false, activities: activities}),
    do: :pairing in activities

  defp displaced_pairing?(_conn), do: false

  # Park a challenger behind a live trust-`user` incumbent and probe the
  # incumbent's liveness. Only one challenger parks at a time.
  defp park_socket(%__MODULE__{parked_socket: parked} = state, pid) when is_pid(parked) do
    send(pid, {:sendspin_ws_close, :busy})
    state
  end

  defp park_socket(state, pid) do
    Logger.info(
      "Audio.Input.Source #{inspect(state.key)} parking a challenger behind the live " <>
        "trust-user session; probing incumbent liveness"
    )

    state = %{state | parked_socket: pid, parked_monitor: Process.monitor(pid)}
    probe_incumbent(state)
  end

  # Probe the incumbent's liveness so a genuinely dead (half-open) connection
  # yields the slot to the parked challenger. A `client/time` goes out and the
  # short liveness timer is armed; an inbound frame before it fires proves the
  # incumbent alive and drops the challenger, silence promotes it.
  #
  # BUT a consented pairing exchange must NOT be probed: it is legitimately
  # silent while the operator reads and types the PIN (often longer than the
  # probe window) and its `client/time` keepalive is itself suppressed for the
  # exchange, so the incumbent cannot answer the probe even though it is alive.
  # Promoting on that silence would tear down a live pairing. Park the challenger
  # and let the exchange bound itself (pairing timeout / socket close);
  # `maybe_probe_parked/1` re-probes once the exchange resolves.
  #
  # Nor is a provisional incumbent (no first `server/activate` yet) probed: the
  # client may send nothing but `client/goodbye` before that activation, and the
  # `server/time` reply would be out of sequence and close the connection. Its
  # next inbound frame (the activation) proves it alive as usual, and the
  # bring-up timer bounds the wait, promoting the challenger if it fires.
  defp probe_incumbent(state) do
    if not state.conn.activated or pairing_in_progress?(state) do
      state
    else
      state |> probe_time() |> arm_liveness_timer()
    end
  end

  # After a pairing attempt resolves with a challenger still parked, decide the
  # incumbent's fate the normal way — probe it. A live incumbent (its keepalive
  # resumed now the exchange is over) answers and the challenger is dropped; a
  # genuinely dead one (the attempt timed out on a half-open socket, so no
  # inbound frame ever arrived to drop the challenger) fails the probe and the
  # challenger is promoted. On a live incumbent the resolving frame already ran
  # `incumbent_alive/1` and dropped the challenger, so this is a no-op there.
  defp maybe_probe_parked(%__MODULE__{parked_socket: nil} = state), do: state

  defp maybe_probe_parked(%__MODULE__{liveness_timer: timer} = state) when not is_nil(timer),
    do: state

  defp maybe_probe_parked(state), do: probe_incumbent(state)

  # A pairing exchange the operator has actually consented to is mid-flight and
  # must not be evicted by a concurrent connection even though it is still trust
  # `none`: an open `Sendspin.Pairing` attempt (`pairing != nil`, from
  # `client/pair-init` until it resolves) or the post-pairing re-handshake window
  # (`:awaiting_rehandshake`). The un-authenticated self-heal replace would
  # otherwise discard the in-progress CPace / re-handshake state the operator is
  # completing.
  #
  # A merely HELD, pre-consent offer (`:pairing_required` with `pairing == nil`,
  # consent-wait timer armed) is deliberately NOT protected: it carries no
  # operator-consented state worth keeping, and protecting it would let an
  # unauthenticated Sentinel-PSK peer squat the single connection slot and block
  # legit MA from ever pairing. A challenger arriving while we only hold an
  # un-consented offer falls through to the normal un-authenticated self-heal
  # replace, so the held offer is replaceable.
  defp pairing_in_progress?(state) do
    not is_nil(state.pairing) or state.fsm == :awaiting_rehandshake
  end

  # Any inbound frame from the incumbent proves it alive: cancel the probe and
  # drop the challenger. This drops a parked challenger even when no liveness
  # timer is armed — the case during a consented pairing exchange, where the
  # incumbent's own pairing frames are what prove it alive (the promote-on-silence
  # probe is deliberately withheld for the exchange, see `probe_incumbent/1`).
  defp incumbent_alive(%__MODULE__{parked_socket: nil, liveness_timer: nil} = state), do: state

  defp incumbent_alive(state) do
    state |> cancel_liveness_timer() |> drop_parked()
  end

  # Detach the parked challenger (if any) for promotion, so the incumbent's
  # teardown does not discard it.
  defp take_parked(%__MODULE__{parked_socket: nil} = state), do: {nil, state}

  defp take_parked(%__MODULE__{parked_socket: pid, parked_monitor: monitor} = state) do
    if monitor, do: Process.demonitor(monitor, [:flush])
    state = cancel_liveness_timer(state)
    {pid, %{state | parked_socket: nil, parked_monitor: nil}}
  end

  defp drop_parked(%__MODULE__{parked_socket: nil} = state), do: state

  defp drop_parked(%__MODULE__{parked_socket: pid, parked_monitor: monitor} = state) do
    if monitor, do: Process.demonitor(monitor, [:flush])
    send(pid, {:sendspin_ws_close, :discarded})
    %{state | parked_socket: nil, parked_monitor: nil}
  end

  defp arm_liveness_timer(state) do
    state = cancel_liveness_timer(state)
    {gen, state} = next_timer_gen(state)

    %{
      state
      | liveness_timer:
          Process.send_after(self(), {:incumbent_liveness_timeout, gen}, state.incumbent_probe_ms),
        liveness_gen: gen
    }
  end

  defp arm_bring_up_timer(state) do
    state = cancel_bring_up_timer(state)
    {gen, state} = next_timer_gen(state)
    timer = Process.send_after(self(), {:bring_up_timeout, gen}, @bring_up_timeout_ms)
    put_in(state.conn.bring_up, {timer, gen})
  end

  defp cancel_bring_up_timer(%__MODULE__{conn: %{bring_up: nil}} = state), do: state

  defp cancel_bring_up_timer(%__MODULE__{conn: %{bring_up: {timer, _gen}}} = state) do
    _ = Process.cancel_timer(timer)
    put_in(state.conn.bring_up, nil)
  end

  defp cancel_liveness_timer(%__MODULE__{liveness_timer: nil} = state),
    do: %{state | liveness_gen: nil}

  defp cancel_liveness_timer(%__MODULE__{liveness_timer: timer} = state) do
    _ = Process.cancel_timer(timer)
    %{state | liveness_timer: nil, liveness_gen: nil}
  end

  # A simple sliding-window accept rate limit, spanning connections.
  defp accept_allowed?(state) do
    now = System.monotonic_time(:millisecond)
    Enum.count(state.accepts, &(now - &1 < @accept_window_ms)) < @max_accepts
  end

  defp record_accept(state) do
    now = System.monotonic_time(:millisecond)
    %{state | accepts: Enum.filter([now | state.accepts], &(now - &1 < @accept_window_ms))}
  end

  # Outbound backpressure: when the socket process is this far behind, drop the
  # frame rather than growing its mailbox. Dropping audio is the correct
  # failure for a real-time path (see capture-path research).
  defp outbound_congested?(%__MODULE__{socket: pid}) when is_pid(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} -> len > @max_outbound_backlog
      _other -> false
    end
  end

  defp outbound_congested?(_state), do: false

  defp drop_frame(state) do
    dropped = state.frames_dropped + 1

    if rem(dropped, 100) == 1 do
      Logger.warning(
        "Audio.Input.Source #{inspect(state.key)} dropping outbound audio; the MA peer is " <>
          "behind (#{dropped} frames dropped)"
      )
    end

    %{state | frames_dropped: dropped}
  end

  # -- Cleartext handshake --

  defp send_client_init(state) do
    # The pairing PSK must already exist when Noise message 1 arrives: a
    # server holding our token keys the very first handshake with it.
    with {:ok, {pub, _priv} = keypair} <- Store.ensure_client_keypair(state.store, state.key),
         {:ok, _pairing_psk} <- Store.ensure_pairing_psk(state.store, state.key) do
      client_id = Store.client_id(pub)
      text = Wire.encode_client_init(client_id, @protocol_version, state.suite)
      push(state, {:text, text})

      {:ok, %{state | keypair: keypair, client_id: client_id, client_init: text}}
    else
      {:error, reason} -> {:error, {:keypair_unavailable, reason}}
    end
  catch
    :exit, reason -> {:error, {:keypair_unavailable, {:store_unavailable, reason}}}
  end

  defp handle_frame(%{fsm: :awaiting_server_init} = state, :text, text) do
    with {:ok, %{server_id: server_id, version: @protocol_version}} <-
           Wire.decode_server_init(text),
         {:ok, remote_static} <- decode_public_key(server_id) do
      {:ok,
       %{
         state
         | server_init: text,
           server_id: server_id,
           remote_static: remote_static,
           fsm: :awaiting_handshake
       }}
    else
      {:ok, %{version: version}} -> {:error, {:unsupported_version, version}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp handle_frame(%{fsm: :awaiting_handshake} = state, :text, text) do
    case Wire.decode_noise_handshake(text) do
      {:ok, message_1} -> run_handshake(state, message_1)
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp handle_frame(%{noise: noise} = state, :binary, data) when not is_nil(noise) do
    case Noise.decrypt(noise, data) do
      {:ok, plaintext} -> reassemble(state, plaintext)
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp handle_frame(state, opcode, _data) do
    {:error, {:unexpected_frame, opcode, state.fsm}, state}
  end

  defp reassemble(state, plaintext) do
    case Wire.decode_frame(plaintext, state.reassembler) do
      {:pending, reassembler} ->
        {:ok, %{state | reassembler: reassembler}}

      {:complete, frame, reassembler} ->
        handle_transport_frame(%{state | reassembler: reassembler}, frame)

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # The server is the Noise initiator. Message 1's payload carries the
  # `psk_id` it chose and its `psk_category`, and psk2 means the PSK is not
  # mixed until message 2 — so message 1 authenticates under *any* PSK and we
  # can read them out of it before committing. Decibel fixes the PSK at
  # session creation, so a mismatch means opening a second session and
  # re-reading the same bytes.
  defp run_handshake(state, message_1) do
    prologue = Wire.prologue(state.client_init, state.server_init)

    case exchange_handshake(state, message_1, prologue, :sentinel_fallback) do
      {:ok, session, category, record_id} ->
        case Noise.write_handshake(session, @noise_msg2_payload) do
          {:ok, message_2} ->
            push(state, {:text, Wire.encode_noise_handshake(message_2)})
            touch_record(state, category, record_id)

            {:ok,
             %{
               state
               | noise: session,
                 handshake_hash: Noise.handshake_hash(session),
                 psk_category: category,
                 trust: trust_level(category),
                 pairing_index: 0,
                 conn: %{state.conn | record_id: record_id},
                 fsm: :awaiting_server_hello
             }}

          {:error, reason} ->
            # The session authenticated but we could not produce message 2:
            # close it so its keys don't leak into the process dictionary.
            close_noise(session)
            {:error, reason, state}
        end

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # Reads message 1 and leaves a session that has produced neither its own
  # message 2 nor any transport frame — the caller decides how message 2
  # travels, which is the one thing an in-band re-handshake does differently.
  #
  # Decibel keeps session state in the (long-lived `Source`) process
  # dictionary, so every error branch here MUST close whatever candidate
  # session it is holding; otherwise a peer that loops `connect → garbage
  # msg1 → disconnect` permanently accretes key material.
  defp exchange_handshake(state, message_1, prologue, on_miss) do
    # One Store read per handshake; every lookup below works on this config.
    config = stored_pairing(state)
    candidate = candidate_psk(config)

    with {:ok, session, payload} <- open_session(state, candidate, message_1, prologue) do
      finalize_session(
        %{state: state, config: config, on_miss: on_miss},
        {session, candidate},
        payload,
        {message_1, prologue}
      )
    end
  end

  # Resolves the real PSK from message 1's plaintext and, if it differs from
  # the candidate we opened with, reopens under it. Closes the session it holds
  # on any error path so nothing leaks.
  defp finalize_session(ctx, {session, candidate}, payload, {message_1, prologue}) do
    with {:ok, reference} <- Wire.decode_noise_msg1_payload(payload),
         {:ok, psk, category, record_id} <- resolve_psk(ctx, reference) do
      if secure_equal?(psk, candidate) do
        {:ok, session, category, record_id}
      else
        close_noise(session)

        case open_session(ctx.state, psk, message_1, prologue) do
          {:ok, new_session, _payload} -> {:ok, new_session, category, record_id}
          {:error, reason} -> {:error, reason}
        end
      end
    else
      {:error, reason} ->
        close_noise(session)
        {:error, reason}
    end
  end

  defp open_session(state, psk, message_1, prologue) do
    case Noise.start(
           suite: state.suite,
           static_keypair: state.keypair,
           remote_static_key: state.remote_static,
           psk: psk,
           prologue: prologue
         ) do
      {:ok, session} ->
        # `Noise.start` created the session (process-dictionary state); if
        # reading message 1 fails, close it here so it can't leak.
        case Noise.read_handshake(session, message_1) do
          {:ok, payload} -> {:ok, session, payload}
          {:error, reason} -> {:error, close_and_return(session, reason)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp close_and_return(session, reason) do
    close_noise(session)
    reason
  end

  # Look the `psk_id` up among our PSKs of the declared category only. A miss
  # in the initial handshake completes under the Sentinel (`connection.md`
  # "Sentinel Fallback": the server learns we could not use the PSK it
  # referenced); a miss during a re-handshake fails it. On a match the result
  # carries the id of the record (or pairing PSK) now backing the session.
  defp resolve_psk(ctx, %{psk_id: psk_id, psk_category: category}) do
    case lookup_psk(ctx.config, category, psk_id) do
      {:ok, psk, record} ->
        verify_record_server(ctx.state, category, psk, record)

      :miss when ctx.on_miss == :sentinel_fallback ->
        Logger.info(
          "Audio.Input.Source #{inspect(ctx.state.key)} does not hold the PSK the server " <>
            "referenced (#{category}); completing the handshake under the Sentinel PSK"
        )

        {:ok, Noise.sentinel_psk(), :sentinel, nil}

      :miss ->
        {:error, {:unknown_psk_id, category}}
    end
  end

  # `psk_id` is a public hash, so timing is a negligible leak — but a
  # constant-time compare keeps the module uniformly constant-time.
  defp lookup_psk(_config, :sentinel, psk_id) do
    if secure_equal?(@sentinel_psk_id, psk_id), do: {:ok, Noise.sentinel_psk(), nil}, else: :miss
  end

  defp lookup_psk(config, :long_term, psk_id) do
    case Enum.find(Store.pairings(config), &secure_equal?(&1.psk_id, psk_id)) do
      %{psk: psk} = record -> {:ok, psk, record}
      nil -> :miss
    end
  end

  defp lookup_psk(%{pairing_psk: <<_::256>> = psk}, :pairing, psk_id) do
    if secure_equal?(Pairing.psk_id_for(psk), psk_id), do: {:ok, psk, nil}, else: :miss
  end

  defp lookup_psk(_config, _category, _psk_id), do: :miss

  # A long-term PSK is bound to the server it was paired with: after a match,
  # the record's `server_id` must equal the one in `server/init`, or the
  # handshake fails (a misbinding, not a miss — no Sentinel Fallback).
  defp verify_record_server(state, :long_term, psk, %{server_id: stored, psk_id: id}) do
    if is_binary(state.server_id) and secure_equal?(stored, state.server_id),
      do: {:ok, psk, :long_term, id},
      else: {:error, :pairing_record_server_mismatch}
  end

  defp verify_record_server(_state, :pairing, psk, _record),
    do: {:ok, psk, :pairing, Pairing.psk_id_for(psk)}

  defp verify_record_server(_state, category, psk, _record), do: {:ok, psk, category, nil}

  defp secure_equal?(a, b) when byte_size(a) == byte_size(b), do: :crypto.hash_equals(a, b)
  defp secure_equal?(_a, _b), do: false

  # Open the first session under the most recently used record (the likeliest
  # server to be dialing), else the Sentinel.
  defp candidate_psk(config) do
    case Store.pairings(config) do
      [%{psk: psk} | _rest] -> psk
      [] -> Noise.sentinel_psk()
    end
  end

  defp touch_record(state, :long_term, psk_id) when is_binary(psk_id) do
    Store.touch_pairing(state.store, state.key, psk_id)
  catch
    :exit, _ -> :ok
  end

  defp touch_record(_state, _category, _record_id), do: :ok

  defp stored_pairing(state) do
    case Store.get_config(state.store, state.key) do
      {:ok, config} -> config
      :error -> %{}
    end
  catch
    :exit, _ -> %{}
  end

  # Trust `user` is exactly "the matched PSK is our long-term pairing record":
  # only such a session may activate roles (we advertise no unpaired access).
  defp trust_level(:long_term), do: :user
  defp trust_level(_category), do: :none

  # -- Transport-mode dispatch --

  # `messaging.md` "Communication": the rules to ignore an unrecognized JSON
  # `type` or binary type "apply after the server sends, or the client
  # receives, the initial `server/activate`". Before it only the recognized
  # bring-up messages are allowed, so anything else closes the connection, as
  # aiosendspin's own client does when the message after `server/hello` is not
  # a `server/activate`.
  defp handle_transport_frame(state, {:json, body}) do
    activated = state.conn.activated

    case Wire.decode_message(body, inactive_roles: inactive_roles(state)) do
      {:ok, {tag, payload}} -> dispatch_in_sequence(state, tag, payload)
      {:unknown, type, _payload} when activated -> {:ok, log_unknown(state, type)}
      {:unknown, type, _payload} -> {:error, {:unexpected_message, type, state.fsm}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  # Source audio (type 12) is the one binary type this client implements, and
  # it flows client-to-server only, so it is a direction error in every state.
  defp handle_transport_frame(state, {:audio, _timestamp_us, _payload}),
    do: {:error, {:unexpected_binary, :source_audio, state.fsm}, state}

  defp handle_transport_frame(%{conn: %{activated: false}} = state, {:binary, type, _payload}),
    do: {:error, {:unexpected_binary, type, state.fsm}, state}

  # Every other binary type (player, artwork, visualizer, reserved, ...) is one
  # this client does not implement.
  defp handle_transport_frame(state, {:binary, _type, _payload}), do: {:ok, state}

  # `messaging.md` "Communication": the direction and sequencing rules of a
  # recognized message apply even where an unknown one would be ignored. A
  # client message coming back at us, a cleartext-only `server/init` inside
  # transport mode, anything but `server/hello` first, a second
  # `server/hello` (sent once per connection), or anything before the first
  # `server/activate` other than that activation or the server's pre-activation
  # re-handshake into a pairing PSK is a protocol error.
  defp dispatch_in_sequence(state, tag, payload) do
    if in_sequence?(state, tag) do
      # Noted before the FSM sees it: a `server/activate` it then rejects
      # closes the connection or leaves it idle by design either way.
      handle_message(note_activation(state, tag), tag, payload)
    else
      {:error, {:unexpected_message, tag, state.fsm}, state}
    end
  end

  defp in_sequence?(_state, tag) when tag in @client_sent_tags or tag == :server_init, do: false
  defp in_sequence?(%{fsm: :awaiting_server_hello}, tag), do: tag == :server_hello
  defp in_sequence?(_state, :server_hello), do: false
  defp in_sequence?(%{conn: %{activated: true}}, _tag), do: true
  defp in_sequence?(_state, tag), do: tag in [:server_activate, :noise_handshake]

  # Every `server/activate` also ends the silent discard that follows our own
  # `pair/abort` (`pairing.md` "Entering and leaving pairing").
  defp note_activation(state, :server_activate) do
    state = cancel_bring_up_timer(state)
    %{state | conn: %{state.conn | activated: true, pairing_discard: false}}
  end

  defp note_activation(state, _tag), do: state

  # Role objects the client must ignore unvalidated (`messaging.md`
  # `server/activate`): `source` whenever `source@v1` is not active.
  defp inactive_roles(%__MODULE__{fsm: fsm}) when fsm in @active_states, do: []
  defp inactive_roles(_state), do: ["source"]

  defp log_unknown(state, type) do
    Logger.debug(
      "Audio.Input.Source #{inspect(state.key)} ignoring message type #{truncate_text(Wire.plain_text(type))}"
    )

    state
  end

  # Never activate a role omitted from our client/hello, including on
  # reaffirmation and after a re-handshake.
  defp handle_message(state, :server_activate, %{active_roles: roles})
       when roles not in [nil, [], [@source_role]], do: goodbye(state, :unauthorized)

  defp handle_message(%{fsm: :awaiting_server_hello} = state, :server_hello, payload) do
    codecs = get_in(payload, [:source_v1_support, :supported_codecs])

    case send_client_hello(state) do
      :ok ->
        {:ok, %{state | fsm: :awaiting_activate, conn: %{state.conn | source_codecs: codecs}}}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # The first `server/activate` after an in-band re-handshake. Whatever the
  # FSM state, the session's PSK (and so its trust) may have changed: a role
  # we hold active under a session that is no longer long-term is dropped
  # first, then the activation is applied like any other.
  defp handle_message(%{conn: %{rekeying: true} = conn} = state, :server_activate, payload) do
    state = ensure_time_loop(%{state | conn: %{conn | rekeying: false}})

    # A stream that ended while re-keying is closed now, ahead of the
    # activation's own effects.
    state =
      if state.conn.stream_end_pending do
        _ = send_json(state, Wire.encode_client_stream_end())
        put_in(state.conn.stream_end_pending, false)
      else
        state
      end

    result =
      cond do
        state.fsm in @active_states and state.trust != :user ->
          handle_activate(deactivate_source(state), payload)

        state.fsm in @active_states ->
          reaffirm_activate(state, payload)

        true ->
          handle_activate(state, payload)
      end

    # A start authorized before Noise message 1 whose capture was still being
    # released could not open while re-keying; it opens now if this activation
    # kept it (one dropping `playback` or the role has already cleared it). A
    # line-sense capture due while re-keying (a respawn, or the device freed)
    # starts now, under the trust this activation kept.
    with {:ok, state} <- result,
         {:ok, state} <- maybe_start_streaming(state) do
      {:ok, ensure_sense_capture(state)}
    end
  end

  # A second (third, …) pairing `server/activate` is how the server retries
  # after a failed attempt, so `:pairing_required` accepts activate too. This
  # is the *initial* activation / pairing-retry path; a role change once
  # `source@v1` is already active is handled by the clause below.
  #
  # The `client/time` clock-sync loop starts at the first activation — the
  # client may send nothing before it (`messaging.md` "Communication") — and
  # runs for the rest of the connection: time sync is connection-level and
  # role-independent, a `source@v1` must have a clock measurement before it
  # sends its initial `client/state`, and the `server/time` replies keep a
  # live-but-idle (connected-yet-unpaired) session from tripping Cowboy's idle
  # timeout.
  defp handle_message(%{fsm: fsm} = state, :server_activate, payload)
       when fsm in [:awaiting_activate, :pairing_required] do
    handle_activate(ensure_time_loop(state), payload)
  end

  defp handle_message(%{fsm: fsm} = state, :server_activate, payload)
       when fsm in @active_states do
    reaffirm_activate(state, payload)
  end

  defp handle_message(state, :server_time, payload), do: handle_server_time(state, payload)

  defp handle_message(state, :server_command, %{source: source}) do
    handle_source_command(state, source)
  end

  # The in-band re-handshake. Expected to rotate keys on an authenticated
  # (trust `user`) session, which is uncapped; and on an unpaired one right
  # after a successful pairing, when the server switches it to our pairing PSK,
  # or back to its record after a cancelled attempt. Those are capped per
  # connection (`@max_unpaired_rehandshakes`) so an unauthenticated peer can't
  # drive unlimited X25519 handshakes on one connection (CPU amplification).
  defp handle_message(%{trust: :user} = state, :noise_handshake, %{data: message_1}) do
    run_rehandshake(state, message_1)
  end

  defp handle_message(
         %{conn: %{unpaired_rehandshakes: count} = conn} = state,
         :noise_handshake,
         %{data: m1}
       )
       when count < @max_unpaired_rehandshakes do
    run_rehandshake(%{state | conn: %{conn | unpaired_rehandshakes: count + 1}}, m1)
  end

  defp handle_message(state, :noise_handshake, %{data: _message_1}) do
    {:error, {:unexpected_rehandshake, state.fsm, state.trust}, state}
  end

  defp handle_message(state, tag, payload) when tag in @server_pairing_tags do
    handle_pairing_message(state, tag, payload)
  end

  # `messaging.md` `server/unpair`: a paired server drops its own record. In a
  # session keyed by that record we drop ours too, say so and close; in an
  # unpaired session it is ignored.
  defp handle_message(%{trust: :user} = state, :server_unpair, _payload) do
    Logger.info("Audio.Input.Source #{inspect(state.key)} unpaired by the server")

    case Store.remove_pairing(state.store, state.key, psk_id: state.conn.record_id) do
      :ok -> notify(state, :unpaired)
      {:error, reason} -> Logger.error("Audio.Input.Source unpair failed: #{inspect(reason)}")
    end

    goodbye(state, :unpaired)
  catch
    :exit, _ -> goodbye(state, :unpaired)
  end

  defp handle_message(state, :pair_abort, %{reason: reason}) do
    {:ok, abandon_pairing(state, {:peer_abort, reason})}
  end

  defp handle_message(state, tag, _payload) do
    Logger.debug("Audio.Input.Source #{inspect(state.key)} ignoring #{tag} in state #{state.fsm}")

    {:ok, state}
  end

  defp send_client_hello(state) do
    send_json(
      state,
      Wire.encode_client_hello(%{
        name: state.name,
        device_info: state.device_info,
        # Formats are NOT announced here — they go in `client-stream/start`.
        supported_roles: [@source_role],
        supported_pair_methods: state.pair_methods,
        # A capture card exposes a live input to whoever streams it, so it
        # only ever streams to a server it has paired with.
        unpaired_access: %{enabled: false}
      })
    )
  end

  # Apply an activation to a connection that has no active `source@v1`
  # (`messaging.md` `server/activate`: allowed activity sets per matched PSK,
  # and the rejection order when one is not admissible). An activation without
  # `pairing` also cancels any attempt or held offer in progress.
  defp handle_activate(state, %{active_roles: roles, activities: activities} = payload) do
    roles = roles || []
    pairing? = :pairing in activities
    state = if pairing?, do: state, else: leave_pairing(state)
    # A refused offer counts toward the index but leaves the last applied
    # activation intact. It still supersedes any outstanding attempt.
    state = if pairing?, do: state, else: put_in(state.conn.activities, activities)

    cond do
      # Not an allowed activity set for any key we hold: one we don't know, or
      # pairing on a long-term session.
      not allowed_activities?(state, activities) ->
        goodbye(state, :unauthorized)

      state.psk_category == :long_term and @source_role in roles ->
        notify(state, :activated)
        state |> discard_pairing() |> activate()

      # Unpaired, and we admit no unpaired access: playback or roles would only
      # be admissible with it enabled.
      unpaired_playback?(state, activities, roles) ->
        goodbye(state, :pairing_required)

      pairing? ->
        pairing_offer(state, payload.pairing, activities)

      # An idle `server/activate`: no role, no pairing. This is MA's steady
      # state before the operator acts (it dials every discovered source and
      # holds it). Stay connected and idle in `:awaiting_activate` so MA keeps a
      # stable connection and can later send a pairing or `source@v1` activate;
      # closing here made the source flap "unavailable" and never present a
      # device to pair.
      true ->
        Logger.debug(
          "Audio.Input.Source #{inspect(state.key)} idle activate (roles=#{inspect(roles)}); staying idle"
        )

        {:ok, %{state | fsm: :awaiting_activate}}
    end
  end

  # `source@v1` is already active and the server re-sends `server/activate`.
  # Neither case may be silently ignored — doing so would keep us capturing
  # after the role was revoked:
  #
  #   * `source@v1` still present (or `active_roles` omitted, which keeps the
  #     previous roles) — a benign re-affirmation: don't tear down a healthy
  #     stream or reset the clock filter. Only the activities change; one
  #     without `playback` ends any stream (`apply_activities/2`). MA toggles
  #     `playback` this way around each `start`/`stop`.
  #   * `source@v1` absent — the role was revoked. Stop capture and, if
  #     streaming, send `client-stream/end`; rewind to `:awaiting_activate`
  #     holding the connection, then apply the rest of the activation (which
  #     may, for instance, offer pairing).
  defp reaffirm_activate(state, %{active_roles: roles} = payload) do
    cond do
      :pairing in payload.activities or unknown_activity?(payload.activities) ->
        goodbye(state, :unauthorized)

      is_nil(roles) or @source_role in roles ->
        {:ok, apply_activities(state, payload.activities)}

      true ->
        handle_activate(deactivate_source(state), payload)
    end
  end

  # `roles/source/v1.md`: an activation dropping `playback` clears any pending
  # start authorization and ends an open input stream with `client-stream/end`.
  defp apply_activities(state, activities) do
    state = put_in(state.conn.activities, activities)
    if :playback in activities, do: state, else: end_stream(state)
  end

  defp activate(state) do
    # The server holds the role until it has the `source` object this
    # activation requires, and that initial `client/state` may only go out
    # once the clock filter has a measurement. The `client/time` loop has been
    # running since the first activation, so the filter may already have one:
    # do NOT reset it, drop in-flight measurements, or re-start the tick loop.
    # Just move to `:syncing` and re-check, so a synced filter reports promptly.
    #
    # This is the one edge into the role's active states, reached only from a
    # long-term (trust `user`) activation, so it is where a line-sense capture
    # starts; every later re-start goes through `ensure_sense_capture/1` too.
    # The signal starts afresh, and with sensing on its first decision is
    # waited for at most `@signal_settle_ms`.
    %{reset_signal(state) | fsm: :syncing}
    |> arm_signal_settle()
    |> ensure_sense_capture()
    |> maybe_send_initial_state()
  end

  defp unknown_activity?(activities), do: Enum.any?(activities, &match?({:unknown, _}, &1))

  defp allowed_activities?(state, activities) do
    not unknown_activity?(activities) and
      not (state.psk_category == :long_term and :pairing in activities)
  end

  defp unpaired_playback?(state, activities, roles) do
    state.psk_category != :long_term and (:playback in activities or roles != [])
  end

  # Full state only: every `client/state` an active source sends carries the
  # complete `source` object (`messaging.md` `client/state`), so a signal
  # change re-sends all of it. `signal` is required and has no "unknown"
  # value (see "Signal" in the moduledoc). `available: false` means taken
  # over by a non-Sendspin system, which never happens to a capture card, so
  # it is always `true`.
  defp client_state(signal), do: Wire.encode_client_state(true, %{signal: signal})

  # Say why, then close (`messaging.md` `client/goodbye`).
  defp goodbye(state, reason) do
    Logger.info("Audio.Input.Source #{inspect(state.key)} closing the connection: #{reason}")
    _ = send_json(state, Wire.encode_client_goodbye(reason))
    {:error, {:goodbye, reason}, state}
  end

  # -- Pairing --

  # A pairing `server/activate` on an unpaired session. Each one admits one
  # attempt and advances `pairing_index` (the count of them since the last
  # handshake), whether or not we open the attempt. The method must be one we
  # offer, and `pairing_psk` exactly when the session is keyed by our pairing
  # PSK; anything else is answered with `pair/abort` `method_not_supported`.
  defp pairing_offer(state, params, activities) do
    state = %{
      cancel_consent_wait_timer(discard_pairing(state))
      | fsm: :pairing_required,
        last_pairing_params: params,
        pairing_index: state.pairing_index + 1
    }

    case offered_method(state, params) do
      :pairing_psk ->
        # Holding the token is the operator's authorization: no consent hold.
        start_pairing(put_in(state.conn.activities, activities), params)

      :dynamic_pairing_code ->
        notify(state, {:pairing_required, params})
        maybe_start_pairing(put_in(state.conn.activities, activities), params)

      :unsupported ->
        refuse_method(state, params)
    end
  end

  defp offered_method(%{psk_category: :pairing}, %{method: :pairing_psk, format: nil}),
    do: :pairing_psk

  defp offered_method(%{psk_category: :sentinel}, %{
         method: :dynamic_pairing_code,
         format: :digits
       }),
       do: :dynamic_pairing_code

  defp offered_method(_state, _params), do: :unsupported

  # The consent gate for the dynamic pairing code. An offer only opens an
  # attempt when the operator has opened a local "allow pairing" window that
  # still has code rounds left; the record it produces is added beside any the
  # input already holds. Absent consent we do NOT abort: we HOLD
  # the offer in `:pairing_required` (surfacing the "Allow pairing" affordance)
  # and tell the server with `client/pair-pending`, which keeps its own wait
  # open for the operator's gesture. An un-consented offer just waits, then
  # times out with no pairing.
  defp maybe_start_pairing(state, params) do
    if rounds_left(state) > 0, do: start_pairing(state, params), else: hold_for_consent(state)
  end

  # Code rounds the open consent window still admits; none while it is closed.
  defp rounds_left(%__MODULE__{pairing_window: %{rounds: rounds}}),
    do: Pairing.round_limit() - rounds

  defp rounds_left(_state), do: 0

  # No operator consent yet. Don't open the attempt: answer
  # `client/pair-pending` and hold in `:pairing_required` (already set by the
  # caller, along with the `{:pairing_required, params}` notification and
  # `last_pairing_params`), arming a consent-wait timeout. The `client/time`
  # keepalive holds the connection open in the meantime.
  #
  # Once a source has burned `@max_holds` un-consented offers within
  # `@hold_window_ms`, stop re-arming the prompt and decline outright, so a peer
  # can't keep the UI nagging by re-offering as soon as each hold lapses. The
  # budget lives in `hold_times`, which survives teardown, so it bounds the churn
  # across reconnects rather than per-connection.
  defp hold_for_consent(state) do
    if holds_exhausted?(state) do
      Logger.info(
        "Audio.Input.Source #{inspect(state.key)} exceeded #{@max_holds} un-consented pairing " <>
          "offers within the hold window; declining instead of re-holding"
      )

      {:ok, decline_held_offer(state)}
    else
      pending = Wire.encode_client_pair_pending(state.pairing_index, @pair_pending_message)

      case send_json(state, pending) do
        :ok -> {:ok, arm_consent_wait(record_hold(state))}
        {:error, reason} -> {:error, reason, state}
      end
    end
  end

  defp holds_exhausted?(state) do
    now = System.monotonic_time(:millisecond)
    Enum.count(state.hold_times, &(now - &1 < @hold_window_ms)) >= @max_holds
  end

  defp record_hold(state) do
    now = System.monotonic_time(:millisecond)
    %{state | hold_times: Enum.filter([now | state.hold_times], &(now - &1 < @hold_window_ms))}
  end

  # A fresh monotonic generation token for a cross-connection-risky timer. Each
  # arm gets a unique gen, so any older queued timeout (from an earlier arm or an
  # old connection) fails its handler's gen match and is dropped.
  defp next_timer_gen(state) do
    gen = state.timer_gen + 1
    {gen, %{state | timer_gen: gen}}
  end

  defp arm_consent_wait(state) do
    state = cancel_consent_wait_timer(state)
    {gen, state} = next_timer_gen(state)
    timer = Process.send_after(self(), {:consent_wait_timeout, gen}, state.pairing_timing.window)
    %{state | consent_wait_timer: timer, consent_wait_gen: gen}
  end

  defp cancel_consent_wait_timer(%__MODULE__{consent_wait_timer: nil} = state),
    do: %{state | consent_wait_gen: nil}

  defp cancel_consent_wait_timer(%__MODULE__{consent_wait_timer: timer} = state) do
    _ = Process.cancel_timer(timer)
    %{state | consent_wait_timer: nil, consent_wait_gen: nil}
  end

  # The consent-wait timeout fired with no `allow_pairing/1` gesture: MA's own
  # pairing window has (about) elapsed too. Decline the held offer with
  # `pair/abort` and return to connected-idle, holding the connection for a
  # later offer. No pairing happened, so an un-consented attacker gains nothing.
  defp decline_held_offer(state) do
    Logger.info("Audio.Input.Source #{inspect(state.key)} pairing offer expired without consent")

    state = cancel_consent_wait_timer(state)
    _ = send_json(state, Wire.encode_pair_abort(:user_cancelled, state.pairing_index))
    state = %{note_own_abort(state) | fsm: :awaiting_activate, last_pairing_params: nil}
    notify(state, :pairing_declined)
    state
  end

  # We sent `pair/abort`: pairing messages the server sent before it saw it
  # are dropped until the next `server/activate` (`pairing.md` "Entering and
  # leaving pairing").
  defp note_own_abort(state), do: put_in(state.conn.pairing_discard, true)

  # Attempts are capped at `@max_pairing_attempts` per connection to bound an
  # online code brute force; retries back off. The attempt runs under the
  # current `pairing_index` (set when its offer arrived).
  defp start_pairing(state, params) do
    # Opening an attempt supersedes any held-offer wait.
    state = cancel_consent_wait_timer(state)
    attempt = state.conn.pairing_attempts + 1

    cond do
      attempt > @max_pairing_attempts ->
        Logger.warning(
          "Audio.Input.Source #{inspect(state.key)} exceeded #{@max_pairing_attempts} " <>
            "pairing attempts; closing the connection"
        )

        {:error, :pairing_attempts_exhausted, state}

      attempt > 1 ->
        # Back off before a retry so a wrong-code loop can't be hammered.
        state = put_in(state.conn.pairing_attempts, attempt)
        delay = state.pairing_timing.backoff * (attempt - 1)
        {gen, state} = next_timer_gen(state)
        timer = Process.send_after(self(), {:open_pairing_attempt, gen, params}, delay)
        {:ok, %{state | pairing_attempt_timer: {timer, gen}}}

      true ->
        open_pairing_now(put_in(state.conn.pairing_attempts, attempt), params)
    end
  end

  defp open_pairing_now(state, params) do
    # Transitioning into an active attempt: cancel any queued backoff retry so a
    # stray `{:open_pairing_attempt, _}` can't open a second concurrent attempt.
    state |> cancel_pairing_attempt_timer() |> open_attempt(params)
  end

  # Whether a deferred (backed-off) attempt is still valid to open: the
  # connection is up, still awaiting pairing, no attempt is already in flight,
  # and — for a code attempt — consent stands and no long-term PSK has
  # appeared meanwhile.
  defp can_open_pairing?(state, params) do
    state.fsm == :pairing_required and not is_nil(state.socket) and is_nil(state.pairing) and
      (offered_method(state, params) == :pairing_psk or not is_nil(state.pairing_window))
  end

  # -- Pairing consent window --

  # Opening the window is the operator action that also resets the code-round
  # count (`pairing.md` "Rounds").
  defp open_pairing_window(state) do
    state = arm_pairing_window(state)

    # Act on an offer that is already pending on the live connection. A second
    # `allow_pairing` (LiveView double-click, or one arriving during a queued
    # backoff retry) must be a no-op: `pairing != nil` means an attempt is already
    # exchanging, and `pairing_attempt_timer != nil` means one is already queued
    # to open — either way, driving `start_pairing` again would double-increment
    # `pairing_index` and race two writers of `state.pairing`.
    if state.fsm == :pairing_required and not is_nil(state.socket) and
         not is_nil(state.last_pairing_params) and is_nil(state.pairing) and
         is_nil(state.pairing_attempt_timer) and
         offered_method(state, state.last_pairing_params) == :dynamic_pairing_code do
      case start_pairing(state, state.last_pairing_params) do
        {:ok, state} -> state
        {:error, reason, state} -> fail(state, reason)
      end
    else
      state
    end
  end

  defp arm_pairing_window(state) do
    state = cancel_pairing_window(state)
    {gen, state} = next_timer_gen(state)

    timer =
      Process.send_after(self(), {:pairing_window_timeout, gen}, state.pairing_timing.window)

    expires_at = System.system_time(:second) + div(state.pairing_timing.window, 1_000)
    state = %{state | pairing_window: %{timer: timer, gen: gen, rounds: 0}}
    notify(state, {:pairing_window, expires_at})
    state
  end

  defp close_pairing_window(state) do
    state = cancel_pairing_window(state)
    notify(state, {:pairing_window, nil})
    state
  end

  defp cancel_pairing_window(%__MODULE__{pairing_window: nil} = state), do: state

  defp cancel_pairing_window(%__MODULE__{pairing_window: %{timer: timer}} = state) do
    _ = Process.cancel_timer(timer)
    %{state | pairing_window: nil}
  end

  # The operator's cancel gesture (`pairing.md` "Pairing window": a window
  # closes on "cancellation by an operator gesture on the client"). It closes
  # the window and ends the dynamic-code attempt the window admitted. A code
  # attempt can outlive its window, so with none open the gesture still ends
  # a running one; a held offer with no window has nothing to cancel.
  defp cancel_by_operator(%__MODULE__{pairing_window: nil, pairing: %Pairing{}} = state),
    do: end_attempt_by_operator(state)

  defp cancel_by_operator(%__MODULE__{pairing_window: nil} = state), do: state

  defp cancel_by_operator(state) do
    Logger.info("Audio.Input.Source #{inspect(state.key)} pairing window cancelled")
    state |> end_attempt_by_operator() |> close_pairing_window()
  end

  # A dynamic-code attempt exchanging: abort it as any client-ended attempt is
  # (`pair/abort`, then drop the server's in-flight messages). Once
  # `client/pair-finalize` is out the server may already have stored the
  # record, and an abort would leave it paired with us not, so the attempt
  # runs to its own end, as aiosendspin's client does.
  defp end_attempt_by_operator(
         %__MODULE__{pairing: %Pairing{method: :dynamic_pairing_code} = pairing} = state
       ) do
    if Pairing.stage(pairing) == :awaiting_pair_finalize do
      Logger.info(
        "Audio.Input.Source #{inspect(state.key)} pairing cancel came after " <>
          "client/pair-finalize; letting the attempt finish"
      )

      state
    else
      case pairing |> Pairing.abort(:user_cancelled) |> apply_pairing_step(state) do
        {:ok, state} -> state
        {:error, reason, state} -> fail(state, reason)
      end
    end
  end

  # A Pairing PSK (token) attempt: the window never gated it, so it finishes.
  defp end_attempt_by_operator(%__MODULE__{pairing: %Pairing{}} = state), do: state

  # A code offer this connection is still holding, or whose attempt is queued
  # behind the retry backoff: `pair/abort` covers an attempt "started or not"
  # (`pairing.md` `pair/abort`), so end it the same way.
  defp end_attempt_by_operator(
         %__MODULE__{fsm: :pairing_required, last_pairing_params: %{} = params, socket: socket} =
           state
       )
       when not is_nil(socket) do
    if offered_method(state, params) == :dynamic_pairing_code do
      abort_held_offer(state)
    else
      state
    end
  end

  defp end_attempt_by_operator(state), do: state

  defp abort_held_offer(state) do
    case send_json(state, Wire.encode_pair_abort(:user_cancelled, state.pairing_index)) do
      :ok ->
        state
        |> cancel_consent_wait_timer()
        |> note_own_abort()
        |> pairing_failed(:user_cancelled)

      {:error, reason} ->
        fail(state, reason)
    end
  end

  defp open_attempt(state, params) do
    opts = [
      handshake_hash: state.handshake_hash,
      pairing_index: state.pairing_index,
      suite: state.suite,
      method: params.method,
      max_rounds: max(rounds_left(state), 1)
    ]

    case Pairing.start(opts) do
      {:ok, messages, pairing} ->
        state = arm_pairing_timer(%{state | pairing: pairing})
        notify(state, :pairing_started)
        send_pairing_messages(state, messages)

      {:error, reason} ->
        {:ok, pairing_failed(state, reason)}
    end
  end

  # A method we don't offer, a format we don't offer, or a method the matched
  # PSK disallows: the spec's answer is `pair/abort` with
  # `method_not_supported`, leaving the connection open.
  defp refuse_method(state, params) do
    case send_json(state, Wire.encode_pair_abort(:method_not_supported, state.pairing_index)) do
      :ok ->
        reason = {:unsupported_method, pairing_method(params)}
        {:ok, state |> note_own_abort() |> pairing_failed(reason)}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp pairing_method(%{method: method}), do: method
  defp pairing_method(_params), do: nil

  # No attempt is open. After our own `pair/abort` the server's messages still
  # in flight are dropped; any other server pairing message is out of sequence,
  # a protocol error (`pairing.md` "Messages").
  defp handle_pairing_message(
         %{pairing: nil, conn: %{pairing_discard: true}} = state,
         tag,
         _payload
       ) do
    Logger.debug(
      "Audio.Input.Source #{inspect(state.key)} discarding #{tag} after our pair/abort"
    )

    {:ok, state}
  end

  defp handle_pairing_message(%{pairing: nil} = state, tag, _payload) do
    {:error, {:pairing_error, {:unexpected_message, tag, state.fsm}}, state}
  end

  defp handle_pairing_message(state, tag, payload) do
    {type, wire_payload} = pairing_wire_message(tag, payload)

    state.pairing
    |> Pairing.handle(type, wire_payload)
    |> apply_pairing_step(state)
  end

  # `Pairing` speaks the wire's own shapes — string keys, base64url values —
  # so that the same module can be driven from a scripted peer and from here.
  # `Wire` has already decoded these fields, and re-encoding four small
  # strings per attempt is cheaper than parsing every frame twice.
  defp pairing_wire_message(:server_pair_init, %{nonce_a: nil}),
    do: {"server/pair-init", %{}}

  defp pairing_wire_message(:server_pair_init, %{nonce_a: nonce_a}),
    do: {"server/pair-init", %{"nonce_A" => b64(nonce_a)}}

  defp pairing_wire_message(:server_pair_auth, %{pake_msg_1: share}),
    do: {"server/pair-auth", %{"pake_msg_1" => b64(share)}}

  defp pairing_wire_message(:server_pair_confirm, %{server_kc: tag}),
    do: {"server/pair-confirm", %{"server_kc" => b64(tag)}}

  defp pairing_wire_message(:server_pair_finalize, _payload),
    do: {"server/pair-finalize", %{}}

  defp apply_pairing_step({:send, messages, pairing}, state) do
    send_pairing_messages(%{state | pairing: pairing}, messages)
  end

  # Each round emits the code (again) and counts against the window's limit.
  defp apply_pairing_step({:pin, pin, pairing}, state) do
    state = %{state | pairing: pairing} |> count_round()
    notify(state, {:pairing_pin, pin})
    {:ok, state}
  end

  defp apply_pairing_step({:paired, outcome, _pairing}, state) do
    complete_pairing(state, outcome)
  end

  defp apply_pairing_step({:abort, reason, messages, _pairing}, state) do
    case send_pairing_messages(state, messages) do
      {:ok, state} -> {:ok, state |> note_own_abort() |> pairing_failed(reason)}
      {:error, reason, state} -> {:error, reason, state}
    end
  end

  defp apply_pairing_step({:aborted, reason, _pairing}, state) do
    {:ok, pairing_failed(state, {:peer_abort, reason})}
  end

  # A malformed pairing field is a protocol error, not a failed attempt: the
  # connection goes down and nothing is persisted (ground truth §3).
  defp apply_pairing_step({:error, reason, _pairing}, state) do
    {:error, {:pairing_error, reason}, discard_pairing(state)}
  end

  # The new record replaces this server's, or is added beside the others
  # (`Store.save_pairing/4`), whichever method produced it.
  defp complete_pairing(state, %{psk: psk}) do
    attrs = %{psk: psk, server_id: state.server_id, paired_at: DateTime.utc_now()}

    case save_pairing(state, attrs) do
      :ok ->
        # The server now re-runs the Noise handshake in band; until it does,
        # this session is still keyed by the Sentinel PSK at trust `none`.
        # Consent is consumed by a successful pairing.
        #
        # Pause the `client/time` loop for the re-handshake window: the swap to
        # the new session keys takes effect "from the next frame onwards" (ground
        # truth §4), so a `client/time` sent under the old session whose
        # `server/time` reply lands after we swap would fail to decrypt and drop
        # the connection. The loop restarts at the activation that follows.
        state =
          %{
            drop_time_burst(cancel_time_timer(discard_pairing(close_pairing_window(state))))
            | fsm: :awaiting_rehandshake
          }

        notify(state, :paired)
        {:ok, state}

      {:error, reason} ->
        # The peer already stored the PSK when it sent `server/pair-finalize`;
        # if our own persist fails we would be out of sync (its next handshake
        # arrives with a `psk_id` we don't know → wedged card). Abort and drop
        # the connection so a fresh handshake starts clean and, since nothing
        # was persisted here, we come back unpaired-and-pairable rather than
        # wedged.
        Logger.error(
          "Audio.Input.Source #{inspect(state.key)} pairing persist failed " <>
            "(#{inspect(reason)}); aborting to force a fresh handshake"
        )

        _ = send_json(state, Wire.encode_pair_abort(:user_cancelled, state.pairing_index))
        {:error, {:persist_failed, reason}, discard_pairing(state)}
    end
  end

  defp send_pairing_messages(state, messages) do
    Enum.reduce_while(messages, {:ok, state}, fn {type, payload}, {:ok, state} ->
      case send_json(state, Wire.encode_message(type, payload)) do
        :ok -> {:cont, {:ok, state}}
        {:error, reason} -> {:halt, {:error, reason, state}}
      end
    end)
  end

  # A failed attempt leaves the connection up in `:pairing_required`: the
  # server retries by sending another pairing `server/activate`, which is also
  # what advances `pairing_index`. Each such activation admits one attempt
  # (`pairing.md` "Entering and leaving pairing"), so its params are dropped
  # and a later `allow_pairing/1` only opens a window for the next one.
  defp pairing_failed(state, reason) do
    Logger.info(
      "Audio.Input.Source #{inspect(state.key)} pairing failed: #{truncate_reason(reason)}"
    )

    state = %{discard_pairing(state) | fsm: :pairing_required, last_pairing_params: nil}
    notify(state, {:pairing_failed, reason})
    # The attempt just resolved: if a challenger parked (without a liveness probe)
    # during the exchange is still waiting, probe the now-unprotected incumbent so
    # a dead pairing connection yields the slot rather than deadlocking behind it.
    maybe_probe_parked(state)
  end

  # An active attempt was aborted (by the peer): fail it, staying connected in
  # `:pairing_required` for a retry.
  defp abandon_pairing(%__MODULE__{pairing: %Pairing{}} = state, reason),
    do: pairing_failed(state, reason)

  # The peer aborted while we were only HOLDING a pre-consent offer (no attempt
  # open). Tear the hold down, otherwise a later `allow_pairing/1` would drive
  # `client/pair-init` for an offer MA has already withdrawn: cancel the
  # consent-wait timer, forget the offer params, and return to connected-idle so
  # the UI drops its "Allow pairing" affordance. No `pair/abort` is echoed back —
  # the peer is the one that aborted.
  defp abandon_pairing(
         %__MODULE__{fsm: :pairing_required, pairing: nil, last_pairing_params: %{}} = state,
         reason
       ) do
    state = %{
      cancel_consent_wait_timer(discard_pairing(state))
      | fsm: :awaiting_activate,
        last_pairing_params: nil
    }

    notify(state, {:pairing_failed, reason})
    notify(state, :pairing_left)
    state
  end

  # Nothing pending (idle, or the attempt already ended): a `pair/abort`
  # received after we ended the attempt ourselves has no effect (`pairing.md`
  # `pair/abort`).
  defp abandon_pairing(state, _reason), do: state

  defp count_round(%__MODULE__{pairing_window: %{rounds: rounds} = window} = state),
    do: %{state | pairing_window: %{window | rounds: rounds + 1}}

  defp count_round(state), do: state

  defp discard_pairing(state) do
    %{cancel_pairing_attempt_timer(cancel_pairing_timer(state)) | pairing: nil}
  end

  # An activation without `pairing`, or a re-handshake, ends any attempt or held
  # offer: the client abandons it, discarding all pairing state (`pairing.md`
  # "Entering and leaving pairing"). That includes the `:pairing_required` left
  # by a failed attempt, which holds no offer of its own.
  defp leave_pairing(state) do
    if state.pairing, do: notify(state, {:pairing_failed, :cancelled})
    left? = state.fsm == :pairing_required

    state = %{
      cancel_consent_wait_timer(discard_pairing(state))
      | last_pairing_params: nil,
        fsm: if(left?, do: :awaiting_activate, else: state.fsm)
    }

    if left?, do: notify(state, :pairing_left)
    state
  end

  defp cancel_pairing_attempt_timer(%__MODULE__{pairing_attempt_timer: nil} = state), do: state

  defp cancel_pairing_attempt_timer(%__MODULE__{pairing_attempt_timer: {timer, _gen}} = state) do
    _ = Process.cancel_timer(timer)
    %{state | pairing_attempt_timer: nil}
  end

  defp arm_pairing_timer(state) do
    state = cancel_pairing_timer(state)
    {gen, state} = next_timer_gen(state)

    timer =
      Process.send_after(self(), {:pairing_timeout, gen}, state.pairing_timing.attempt_timeout)

    %{state | pairing_timer: timer, pairing_timer_gen: gen}
  end

  defp cancel_pairing_timer(%__MODULE__{pairing_timer: nil} = state),
    do: %{state | pairing_timer_gen: nil}

  defp cancel_pairing_timer(%__MODULE__{pairing_timer: timer} = state) do
    _ = Process.cancel_timer(timer)
    %{state | pairing_timer: nil, pairing_timer_gen: nil}
  end

  defp resolve_pairing_step({:ok, state}), do: {:noreply, state}
  defp resolve_pairing_step({:error, reason, state}), do: {:noreply, fail(state, reason)}

  # The record keying this session (if any) is the one eviction must spare.
  # A `GenServer.call` exit carries the call's arguments, the new PSK among
  # them, and the reason is logged and shown on the Audio tab: keep only an
  # atom reason.
  defp save_pairing(state, attrs) do
    Store.save_pairing(state.store, state.key, attrs, protect: state.conn.record_id)
  catch
    :exit, {reason, _call} when is_atom(reason) -> {:error, {:store_unavailable, reason}}
    :exit, _reason -> {:error, :store_unavailable}
  end

  # -- Re-handshake --

  # Ground truth §4: the server re-runs the handshake without a new websocket
  # and without repeating client/init or server/init. The prologue is the
  # *previous* handshake's hash, our message 2 travels as an ordinary
  # encrypted JSON message under the **old** session, and the new keys take
  # effect only from the next frame onwards.
  defp run_rehandshake(%__MODULE__{handshake_hash: nil} = state, _message_1) do
    {:error, :rehandshake_before_handshake, state}
  end

  defp run_rehandshake(state, message_1) do
    previous = state.noise

    case exchange_handshake(state, message_1, state.handshake_hash, :fail) do
      {:ok, session, category, record_id} ->
        # `send_json/2` still encrypts message 2 under the *old* session
        # (`state.noise` = `previous`); the new keys take effect only from the
        # next frame. If message 2 can't be produced or sent, close the freshly
        # opened session so it doesn't leak.
        with {:ok, message_2} <- Noise.write_handshake(session, @noise_msg2_payload),
             :ok <- send_json(state, Wire.encode_noise_handshake(message_2)) do
          close_noise(previous)
          touch_record(state, category, record_id)
          {:ok, swap_session(state, session, category, record_id)}
        else
          {:error, reason} ->
            close_noise(session)
            {:error, reason, state}
        end

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # Only the keys, the matched PSK (and so trust), the handshake hash and the
  # pairing counter change; connection state — the FSM, an open stream, the
  # clock filter — persists. No hellos are replayed: the server's next message
  # is `server/activate`, and until it arrives we send nothing (`rekeying`), so
  # the clock-sync loop pauses and capture frames are dropped. A `client/time`
  # burst in flight is dropped rather than timed out — the server may discard
  # an old-key message unanswered — and the activation starts a fresh one.
  #
  # Any pairing attempt or held offer ends (its consent-wait timer must not
  # fire into the re-keyed session), and so does the silent discard after our
  # own `pair/abort`: pairing messages the server sent before Noise message 1
  # have all arrived ahead of it, and after it the server may send nothing but
  # the handshake and `server/activate` (`connection.md` "Re-handshake"), so a
  # pairing message now is a protocol error. A session that drops below trust
  # `user` stops capturing at once, a line-sense capture included; its
  # `client-stream/end` waits for the activation (`end_stream/1`).
  defp swap_session(state, session, category, record_id) do
    downgrade? = state.trust == :user and trust_level(category) != :user
    state = state |> cancel_time_timer() |> drop_time_burst() |> leave_pairing()

    state = %{
      state
      | noise: session,
        handshake_hash: Noise.handshake_hash(session),
        psk_category: category,
        trust: trust_level(category),
        pairing_index: 0,
        conn: %{state.conn | rekeying: true, record_id: record_id, pairing_discard: false}
    }

    if downgrade?,
      do: state |> end_stream() |> stop_sense_capture() |> reset_signal(),
      else: state
  end

  # -- Time sync --

  # `messaging.md` "Clock synchronization": a burst of `@time_burst_size`
  # `client/time` messages, each sent once the previous one's reply arrived.
  # The first burst starts at the first activation (`ensure_time_loop/1`).
  defp new_time_sync(retry_ms), do: %{timer: nil, burst: nil, retry_ms: retry_ms}

  defp start_time_burst(state) do
    burst = %{started_ms: now_ms(), answered: 0, pending: nil, best: nil}
    send_time_request(put_in(state.time_sync.burst, burst))
  end

  defp drop_time_burst(state), do: put_in(state.time_sync.burst, nil)

  # Drop the burst and leave no tick armed: the loop is restarted by the next
  # activation (`ensure_time_loop/1`, which needs `timer: nil`) or connection.
  defp stop_time_loop(state), do: state |> cancel_time_timer() |> drop_time_burst()

  # The incumbent-liveness probe needs only an exchange in flight: a burst that
  # is running already awaits a reply, otherwise the next burst starts early
  # (the spec bounds only how far apart bursts start).
  defp probe_time(%__MODULE__{time_sync: %{burst: nil}} = state), do: start_time_burst(state)
  defp probe_time(state), do: state

  # No `client/time` may leave while a pairing exchange is live: MA's strict
  # `_receive_pairing` aborts on any interleaved non-pairing frame. The burst
  # is dropped and the `:time_tick` loop re-arms without sending, so keepalive
  # resumes automatically once `pairing` clears. The incumbent-liveness probe is
  # separately withheld while an exchange is active (see `probe_incumbent/1`) —
  # a parked challenger is instead dropped by the pairing frames the exchange
  # carries inbound — so this suppression no longer doubles as liveness
  # silencing.
  defp send_time_request(%__MODULE__{pairing: %Pairing{}} = state) do
    state |> drop_time_burst() |> schedule_time_tick(state.time_burst_ms)
  end

  # Same suppression for the post-pairing in-band re-handshake window: the swap to
  # the new session keys takes effect from the next frame, so a `client/time`
  # emitted here (e.g. from a `:time_tick` already queued when `complete_pairing`
  # cancelled the loop) would draw a `server/time` reply the source can no longer
  # decrypt, dropping the connection. `complete_pairing` cancels the timer; this
  # guard closes the queued-tick race the cancel can't.
  defp send_time_request(%__MODULE__{fsm: :awaiting_rehandshake} = state),
    do: stop_time_loop(state)

  # Nor between a re-handshake's Noise message 1 and the activation after it,
  # which starts the next burst.
  defp send_time_request(%__MODULE__{conn: %{rekeying: true}} = state),
    do: stop_time_loop(state)

  defp send_time_request(%__MODULE__{noise: nil} = state), do: stop_time_loop(state)

  defp send_time_request(state) do
    transmitted = now_us()

    case send_json(state, Wire.encode_client_time(transmitted)) do
      :ok ->
        state = cancel_time_timer(state)

        timer =
          Process.send_after(
            self(),
            {:time_reply_timeout, transmitted},
            state.time_reply_timeout_ms
          )

        time_sync = state.time_sync
        burst = %{time_sync.burst | pending: transmitted}
        %{state | time_sync: %{time_sync | burst: burst, timer: timer}}

      {:error, reason} ->
        fail(state, reason)
    end
  end

  # Only the reply to the message awaiting one counts. A late reply to a message
  # whose burst already ended, or one to nothing we sent, is ignored.
  defp handle_server_time(
         %__MODULE__{time_sync: %{burst: %{pending: transmitted} = burst}} = state,
         %{client_transmitted: transmitted} = payload
       )
       when is_integer(transmitted) do
    t4 = state.received_us

    {measurement, max_error} =
      ClockFilter.measure(transmitted, payload.server_received, payload.server_transmitted, t4)

    burst = %{
      burst
      | pending: nil,
        answered: burst.answered + 1,
        best: best_sample(burst.best, {measurement, max_error, t4})
    }

    state = cancel_time_timer(put_in(state.time_sync.burst, burst))

    if burst.answered >= @time_burst_size do
      state |> complete_time_burst() |> maybe_send_initial_state()
    else
      {:ok, send_time_request(state)}
    end
  end

  defp handle_server_time(state, _payload), do: {:ok, state}

  # The lowest `max_error` above 0 (`ClockFilter` discards the rest anyway).
  defp best_sample(best, {_measurement, max_error, _t4}) when max_error <= 0, do: best

  defp best_sample({_measurement, best_error, _t4} = best, {_, max_error, _})
       when best_error <= max_error,
       do: best

  defp best_sample(_best, sample), do: sample

  # A valid burst: feed its best measurement and schedule the next burst one
  # interval after this one started.
  defp complete_time_burst(%__MODULE__{time_sync: %{burst: burst} = time_sync} = state) do
    filter =
      case burst.best do
        {measurement, max_error, t4} ->
          ClockFilter.update_measurement(state.filter, measurement, max_error, t4)

        nil ->
          Logger.debug(
            "Audio.Input.Source #{inspect(state.key)} client/time burst had no sample " <>
              "with max_error above 0; it fed the clock filter nothing"
          )

          state.filter
      end

    time_sync = %{time_sync | burst: nil, retry_ms: state.time_reply_timeout_ms}

    %{state | filter: filter, time_sync: time_sync}
    |> schedule_next_burst(burst.started_ms, state.time_burst_ms)
  end

  # A reply timed out: the burst ends there and feeds the filter nothing. The
  # next one starts after the retry delay if that is sooner than its schedule.
  defp abandon_time_burst(%__MODULE__{time_sync: %{burst: burst, retry_ms: retry}} = state) do
    Logger.debug(
      "Audio.Input.Source #{inspect(state.key)} client/time #{burst.answered + 1}/" <>
        "#{@time_burst_size} got no reply; burst dropped"
    )

    time_sync = %{state.time_sync | burst: nil, retry_ms: min(2 * retry, state.time_burst_ms)}

    %{state | time_sync: time_sync}
    |> schedule_next_burst(burst.started_ms, retry)
  end

  defp schedule_next_burst(state, started_ms, max_delay) do
    due_in = started_ms + state.time_burst_ms - now_ms()
    schedule_time_tick(state, due_in |> max(0) |> min(max_delay))
  end

  # `messaging.md` "Clock synchronization": an active source sends its initial
  # `client/state` only once the time filter's `count` is at least 1. It also
  # waits for a decided signal (see "Signal" in the moduledoc), and, like
  # everything else, for a re-key window to end.
  defp maybe_send_initial_state(%{fsm: :syncing, conn: %{rekeying: false}} = state) do
    signal = reported_signal(state)

    if ClockFilter.count(state.filter) >= 1 and not is_nil(signal) do
      case send_json(state, client_state(signal)) do
        :ok ->
          state = cancel_signal_settle(%{state | fsm: :ready})
          {:ok, put_in(state.sense.sent, signal)}

        {:error, reason} ->
          {:error, reason, state}
      end
    else
      {:ok, state}
    end
  end

  defp maybe_send_initial_state(state), do: {:ok, state}

  # -- Signal --

  # What `client/state` reports: `present` without sensing, otherwise the
  # verdict (`nil` while undecided).
  defp reported_signal(%__MODULE__{sense: %{enabled: false}}), do: :present
  defp reported_signal(%__MODULE__{sense: %{verdict: verdict}}), do: verdict

  # Brings the owner and the server up to date with the reported signal. On
  # the wire: before the initial state, that state if it is due; after it, a
  # `client/state` when the signal differs from the one last sent, never while
  # re-keying (the activation that ends the window gets here again).
  defp settle_signal(state) do
    case state |> notify_signal() |> sync_signal() do
      {:ok, state} -> state
      {:error, reason, state} -> fail(state, reason)
    end
  end

  defp sync_signal(%__MODULE__{fsm: :syncing} = state), do: maybe_send_initial_state(state)

  defp sync_signal(%__MODULE__{fsm: fsm, conn: %{rekeying: false}, sense: %{sent: sent}} = state)
       when fsm in [:ready, :streaming, :degraded] and not is_nil(sent) do
    signal = reported_signal(state)

    if is_nil(signal) or signal == sent do
      {:ok, state}
    else
      case send_json(state, client_state(signal)) do
        :ok -> {:ok, put_in(state.sense.sent, signal)}
        {:error, reason} -> {:error, reason, state}
      end
    end
  end

  defp sync_signal(state), do: {:ok, state}

  # The owner sees the reported signal while the role is active at trust
  # `user`, `:unknown` otherwise, and hears only of changes. A re-key below
  # trust `user` leaves the FSM active until the activation that ends the
  # window, so the FSM alone does not say the role is live.
  defp notify_signal(state) do
    signal = owner_signal(state)

    if signal == state.sense.notified do
      state
    else
      notify(state, {:signal, signal})
      put_in(state.sense.notified, signal)
    end
  end

  defp owner_signal(%__MODULE__{fsm: fsm, trust: :user} = state) when fsm in @active_states,
    do: reported_signal(state) || :unknown

  defp owner_signal(_state), do: :unknown

  # Nothing sent, nothing decided: the start of an activation, or the end of
  # one.
  defp reset_signal(state) do
    state = cancel_signal_settle(state)
    sense = state.sense
    detector = sense.detector && LineSense.reset(sense.detector)
    %{state | sense: %{sense | detector: detector, verdict: nil, sent: nil}}
  end

  # The capture is gone or could not start: the detector starts over and,
  # until a capture decides again, the input has nothing to offer.
  defp sense_lost(%__MODULE__{sense: %{detector: nil}} = state), do: state

  defp sense_lost(%__MODULE__{sense: sense} = state) do
    %{state | sense: %{sense | detector: LineSense.reset(sense.detector), verdict: :absent}}
  end

  defp arm_signal_settle(
         %__MODULE__{fsm: :syncing, sense: %{detector: detector, settle: nil}} = state
       )
       when not is_nil(detector) do
    {gen, state} = next_timer_gen(state)
    timer = state.sense.send_after.(self(), {:signal_settle_timeout, gen}, @signal_settle_ms)
    put_in(state.sense.settle, {timer, gen})
  end

  defp arm_signal_settle(state), do: state

  defp cancel_signal_settle(%__MODULE__{sense: %{settle: nil}} = state), do: state

  defp cancel_signal_settle(%__MODULE__{sense: %{settle: {timer, _gen}}} = state) do
    _ = Process.cancel_timer(timer)
    put_in(state.sense.settle, nil)
  end

  # The detector follows the setting: built undecided when sensing is turned
  # on (the verdict is undecided too, so the wire keeps the value last sent
  # until it decides while the owner sees `:unknown`), dropped when it is
  # turned off, and re-thresholded in place otherwise.
  defp apply_detector_toggle(state, true, true) do
    detector = LineSense.set_threshold_dbfs(state.sense.detector, state.sense.threshold_dbfs)
    put_in(state.sense.detector, detector)
  end

  defp apply_detector_toggle(state, false, true) do
    sense = state.sense
    sense = %{sense | detector: new_detector(sense), verdict: nil}
    arm_signal_settle(%{state | sense: sense})
  end

  defp apply_detector_toggle(state, true, false) do
    state = cancel_signal_settle(state)
    %{state | sense: %{state.sense | detector: nil, verdict: nil}}
  end

  defp apply_detector_toggle(state, false, false), do: state

  defp new_detector(%{threshold_dbfs: threshold, detector_opts: opts}),
    do: LineSense.new(Keyword.put(opts, :threshold_dbfs, threshold))

  # Start the clock-sync loop if it is not already running.
  defp ensure_time_loop(%__MODULE__{time_sync: %{timer: nil}} = state),
    do: schedule_time_tick(state, 0)

  defp ensure_time_loop(state), do: state

  defp schedule_time_tick(state, delay) do
    state = cancel_time_timer(state)
    put_in(state.time_sync.timer, Process.send_after(self(), :time_tick, delay))
  end

  # The timer is either the next burst's `:time_tick` or the pending message's
  # `{:time_reply_timeout, transmitted}`, which carries its message so a stale
  # one is ignored.
  defp cancel_time_timer(%__MODULE__{time_sync: %{timer: nil}} = state), do: state

  defp cancel_time_timer(%__MODULE__{time_sync: %{timer: timer}} = state) do
    _ = Process.cancel_timer(timer)

    # A tick that fired before the cancel is already queued; drop it so it
    # isn't handled as the next one (an early or post-stop time request).
    receive do
      :time_tick -> :ok
    after
      0 -> :ok
    end

    put_in(state.time_sync.timer, nil)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp now_us, do: System.monotonic_time(:microsecond)

  # -- Streaming --

  # `roles/source/v1.md` "Source command semantics". A `start` authorizes at
  # most one opening: one arriving while a start is pending or the stream is
  # open has no effect, and one we cannot serve is declined.
  defp handle_source_command(state, %{command: :start}) do
    cond do
      # `connection.md` "Re-handshake": after Noise message 1 the server starts
      # no new application message but `server/activate`, and we may send
      # nothing but the handshake, so neither open nor decline. The activation
      # that ends the window replaces the activities; a start still wanted
      # needs a new command after it.
      state.conn.rekeying ->
        ignore_start(state, "a re-handshake is in progress", :warning)

      :playback not in state.conn.activities ->
        ignore_start(state, "playback is not among the activities", :debug)

      # The server MUST NOT start before it has our initial `client/state`, so
      # this is a non-conforming server; nothing is remembered for later.
      state.fsm == :syncing ->
        ignore_start(state, "the initial client/state has not been sent", :warning)

      state.start_requested ->
        {:ok, state}

      state.fsm == :degraded ->
        decline_start(state, :capture_unavailable)

      state.conn.source_codecs == nil ->
        decline_start(state, :source_role_not_supported)

      @codec not in state.conn.source_codecs ->
        decline_start(state, {:codec_not_offered, @codec, state.conn.source_codecs})

      true ->
        maybe_start_streaming(%{state | start_requested: true})
    end
  end

  # Our one format (pcm, 48 kHz, 16-bit, stereo) is within the set every
  # server MUST accept, so the spec's answer — announce a format from that set
  # on the next start — is what we already do: handle it as a stop, and say so.
  defp handle_source_command(state, %{command: :stop, unsupported_format: true}) do
    Logger.warning(
      "Audio.Input.Source #{inspect(state.key)} server rejected the #{@codec} " <>
        "#{@sample_rate}/#{@bit_depth}/#{@channels} input format"
    )

    notify(state, {:error, :unsupported_format})
    {:ok, end_stream(state)}
  end

  defp handle_source_command(state, %{command: :stop}) do
    {:ok, end_stream(state)}
  end

  defp handle_source_command(state, nil), do: {:ok, state}

  # `set_name` is not in our `supported_commands`, and unknown commands are
  # ignored too (`roles/source/v1.md`).
  defp handle_source_command(state, %{command: command}) do
    Logger.debug(
      "Audio.Input.Source #{inspect(state.key)} ignoring source command #{inspect(command)}"
    )

    {:ok, state}
  end

  # A previous capture is still shutting down (async stop). Opening `arecord`
  # now would race it on the same ALSA device (EBUSY). Defer: the
  # `{:EXIT, stopping_capture}` handler re-runs this once the old process is
  # gone, and `start_requested` carries the pending intent across the wait.
  defp maybe_start_streaming(%{stopping_capture: pid} = state) when is_pid(pid) do
    {:ok, state}
  end

  # Likewise held while re-keying, when neither `client-stream/start` nor a
  # decline may go out; the activation ending the window re-runs this.
  defp maybe_start_streaming(%{conn: %{rekeying: true}} = state), do: {:ok, state}

  # A line-sense capture is already running: the stream opens on it at once,
  # with no spawn and so no gap, but its audio starts at the capture's sync
  # reply: frames it read before are not the stream's. `client-stream/start`
  # does not wait for the reply; only the frames do.
  defp maybe_start_streaming(%{fsm: :ready, start_requested: true, capture: pid} = state)
       when is_pid(pid) do
    ref = make_ref()
    :ok = Capture.sync(pid, ref)
    open_stream(put_in(state.sense.sync_ref, ref))
  end

  defp maybe_start_streaming(%{fsm: :ready, start_requested: true} = state) do
    case start_capture(state) do
      {:ok, state} -> open_stream(state)
      {:retrying, state} -> decline_start(state, :capture_unavailable)
      {:degraded, state} -> decline_start(state, :capture_unavailable)
    end
  end

  defp maybe_start_streaming(state), do: {:ok, state}

  defp ignore_start(state, why, level) do
    Logger.log(level, "Audio.Input.Source #{inspect(state.key)} ignoring start: #{why}")
    {:ok, state}
  end

  # `roles/source/v1.md`: a client declines a pending start by clearing the
  # authorization and sending `client-stream/end` without opening a stream, so
  # the server is not left waiting on it.
  defp decline_start(state, why) do
    Logger.warning(
      "Audio.Input.Source #{inspect(state.key)} declining start: #{truncate_reason(why)}"
    )

    case send_json(state, Wire.encode_client_stream_end()) do
      :ok -> {:ok, %{state | start_requested: false}}
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp open_stream(state) do
    case send_json(state, stream_start_message()) do
      :ok ->
        notify(state, :streaming)
        {:ok, %{state | fsm: :streaming}}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp stream_start_message do
    Wire.encode_client_stream_start(%{
      codec: @codec,
      channels: @channels,
      sample_rate: @sample_rate,
      bit_depth: @bit_depth,
      codec_header: nil
    })
  end

  # The stream's own capture. With sensing on, a spawn failure is a line-sense
  # failure like any other: it counts toward the streak and the start is
  # declined, but the FSM stays `:ready` with the respawn armed (one already
  # pending keeps its time), so a later start or the respawn can recover.
  # Otherwise it is reported every time and parks the FSM in `:degraded`,
  # where every start is declined. A missing binary always degrades.
  defp start_capture(state) do
    case spawn_capture(state) do
      {:ok, state} ->
        {:ok, state}

      {:error, {:spawn_failed, reason}, %__MODULE__{sense: %{enabled: true}} = state} ->
        state =
          report_capture_failure(
            state,
            :error,
            "could not start capture: #{inspect(reason)}",
            {:capture_failed, reason}
          )

        state = if state.sense.respawn, do: state, else: arm_capture_respawn(state)
        {:retrying, sense_lost(state)}

      {:error, {:spawn_failed, reason}, state} ->
        Logger.error(
          "Audio.Input.Source #{inspect(state.key)} could not start capture: #{inspect(reason)}"
        )

        notify(state, {:error, {:capture_failed, reason}})
        {:degraded, degrade(state, :spawn_failed)}

      {:error, why, state} ->
        {:degraded, state |> degrade(why) |> sense_lost()}
    end
  end

  defp degrade(state, why), do: %{state | fsm: :degraded, conn: %{state.conn | degraded_by: why}}

  # Defense in depth: capture opens the card's live audio, so it must never run
  # below trust `user`. Activation is already trust-gated (B1), so this should
  # be unreachable — but no FSM edge may reach `arecord` from an untrusted
  # session, the line-sense capture's included.
  defp spawn_capture(%__MODULE__{trust: trust} = state) when trust != :user do
    Logger.error(
      "Audio.Input.Source #{inspect(state.key)} refusing to capture at trust #{inspect(trust)}"
    )

    notify(state, {:error, {:capture_requires_trust, trust}})
    {:error, :untrusted, state}
  end

  defp spawn_capture(state) do
    peak = state.sense.enabled

    opts =
      state.capture_opts
      |> Keyword.put(:alsa_device, state.alsa_device)
      |> Keyword.put(:subscriber, self())
      |> Keyword.put(:peak, peak)

    case Capture.start_link(opts) do
      {:ok, pid} ->
        # `Capture` stamps frames on the same monotonic basis the clock filter
        # uses (`System.monotonic_time/1`), so frames feed `server_time/2`
        # directly — no realtime→monotonic conversion.
        state = cancel_capture_respawn(state)
        sense = %{state.sense | peak: peak, frames: 0, sync_ref: nil}
        {:ok, %{state | capture: pid, sense: sense}}

      {:error, {:binary_missing, path}} ->
        notify(state, {:capture_missing, path})
        {:error, :binary_missing, state}

      {:error, reason} ->
        {:error, {:spawn_failed, reason}, state}
    end
  end

  # Start the line-sense capture if it is due: sensing on, the role active and
  # idle, no capture running or still releasing the device (its `{:EXIT, _}`
  # re-runs this), no respawn backoff pending (its timer re-runs this), and not
  # inside a re-handshake window (the activation that ends it re-runs this).
  # A missing binary is not retried (the next activation tries again); any
  # other spawn failure is, after the backoff, and counts toward the streak.
  defp ensure_sense_capture(
         %__MODULE__{
           sense: %{enabled: true, respawn: nil},
           capture: nil,
           stopping_capture: nil,
           conn: %{rekeying: false},
           fsm: fsm
         } = state
       )
       when fsm in [:syncing, :ready] do
    case spawn_capture(state) do
      {:ok, state} ->
        state

      {:error, {:spawn_failed, reason}, state} ->
        state
        |> report_capture_failure(
          :error,
          "could not start the line-sense capture: #{inspect(reason)}",
          {:capture_failed, reason}
        )
        |> arm_capture_respawn()
        |> sense_lost()

      {:error, _why, state} ->
        sense_lost(state)
    end
  end

  defp ensure_sense_capture(state), do: state

  # One line-sense failure streak (see "Line-sense capture" in the moduledoc)
  # is reported once: the first failure is logged at `level` and sent to the
  # owner, and the rest are logged at debug.
  defp report_capture_failure(%__MODULE__{sense: %{failing: true}} = state, _level, what, _e) do
    Logger.debug("Audio.Input.Source #{inspect(state.key)} #{what} (still failing)")
    state
  end

  defp report_capture_failure(state, level, what, event) do
    Logger.log(level, "Audio.Input.Source #{inspect(state.key)} #{what}")
    notify(state, {:error, event})
    mark_failing(state)
  end

  # Only a line-sense capture is respawned, so only with sensing on does a
  # failure start a streak.
  defp mark_failing(%__MODULE__{sense: %{enabled: true}} = state),
    do: put_in(state.sense.failing, true)

  defp mark_failing(state), do: state

  # Losing the stream's audio is reported every time; it also starts (or
  # continues) the failure streak of the line-sense respawns that follow.
  # Outside a stream only a line-sense capture runs; losing it stops no audio
  # anyone is listening to, so it is respawned, and reported once per streak.
  defp lose_capture(%__MODULE__{fsm: :streaming} = state, what, event) do
    Logger.warning("Audio.Input.Source #{inspect(state.key)} capture #{what}")
    notify(state, {:error, event})
    state |> mark_failing() |> capture_lost()
  end

  defp lose_capture(state, what, event) do
    state
    |> report_capture_failure(:warning, "line-sense capture #{what}", event)
    |> capture_lost()
  end

  # An exit reason can carry arbitrary terms (a crashed process's state, audio
  # included); only its atom or exception module is reported.
  defp exit_kind(reason) when is_atom(reason), do: reason
  defp exit_kind({%{__exception__: true, __struct__: module}, _stack}), do: module
  defp exit_kind({reason, _detail}) when is_atom(reason), do: reason
  defp exit_kind(_reason), do: :abnormal

  # The current capture is gone (it exited, or crashed). A stream it fed ends;
  # with sensing on, a replacement is due after the backoff, and until it
  # decides the signal is `absent`.
  defp capture_lost(state) do
    %{state | capture: nil, sense: %{state.sense | sync_ref: nil}}
    |> end_stream()
    |> arm_capture_respawn()
    |> sense_lost()
  end

  defp arm_capture_respawn(%__MODULE__{sense: %{enabled: true} = sense, fsm: fsm} = state)
       when fsm in [:syncing, :ready] do
    delay = sense.backoff_ms
    state = cancel_capture_respawn(state)
    {gen, state} = next_timer_gen(state)
    timer = sense.send_after.(self(), {:capture_respawn, gen}, delay)

    Logger.debug(
      "Audio.Input.Source #{inspect(state.key)} restarting the line-sense capture in #{delay} ms"
    )

    %{
      state
      | sense: %{
          state.sense
          | respawn: {timer, gen},
            backoff_ms: min(delay * 2, @capture_respawn_max_ms)
        }
    }
  end

  defp arm_capture_respawn(state), do: state

  defp cancel_capture_respawn(%__MODULE__{sense: %{respawn: nil}} = state), do: state

  defp cancel_capture_respawn(%__MODULE__{sense: %{respawn: {timer, _gen}}} = state) do
    _ = Process.cancel_timer(timer)
    put_in(state.sense.respawn, nil)
  end

  # Leaving the active session (or turning sensing off while idle): stop the
  # capture, drop any pending respawn and end any failure streak, so the next
  # session's backoff and reporting start afresh.
  defp stop_sense_capture(state), do: state |> end_sense_streak() |> stop_capture()

  defp end_sense_streak(state) do
    state = cancel_capture_respawn(state)
    %{state | sense: %{state.sense | backoff_ms: @capture_respawn_ms, failing: false}}
  end

  # See "Line-sense capture" in the moduledoc. A threshold-only change has no
  # effect on the capture. Turned off mid-stream, the stream keeps its capture
  # but the streak still ends: a later enable starts afresh.
  defp apply_sense_toggle(state, enabled, enabled), do: state

  defp apply_sense_toggle(%__MODULE__{fsm: :streaming} = state, _was, false),
    do: end_sense_streak(state)

  defp apply_sense_toggle(state, _was, false), do: stop_sense_capture(state)

  # Degraded by a spawn failure without sensing, the source rejoins the
  # line-sense retry path: back to `:ready` (the state it degraded from) and
  # a spawn attempt now. A missing binary stays degraded.
  defp apply_sense_toggle(
         %__MODULE__{fsm: :degraded, conn: %{degraded_by: :spawn_failed} = conn} = state,
         _was,
         true
       ),
       do: ensure_sense_capture(%{state | fsm: :ready, conn: %{conn | degraded_by: nil}})

  # Degraded otherwise (a missing binary, or below trust `user`), no capture
  # can start until the next activation: the input has nothing to offer.
  defp apply_sense_toggle(%__MODULE__{fsm: :degraded} = state, _was, true),
    do: sense_lost(state)

  defp apply_sense_toggle(state, _was, true), do: ensure_sense_capture(state)

  defp new_sense(%{enabled: enabled, threshold_dbfs: threshold}, send_after, detector_opts)
       when is_boolean(enabled) and is_integer(threshold) and threshold <= 0 and
              is_function(send_after, 3) and is_list(detector_opts) do
    sense = %{
      enabled: enabled,
      threshold_dbfs: threshold,
      peak: false,
      frames: 0,
      respawn: nil,
      backoff_ms: @capture_respawn_ms,
      failing: false,
      sync_ref: nil,
      send_after: send_after,
      detector_opts: detector_opts,
      detector: nil,
      verdict: nil,
      sent: nil,
      settle: nil,
      notified: :unknown
    }

    if enabled, do: %{sense | detector: new_detector(sense)}, else: sense
  end

  # `source@v1` was removed from `active_roles` mid-session. End any open stream
  # (reusing the async `stop_capture` path — never a synchronous stop from a
  # handler) and rewind to `:awaiting_activate` while holding the connection, so
  # a later `server/activate` re-activates without a reconnect. `end_stream/1`
  # emits `client-stream/end` + `:stopped` only when a stream was actually open.
  # Trust and the Noise session are kept — and so are the `client/time` loop and
  # the clock filter: time sync is connection-level, so it must keep running
  # here both to hold the connection and to leave the filter's measurements in
  # place, so a re-activation sends its `client/state` at once (the filter
  # resets only at teardown; a re-handshake just pauses the loop). A line-sense
  # capture stops with the role.
  defp deactivate_source(state) do
    Logger.info(
      "Audio.Input.Source #{inspect(state.key)} source@v1 role removed mid-session; deactivating"
    )

    state = state |> end_stream() |> reset_signal()
    stop_sense_capture(%{state | fsm: :awaiting_activate, conn: %{state.conn | degraded_by: nil}})
  end

  # Clears any pending start authorization and closes an open stream if there
  # is one; a no-op otherwise, so both a redundant `stop` command and a capture
  # crash land here safely. After the `client-stream/end` only a new `start`
  # may reopen the stream. While re-keying nothing but the handshake may go
  # out, so the `client-stream/end` is held until the activation that follows.
  defp end_stream(%{fsm: :streaming} = state) do
    state = release_capture(%{state | start_requested: false})

    state =
      if state.conn.rekeying do
        put_in(state.conn.stream_end_pending, true)
      else
        _ = send_json(state, Wire.encode_client_stream_end())
        state
      end

    notify(state, :stopped)
    %{state | fsm: :ready, sense: %{state.sense | sync_ref: nil}}
  end

  defp end_stream(state), do: release_capture(%{state | start_requested: false})

  # The capture outlives the stream while sensing is on. One started without
  # `peak` (sensing turned on mid-stream) cannot switch, so it is replaced: the
  # `{:EXIT, _}` of the stop starts the line-sense capture.
  defp release_capture(%__MODULE__{sense: %{enabled: true, peak: true}} = state), do: state
  defp release_capture(state), do: stop_capture(state)

  defp stop_capture(%__MODULE__{capture: nil} = state), do: state

  # Stop asynchronously: a synchronous `GenServer.stop(pid, :normal, 2_000)`
  # here would block the FSM inside a `handle_info` for up to the shutdown
  # timeout, stalling a racing new handshake or `stop`/`start`. `Capture` is
  # linked and we trap exits, so its eventual normal exit arrives as an
  # `{:EXIT, pid, _}` message.
  #
  # We remember it as `stopping_capture` so a following `start` does NOT open a
  # second `arecord` on the still-held device (real ALSA rejects that as
  # EBUSY, and late frames from the old capture would bleed into the new
  # stream). A deferred start waits for this pid's `{:EXIT, _}` — see the
  # `maybe_start_streaming/1` guard and the matching `handle_info`. The
  # invariant `capture` is nil while `stopping_capture` is set keeps a new
  # capture from ever starting before the old one is gone, so there is exactly
  # one to track.
  defp stop_capture(%__MODULE__{capture: pid} = state) do
    Task.Supervisor.start_child(UniversalProxy.TaskSupervisor, fn ->
      stop_capture_process(pid, 2_000)
    end)

    %{state | capture: nil, stopping_capture: pid}
  end

  # Runs in the async stop task. The capture may exit on its own between the
  # alive? check and the stop (it is linked to this Source) — that is the
  # outcome we want, so the already-gone exits are fine. A stop that times
  # out leaves the capture alive and `stopping_capture` set, blocking every
  # later start: log it and kill the capture, so its `{:EXIT, _}` still
  # reaches the Source and the deferred start proceeds. Any other exit
  # propagates and crashes the task (logged by the Task.Supervisor).
  @doc false
  @spec stop_capture_process(pid(), timeout()) :: :ok
  def stop_capture_process(pid, timeout) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, timeout)
    :ok
  catch
    :exit, reason when reason in [:noproc, :normal, :shutdown] ->
      :ok

    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
      :ok

    :exit, {{:shutdown, _}, _} ->
      :ok

    :exit, reason when reason == :timeout or (is_tuple(reason) and elem(reason, 0) == :timeout) ->
      Logger.warning(
        "Audio.Input.Source capture #{inspect(pid)} did not stop within #{timeout}ms; killing it"
      )

      Process.exit(pid, :kill)
      :ok
  end

  # -- Connection teardown --

  defp fail(state, reason) do
    Logger.warning(
      "Audio.Input.Source #{inspect(state.key)} connection failed: #{truncate_reason(reason)}"
    )

    notify(state, {:error, reason})
    state = teardown_connection(state, :protocol_error)
    notify(state, :disconnected)
    state
  end

  defp teardown_connection(state, reason) do
    state =
      state
      |> stop_sense_capture()
      |> reset_signal()
      |> cancel_time_timer()
      |> discard_pairing()
      |> cancel_consent_wait_timer()
      |> cancel_liveness_timer()
      |> cancel_bring_up_timer()
      |> drop_parked()

    if state.socket_monitor, do: Process.demonitor(state.socket_monitor, [:flush])
    if state.socket, do: send(state.socket, {:sendspin_ws_close, reason})
    close_noise(state.noise)

    # The operator's pairing consent window (`pairing_window`) deliberately
    # survives a teardown: a transient reconnect inside the 5-minute window
    # shouldn't force the operator to click "allow pairing" again.
    %{
      state
      | socket: nil,
        socket_monitor: nil,
        noise: nil,
        psk_category: nil,
        trust: :none,
        client_init: nil,
        server_init: nil,
        server_id: nil,
        remote_static: nil,
        handshake_hash: nil,
        pairing_index: 0,
        conn: @conn_defaults,
        last_pairing_params: nil,
        frames_dropped: 0,
        fsm: :listening,
        reassembler: Wire.Reassembler.new(),
        # A fresh connection means a fresh server clock and a fresh local
        # basis; the filter must not carry an offset across it.
        filter: ClockFilter.reset(state.filter),
        time_sync: new_time_sync(state.time_reply_timeout_ms),
        received_us: nil,
        start_requested: false
    }
    |> notify_signal()
  end

  defp close_noise(nil), do: :ok

  # The rescue is required: decibel 1.0 raises `Decibel.SessionError` on an
  # already-closed session, and several teardown paths here can reach the same
  # session twice (a re-handshake retiring `previous`, then terminate/2).
  defp close_noise(session) do
    Noise.close(session)
  rescue
    _ -> :ok
  end

  # -- Websocket plumbing --

  defp send_json(state, json_text) do
    case Noise.encrypt(state.noise, Wire.wrap_json(json_text)) do
      {:ok, ciphertext} ->
        push(state, {:binary, ciphertext})
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp push(%__MODULE__{socket: nil}, _frame), do: :ok

  defp push(%__MODULE__{socket: pid}, frame) do
    send(pid, {:sendspin_ws_push, [frame]})
    :ok
  end

  defp notify(%__MODULE__{owner: owner, key: key}, event) do
    send(owner, {:source_event, key, event})
    :ok
  end

  # -- Helpers --

  # `client_id`/`server_id` must be exactly 43 base64url characters decoding
  # to exactly 32 raw bytes — both checks, per aiosendspin's `_peer_pub_bytes`.
  defp decode_public_key(text) when byte_size(text) == 43 do
    case Base.url_decode64(text, padding: false) do
      {:ok, <<key::binary-size(32)>>} -> {:ok, key}
      _other -> {:error, {:invalid_public_key, text}}
    end
  end

  defp decode_public_key(text) when is_binary(text),
    do: {:error, {:invalid_public_key, truncate_text(text)}}

  # `server_id` and peer-chosen reasons are unbounded attacker input; bound
  # them before they reach the log so a peer can't flood RingLogger.
  defp truncate_reason(reason), do: reason |> inspect() |> truncate_text()

  # Slices by codepoints (values here come from JSON, i.e. valid UTF-8) so the
  # truncated string stays a valid binary for the logger.
  defp truncate_text(text) when is_binary(text) and byte_size(text) > @log_reason_max,
    do: String.slice(text, 0, @log_reason_max) <> "…"

  defp truncate_text(text), do: text

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)

  # Every client offers the Pairing PSK method; beside it, the dynamic pairing
  # code in `digits` form, which we show on the Audio tab (the operator types it
  # into MA).
  defp default_pair_methods do
    %{pairing_psk: %{}, dynamic_pairing_code: %{out_channels: ["display"], formats: ["digits"]}}
  end

  # Same four fields the C++ player reports, sourced the same way, so both
  # roles of one device present identically in MA.
  defp default_device_info do
    %{
      product_name: DeviceInfo.node_name() || "universal_proxy",
      manufacturer: "Universal Proxy",
      software_version: to_string(Application.spec(:universal_proxy, :vsn))
    }
    |> put_mac_address(DeviceInfo.mac_address())
  end

  defp put_mac_address(info, mac) when is_binary(mac), do: Map.put(info, :mac_address, mac)
  defp put_mac_address(info, _mac), do: info
end
