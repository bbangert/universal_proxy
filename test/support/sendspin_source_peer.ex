defmodule UniversalProxy.SendspinSourcePeer do
  @moduledoc """
  A scripted Music-Assistant-side peer for `UniversalProxy.Audio.Input.Source`.

  Dials the source's own websocket listener (MA connects *in* — see the
  ground-truth doc §2/§5), then drives the server half of the protocol:
  `server/init` + Noise message 1 as the **initiator**, `server/hello`,
  `server/activate`, `server/time` replies and `server/command`.

  Two independence properties are deliberate, mirroring
  `UniversalProxy.SendspinPairingServer`:

    * the Noise initiator is `Decibel` driven directly, not our
      `Sendspin.Noise` responder wrapper, so a round trip exercises both
      halves rather than one implementation talking to itself;
    * the websocket client is `mint_web_socket` in **passive** mode, so the
      test process's mailbox stays free for the `{:source_event, ...}`
      notifications the source sends it.

  The peer keeps a server clock that is deliberately far away from the
  client's (`:clock_offset_us`), so a test can prove that audio-frame
  timestamps really were mapped through the clock filter rather than passed
  through unchanged.

  ## Pumping

  `client/time` messages arrive in bursts once the source is active — each
  only after the previous one's reply, `burst_size/0` to a burst — and audio
  frames arrive continuously once it is streaming. Every `await_*` helper
  therefore *pumps*: it answers `client/time` at once (counting it in
  `:time_exchanges`), so a burst completes, stashes audio frames in `:audio`
  and other messages in `:messages`, and returns only when the message it was
  waiting for arrives. `serve_time!/3` is the exception — it waits for
  `client/time` itself so a test can drive the filter deliberately — and
  `await_unanswered_time!/2` withholds a reply (`answer_time!/2` sends it
  late, `inject_time_reply!/4` with a chosen receive time). Because pumping
  never flags a frame it did not wait for, a test that cares uses
  `barrier!/3` and then `take_stray/1` or `assert_no_stray!/2`.
  """

  import ExUnit.Assertions

  alias UniversalProxy.Sendspin.Noise
  alias UniversalProxy.Sendspin.Pairing
  alias UniversalProxy.Sendspin.Wire
  alias UniversalProxy.SendspinPairingServer, as: PairingServer

  @default_timeout 5_000

  # `client/time` messages per burst (`Audio.Input.Source`'s `@time_burst_size`).
  @burst_size 8

  @doc "`client/time` messages per valid burst; each feeds the filter once."
  def burst_size, do: @burst_size

  # One fixed server identity by default, so a test can persist a pairing
  # record bound to it (`default_server_id/0`) before the peer connects.
  @default_server_keypair :crypto.generate_key(:ecdh, :x25519)

  @doc "The server static keypair `connect!/2` uses unless given `:server_keypair`."
  def default_server_keypair, do: @default_server_keypair

  @doc "The `server_id` of `default_server_keypair/0`."
  def default_server_id do
    {pub, _priv} = @default_server_keypair
    Base.url_encode64(pub, padding: false)
  end

  defstruct [
    :conn,
    :ref,
    :websocket,
    :noise,
    :handshake_hash,
    :server_keypair,
    :server_id,
    :client_id,
    :psk,
    :psk_id,
    :psk_category,
    :suite,
    :pairing,
    # Pairing `server/activate`s sent since the last (re-)handshake: the
    # server's own count, which `client/pair-init` must match.
    pairing_index: 0,
    clock_offset_us: 0,
    frames: [],
    audio: [],
    messages: [],
    time_exchanges: 0
  ]

  @doc """
  Open a websocket to `port` and perform the HTTP upgrade only.

  Options:

    * `:path` — defaults to `UniversalProxy.Audio.Input.Source.default_path/0`.
    * `:server_keypair` — X25519 `{pub, priv}`; `default_server_keypair/0`
      when absent.
    * `:psk` — the PSK to hand the Noise session; defaults to the Sentinel PSK.
    * `:psk_id` — the id advertised in Noise message 1; defaults to the id of
      `:psk`.
    * `:psk_category` — the category advertised beside it: `:sentinel` for
      the Sentinel PSK and `:long_term` for anything else unless given.
    * `:clock_offset_us` — server clock minus client clock, in µs.
  """
  def connect!(port, opts \\ []) do
    path = Keyword.get(opts, :path, UniversalProxy.Audio.Input.Source.default_path())
    psk = Keyword.get(opts, :psk, Noise.sentinel_psk())
    server_keypair = Keyword.get(opts, :server_keypair, @default_server_keypair)
    {server_pub, _priv} = server_keypair

    {:ok, conn} =
      Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])

    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, [])
    {conn, status, headers, early} = await_upgrade(conn, ref, %{})
    {:ok, conn, websocket} = Mint.WebSocket.new(conn, ref, status, headers, mode: :passive)

    # The Source pushes `client/init` the moment the socket opens, so under load
    # the first frame can share a TCP read with the 101 response.
    {websocket, early_frames} =
      case early do
        <<>> ->
          {websocket, []}

        data ->
          {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, data)
          {websocket, frames}
      end

    %__MODULE__{
      conn: conn,
      ref: ref,
      websocket: websocket,
      frames: early_frames,
      server_keypair: server_keypair,
      server_id: Base.url_encode64(server_pub, padding: false),
      psk: psk,
      psk_id: Keyword.get_lazy(opts, :psk_id, fn -> Pairing.psk_id_for(psk) end),
      psk_category: Keyword.get_lazy(opts, :psk_category, fn -> default_category(psk) end),
      clock_offset_us: Keyword.get(opts, :clock_offset_us, 0)
    }
  end

  @doc """
  Run the cleartext exchange and the Noise handshake, leaving the peer in
  transport mode.

  Asserts the client half along the way: `client/init` first (even though the
  client accepted rather than opened the socket), protocol version 1, and a
  Noise message 2 whose inner payload is the literal `{}`.
  """
  def handshake!(peer, timeout \\ @default_timeout) do
    {client_init, peer} = expect_text!(peer, timeout)

    assert {:ok, %{client_id: client_id, version: 1, suite: suite}} =
             Wire.decode_client_init(client_init)

    assert byte_size(client_id) == 43
    {:ok, client_pub} = Base.url_decode64(client_id, padding: false)

    server_init = Wire.encode_server_init(peer.server_id, 1)
    peer = send_ws!(peer, {:text, server_init})

    {:ok, protocol} = Noise.protocol_name(suite)

    noise =
      Decibel.new(protocol, :ini, %{
        s: peer.server_keypair,
        rs: client_pub,
        psks: [peer.psk],
        prologue: client_init <> server_init
      })

    message_1 =
      noise
      |> Decibel.handshake_encrypt(Wire.encode_noise_msg1_payload(peer.psk_id, peer.psk_category))
      |> IO.iodata_to_binary()

    peer = send_ws!(peer, {:text, Wire.encode_noise_handshake(message_1)})

    {text, peer} = expect_text!(peer, timeout)
    assert {:ok, message_2} = Wire.decode_noise_handshake(text)
    assert IO.iodata_to_binary(Decibel.handshake_decrypt(noise, message_2)) == "{}"

    %{
      peer
      | noise: noise,
        handshake_hash: Decibel.handshake_hash(noise),
        suite: suite,
        client_id: client_id,
        pairing_index: 0
    }
  end

  @doc """
  Re-run the Noise handshake **in band**, as a server does after a successful
  pairing.

  The two `noise/handshake` messages travel as ordinary encrypted JSON under
  the *old* session, the prologue is the previous handshake's hash, and `psk`
  (by default the freshly paired long-term PSK; `:category` says which kind)
  keys the new session. On return the peer talks under the new session; the
  next message a server sends is `server/activate` (no hellos are replayed).

  `tolerate_time: true` discards `client/time` frames and audio chunks the
  source sent before it received message 1 (a server must tolerate those); by
  default any frame other than message 2 flunks.
  """
  def rehandshake!(peer, psk, opts \\ []) do
    category = Keyword.get(opts, :category, :long_term)
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    {:ok, protocol} = Noise.protocol_name(peer.suite)
    {:ok, client_pub} = Base.url_decode64(peer.client_id, padding: false)
    psk_id = Pairing.psk_id_for(psk)

    noise =
      Decibel.new(protocol, :ini, %{
        s: peer.server_keypair,
        rs: client_pub,
        psks: [psk],
        prologue: peer.handshake_hash
      })

    message_1 =
      noise
      |> Decibel.handshake_encrypt(Wire.encode_noise_msg1_payload(psk_id, category))
      |> IO.iodata_to_binary()

    peer = send_message!(peer, "noise/handshake", %{"data" => b64(message_1)})

    # STRICT, mirroring the pairing exchange: the in-band re-handshake is the same
    # strict-sequential exchange, and the source suppresses `client/time` for its
    # whole `:awaiting_rehandshake` window (a `server/time` reply sent under the
    # old session would reach the source after it swaps to the new keys and fail
    # to decrypt). So the ONLY frame here is the source's `noise/handshake`
    # message 2 — flunk on anything interleaved rather than tolerating it, which
    # is what makes a future regression that emits `client/time` one boundary
    # later (during re-handshake instead of pairing) fail loudly.
    {payload, peer} = await_message_2!(peer, Keyword.get(opts, :tolerate_time, false), timeout)

    {:ok, message_2} = Base.url_decode64(payload["data"], padding: false)
    assert IO.iodata_to_binary(Decibel.handshake_decrypt(noise, message_2)) == "{}"

    Decibel.close(peer.noise)

    %{
      peer
      | noise: noise,
        handshake_hash: Decibel.handshake_hash(noise),
        psk: psk,
        psk_id: psk_id,
        psk_category: category,
        pairing_index: 0
    }
  end

  defp await_message_2!(peer, tolerate_time?, timeout) do
    case next!(peer, timeout) do
      {{:json, "noise/handshake", payload}, peer} ->
        {payload, peer}

      {{:json, "client/time", _payload}, peer} when tolerate_time? ->
        await_message_2!(peer, tolerate_time?, timeout)

      {{:audio, _timestamp_us, _payload}, peer} when tolerate_time? ->
        await_message_2!(peer, tolerate_time?, timeout)

      {other, _peer} ->
        flunk(
          "expected noise/handshake message 2 but received #{inspect(other)} mid-rehandshake; " <>
            "a real server never interleaves frames with the in-band re-handshake"
        )
    end
  end

  @doc "Read the first (client/init) text frame without proceeding further."
  def expect_client_init!(peer, timeout \\ @default_timeout), do: expect_text!(peer, timeout)

  @doc "Send a raw text frame (test seam for malformed / out-of-order input)."
  def send_text!(peer, text) when is_binary(text), do: send_ws!(peer, {:text, text})

  @doc "Send a raw binary frame — not necessarily a valid Noise transport frame."
  def send_raw_binary!(peer, data) when is_binary(data), do: send_ws!(peer, {:binary, data})

  @doc "Send an encrypted JSON message."
  def send_message!(peer, type, payload \\ %{}),
    do: send_json!(peer, Wire.encode_message(type, payload))

  @doc "Send an already-encoded JSON message text, encrypted."
  def send_json!(peer, json_text) when is_binary(json_text),
    do: send_plaintext!(peer, Wire.wrap_json(json_text))

  @doc "Encrypt and send a transport plaintext (type byte and body) as given."
  def send_plaintext!(peer, plaintext) when is_binary(plaintext) do
    ciphertext = peer.noise |> Decibel.encrypt(plaintext) |> IO.iodata_to_binary()
    send_ws!(peer, {:binary, ciphertext})
  end

  @doc """
  Send `server/hello`. Like aiosendspin 14, it lists the codecs accepted for
  `source@v1` input (`["flac", "pcm"]` unless `:supported_codecs` says
  otherwise; `supported_codecs: nil` omits `source@v1_support`).
  """
  def hello!(peer, name \\ "Music Assistant", opts \\ []) do
    support =
      case Keyword.get(opts, :supported_codecs, ["flac", "pcm"]) do
        nil -> nil
        codecs -> %{"supported_codecs" => codecs}
      end

    send_message!(
      peer,
      "server/hello",
      maybe_put(%{"name" => name}, "source@v1_support", support)
    )
  end

  @doc """
  Send `server/activate`. `opts[:roles]` defaults to activating `source@v1`
  and `opts[:activities]` to `["playback"]`; pass `roles: []` plus
  `activities: ["pairing"]` to exercise the pairing-required path. A pairing
  activation advances the peer's `pairing_index`, as aiosendspin counts it.
  """
  def activate!(peer, opts \\ []) do
    activities = Keyword.get(opts, :activities, ["playback"])

    payload =
      %{
        "activities" => activities,
        "active_roles" => Keyword.get(opts, :roles, ["source@v1"])
      }
      |> maybe_put("pairing", Keyword.get(opts, :pairing))

    peer =
      if "pairing" in activities, do: %{peer | pairing_index: peer.pairing_index + 1}, else: peer

    send_message!(peer, "server/activate", payload)
  end

  @doc """
  Leave pairing the way aiosendspin 14 does after any attempt that did not
  pair (either side's `pair/abort`, or its own timeout): a `server/activate`
  without `pairing`, here on a connection with no playback or roles.
  """
  def leave_pairing!(peer), do: activate!(peer, roles: [], activities: [])

  @doc """
  Re-send `server/activate` with only `activities`, keeping the active roles,
  as aiosendspin 14 does when it declares `playback` before a `start` and
  drops it after a `stop`.
  """
  def set_activities!(peer, activities) do
    send_message!(peer, "server/activate", %{"activities" => activities})
  end

  @doc """
  Assert the source sends nothing for `ms` (e.g. inside a re-handshake window).
  Returns the peer unchanged.
  """
  def refute_frames!(peer, ms) do
    case peer.frames do
      [] -> :ok
      frames -> flunk("unexpected buffered frames: #{inspect(frames)}")
    end

    case Mint.WebSocket.recv(peer.conn, 0, ms) do
      {:error, _conn, reason, _} when reason == :timeout ->
        peer

      {:error, _conn, %Mint.TransportError{reason: :timeout}, _} ->
        peer

      {:ok, _conn, [{:data, _ref, data}]} ->
        {:ok, _websocket, frames} = Mint.WebSocket.decode(peer.websocket, data)
        flunk("expected silence but the source sent #{length(frames)} frame(s)")

      other ->
        flunk("unexpected receive result: #{inspect(other)}")
    end
  end

  @doc """
  Send `server/command` with a source `start`/`stop`; `fields` adds to the
  source object (e.g. `%{"unsupported_format" => true}`).
  """
  def command!(peer, command, fields \\ %{}) when command in ["start", "stop"] do
    send_message!(peer, "server/command", %{"source" => Map.put(fields, "command", command)})
  end

  @doc """
  Wait for `client/pair-init` and answer it with `server/pair-init`.

  This is the exchange boundary and stays *tolerant*: the source's `client/time`
  keepalive runs across `:awaiting_activate` and the consent hold, so pre-exchange
  `client/time` frames legitimately precede `client/pair-init` on the wire and are
  answered here. Suppression begins only once the source has sent `client/pair-init`
  (it sets `pairing != nil`), so every helper *after* this one is strict.

  Opens a fresh `UniversalProxy.SendspinPairingServer` attempt bound to this
  connection's handshake hash and to the peer's own count of pairing
  activations, so a retry after a failed attempt really is a second attempt.
  Like aiosendspin's `_receive_pair_init`, a `client/pair-init` behind that
  count is a leftover and skipped, and one ahead of it fails. With
  `strict: true` a leftover fails too, so a test can prove the client never
  re-sent a `client/pair-init` for an earlier activation. Returns
  `{pairing_index, peer}`.
  """
  def await_pair_init!(peer, opts \\ [], timeout \\ @default_timeout) do
    {payload, peer} = await_json!(peer, "client/pair-init", timeout)
    index = Map.fetch!(payload, "pairing_index")

    cond do
      index < peer.pairing_index and Keyword.get(opts, :strict, false) ->
        flunk("stale client/pair-init pairing_index #{index}, behind #{peer.pairing_index}")

      index < peer.pairing_index ->
        await_pair_init!(peer, opts, timeout)

      index > peer.pairing_index ->
        flunk("client/pair-init pairing_index #{index} is ahead of #{peer.pairing_index}")

      true ->
        open_server_attempt!(peer, payload, opts)
    end
  end

  defp open_server_attempt!(peer, payload, opts) do
    index = peer.pairing_index
    pairing_psk = if peer.psk_category == :pairing, do: peer.psk

    pairing =
      PairingServer.start(
        handshake_hash: peer.handshake_hash,
        pairing_index: index,
        suite: peer.suite,
        method: Keyword.get(opts, :method, :dynamic_pairing_code),
        pairing_psk: pairing_psk
      )

    case PairingServer.handle(pairing, "client/pair-init", payload) do
      {:send, messages, pairing} -> {index, send_pairing!(%{peer | pairing: pairing}, messages)}
      {:ok, pairing} -> {index, %{peer | pairing: pairing}}
    end
  end

  @doc """
  Serve the rest of a Pairing PSK attempt opened by `await_pair_init!/3`
  (with `method: :pairing_psk`): `client/pair-finalize {long_term_psk}`
  follows `client/pair-init` immediately, and is answered with
  `server/pair-finalize`. Strict. Returns `{psk, peer}`.
  """
  def serve_pairing_psk_finalize!(peer, timeout \\ @default_timeout) do
    {finalize, peer} = await_pairing_json!(peer, "client/pair-finalize", timeout)

    {:send, messages, pairing} =
      PairingServer.handle(peer.pairing, "client/pair-finalize", finalize)

    peer = send_pairing!(%{peer | pairing: pairing}, messages)
    {PairingServer.psk(pairing), peer}
  end

  @doc """
  Wait for `client/pair-retry` (after a wrong code) and start the next round
  with a nonce-less `server/pair-init`. Strict.
  """
  def serve_pair_retry!(peer, timeout \\ @default_timeout) do
    {payload, peer} = await_pairing_json!(peer, "client/pair-retry", timeout)
    {:send, messages, pairing} = PairingServer.handle(peer.pairing, "client/pair-retry", payload)
    send_pairing!(%{peer | pairing: pairing}, messages)
  end

  @doc """
  Type a PIN into "Music Assistant", producing `server/pair-auth`.

  Pass the PIN the source displayed to pair successfully, or anything else to
  make the CPace confirmation fail exactly as a mistyped PIN does.
  """
  def submit_pin!(peer, pin) do
    {:send, messages, pairing} = PairingServer.submit_pin(peer.pairing, pin)
    send_pairing!(%{peer | pairing: pairing}, messages)
  end

  @doc """
  Wait for `client/pair-auth` and answer it with `server/pair-confirm`.

  Strict: once the exchange is live (from `client/pair-init` onwards) this
  flunks on a stray `client/time` rather than tolerating it
  (`await_pairing_json!/3`).
  """
  def serve_pair_auth!(peer, timeout \\ @default_timeout) do
    {payload, peer} = await_pairing_json!(peer, "client/pair-auth", timeout)
    {:send, messages, pairing} = PairingServer.handle(peer.pairing, "client/pair-auth", payload)
    send_pairing!(%{peer | pairing: pairing}, messages)
  end

  @doc """
  Verify `client/pair-confirm`, unwrap the PSK from `client/pair-finalize` and
  answer `server/pair-finalize`. Returns `{psk, peer}`.

  Strict like `serve_pair_auth!/2`: both receives flunk on any interleaved
  non-pairing frame.
  """
  def serve_pair_finalize!(peer, timeout \\ @default_timeout) do
    {ack, peer} = await_pair_finalize!(peer, timeout)
    ack_pair_finalize!(peer, ack)
  end

  @doc """
  The first half of `serve_pair_finalize!/2`: verify `client/pair-confirm` and
  unwrap the PSK from `client/pair-finalize`, but hold back the
  `server/pair-finalize`, so a test can act while the client waits for it.
  Returns `{ack, peer}`; pass `ack` to `ack_pair_finalize!/2`.
  """
  def await_pair_finalize!(peer, timeout \\ @default_timeout) do
    {confirm, peer} = await_pairing_json!(peer, "client/pair-confirm", timeout)
    {:ok, pairing} = PairingServer.handle(peer.pairing, "client/pair-confirm", confirm)

    {finalize, peer} = await_pairing_json!(peer, "client/pair-finalize", timeout)
    {:send, messages, pairing} = PairingServer.handle(pairing, "client/pair-finalize", finalize)
    {messages, %{peer | pairing: pairing}}
  end

  @doc """
  Send the `server/pair-finalize` held back by `await_pair_finalize!/2`.
  Returns `{psk, peer}`.
  """
  def ack_pair_finalize!(peer, ack) do
    peer = send_pairing!(peer, ack)
    {PairingServer.psk(peer.pairing), peer}
  end

  @doc """
  Wait for `client/pair-pending` and check it as aiosendspin does: its
  `pairing_index` is the peer's own count and its `message`, if any, fits in
  200 bytes of UTF-8. Returns `{message, peer}`.
  """
  def await_pair_pending!(peer, timeout \\ @default_timeout) do
    {payload, peer} = await_json!(peer, "client/pair-pending", timeout)
    assert payload["pairing_index"] == peer.pairing_index
    message = payload["message"]
    assert is_nil(message) or byte_size(message) <= 200
    {message, peer}
  end

  @doc "Wait for a `pair/abort` from the client, returning `{reason, peer}`."
  def await_pair_abort!(peer, timeout \\ @default_timeout) do
    {payload, peer} = await_json!(peer, "pair/abort", timeout)
    {Map.get(payload, "reason"), peer}
  end

  @doc "Abort the attempt from the server side."
  def abort_pairing!(peer, reason) when is_binary(reason) do
    send_message!(peer, "pair/abort", %{"reason" => reason})
  end

  defp send_pairing!(peer, messages) do
    Enum.reduce(messages, peer, fn {type, payload}, peer ->
      send_message!(peer, type, payload)
    end)
  end

  @doc "This peer's current server-domain clock reading, in µs."
  def server_now_us(%__MODULE__{clock_offset_us: offset}) do
    System.monotonic_time(:microsecond) + offset
  end

  @doc """
  Wait for one JSON message of `type`, pumping everything else. Returns
  `{payload, peer}` with the payload string-keyed, exactly as it arrived.
  """
  def await_json!(peer, type, timeout \\ @default_timeout) do
    {{:json, ^type, payload}, peer} =
      pump!(peer, fn event -> match?({:json, ^type, _}, event) end, timeout)

    {payload, peer}
  end

  @doc """
  Wait for one pairing message of `type`, refusing to pump anything else.

  Earlier aiosendspin read the live exchange with blocking sequential receives
  and treated ANY other frame — a `client/time` keepalive, an audio chunk — as
  malformed, aborting the pairing ("malformed message awaiting
  ClientPairAuthMessage" on real MA). aiosendspin 14 routes pairing frames to
  the attempt and the rest to its main loop, and still reads only pairing
  frames from legacy-generation clients. The source keeps its keepalive out of
  the exchange either way, and this flunks on a non-pairing frame instead of
  answering it so the tests pin that. Returns `{payload, peer}`.
  """
  def await_pairing_json!(peer, type, timeout \\ @default_timeout) do
    case next!(peer, timeout) do
      {{:json, ^type, payload}, peer} ->
        {payload, peer}

      {other, _peer} ->
        flunk(
          "expected pairing message #{type} but received #{inspect(other)} mid-exchange; " <>
            "a real MA aborts pairing on any frame interleaved with the pairing exchange"
        )
    end
  end

  @doc """
  Pump until the next `client/state`, answering `client/time` along the way,
  which is what lets the source send it: an active source holds its initial
  `client/state` until its clock filter has a measurement. Returns
  `{payload, peer}`.
  """
  def await_client_state!(peer, timeout \\ @default_timeout),
    do: await_json!(peer, "client/state", timeout)

  @doc """
  Wait for one `client/time` and leave it unanswered, stashing anything else
  in `:messages`, so a test can hold the source's clock filter empty.
  """
  def await_unanswered_time!(peer, timeout \\ @default_timeout) do
    {{:json, "client/time", payload}, peer} =
      pump!(peer, fn event -> match?({:json, "client/time", _}, event) end, timeout, false)

    {payload, peer}
  end

  @doc "Wait for one binary audio frame, pumping everything else."
  def await_audio!(peer, timeout \\ @default_timeout) do
    {{:audio, timestamp_us, payload}, peer} =
      pump!(peer, fn event -> match?({:audio, _, _}, event) end, timeout)

    {timestamp_us, payload, peer}
  end

  @doc """
  Answer exactly `count` `client/time` messages, stashing anything else.

  `burst_size/0` answered in a row complete one burst, which feeds the filter
  one measurement.
  """
  def serve_time!(peer, count, timeout \\ @default_timeout) do
    Enum.reduce(1..count, peer, fn _index, peer ->
      {{:json, "client/time", payload}, peer} =
        pump!(peer, fn event -> match?({:json, "client/time", _}, event) end, timeout)

      reply_time!(peer, payload)
    end)
  end

  @doc """
  An ordering barrier that changes no Sendspin state: on return the source has
  handled every frame this peer sent before the call, and everything it sent
  in response is in `:messages` / `:audio`.

  It rides websocket ping/pong, which Cowboy answers in the socket process
  without involving the source:

    1. a pong proves the socket process has read every earlier frame, and so
       has already forwarded it into `source`'s mailbox;
    2. `Source.status/1` then queues behind those frames, so its reply proves
       the source has handled them and pushed whatever they caused to the
       socket process;
    3. a second pong is written by the socket process only after those
       pushes, so pumping up to it collects them.

  Each step is causally after the last, and local sends are enqueued at send
  time, so the ordering holds without any timing window. `client/time` met on
  the way is answered unless `answer_time: false` (keep the clock filter
  untouched, e.g. while a source is syncing).
  """
  def barrier!(peer, source, opts \\ []) do
    answer_time? = Keyword.get(opts, :answer_time, true)
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    peer = ping_pong!(peer, answer_time?, timeout)
    _fsm = UniversalProxy.Audio.Input.Source.status(source)
    ping_pong!(peer, answer_time?, timeout)
  end

  defp ping_pong!(peer, answer_time?, timeout) do
    token = Integer.to_string(System.unique_integer([:positive]))
    peer = send_ws!(peer, {:ping, token})

    {{:pong, ^token}, peer} =
      pump!(peer, &match?({:pong, ^token}, &1), timeout, answer_time?)

    peer
  end

  @doc """
  The non-audio frames pumped past so far (oldest first), and the peer with
  them cleared, so a test can check exactly what one step produced.
  """
  def take_stray(peer), do: {Enum.reverse(peer.messages), %{peer | messages: []}}

  @doc """
  Flunk if any non-audio frame other than one of `allowed` types was pumped
  past and stashed; returns the peer with `:messages` cleared.
  """
  def assert_no_stray!(peer, allowed \\ []) do
    {stray, peer} = take_stray(peer)
    unexpected = Enum.reject(stray, &allowed?(&1, allowed))
    assert unexpected == [], "unexpected frames from the source: #{inspect(unexpected)}"
    peer
  end

  @doc """
  Read until the source closes the connection with a websocket close frame.

  Returns `{frames, {code, reason}, peer}`: the non-audio frames that came
  before the close (oldest first, including any already stashed by an earlier
  pump, which may have stashed the close itself), the close frame's code and
  reason, and the peer with `:messages` cleared. Audio goes to `:audio`;
  `client/time` is stashed, not answered. `timeout` bounds the whole wait.
  Flunks, listing the frames read so far, on a receive timeout or a TCP close
  without a close frame.
  """
  def await_close!(peer, timeout \\ @default_timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    case Enum.split_while(Enum.reverse(peer.messages), &(not match?({:close, _, _}, &1))) do
      {before, [{:close, code, reason} | _rest]} ->
        {before, {code, reason}, %{peer | messages: []}}

      {_before, []} ->
        await_close_loop(peer, deadline, timeout, nil)
    end
  end

  defp await_close_loop(%__MODULE__{frames: [_ | _]} = peer, deadline, timeout, error) do
    case next!(peer, 0) do
      {{:close, code, reason}, peer} ->
        {frames, peer} = take_stray(peer)
        {frames, {code, reason}, peer}

      {{:audio, timestamp_us, payload}, peer} ->
        peer = %{peer | audio: [{timestamp_us, payload} | peer.audio]}
        await_close_loop(peer, deadline, timeout, error)

      {event, peer} ->
        await_close_loop(%{peer | messages: [event | peer.messages]}, deadline, timeout, error)
    end
  end

  defp await_close_loop(peer, _deadline, timeout, error) when not is_nil(error) do
    flunk(
      "expected a websocket close frame but #{describe_recv_error(error, timeout)}; " <>
        "frames before it: #{inspect(Enum.reverse(peer.messages))}"
    )
  end

  defp await_close_loop(peer, deadline, timeout, nil) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      await_close_loop(peer, deadline, timeout, :timeout)
    else
      case Mint.WebSocket.recv(peer.conn, 0, remaining) do
        {:ok, conn, responses} ->
          peer |> absorb_responses(conn, responses) |> await_close_loop(deadline, timeout, nil)

        # Responses read before the error are kept: the close may be among them.
        {:error, conn, error, responses} ->
          peer |> absorb_responses(conn, responses) |> await_close_loop(deadline, timeout, error)
      end
    end
  end

  defp absorb_responses(peer, conn, responses) do
    {websocket, frames} =
      for {:data, _ref, data} <- responses, reduce: {peer.websocket, peer.frames} do
        {websocket, acc} ->
          {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, data)
          {websocket, acc ++ frames}
      end

    %{peer | conn: conn, websocket: websocket, frames: frames}
  end

  defp describe_recv_error(error, timeout)
       when error == :timeout or error == %Mint.TransportError{reason: :timeout},
       do: "none arrived within #{timeout} ms"

  defp describe_recv_error(%Mint.TransportError{reason: :closed}, _timeout),
    do: "the TCP connection closed without one"

  defp describe_recv_error(error, _timeout), do: "the receive failed: #{inspect(error)}"

  defp allowed?({:json, type, _payload}, allowed), do: type in allowed
  defp allowed?(_frame, _allowed), do: false

  @doc "Close the underlying TCP connection without a websocket close frame."
  def close!(peer) do
    Mint.HTTP.close(peer.conn)
    :ok
  end

  @doc """
  Whether the source closed this connection — either a websocket close frame
  or a closed TCP socket, both of which a replaced connection may produce.
  Frames that arrive first are skipped. A receive that times out is `false`:
  nothing closed within `timeout`.
  """
  def closed?(peer, timeout \\ @default_timeout)

  def closed?(%__MODULE__{frames: [_ | _] = frames} = peer, timeout) do
    Enum.any?(frames, &match?({:close, _code, _reason}, &1)) or
      closed?(%{peer | frames: []}, timeout)
  end

  def closed?(peer, timeout) do
    case Mint.WebSocket.recv(peer.conn, 0, timeout) do
      {:ok, conn, responses} ->
        {websocket, frames} =
          for {:data, _ref, data} <- responses, reduce: {peer.websocket, []} do
            {websocket, acc} ->
              {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, data)
              {websocket, acc ++ frames}
          end

        Enum.any?(frames, &match?({:close, _code, _reason}, &1)) or
          closed?(%{peer | conn: conn, websocket: websocket}, timeout)

      # Mint reports a passive-mode receive timeout as a bare `:timeout`.
      {:error, _conn, reason, _responses}
      when reason == :timeout or reason == %Mint.TransportError{reason: :timeout} ->
        false

      {:error, _conn, _error, _responses} ->
        true
    end
  end

  # -- Pumping --

  defp pump!(peer, match_fun, timeout), do: pump!(peer, match_fun, timeout, true)

  defp pump!(peer, match_fun, timeout, answer_time?) do
    {event, peer} = next!(peer, timeout)

    cond do
      match_fun.(event) ->
        {event, peer}

      answer_time? and match?({:json, "client/time", _}, event) ->
        {:json, _type, payload} = event
        peer |> reply_time!(payload) |> pump!(match_fun, timeout, answer_time?)

      match?({:audio, _, _}, event) ->
        {:audio, timestamp_us, payload} = event

        pump!(
          %{peer | audio: [{timestamp_us, payload} | peer.audio]},
          match_fun,
          timeout,
          answer_time?
        )

      true ->
        pump!(%{peer | messages: [event | peer.messages]}, match_fun, timeout, answer_time?)
    end
  end

  @doc """
  Answer a `client/time` payload (e.g. one `await_unanswered_time!/2` withheld)
  with `server/time` now.
  """
  def answer_time!(peer, payload), do: reply_time!(peer, payload)

  @doc """
  Deliver a `server/time` for `payload` straight into `source`'s mailbox as if
  its socket process had received it at `:received_us` (the T4
  `Socket.handle_in/2` stamps), bypassing the websocket. `:server_received`
  and `:server_transmitted` are the reply's T2/T3.

  Two side effects:

    * it bumps `:time_exchanges`, like an answer sent over the websocket, so
      that counter means "replies the peer produced", not "replies the source
      handled";
    * it encrypts under the peer's Noise session, advancing its send nonce.
      The source decrypts in arrival order, so a frame still in flight over
      the websocket when this lands would reach it out of nonce order and
      fail the connection: call it only when nothing sent over the websocket
      is still unread by the source (e.g. right after the source sent the
      `client/time` being answered).
  """
  def inject_time_reply!(peer, source, %{"client_transmitted" => transmitted}, opts) do
    body =
      Wire.encode_message("server/time", %{
        "client_transmitted" => transmitted,
        "server_received" => Keyword.fetch!(opts, :server_received),
        "server_transmitted" => Keyword.fetch!(opts, :server_transmitted)
      })

    ciphertext = peer.noise |> Decibel.encrypt(Wire.wrap_json(body)) |> IO.iodata_to_binary()
    socket = :sys.get_state(source).socket

    send(
      source,
      {:sendspin_ws_in, socket, :binary, ciphertext, Keyword.fetch!(opts, :received_us)}
    )

    %{peer | time_exchanges: peer.time_exchanges + 1}
  end

  defp reply_time!(peer, %{"client_transmitted" => transmitted}) do
    received = server_now_us(peer)

    peer =
      send_message!(peer, "server/time", %{
        "client_transmitted" => transmitted,
        "server_received" => received,
        "server_transmitted" => server_now_us(peer)
      })

    %{peer | time_exchanges: peer.time_exchanges + 1}
  end

  defp next!(peer, timeout) do
    case next_ws!(peer, timeout) do
      {{:binary, data}, peer} -> {decode_transport!(peer, data), peer}
      {frame, peer} -> {frame, peer}
    end
  end

  defp decode_transport!(peer, data) do
    plaintext = IO.iodata_to_binary(Decibel.decrypt(peer.noise, data))

    case Wire.decode_frame(plaintext, Wire.Reassembler.new()) do
      {:complete, {:json, body}, _reassembler} ->
        {:ok, type, payload} = Wire.decode_envelope(body)
        {:json, type, payload}

      {:complete, {:audio, timestamp_us, payload}, _reassembler} ->
        {:audio, timestamp_us, payload}

      other ->
        flunk("unexpected transport frame: #{inspect(other)}")
    end
  end

  defp expect_text!(peer, timeout) do
    {{:text, text}, peer} = next_ws!(peer, timeout)
    {text, peer}
  end

  # -- Websocket plumbing --

  defp send_ws!(peer, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(peer.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(peer.conn, peer.ref, data)
    %{peer | websocket: websocket, conn: conn}
  end

  defp next_ws!(%__MODULE__{frames: [frame | rest]} = peer, _timeout) do
    {frame, %{peer | frames: rest}}
  end

  defp next_ws!(peer, timeout) do
    case Mint.WebSocket.recv(peer.conn, 0, timeout) do
      {:ok, conn, [{:data, _ref, data}]} ->
        {:ok, websocket, frames} = Mint.WebSocket.decode(peer.websocket, data)
        next_ws!(%{peer | conn: conn, websocket: websocket, frames: frames}, timeout)

      {:error, _conn, error, _responses} ->
        flunk("websocket receive failed: #{inspect(error)}")
    end
  end

  defp await_upgrade(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, @default_timeout)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, status}, acc -> Map.put(acc, :status, status)
        {:headers, ^ref, headers}, acc -> Map.put(acc, :headers, headers)
        {:data, ^ref, data}, acc -> Map.update(acc, :data, data, &(&1 <> data))
        _other, acc -> acc
      end)

    case acc do
      %{status: status, headers: headers} -> {conn, status, headers, Map.get(acc, :data, <<>>)}
      _incomplete -> await_upgrade(conn, ref, acc)
    end
  end

  defp default_category(psk) do
    if psk == Noise.sentinel_psk(), do: :sentinel, else: :long_term
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)
end
