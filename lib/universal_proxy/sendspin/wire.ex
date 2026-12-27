defmodule UniversalProxy.Sendspin.Wire do
  @moduledoc """
  Pure Sendspin message codecs: no process, no I/O, no crypto.

  Covers every wire layer a `source@v1` client touches, per Sendspin
  1.0.0-rc2 (`Sendspin/spec` @ `1.0.0-rc2`, as implemented by aiosendspin
  14.x):

    * The two cleartext JSON messages exchanged before Noise starts
      (`client/init`, `server/init`), plus the `prologue/2` helper that
      concatenates their exact wire bytes — the Noise handshake prologue must
      be the literal bytes sent/received, not a re-serialization.
    * `noise/handshake`'s JSON envelope (base64url `data` field), reused
      unmodified for the in-band re-handshake, and the inner JSON payload of
      Noise message 1 (`psk_id` + `psk_category`, `decode_noise_msg1_payload/1`).
    * Post-handshake plaintext framing: `wrap_json/1` / `unwrap_json/1`
      prefix/strip the type-`0` byte that marks a JSON body inside one Noise
      transport plaintext (`messaging.md` "Binary message type structure").
    * The source-role binary audio frame: type byte `12` (`0x0C`) + **big-endian
      signed** int64 microsecond timestamp + raw audio bytes. Only the
      timestamp prefix is big-endian; PCM sample payloads are little-endian.
    * Fragmentation (type `1`, `[1][flags][orig_type][data]` then
      `[1][flags][data]`) via the pure `Reassembler` struct — a single Noise
      transport message is capped at 65535 bytes minus the 16-byte AEAD tag,
      so large messages arrive split across several (`messaging.md`
      "Fragmentation").
    * JSON payload builders/parsers for every message the source FSM needs:
      `client/hello` / `server/hello`, `server/activate`, `client/state`,
      `client/time` / `server/time`, `server/command`, `client-stream/start` /
      `client-stream/end`, `client/goodbye`, `group/update` (validated, not
      used by the source), and every pairing message
      (`client/pair-pending`, `client/pair-init`, `server/pair-init`,
      `server/pair-auth`, `client/pair-auth`, `server/pair-confirm`,
      `client/pair-retry`, `client/pair-confirm`, `client/pair-finalize`,
      `server/pair-finalize`, `pair/abort`). Pairing fields are typed
      passthrough only — base64url text on the wire becomes a raw binary
      here, nothing more; the CPace/wrap math lives in
      `UniversalProxy.Sendspin.{CPace,Pairing}`.

  **`UniversalProxy.Sendspin.Pairing` does not call the typed pairing
  functions below.** It works directly with `decode_envelope/1`'s raw,
  string-keyed payload maps (it does its own base64url decode via a private
  `decode_field/3`) and hands back `{type, payload}` tuples already
  wire-shaped, ready for `encode_message/2`. The typed `encode_*`/`decode_*`
  pairing functions here exist for symmetry with every other message type,
  tests, and any future caller that wants atom-keyed, already-decoded
  fields — field names are kept in lockstep with what `Pairing` actually
  produces/consumes (`pake_msg_1`, `pake_msg_2`, `server_kc`, `client_kc`,
  `wrapped_psk`, `long_term_psk`, `nonce_A`, `commit_B`, `wrapped_nonce_B`,
  `pairing_index`, `reason`).

  ## Decode contract

  Every `decode_*/1` function takes the raw JSON text of one message (for
  cleartext messages: the exact WS text frame; for post-handshake messages:
  the JSON body already stripped of its leading type-`0` byte, e.g. via
  `unwrap_json/1` or the `{:json, body}` result of `decode_frame/2`) and
  returns `{:ok, parsed}` or `{:error, reason}`. `decode_message/1` is the
  generic dispatcher used once inside Noise transport mode: it recognizes
  every message type listed above and returns `{:unknown, type, payload}` —
  not an error — for anything else, so a future message type doesn't break
  an already-deployed client (forward compatibility).

  Closed-enum wire strings (`command`, `signal`, `codec`, `activities`,
  `psk_category`, pairing `method`/`format`) decode to fixed, already-existing
  atoms via explicit `case`/function-head matching — never `String.to_atom/1`
  — so a malicious or buggy peer can't grow the atom table. A pairing
  `method` or `format` this module does not know decodes to
  `{:unknown, string}`: the spec answers it with `pair/abort`
  (`method_not_supported`), not a protocol error. Likewise a source
  `server/command` `command` we do not know decodes to `{:unknown, string}`,
  which the client ignores.

  ## Length limits

  rc2 caps friendly-name style text in UTF-8 **bytes** (`name`,
  `device_info` strings, the source input `name`: 64; `server/hello`
  `languages`: 1-8 tags of at most 35). The client-side encoders
  (`client/hello`, `client/state`) truncate our own text to the cap on a
  codepoint boundary (`truncate_utf8/2`), so a long configured name can never
  produce a non-compliant message. The server-side encoders
  (`encode_server_hello/2`, `encode_server_command/1`) exist for tests and
  pass text through untouched. Decoders treat an out-of-range
  value from the peer as a protocol error (`messaging.md` "Out-of-range
  values").
  """

  # Transport-mode binary message type byte (byte 0 of the Noise-decrypted
  # plaintext). `messaging.md` "Binary message type structure".
  @json_body 0
  @fragment 1
  @source_audio_chunk 12

  # Fragment `flags` byte: bit 1 marks the first fragment, bit 0 the last;
  # bits 2-7 are reserved and MUST be zero (`messaging.md` "Fragmentation").
  @fragment_first 0b10
  @fragment_last 0b01
  @fragment_reserved 0b1111_1100

  # Bounds a single connection's reassembly buffer against a peer streaming
  # endless fragments (mirrors aiosendspin's `MAX_REASSEMBLED_MESSAGE_BYTES`).
  # The largest legitimate inbound message a source@v1 client ever receives
  # is a few kB of JSON (pairing/control messages) — 1 MB is already a
  # generous multiple of that, while still bounding per-connection memory on
  # a 1 GB Pi 3 shared across however many capture-card listeners it runs.
  @max_reassembled_bytes 1024 * 1024

  # A fragment can carry as little as 1 byte of payload, so the
  # byte cap alone still permits `@max_reassembled_bytes` reduce steps
  # (again, per connection) before it trips. Capping the fragment count
  # bounds that work independent of how small the attacker makes each one.
  @max_reassembled_fragments 4_096

  # UTF-8 byte caps (`messaging.md` `server/hello` / `client/hello` /
  # `client/state`, `roles/source/v1.md`).
  @max_name_bytes 64
  @max_languages 8
  @max_language_tag_bytes 35

  # `group/update` `group_id`: 32 bytes, base64url without padding.
  @group_id_chars 43

  @type device_info :: %{
          optional(:product_name) => String.t(),
          optional(:manufacturer) => String.t(),
          optional(:software_version) => String.t(),
          optional(:mac_address) => String.t()
        }

  @type pair_method :: :dynamic_pairing_code | :pairing_psk | :static_pairing_code

  @typedoc """
  A pair-method descriptor (`pairing.md` "client/hello pair-method
  descriptor"). `pairing_psk` / `static_pairing_code` take an optional
  `locations` hint; `dynamic_pairing_code` requires non-empty `out_channels`
  and `formats`.
  """
  @type pair_method_descriptor :: %{
          optional(:locations) => [String.t()],
          optional(:out_channels) => [String.t()],
          optional(:formats) => [String.t()]
        }

  @typedoc "`supported_pair_methods`: an object keyed by method identifier."
  @type supported_pair_methods :: %{optional(pair_method()) => pair_method_descriptor()}

  @type client_hello :: %{
          name: String.t(),
          device_info: device_info() | nil,
          supported_roles: [String.t()],
          supported_pair_methods: supported_pair_methods(),
          unpaired_access: %{enabled: boolean()}
        }

  @type codec :: :pcm | :opus | :flac

  @type server_hello :: %{
          name: String.t(),
          languages: [String.t()] | nil,
          source_v1_support: %{supported_codecs: [codec()]} | nil
        }

  @typedoc """
  `group/update`. A field the server left out is `nil`; `playback_state` is
  kept as sent, since an unknown value is not a protocol error.
  """
  @type group_update :: %{
          playback_state: String.t() | nil,
          group_id: String.t() | nil,
          group_name: String.t() | nil
        }

  @type signal :: :present | :absent

  @typedoc "Commands a source accepts besides `start`/`stop` (`roles/source/v1.md`)."
  @type source_extra_command :: :set_name

  @typedoc """
  The `client/state` `source` object. `signal` is required; `nil`
  `supported_commands` / `name` omit those fields.
  """
  @type client_state_source :: %{
          required(:signal) => signal(),
          optional(:supported_commands) => [source_extra_command()] | nil,
          optional(:name) => String.t() | nil
        }

  @typedoc "The client-level `client/state` `client` object (`messaging.md` `client/state`)."
  @type client_state_client :: %{supported_commands: [:set_name], name: String.t()}

  @typedoc """
  A source `server/command`. A command this module does not know decodes to
  `{:unknown, string}`; the client ignores it (and an unlisted `set_name`).
  """
  @type source_command ::
          %{command: :start}
          | %{command: :stop, unsupported_format: boolean()}
          | %{command: :set_name, name: String.t()}
          | %{command: {:unknown, String.t()}}

  @typedoc """
  A source `server/command` the encoder can emit: `stop`'s
  `unsupported_format` is optional (omitted unless `true`) and an unknown
  command has no wire form.
  """
  @type encodable_source_command ::
          %{command: :start}
          | %{required(:command) => :stop, optional(:unsupported_format) => boolean()}
          | %{command: :set_name, name: String.t()}

  @type pairing_format :: :digits | :qr_code

  @type server_activate :: %{
          activities: [:playback | :pairing | {:unknown, String.t()}],
          active_roles: [String.t()] | nil,
          pairing:
            %{
              method: pair_method() | {:unknown, String.t()},
              format: pairing_format() | {:unknown, String.t()} | nil
            }
            | nil
        }

  @typedoc "Which category of PSK a Noise message 1 says it references (`connection.md`)."
  @type psk_category :: :long_term | :pairing | :sentinel

  @type goodbye_reason ::
          :another_server
          | :shutdown
          | :restart
          | :user_request
          | :unauthorized
          | :pairing_required
          | :concurrent_attempt
          | :unpaired

  @type client_stream_start :: %{
          codec: codec(),
          channels: pos_integer(),
          sample_rate: pos_integer(),
          bit_depth: pos_integer(),
          codec_header: binary() | nil
        }

  @typedoc "One reassembled or single-frame transport plaintext, dispatched by leading type byte."
  @type frame ::
          {:json, binary()}
          | {:audio, integer(), binary()}
          | {:binary, byte(), binary()}

  defmodule Reassembler do
    @moduledoc """
    Pure fragment-reassembly state for the Sendspin fragment message types.

    No process, no I/O — the connection owns one of these per direction and
    threads it through `UniversalProxy.Sendspin.Wire.decode_frame/2` for every
    decrypted transport plaintext it receives.
    """

    # `size`/`fragment_count` are carried running totals, not recomputed —
    # see `UniversalProxy.Sendspin.Wire.grow_reassembly/2`'s moduledoc note
    # on why (an `IO.iodata_length/1` call per fragment would be O(N²) over
    # the life of one fragmented message).
    defstruct type: nil, buffer: [], size: 0, fragment_count: 0

    @type t :: %__MODULE__{
            type: byte() | nil,
            buffer: iodata(),
            size: non_neg_integer(),
            fragment_count: non_neg_integer()
          }

    @doc "An empty reassembler: no fragmented message currently in flight."
    @spec new() :: t()
    def new, do: %__MODULE__{}
  end

  # -- Cleartext init exchange --
  #
  # `client_id`/`server_id` are passed through as opaque strings: shape
  # validation (43 chars, decodes to exactly 32 bytes) and `version`/`suite`
  # value validation happen where those fields are actually consumed
  # (`UniversalProxy.Sendspin.Noise`), not duplicated here.

  @doc """
  Encode the cleartext `client/init` message, first sent by us after the
  websocket opens (ground truth §2 — we always send this first, even on an
  inbound connection). The returned bytes are the exact wire text; keep them
  for `prologue/2`.
  """
  @spec encode_client_init(String.t(), pos_integer(), String.t()) :: binary()
  def encode_client_init(client_id, version, suite)
      when is_binary(client_id) and is_integer(version) and is_binary(suite) do
    encode_message("client/init", %{
      "client_id" => client_id,
      "version" => version,
      "suite" => suite
    })
  end

  @doc "Decode a `client/init` message."
  @spec decode_client_init(binary()) ::
          {:ok, %{client_id: String.t(), version: integer(), suite: String.t()}}
          | {:error, term()}
  def decode_client_init(text), do: decode_as(text, "client/init", &parse_client_init_payload/1)

  @doc """
  Encode the cleartext `server/init` reply.
  """
  @spec encode_server_init(String.t(), pos_integer()) :: binary()
  def encode_server_init(server_id, version) when is_binary(server_id) and is_integer(version) do
    encode_message("server/init", %{"server_id" => server_id, "version" => version})
  end

  @doc """
  Decode a `server/init` message. The exact bytes passed in are what a
  responder must feed to `prologue/2` — decode does not, and cannot,
  reconstruct byte-identical text from the parsed fields alone.
  """
  @spec decode_server_init(binary()) ::
          {:ok, %{server_id: String.t(), version: integer()}} | {:error, term()}
  def decode_server_init(text) when byte_size(text) > 16_384, do: {:error, :handshake_too_large}
  def decode_server_init(text), do: decode_as(text, "server/init", &parse_server_init_payload/1)

  @doc """
  Build the Noise handshake prologue: the exact wire bytes of `client/init`
  followed by the exact wire bytes of `server/init` (ground truth §2). Both
  arguments must be the literal bytes transmitted/received — not
  re-serialized JSON, which could differ in whitespace or key order and
  silently break the handshake.
  """
  @spec prologue(iodata(), iodata()) :: binary()
  def prologue(client_init_text, server_init_text) do
    IO.iodata_to_binary([client_init_text, server_init_text])
  end

  @doc """
  Encode a `noise/handshake` message carrying one raw Noise handshake message
  (`data`, base64url on the wire). Used both cleartext (handshake messages 1
  and 2) and, unmodified, as an ordinary type-`0` JSON body during the
  in-band re-handshake (ground truth §4) — wrap the result with `wrap_json/1`
  in that case.
  """
  @spec encode_noise_handshake(binary()) :: binary()
  def encode_noise_handshake(data) when is_binary(data) do
    encode_message("noise/handshake", %{"data" => b64url_encode(data)})
  end

  @doc "Decode a `noise/handshake` message, returning the raw handshake bytes."
  @spec decode_noise_handshake(binary()) :: {:ok, binary()} | {:error, term()}
  def decode_noise_handshake(text) when byte_size(text) > 16_384,
    do: {:error, :handshake_too_large}

  def decode_noise_handshake(text) do
    case decode_as(text, "noise/handshake", &parse_noise_handshake_payload/1) do
      {:ok, %{data: data}} -> {:ok, data}
      {:error, _} = error -> error
    end
  end

  @doc """
  Decode the inner plaintext of Noise message 1: a JSON object carrying the
  `psk_id` the server's PSK hashes to and the `psk_category` it uses that PSK
  as (`'lt'` long-term, `'pr'` pairing, `'sn'` Sentinel). Anything else —
  not JSON, no `psk_id` string, a category outside the three codes — is a
  malformed handshake payload, which the spec makes a silent failure.
  """
  @spec decode_noise_msg1_payload(binary()) ::
          {:ok, %{psk_id: String.t(), psk_category: psk_category()}}
          | {:error, :malformed_handshake_payload}
  def decode_noise_msg1_payload(payload) when is_binary(payload) do
    with {:ok, %{"psk_id" => psk_id, "psk_category" => code}} when is_binary(psk_id) <-
           decode_json(payload),
         {:ok, category} <- decode_psk_category(code) do
      {:ok, %{psk_id: psk_id, psk_category: category}}
    else
      _other -> {:error, :malformed_handshake_payload}
    end
  end

  @doc "Encode a Noise message 1 inner payload (the server side, for tests and peers)."
  @spec encode_noise_msg1_payload(String.t(), psk_category()) :: binary()
  def encode_noise_msg1_payload(psk_id, category) when is_binary(psk_id) do
    Jason.encode!(%{"psk_id" => psk_id, "psk_category" => encode_psk_category(category)})
  end

  defp encode_psk_category(:long_term), do: "lt"
  defp encode_psk_category(:pairing), do: "pr"
  defp encode_psk_category(:sentinel), do: "sn"

  defp decode_psk_category("lt"), do: {:ok, :long_term}
  defp decode_psk_category("pr"), do: {:ok, :pairing}
  defp decode_psk_category("sn"), do: {:ok, :sentinel}
  defp decode_psk_category(_other), do: :error

  # -- Generic envelope --

  @doc """
  Build the generic `{"type": type, "payload": payload}` envelope every
  Sendspin message uses. Every specific `encode_*` function is a thin
  wrapper over this.
  """
  @spec encode_message(String.t(), map()) :: binary()
  def encode_message(type, payload) when is_binary(type) and is_map(payload) do
    Jason.encode!(%{"type" => type, "payload" => payload})
  end

  # Jason's default map decoder keeps the first repeated key. Preserve
  # wire order until we can apply the draft's last-value rule at every level.
  defp decode_json(text) do
    with {:ok, value} <- Jason.decode(text, objects: :ordered_objects) do
      {:ok, normalize_json(value, 10)}
    end
  catch
    :too_deep -> {:error, :too_deep}
  end

  defp normalize_json(value, 0) when is_map(value) or is_list(value), do: throw(:too_deep)

  defp normalize_json(%Jason.OrderedObject{values: pairs}, n) do
    Map.new(pairs, fn {key, value} -> {key, normalize_json(value, n - 1)} end)
  end

  defp normalize_json(list, n) when is_list(list), do: Enum.map(list, &normalize_json(&1, n - 1))
  defp normalize_json(value, _), do: value

  @doc "Replace C0, DEL and C1 controls in peer-provided plain text."
  @spec plain_text(String.t()) :: String.t()
  def plain_text(text), do: String.replace(text, ~r/[\x00-\x1F\x7F-\x9F]/u, "�")

  @doc """
  Parse the generic envelope, returning the message type and its payload
  object. `payload` is required even for messages with no fields (sent as
  `{}`): a JSON body without a `type` string and a `payload` object is a
  protocol error (`messaging.md` "Binary message type structure").
  """
  @spec decode_envelope(binary()) :: {:ok, String.t(), map()} | {:error, term()}
  def decode_envelope(text) when is_binary(text) do
    case decode_json(text) do
      {:ok, %{"type" => type} = message} when is_binary(type) ->
        case Map.fetch(message, "payload") do
          {:ok, payload} when is_map(payload) -> {:ok, type, payload}
          {:ok, _other} -> {:error, :invalid_payload}
          :error -> {:error, :missing_payload}
        end

      {:ok, _other} ->
        {:error, :invalid_envelope}

      {:error, reason} ->
        {:error, {:invalid_json, reason}}
    end
  end

  @doc """
  Dispatch a post-handshake JSON message body by its `type` field. Returns
  `{:unknown, type, payload}` — never an error — for a type this module
  doesn't recognize, so a future protocol addition degrades gracefully
  instead of breaking an already-deployed client.

  `opts[:inactive_roles]` lists role families (e.g. `["source"]`) that are not
  active on the connection. A client MUST ignore their objects in
  `server/command`, leaving them unvalidated (`messaging.md`
  `server/activate`), so those objects are dropped before parsing and a
  malformed one is not an error. Default `[]`: every object is validated.
  """
  @spec decode_message(binary(), [{:inactive_roles, [String.t()]}]) ::
          {:ok, {atom(), map()}} | {:unknown, String.t(), map()} | {:error, term()}
  def decode_message(text, opts \\ []) when is_binary(text) and is_list(opts) do
    with {:ok, type, payload} <- decode_envelope(text) do
      case type_tag_and_parser(type) do
        nil ->
          {:unknown, type, payload}

        {tag, parser} ->
          inactive = Keyword.get(opts, :inactive_roles, [])
          tag_result(tag, parser.(drop_inactive_role_objects(type, payload, inactive)))
      end
    end
  end

  defp drop_inactive_role_objects("server/command", payload, inactive),
    do: Map.drop(payload, inactive)

  defp drop_inactive_role_objects(_type, payload, _inactive), do: payload

  @doc """
  Truncate `text` to at most `max_bytes` bytes of UTF-8 without splitting a
  codepoint: the cut backs up over continuation bytes (`0b10xxxxxx`) to the
  start of the codepoint that would straddle it.
  """
  @spec truncate_utf8(String.t(), non_neg_integer()) :: String.t()
  def truncate_utf8(text, max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes >= 0 do
    if byte_size(text) <= max_bytes,
      do: text,
      else: binary_part(text, 0, codepoint_cut(text, max_bytes))
  end

  defp codepoint_cut(_text, 0), do: 0

  defp codepoint_cut(text, cut) do
    case :binary.at(text, cut) do
      byte when Bitwise.band(byte, 0b1100_0000) == 0b1000_0000 -> codepoint_cut(text, cut - 1)
      _start -> cut
    end
  end

  # -- Post-handshake plaintext framing --

  @doc "Prefix a JSON message's wire text with the type-`0` (JSON body) byte."
  @spec wrap_json(binary()) :: binary()
  def wrap_json(json_text) when is_binary(json_text), do: <<@json_body, json_text::binary>>

  @doc "Strip and validate the type-`0` byte from a decrypted transport plaintext."
  @spec unwrap_json(binary()) :: {:ok, binary()} | {:error, term()}
  def unwrap_json(<<@json_body, json_text::binary>>), do: {:ok, json_text}
  def unwrap_json(<<type, _rest::binary>>), do: {:error, {:unexpected_type, @json_body, type}}
  def unwrap_json(<<>>), do: {:error, :empty_plaintext}

  # -- Binary source-audio frame (source role, slot 0, type 0x0C) --

  @doc """
  Encode a source-audio binary frame: type byte `12`, big-endian **signed**
  int64 microsecond timestamp, then the raw (little-endian PCM, for
  `codec: "pcm"`) audio bytes. This is the complete Noise transport
  plaintext — pass the result to `UniversalProxy.Sendspin.Noise.encrypt/2`
  directly.
  """
  @spec encode_audio_frame(integer(), binary()) :: binary()
  def encode_audio_frame(timestamp_us, payload)
      when is_integer(timestamp_us) and is_binary(payload) do
    <<@source_audio_chunk, timestamp_us::signed-big-64, payload::binary>>
  end

  @doc "Decode a source-audio binary frame plaintext."
  @spec decode_audio_frame(binary()) :: {:ok, integer(), binary()} | {:error, term()}
  def decode_audio_frame(<<@source_audio_chunk, timestamp_us::signed-big-64, payload::binary>>) do
    {:ok, timestamp_us, payload}
  end

  def decode_audio_frame(<<@source_audio_chunk, _rest::binary>>),
    do: {:error, :truncated_audio_frame}

  def decode_audio_frame(<<type, _rest::binary>>),
    do: {:error, {:unexpected_type, @source_audio_chunk, type}}

  def decode_audio_frame(<<>>), do: {:error, :empty_plaintext}

  # -- Fragmentation --

  @doc """
  Feed one decrypted transport plaintext through fragment reassembly and, once
  a full message is available, dispatch it by leading type byte.

  Returns `{:pending, reassembler}` while a fragmented message is still in
  flight, `{:complete, frame, reassembler}` (with a fresh, empty reassembler)
  once one is fully reassembled or arrived unfragmented, or `{:error, reason}`
  on any malformed sequence (`messaging.md` "Fragmentation" — these are
  protocol errors the caller should close the connection over).
  """
  @spec decode_frame(binary(), Reassembler.t()) ::
          {:pending, Reassembler.t()} | {:complete, frame(), Reassembler.t()} | {:error, term()}
  def decode_frame(<<>>, %Reassembler{}), do: {:error, :empty_plaintext}

  def decode_frame(<<@fragment, flags, _rest::binary>>, %Reassembler{})
      when Bitwise.band(flags, @fragment_reserved) != 0 do
    {:error, :fragment_reserved_flags}
  end

  def decode_frame(<<@fragment, flags, rest::binary>>, %Reassembler{} = reassembler) do
    fragment(
      Bitwise.band(flags, @fragment_first) != 0,
      Bitwise.band(flags, @fragment_last) != 0,
      rest,
      reassembler
    )
  end

  def decode_frame(<<@fragment>>, %Reassembler{}), do: {:error, :fragment_missing_flags}

  # Any non-fragment frame while a fragmented message is in flight is a
  # protocol error — a sender MUST finish one fragmented message first.
  def decode_frame(_plaintext, %Reassembler{type: type}) when not is_nil(type) do
    {:error, :fragment_interrupted}
  end

  def decode_frame(plaintext, %Reassembler{type: nil}), do: reassembled_frame(plaintext)

  defp fragment(true = _first, _last, _rest, %Reassembler{type: type}) when not is_nil(type),
    do: {:error, :fragment_restarted}

  defp fragment(true, _last, <<>>, _reassembler), do: {:error, :fragment_missing_orig_type}

  # A sender MUST NOT use `1` as `orig_type`.
  defp fragment(true, _last, <<@fragment, _data::binary>>, _reassembler),
    do: {:error, :invalid_orig_type}

  defp fragment(true, last, <<orig_type, data::binary>>, reassembler) do
    %{reassembler | type: orig_type}
    |> grow_reassembly(data)
    |> maybe_complete(last)
  end

  defp fragment(false, _last, _data, %Reassembler{type: nil}),
    do: {:error, :fragment_without_start}

  defp fragment(false, last, data, reassembler) do
    reassembler
    |> grow_reassembly(data)
    |> maybe_complete(last)
  end

  defp maybe_complete({:pending, %Reassembler{type: type, buffer: buffer}}, true = _last),
    do: reassembled_frame(IO.iodata_to_binary([<<type>>, buffer]))

  defp maybe_complete(result, _last), do: result

  # Carries `size`/`fragment_count` as running totals on the struct instead
  # of recomputing `IO.iodata_length(buffer)` on every call — the latter
  # re-walks the whole (ever-deeper-nested) buffer per fragment, so N
  # fragments would cost O(N²) total work over one fragmented message.
  defp grow_reassembly(
         %Reassembler{buffer: buffer, size: size, fragment_count: count} = reassembler,
         data
       ) do
    new_size = size + byte_size(data)
    new_count = count + 1

    cond do
      new_size > @max_reassembled_bytes ->
        {:error, :fragment_too_large}

      new_count > @max_reassembled_fragments ->
        {:error, :too_many_fragments}

      true ->
        {:pending,
         %{reassembler | buffer: [buffer, data], size: new_size, fragment_count: new_count}}
    end
  end

  defp reassembled_frame(plaintext) do
    case dispatch_frame(plaintext) do
      {:error, _} = error -> error
      frame -> {:complete, frame, Reassembler.new()}
    end
  end

  defp dispatch_frame(<<@json_body, body::binary>>), do: {:json, body}

  defp dispatch_frame(<<@source_audio_chunk, _rest::binary>> = plaintext) do
    case decode_audio_frame(plaintext) do
      {:ok, timestamp_us, payload} -> {:audio, timestamp_us, payload}
      {:error, _} = error -> error
    end
  end

  defp dispatch_frame(<<type, payload::binary>>), do: {:binary, type, payload}

  # -- server/hello --

  @doc """
  Encode `server/hello` (server → client, first post-handshake message).
  `opts` may carry `:languages` and `:source_v1_support` (`%{supported_codecs:
  [codec]}`); both are omitted when absent.
  """
  @spec encode_server_hello(String.t(), %{
          optional(:languages) => [String.t()],
          optional(:source_v1_support) => %{supported_codecs: [codec()]}
        }) :: binary()
  def encode_server_hello(name, opts \\ %{}) when is_binary(name) and is_map(opts) do
    source_support =
      case Map.get(opts, :source_v1_support) do
        nil -> nil
        %{supported_codecs: codecs} -> %{"supported_codecs" => Enum.map(codecs, &encode_codec/1)}
      end

    payload =
      %{"name" => name}
      |> maybe_put("languages", Map.get(opts, :languages))
      |> maybe_put("source@v1_support", source_support)

    encode_message("server/hello", payload)
  end

  @doc """
  Decode `server/hello`. `name` and each `languages` tag are checked against
  their UTF-8 byte caps and `languages` against its 1-8 count; out of range is
  a protocol error. `source@v1_support.supported_codecs` must be a non-empty
  string list; codecs we do not recognize are dropped, as a source must. A
  list with no recognized codec is a protocol error too: the spec requires a
  server to list `flac` and `pcm`, so none left means there is no codec the
  source can announce.
  """
  @spec decode_server_hello(binary()) :: {:ok, server_hello()} | {:error, term()}
  def decode_server_hello(text),
    do: decode_as(text, "server/hello", &parse_server_hello_payload/1)

  defp parse_server_hello_payload(payload) do
    with {:ok, name} <- fetch_string(payload, "name"),
         :ok <- check_name_bytes("name", name),
         {:ok, languages} <- parse_optional_languages(payload),
         {:ok, source_support} <- parse_optional_server_source_support(payload) do
      {:ok, %{name: plain_text(name), languages: languages, source_v1_support: source_support}}
    end
  end

  defp parse_optional_languages(payload) do
    case parse_optional_string_list(payload, "languages") do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, tags} when tags == [] or length(tags) > @max_languages ->
        {:error, {:out_of_range, "languages"}}

      {:ok, tags} ->
        check_language_tags(tags)

      {:error, _} = error ->
        error
    end
  end

  defp check_language_tags(tags) do
    if Enum.all?(tags, &(byte_size(&1) <= @max_language_tag_bytes)),
      do: {:ok, tags},
      else: {:error, {:out_of_range, "languages"}}
  end

  # Unknown codecs are dropped; none left means nothing the source can announce.
  defp known_codecs(codecs) do
    case for(c <- codecs, {:ok, codec} <- [decode_codec(c)], do: codec) do
      [] -> {:error, {:invalid_field, "source@v1_support.supported_codecs"}}
      known -> {:ok, %{supported_codecs: known}}
    end
  end

  defp parse_optional_server_source_support(payload) do
    case Map.get(payload, "source@v1_support", :absent) do
      :absent ->
        {:ok, nil}

      support when is_map(support) ->
        case fetch_string_list(support, "supported_codecs") do
          {:ok, [_ | _] = codecs} ->
            known_codecs(codecs)

          {:ok, []} ->
            {:error, {:invalid_field, "source@v1_support.supported_codecs"}}

          {:error, _} = error ->
            error
        end

      _other ->
        {:error, {:invalid_field, "source@v1_support"}}
    end
  end

  # -- group/update --

  @doc "Encode `group/update` (server → client; for tests and peers)."
  @spec encode_group_update(String.t(), String.t(), String.t()) :: binary()
  def encode_group_update(playback_state, group_id, group_name)
      when is_binary(playback_state) and is_binary(group_id) and is_binary(group_name) do
    encode_message("group/update", %{
      "playback_state" => playback_state,
      "group_id" => group_id,
      "group_name" => group_name
    })
  end

  @doc """
  Decode `group/update`. A `group_id` that is not exactly 43 base64url
  characters is a protocol error the client must close on, and so is a
  `group_name` over 64 bytes (`messaging.md` `group/update`, "Out-of-range
  values"). A `playback_state` outside `playing`/`stopped` is kept as sent:
  an unknown value of a known field is not an error by itself. A missing field
  decodes as `nil`, as aiosendspin's own client tolerates.
  """
  @spec decode_group_update(binary()) :: {:ok, group_update()} | {:error, term()}
  def decode_group_update(text),
    do: decode_as(text, "group/update", &parse_group_update_payload/1)

  defp parse_group_update_payload(payload) do
    with {:ok, state} <- optional_string(payload, "playback_state"),
         {:ok, group_id} <- optional_string(payload, "group_id"),
         :ok <- check_group_id(group_id),
         {:ok, group_name} <- optional_string(payload, "group_name"),
         :ok <- if(group_name, do: check_name_bytes("group_name", group_name), else: :ok) do
      {:ok, %{playback_state: state, group_id: group_id, group_name: group_name}}
    end
  end

  defp check_group_id(nil), do: :ok

  defp check_group_id(id) do
    if byte_size(id) == @group_id_chars and base64url_chars?(id),
      do: :ok,
      else: {:error, {:invalid_field, "group_id"}}
  end

  defp base64url_chars?(<<>>), do: true

  defp base64url_chars?(<<c, rest::binary>>)
       when c in ?A..?Z or c in ?a..?z or c in ?0..?9 or c in [?-, ?_],
       do: base64url_chars?(rest)

  defp base64url_chars?(_text), do: false

  defp optional_string(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, value}
      _other -> {:error, {:invalid_field, key}}
    end
  end

  # -- client/hello --

  @doc """
  Encode `client/hello`. rc2 defines no `source@v1` support object (the codec
  list moved to `server/hello`). `name` and every `device_info` string are
  truncated to their 64-byte UTF-8 cap. Like every encoder here it fails fast
  on a malformed field: a non-string `device_info` value raises
  `FunctionClauseError`; `nil` values are omitted.
  """
  @spec encode_client_hello(client_hello()) :: binary()
  def encode_client_hello(fields) when is_map(fields) do
    payload =
      %{}
      |> Map.put("name", fields |> Map.fetch!(:name) |> truncate_name())
      |> maybe_put("device_info", fields |> Map.get(:device_info) |> encode_device_info())
      |> Map.put("supported_roles", Map.fetch!(fields, :supported_roles))
      |> Map.put(
        "supported_pair_methods",
        fields |> Map.fetch!(:supported_pair_methods) |> encode_supported_pair_methods()
      )
      |> Map.put("unpaired_access", %{
        "enabled" => fields |> Map.fetch!(:unpaired_access) |> Map.fetch!(:enabled)
      })

    encode_message("client/hello", payload)
  end

  @doc "Decode `client/hello`."
  @spec decode_client_hello(binary()) :: {:ok, client_hello()} | {:error, term()}
  def decode_client_hello(text),
    do: decode_as(text, "client/hello", &parse_client_hello_payload/1)

  defp parse_client_hello_payload(payload) do
    with {:ok, name} <- fetch_string(payload, "name"),
         {:ok, device_info} <- parse_optional_device_info(payload),
         {:ok, supported_roles} <- fetch_string_list(payload, "supported_roles"),
         {:ok, pair_methods_raw} <- fetch_map(payload, "supported_pair_methods"),
         {:ok, pair_methods} <- parse_supported_pair_methods(pair_methods_raw),
         {:ok, unpaired_access_raw} <- fetch_map(payload, "unpaired_access"),
         {:ok, unpaired_enabled} <- fetch_boolean(unpaired_access_raw, "enabled") do
      {:ok,
       %{
         name: name,
         device_info: device_info,
         supported_roles: supported_roles,
         supported_pair_methods: pair_methods,
         unpaired_access: %{enabled: unpaired_enabled}
       }}
    end
  end

  defp encode_device_info(nil), do: nil

  defp encode_device_info(info) when is_map(info) do
    [:product_name, :manufacturer, :software_version, :mac_address]
    |> Enum.map(&{&1, Map.get(info, &1)})
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new(fn {key, value} ->
      {Atom.to_string(key), truncate_name(value)}
    end)
  end

  defp parse_optional_device_info(payload) do
    case Map.get(payload, "device_info") do
      nil ->
        {:ok, nil}

      info when is_map(info) ->
        {:ok,
         %{}
         |> maybe_put(:product_name, Map.get(info, "product_name"))
         |> maybe_put(:manufacturer, Map.get(info, "manufacturer"))
         |> maybe_put(:software_version, Map.get(info, "software_version"))
         |> maybe_put(:mac_address, Map.get(info, "mac_address"))}

      _other ->
        {:error, {:invalid_field, "device_info"}}
    end
  end

  defp encode_supported_pair_methods(methods) when is_map(methods) do
    Map.new(methods, fn {method, descriptor} ->
      {encode_pair_method(method), encode_pair_method_descriptor(descriptor)}
    end)
  end

  defp encode_pair_method_descriptor(descriptor) do
    %{}
    |> maybe_put("locations", Map.get(descriptor, :locations))
    |> maybe_put("out_channels", Map.get(descriptor, :out_channels))
    |> maybe_put("formats", Map.get(descriptor, :formats))
  end

  # Unknown method keys are ignored, as a server must (`pairing.md`).
  defp parse_supported_pair_methods(raw) do
    Enum.reduce_while(raw, {:ok, %{}}, fn {key, descriptor}, {:ok, acc} ->
      case {decode_pair_method(key), descriptor} do
        {{:unknown, _}, _descriptor} ->
          {:cont, {:ok, acc}}

        {method, descriptor} when is_map(descriptor) ->
          {:cont, {:ok, Map.put(acc, method, parse_pair_method_descriptor(descriptor))}}

        {_method, _other} ->
          {:halt, {:error, {:invalid_field, "supported_pair_methods"}}}
      end
    end)
  end

  defp parse_pair_method_descriptor(descriptor) do
    %{}
    |> maybe_put(:locations, Map.get(descriptor, "locations"))
    |> maybe_put(:out_channels, Map.get(descriptor, "out_channels"))
    |> maybe_put(:formats, Map.get(descriptor, "formats"))
  end

  defp encode_pair_method(:dynamic_pairing_code), do: "dynamic_pairing_code"
  defp encode_pair_method(:pairing_psk), do: "pairing_psk"
  defp encode_pair_method(:static_pairing_code), do: "static_pairing_code"

  defp decode_pair_method("dynamic_pairing_code"), do: :dynamic_pairing_code
  defp decode_pair_method("pairing_psk"), do: :pairing_psk
  defp decode_pair_method("static_pairing_code"), do: :static_pairing_code
  defp decode_pair_method(other), do: {:unknown, other}

  defp encode_pairing_format(:digits), do: "digits"
  defp encode_pairing_format(:qr_code), do: "qr_code"

  defp decode_pairing_format("digits"), do: :digits
  defp decode_pairing_format("qr_code"), do: :qr_code
  defp decode_pairing_format(other) when is_binary(other), do: {:unknown, other}

  # -- server/activate --

  @doc "Encode `server/activate`."
  @spec encode_server_activate(server_activate()) :: binary()
  def encode_server_activate(fields) when is_map(fields) do
    payload =
      %{}
      |> Map.put("activities", fields |> Map.fetch!(:activities) |> Enum.map(&encode_activity/1))
      |> maybe_put("active_roles", Map.get(fields, :active_roles))
      |> maybe_put("pairing", fields |> Map.get(:pairing) |> encode_pairing_params())

    encode_message("server/activate", payload)
  end

  @doc "Decode `server/activate`, extracting `active_roles` and the pairing method (ground truth §2/§7)."
  @spec decode_server_activate(binary()) :: {:ok, server_activate()} | {:error, term()}
  def decode_server_activate(text),
    do: decode_as(text, "server/activate", &parse_server_activate_payload/1)

  defp parse_server_activate_payload(payload) do
    with {:ok, activities_raw} <- fetch_list(payload, "activities"),
         {:ok, activities} <- map_ok(activities_raw, &decode_activity/1),
         {:ok, active_roles} <- parse_optional_string_list(payload, "active_roles"),
         :ok <- unique_activities(activities),
         {:ok, pairing} <- activation_pairing(payload, activities) do
      active_roles = if active_roles, do: Enum.uniq(active_roles)
      {:ok, %{activities: activities, active_roles: active_roles, pairing: pairing}}
    end
  end

  defp encode_pairing_params(nil), do: nil

  defp encode_pairing_params(params) do
    %{}
    |> Map.put("method", encode_pair_method(Map.fetch!(params, :method)))
    |> maybe_put("format", params |> Map.get(:format) |> then(&(&1 && encode_pairing_format(&1))))
  end

  defp unique_activities(activities) do
    if Enum.uniq(activities) == activities,
      do: :ok,
      else: {:error, {:invalid_field, "activities"}}
  end

  defp activation_pairing(payload, activities) do
    if :pairing in activities do
      parse_pairing_params(Map.get(payload, "pairing"))
    else
      {:ok, nil}
    end
  end

  defp parse_pairing_params(params) when is_map(params) do
    with {:ok, method} <- fetch_string(params, "method") do
      case {method, Map.fetch(params, "format")} do
        {"dynamic_pairing_code", :error} ->
          {:error, {:missing_field, "pairing.format"}}

        {_, :error} ->
          {:ok, %{method: decode_pair_method(method), format: nil}}

        {_, {:ok, format}} when is_binary(format) ->
          {:ok, %{method: decode_pair_method(method), format: decode_pairing_format(format)}}

        _ ->
          {:error, {:invalid_field, "pairing.format"}}
      end
    end
  end

  defp parse_pairing_params(_), do: {:error, {:invalid_field, "pairing"}}

  defp encode_activity(:playback), do: "playback"
  defp encode_activity(:pairing), do: "pairing"

  # An unrecognized value in a known field follows that field's rules
  # (`messaging.md` "Forward compatibility"): an activity set holding one is not
  # an allowed set, which the FSM answers with `client/goodbye` `unauthorized`.
  # It decodes to `{:unknown, string}` (no new atom) so the FSM can say so.
  defp decode_activity("playback"), do: {:ok, :playback}
  defp decode_activity("pairing"), do: {:ok, :pairing}
  defp decode_activity(other) when is_binary(other), do: {:ok, {:unknown, other}}
  defp decode_activity(other), do: {:error, {:invalid_field, {"activities", other}}}

  # -- client/time / server/time --

  @doc "Encode `client/time`."
  @spec encode_client_time(integer()) :: binary()
  def encode_client_time(client_transmitted_us) when is_integer(client_transmitted_us) do
    encode_message("client/time", %{"client_transmitted" => client_transmitted_us})
  end

  @doc "Decode `client/time`."
  @spec decode_client_time(binary()) :: {:ok, %{client_transmitted: integer()}} | {:error, term()}
  def decode_client_time(text), do: decode_as(text, "client/time", &parse_client_time_payload/1)

  @doc """
  Encode `server/time`. Field names/units match ground truth §6 exactly:
  all three are server- or client-clock microseconds, not epoch time.
  """
  @spec encode_server_time(integer(), integer(), integer()) :: binary()
  def encode_server_time(client_transmitted_us, server_received_us, server_transmitted_us)
      when is_integer(client_transmitted_us) and is_integer(server_received_us) and
             is_integer(server_transmitted_us) do
    encode_message("server/time", %{
      "client_transmitted" => client_transmitted_us,
      "server_received" => server_received_us,
      "server_transmitted" => server_transmitted_us
    })
  end

  @doc """
  Decode `server/time`. The caller derives the `ClockFilter.update/5`
  measurement from these three fields plus its own local receive time (T4) —
  see ground truth §6.
  """
  @spec decode_server_time(binary()) ::
          {:ok,
           %{
             client_transmitted: integer(),
             server_received: integer(),
             server_transmitted: integer()
           }}
          | {:error, term()}
  def decode_server_time(text), do: decode_as(text, "server/time", &parse_server_time_payload/1)

  defp parse_client_time_payload(payload) do
    with {:ok, client_transmitted} <- fetch_integer(payload, "client_transmitted") do
      {:ok, %{client_transmitted: client_transmitted}}
    end
  end

  defp parse_server_time_payload(payload) do
    with {:ok, client_transmitted} <- fetch_integer(payload, "client_transmitted"),
         {:ok, server_received} <- fetch_integer(payload, "server_received"),
         {:ok, server_transmitted} <- fetch_integer(payload, "server_transmitted") do
      {:ok,
       %{
         client_transmitted: client_transmitted,
         server_received: server_received,
         server_transmitted: server_transmitted
       }}
    end
  end

  # -- client/state (source object) --

  @doc """
  Encode `client/state`. `source` is `nil` to omit the object entirely (no
  active `source` role), otherwise a `t:client_state_source/0` whose
  `signal` is required. `client` is the optional client-level object, sent
  only by a client that supports a client-level command. Full state only:
  every message with an object carries its complete state, and the update an
  activation requires MUST include the role's object (`messaging.md`
  `client/state`). Names are truncated to their 64-byte UTF-8 cap.
  """
  @spec encode_client_state(boolean(), client_state_source() | nil, client_state_client() | nil) ::
          binary()
  def encode_client_state(available, source \\ nil, client \\ nil) when is_boolean(available) do
    payload =
      %{"available" => available}
      |> maybe_put("client", encode_client_state_client(client))
      |> maybe_put("source", encode_client_state_source(source))

    encode_message("client/state", payload)
  end

  @doc """
  Decode `client/state`. A `source` object must carry `signal`; unknown
  `supported_commands` entries are dropped, as a server must ignore them.
  """
  @spec decode_client_state(binary()) ::
          {:ok,
           %{
             available: boolean(),
             client: client_state_client() | nil,
             source: client_state_source() | nil
           }}
          | {:error, term()}
  def decode_client_state(text),
    do: decode_as(text, "client/state", &parse_client_state_payload/1)

  defp encode_client_state_client(nil), do: nil

  defp encode_client_state_client(%{supported_commands: commands, name: name}) do
    %{
      "supported_commands" => Enum.map(commands, &encode_extra_command/1),
      "name" => truncate_name(name)
    }
  end

  defp encode_client_state_source(nil), do: nil

  defp encode_client_state_source(%{signal: signal} = source) do
    commands = Map.get(source, :supported_commands)
    name = Map.get(source, :name)

    %{"signal" => encode_signal(signal)}
    |> maybe_put("supported_commands", encode_source_commands(commands))
    |> maybe_put("name", name && truncate_name(name))
  end

  # The source object's list is absent, not empty, when it accepts none.
  defp encode_source_commands(nil), do: nil
  defp encode_source_commands([]), do: nil
  defp encode_source_commands(commands), do: Enum.map(commands, &encode_extra_command/1)

  defp encode_signal(:present), do: "present"
  defp encode_signal(:absent), do: "absent"

  defp encode_extra_command(:set_name), do: "set_name"

  defp parse_client_state_payload(payload) do
    with {:ok, available} <- fetch_boolean(payload, "available"),
         {:ok, client} <- parse_optional_client_state_client(payload),
         {:ok, source} <- parse_optional_client_state_source(payload) do
      {:ok, %{available: available, client: client, source: source}}
    end
  end

  defp parse_optional_client_state_client(payload) do
    case Map.get(payload, "client") do
      nil ->
        {:ok, nil}

      client when is_map(client) ->
        with {:ok, commands} <- fetch_string_list(client, "supported_commands"),
             {:ok, name} <- fetch_string(client, "name"),
             :ok <- check_name_bytes("client.name", name) do
          {:ok, %{supported_commands: decode_extra_commands(commands), name: name}}
        end

      _other ->
        {:error, {:invalid_field, "client"}}
    end
  end

  defp parse_optional_client_state_source(payload) do
    case Map.get(payload, "source", :absent) do
      :absent ->
        {:ok, nil}

      source when is_map(source) ->
        with {:ok, signal} <- parse_signal(source),
             {:ok, commands} <- parse_optional_string_list(source, "supported_commands"),
             {:ok, name} <- parse_optional_source_name(source) do
          {:ok,
           %{
             signal: signal,
             supported_commands: commands && decode_extra_commands(commands),
             name: name
           }}
        end

      _other ->
        {:error, {:invalid_field, "source"}}
    end
  end

  defp parse_signal(source) do
    case Map.fetch(source, "signal") do
      {:ok, "present"} -> {:ok, :present}
      {:ok, "absent"} -> {:ok, :absent}
      {:ok, other} -> {:error, {:invalid_field, {"source.signal", other}}}
      :error -> {:error, {:missing_field, "source.signal"}}
    end
  end

  defp parse_optional_source_name(map) do
    case Map.get(map, "name") do
      nil ->
        {:ok, nil}

      name when is_binary(name) ->
        with :ok <- check_name_bytes("source.name", name), do: {:ok, name}

      _other ->
        {:error, {:invalid_field, "source.name"}}
    end
  end

  defp decode_extra_commands(commands),
    do: for("set_name" <- commands, do: :set_name)

  # -- server/command (source object) --

  @doc """
  Encode `server/command`. `source` is `nil` to omit the object (no command
  for the source role in this message), otherwise a `t:encodable_source_command/0`
  (`unsupported_format` is sent only when `true`).
  """
  @spec encode_server_command(encodable_source_command() | nil) :: binary()
  def encode_server_command(source \\ nil) do
    payload = %{} |> maybe_put("source", encode_server_command_source(source))
    encode_message("server/command", payload)
  end

  @doc """
  Decode `server/command`. A source `command` outside `start`/`stop`/
  `set_name` decodes to `{:unknown, string}` — the client ignores it
  (`roles/source/v1.md`: commands not in its `supported_commands` are
  ignored), it is not a protocol error.
  """
  @spec decode_server_command(binary()) ::
          {:ok, %{source: source_command() | nil}} | {:error, term()}
  def decode_server_command(text),
    do: decode_as(text, "server/command", &parse_server_command_payload/1)

  defp encode_server_command_source(nil), do: nil
  defp encode_server_command_source(%{command: :start}), do: %{"command" => "start"}

  defp encode_server_command_source(%{command: :stop} = command) do
    flag = if Map.get(command, :unsupported_format), do: true
    maybe_put(%{"command" => "stop"}, "unsupported_format", flag)
  end

  defp encode_server_command_source(%{command: :set_name, name: name}),
    do: %{"command" => "set_name", "name" => name}

  defp parse_server_command_payload(payload) do
    with {:ok, source} <- parse_optional_server_command_source(payload) do
      {:ok, %{source: source}}
    end
  end

  defp parse_optional_server_command_source(payload) do
    case Map.get(payload, "source", :absent) do
      :absent -> {:ok, nil}
      source when is_map(source) -> parse_source_command(source)
      _other -> {:error, {:invalid_field, "source"}}
    end
  end

  defp parse_source_command(source) do
    case fetch_string(source, "command") do
      {:ok, "start"} ->
        {:ok, %{command: :start}}

      {:ok, "stop"} ->
        case Map.get(source, "unsupported_format", false) do
          flag when is_boolean(flag) -> {:ok, %{command: :stop, unsupported_format: flag}}
          _other -> {:error, {:invalid_field, "source.unsupported_format"}}
        end

      {:ok, "set_name"} ->
        with {:ok, name} <- fetch_string(source, "name"),
             :ok <- check_name_bytes("source.name", name) do
          {:ok, %{command: :set_name, name: plain_text(name)}}
        end

      {:ok, other} ->
        {:ok, %{command: {:unknown, other}}}

      {:error, _} = error ->
        error
    end
  end

  # -- client-stream/start / client-stream/end --

  @doc """
  Encode `client-stream/start`. `codec_header` uses **standard** (padded)
  Base64 — a different alphabet/padding convention than every other binary
  field in this protocol, which is base64url without padding (ground truth
  §7). `nil` omits the field, correct for `pcm`/`opus`.
  """
  @spec encode_client_stream_start(client_stream_start()) :: binary()
  def encode_client_stream_start(fields) when is_map(fields) do
    source =
      %{}
      |> Map.put("codec", encode_codec(Map.fetch!(fields, :codec)))
      |> Map.put("channels", Map.fetch!(fields, :channels))
      |> Map.put("sample_rate", Map.fetch!(fields, :sample_rate))
      |> Map.put("bit_depth", Map.fetch!(fields, :bit_depth))
      |> maybe_put("codec_header", fields |> Map.get(:codec_header) |> encode_codec_header())

    encode_message("client-stream/start", %{"source" => source})
  end

  @doc "Decode `client-stream/start`."
  @spec decode_client_stream_start(binary()) :: {:ok, client_stream_start()} | {:error, term()}
  def decode_client_stream_start(text),
    do: decode_as(text, "client-stream/start", &parse_client_stream_start_payload/1)

  @doc """
  Encode `client-stream/end`. `roles` is a non-empty list of role names
  (e.g. `["source"]`), or `nil` to omit it, which ends every open
  client-to-server stream.
  """
  @spec encode_client_stream_end([String.t(), ...] | nil) :: binary()
  def encode_client_stream_end(roles \\ nil)
      when is_nil(roles) or (is_list(roles) and roles != []) do
    encode_message("client-stream/end", maybe_put(%{}, "roles", roles))
  end

  @doc "Decode `client-stream/end`; `roles` is `nil` when omitted."
  @spec decode_client_stream_end(binary()) ::
          {:ok, %{roles: [String.t(), ...] | nil}} | {:error, term()}
  def decode_client_stream_end(text),
    do: decode_as(text, "client-stream/end", &parse_client_stream_end_payload/1)

  defp parse_client_stream_end_payload(payload) do
    case parse_optional_string_list(payload, "roles") do
      {:ok, []} -> {:error, {:invalid_field, "roles"}}
      {:ok, roles} -> {:ok, %{roles: roles}}
      {:error, _} = error -> error
    end
  end

  defp encode_codec_header(nil), do: nil
  defp encode_codec_header(data) when is_binary(data), do: base64_std_encode(data)

  defp encode_codec(:pcm), do: "pcm"
  defp encode_codec(:opus), do: "opus"
  defp encode_codec(:flac), do: "flac"

  defp decode_codec("pcm"), do: {:ok, :pcm}
  defp decode_codec("opus"), do: {:ok, :opus}
  defp decode_codec("flac"), do: {:ok, :flac}
  defp decode_codec(other), do: {:error, {:invalid_field, {"codec", other}}}

  defp parse_client_stream_start_payload(payload) do
    with {:ok, source} <- fetch_map(payload, "source"),
         {:ok, codec_str} <- fetch_string(source, "codec"),
         {:ok, codec} <- decode_codec(codec_str),
         {:ok, channels} <- fetch_integer(source, "channels"),
         {:ok, sample_rate} <- fetch_integer(source, "sample_rate"),
         {:ok, bit_depth} <- fetch_integer(source, "bit_depth"),
         {:ok, codec_header} <- parse_optional_codec_header(source) do
      {:ok,
       %{
         codec: codec,
         channels: channels,
         sample_rate: sample_rate,
         bit_depth: bit_depth,
         codec_header: codec_header
       }}
    end
  end

  defp parse_optional_codec_header(source) do
    case Map.get(source, "codec_header") do
      nil -> {:ok, nil}
      b64 when is_binary(b64) -> base64_std_decode(b64)
      _other -> {:error, {:invalid_field, "codec_header"}}
    end
  end

  # -- server/unpair --

  @doc "Encode `server/unpair` (no payload fields): a paired server drops its record."
  @spec encode_server_unpair() :: binary()
  def encode_server_unpair, do: encode_message("server/unpair", %{})

  # -- client/goodbye --

  @doc """
  Encode `client/goodbye`, sent before we close a connection to say why
  (`messaging.md` `client/goodbye`).
  """
  @spec encode_client_goodbye(goodbye_reason()) :: binary()
  def encode_client_goodbye(reason) when is_atom(reason) do
    encode_message("client/goodbye", %{"reason" => encode_goodbye_reason(reason)})
  end

  defp encode_goodbye_reason(:another_server), do: "another_server"
  defp encode_goodbye_reason(:shutdown), do: "shutdown"
  defp encode_goodbye_reason(:restart), do: "restart"
  defp encode_goodbye_reason(:user_request), do: "user_request"
  defp encode_goodbye_reason(:unauthorized), do: "unauthorized"
  defp encode_goodbye_reason(:pairing_required), do: "pairing_required"
  defp encode_goodbye_reason(:concurrent_attempt), do: "concurrent_attempt"
  defp encode_goodbye_reason(:unpaired), do: "unpaired"

  defp parse_client_goodbye_payload(payload) do
    with {:ok, reason} <- fetch_string(payload, "reason") do
      {:ok, %{reason: decode_goodbye_reason(reason)}}
    end
  end

  defp decode_goodbye_reason("another_server"), do: :another_server
  defp decode_goodbye_reason("shutdown"), do: :shutdown
  defp decode_goodbye_reason("restart"), do: :restart
  defp decode_goodbye_reason("user_request"), do: :user_request
  defp decode_goodbye_reason("unauthorized"), do: :unauthorized
  defp decode_goodbye_reason("pairing_required"), do: :pairing_required
  defp decode_goodbye_reason("concurrent_attempt"), do: :concurrent_attempt
  defp decode_goodbye_reason("unpaired"), do: :unpaired
  defp decode_goodbye_reason(other), do: {:unknown, other}

  # -- Pairing messages --

  @doc """
  Encode `client/pair-pending`: we are holding the selected attempt back
  (awaiting the operator's local gesture). `message` is an optional short
  operator-facing sentence (at most 200 bytes in UTF-8).
  """
  @spec encode_client_pair_pending(non_neg_integer(), String.t() | nil) :: binary()
  def encode_client_pair_pending(pairing_index, message \\ nil) when is_integer(pairing_index) do
    payload = maybe_put(%{"pairing_index" => pairing_index}, "message", message)
    encode_message("client/pair-pending", payload)
  end

  @doc """
  Encode `client/pair-init`, starting the pairing attempt. `commit_B` is our
  commitment to `nonce_B` (`SHA-256("sendspin-pair-commit-v1" || nonce_B)`)
  and is present only for the dynamic pairing code — `nil` omits it for the
  static pairing code and the Pairing PSK flow.
  """
  @spec encode_client_pair_init(non_neg_integer(), binary() | nil) :: binary()
  def encode_client_pair_init(pairing_index, commit_b \\ nil) when is_integer(pairing_index) do
    payload =
      %{"pairing_index" => pairing_index}
      |> maybe_put("commit_B", commit_b && b64url_encode(commit_b))

    encode_message("client/pair-init", payload)
  end

  @doc "Decode `client/pair-init`."
  @spec decode_client_pair_init(binary()) ::
          {:ok, %{pairing_index: non_neg_integer(), commit_b: binary() | nil}} | {:error, term()}
  def decode_client_pair_init(text),
    do: decode_as(text, "client/pair-init", &parse_client_pair_init_payload/1)

  @doc """
  Encode `server/pair-init`, which begins a dynamic-pairing-code round:
  the server's `nonce_A` in the first round, `nil` (no field) after a
  `client/pair-retry`.
  """
  @spec encode_server_pair_init(binary() | nil) :: binary()
  def encode_server_pair_init(nonce_a) do
    encode_message(
      "server/pair-init",
      maybe_put(%{}, "nonce_A", nonce_a && b64url_encode(nonce_a))
    )
  end

  @doc "Decode `server/pair-init`."
  @spec decode_server_pair_init(binary()) :: {:ok, %{nonce_a: binary() | nil}} | {:error, term()}
  def decode_server_pair_init(text),
    do: decode_as(text, "server/pair-init", &parse_server_pair_init_payload/1)

  defp parse_client_pair_init_payload(payload) do
    with {:ok, pairing_index} <- fetch_integer(payload, "pairing_index"),
         {:ok, commit_b} <- parse_optional_b64url(payload, "commit_B") do
      {:ok, %{pairing_index: pairing_index, commit_b: commit_b}}
    end
  end

  defp parse_server_pair_init_payload(payload) do
    with {:ok, nonce_a} <- parse_optional_b64url(payload, "nonce_A") do
      {:ok, %{nonce_a: nonce_a}}
    end
  end

  defp parse_client_pair_pending_payload(payload) do
    with {:ok, pairing_index} <- fetch_integer(payload, "pairing_index") do
      {:ok, %{pairing_index: pairing_index, message: Map.get(payload, "message")}}
    end
  end

  @doc "Encode `server/pair-auth` (server's CPace public share `Ya`)."
  @spec encode_server_pair_auth(binary()) :: binary()
  def encode_server_pair_auth(pake_msg_1) when is_binary(pake_msg_1) do
    encode_message("server/pair-auth", %{"pake_msg_1" => b64url_encode(pake_msg_1)})
  end

  @doc "Decode `server/pair-auth`."
  @spec decode_server_pair_auth(binary()) :: {:ok, %{pake_msg_1: binary()}} | {:error, term()}
  def decode_server_pair_auth(text),
    do: decode_as(text, "server/pair-auth", &parse_server_pair_auth_payload/1)

  @doc "Encode `client/pair-auth` (client's CPace public share `Yb`)."
  @spec encode_client_pair_auth(binary()) :: binary()
  def encode_client_pair_auth(pake_msg_2) when is_binary(pake_msg_2) do
    encode_message("client/pair-auth", %{"pake_msg_2" => b64url_encode(pake_msg_2)})
  end

  @doc "Decode `client/pair-auth`."
  @spec decode_client_pair_auth(binary()) :: {:ok, %{pake_msg_2: binary()}} | {:error, term()}
  def decode_client_pair_auth(text),
    do: decode_as(text, "client/pair-auth", &parse_client_pair_auth_payload/1)

  @doc "Encode `server/pair-confirm` (server's MCF tag `Ta`)."
  @spec encode_server_pair_confirm(binary()) :: binary()
  def encode_server_pair_confirm(server_kc) when is_binary(server_kc) do
    encode_message("server/pair-confirm", %{"server_kc" => b64url_encode(server_kc)})
  end

  @doc "Decode `server/pair-confirm`."
  @spec decode_server_pair_confirm(binary()) :: {:ok, %{server_kc: binary()}} | {:error, term()}
  def decode_server_pair_confirm(text),
    do: decode_as(text, "server/pair-confirm", &parse_server_pair_confirm_payload/1)

  @doc "Encode `client/pair-retry`: ask for another dynamic-pairing-code round."
  @spec encode_client_pair_retry() :: binary()
  def encode_client_pair_retry, do: encode_message("client/pair-retry", %{})

  @doc """
  Encode `client/pair-confirm` (client's MCF tag `Tb`, plus
  `wrapped_nonce_B` — the dynamic pairing code's commitment opening, sealed
  under the CPace output — when applicable; `nil` omits it for the static
  pairing code).
  """
  @spec encode_client_pair_confirm(binary(), binary() | nil) :: binary()
  def encode_client_pair_confirm(client_kc, wrapped_nonce_b \\ nil) when is_binary(client_kc) do
    payload =
      %{"client_kc" => b64url_encode(client_kc)}
      |> maybe_put("wrapped_nonce_B", wrapped_nonce_b && b64url_encode(wrapped_nonce_b))

    encode_message("client/pair-confirm", payload)
  end

  @doc "Decode `client/pair-confirm`."
  @spec decode_client_pair_confirm(binary()) ::
          {:ok, %{client_kc: binary(), wrapped_nonce_b: binary() | nil}} | {:error, term()}
  def decode_client_pair_confirm(text),
    do: decode_as(text, "client/pair-confirm", &parse_client_pair_confirm_payload/1)

  @doc """
  Encode `client/pair-finalize`. Exactly one of `:long_term_psk` (Pairing PSK
  flow) or `:wrapped_psk` (pairing-code flows) must be present — this is the wire's
  documented XOR, so unlike every other `encode_*/1` in this module the
  result is a tagged tuple rather than a bare binary.
  """
  @spec encode_client_pair_finalize(%{long_term_psk: binary()} | %{wrapped_psk: binary()}) ::
          {:ok, binary()} | {:error, term()}
  def encode_client_pair_finalize(fields) when is_map(fields) do
    case {Map.fetch(fields, :long_term_psk), Map.fetch(fields, :wrapped_psk)} do
      {{:ok, psk}, :error} when is_binary(psk) ->
        {:ok, encode_message("client/pair-finalize", %{"long_term_psk" => b64url_encode(psk)})}

      {:error, {:ok, wrapped}} when is_binary(wrapped) ->
        {:ok, encode_message("client/pair-finalize", %{"wrapped_psk" => b64url_encode(wrapped)})}

      {:error, :error} ->
        {:error, :missing_psk_field}

      _both_or_invalid ->
        {:error, :exactly_one_psk_field_required}
    end
  end

  @doc "Decode `client/pair-finalize`."
  @spec decode_client_pair_finalize(binary()) ::
          {:ok, %{long_term_psk: binary()} | %{wrapped_psk: binary()}} | {:error, term()}
  def decode_client_pair_finalize(text),
    do: decode_as(text, "client/pair-finalize", &parse_client_pair_finalize_payload/1)

  @doc "Encode `server/pair-finalize` (no payload fields)."
  @spec encode_server_pair_finalize() :: binary()
  def encode_server_pair_finalize, do: encode_message("server/pair-finalize", %{})

  @doc "Decode `server/pair-finalize`."
  @spec decode_server_pair_finalize(binary()) :: {:ok, %{}} | {:error, term()}
  def decode_server_pair_finalize(text),
    do: decode_as(text, "server/pair-finalize", &parse_empty_payload/1)

  @typedoc "One of the five documented `pair/abort` reasons (`pairing.md` `pair/abort`)."
  @type pair_abort_reason ::
          :attempt_timeout
          | :concurrent_attempt
          | :method_not_supported
          | :pairing_code_mismatch
          | :user_cancelled

  @doc "Encode a client abort with the index of the offer it answers."
  @spec encode_pair_abort(pair_abort_reason(), non_neg_integer()) :: binary()
  def encode_pair_abort(reason, index)
      when is_atom(reason) and is_integer(index) and index >= 0 do
    encode_message("pair/abort", %{
      "reason" => encode_pair_abort_reason(reason),
      "pairing_index" => index
    })
  end

  @doc """
  Decode `pair/abort`. An unrecognized reason decodes to `{:unknown, string}`
  rather than an error — mirrors `UniversalProxy.Sendspin.Pairing`'s own
  `decode_abort_reason/1` (a future spec revision could add reasons, and
  both directions of this message already tolerate that there).
  """
  @spec decode_pair_abort(binary()) ::
          {:ok, %{reason: pair_abort_reason() | {:unknown, String.t()}}} | {:error, term()}
  def decode_pair_abort(text), do: decode_as(text, "pair/abort", &parse_pair_abort_payload/1)

  defp parse_pair_abort_payload(payload) do
    with {:ok, reason_str} <- fetch_string(payload, "reason") do
      {:ok, %{reason: decode_pair_abort_reason(reason_str)}}
    end
  end

  defp encode_pair_abort_reason(:attempt_timeout), do: "attempt_timeout"
  defp encode_pair_abort_reason(:concurrent_attempt), do: "concurrent_attempt"
  defp encode_pair_abort_reason(:method_not_supported), do: "method_not_supported"
  defp encode_pair_abort_reason(:pairing_code_mismatch), do: "pairing_code_mismatch"
  defp encode_pair_abort_reason(:user_cancelled), do: "user_cancelled"

  defp decode_pair_abort_reason("attempt_timeout"), do: :attempt_timeout
  defp decode_pair_abort_reason("concurrent_attempt"), do: :concurrent_attempt
  defp decode_pair_abort_reason("method_not_supported"), do: :method_not_supported
  defp decode_pair_abort_reason("pairing_code_mismatch"), do: :pairing_code_mismatch
  defp decode_pair_abort_reason("user_cancelled"), do: :user_cancelled
  defp decode_pair_abort_reason(other), do: {:unknown, other}

  defp parse_server_pair_auth_payload(payload) do
    with {:ok, b64} <- fetch_string(payload, "pake_msg_1"),
         {:ok, bin} <- b64url_decode(b64) do
      {:ok, %{pake_msg_1: bin}}
    end
  end

  defp parse_client_pair_auth_payload(payload) do
    with {:ok, b64} <- fetch_string(payload, "pake_msg_2"),
         {:ok, bin} <- b64url_decode(b64) do
      {:ok, %{pake_msg_2: bin}}
    end
  end

  defp parse_server_pair_confirm_payload(payload) do
    with {:ok, b64} <- fetch_string(payload, "server_kc"),
         {:ok, bin} <- b64url_decode(b64) do
      {:ok, %{server_kc: bin}}
    end
  end

  defp parse_client_pair_confirm_payload(payload) do
    with {:ok, kc_b64} <- fetch_string(payload, "client_kc"),
         {:ok, client_kc} <- b64url_decode(kc_b64),
         {:ok, wrapped} <- parse_optional_b64url(payload, "wrapped_nonce_B") do
      {:ok, %{client_kc: client_kc, wrapped_nonce_b: wrapped}}
    end
  end

  defp parse_client_pair_finalize_payload(payload) do
    case {Map.fetch(payload, "long_term_psk"), Map.fetch(payload, "wrapped_psk")} do
      {{:ok, b64}, :error} ->
        with {:ok, bin} <- b64url_decode(b64), do: {:ok, %{long_term_psk: bin}}

      {:error, {:ok, b64}} ->
        with {:ok, bin} <- b64url_decode(b64), do: {:ok, %{wrapped_psk: bin}}

      {:error, :error} ->
        {:error, :missing_psk_field}

      {{:ok, _}, {:ok, _}} ->
        {:error, :exactly_one_psk_field_required}
    end
  end

  defp parse_optional_b64url(payload, key) do
    case Map.get(payload, key) do
      nil -> {:ok, nil}
      b64 when is_binary(b64) -> b64url_decode(b64)
      _other -> {:error, {:invalid_field, key}}
    end
  end

  defp parse_empty_payload(_payload), do: {:ok, %{}}

  defp parse_client_init_payload(payload) do
    with {:ok, client_id} <- fetch_string(payload, "client_id"),
         {:ok, version} <- fetch_integer(payload, "version"),
         {:ok, suite} <- fetch_string(payload, "suite") do
      {:ok, %{client_id: client_id, version: version, suite: suite}}
    end
  end

  defp parse_server_init_payload(payload) do
    with {:ok, server_id} <- fetch_string(payload, "server_id"),
         {:ok, version} <- fetch_integer(payload, "version") do
      {:ok, %{server_id: server_id, version: version}}
    end
  end

  defp parse_noise_handshake_payload(payload) do
    with {:ok, b64} <- fetch_string(payload, "data"),
         {:ok, data} <- b64url_decode(b64) do
      {:ok, %{data: data}}
    end
  end

  # -- Generic dispatch table (used by decode_message/1) --

  defp type_tag_and_parser("client/init"), do: {:client_init, &parse_client_init_payload/1}
  defp type_tag_and_parser("server/init"), do: {:server_init, &parse_server_init_payload/1}

  defp type_tag_and_parser("noise/handshake"),
    do: {:noise_handshake, &parse_noise_handshake_payload/1}

  defp type_tag_and_parser("server/hello"), do: {:server_hello, &parse_server_hello_payload/1}
  defp type_tag_and_parser("client/hello"), do: {:client_hello, &parse_client_hello_payload/1}

  defp type_tag_and_parser("server/activate"),
    do: {:server_activate, &parse_server_activate_payload/1}

  defp type_tag_and_parser("client/time"), do: {:client_time, &parse_client_time_payload/1}
  defp type_tag_and_parser("server/time"), do: {:server_time, &parse_server_time_payload/1}
  defp type_tag_and_parser("client/state"), do: {:client_state, &parse_client_state_payload/1}

  defp type_tag_and_parser("server/command"),
    do: {:server_command, &parse_server_command_payload/1}

  defp type_tag_and_parser("client-stream/start"),
    do: {:client_stream_start, &parse_client_stream_start_payload/1}

  defp type_tag_and_parser("client-stream/end"),
    do: {:client_stream_end, &parse_client_stream_end_payload/1}

  defp type_tag_and_parser("client/pair-pending"),
    do: {:client_pair_pending, &parse_client_pair_pending_payload/1}

  defp type_tag_and_parser("client/pair-init"),
    do: {:client_pair_init, &parse_client_pair_init_payload/1}

  defp type_tag_and_parser("client/pair-retry"), do: {:client_pair_retry, &parse_empty_payload/1}

  defp type_tag_and_parser("server/pair-init"),
    do: {:server_pair_init, &parse_server_pair_init_payload/1}

  defp type_tag_and_parser("server/pair-auth"),
    do: {:server_pair_auth, &parse_server_pair_auth_payload/1}

  defp type_tag_and_parser("client/pair-auth"),
    do: {:client_pair_auth, &parse_client_pair_auth_payload/1}

  defp type_tag_and_parser("server/pair-confirm"),
    do: {:server_pair_confirm, &parse_server_pair_confirm_payload/1}

  defp type_tag_and_parser("client/pair-confirm"),
    do: {:client_pair_confirm, &parse_client_pair_confirm_payload/1}

  defp type_tag_and_parser("client/pair-finalize"),
    do: {:client_pair_finalize, &parse_client_pair_finalize_payload/1}

  defp type_tag_and_parser("server/pair-finalize"),
    do: {:server_pair_finalize, &parse_empty_payload/1}

  defp type_tag_and_parser("pair/abort"), do: {:pair_abort, &parse_pair_abort_payload/1}
  defp type_tag_and_parser("server/unpair"), do: {:server_unpair, &parse_empty_payload/1}

  defp type_tag_and_parser("client/goodbye"),
    do: {:client_goodbye, &parse_client_goodbye_payload/1}

  # Controller and group-leave messages this module never encodes. They are
  # recognized only so a receiver can apply their client-to-server direction;
  # their payloads are not validated.
  defp type_tag_and_parser("client/command"), do: {:client_command, &parse_empty_payload/1}
  defp type_tag_and_parser("client/leave"), do: {:client_leave, &parse_empty_payload/1}
  defp type_tag_and_parser("group/update"), do: {:group_update, &parse_group_update_payload/1}
  defp type_tag_and_parser(_other), do: nil

  defp tag_result(tag, {:ok, parsed}), do: {:ok, {tag, parsed}}
  defp tag_result(_tag, {:error, _} = error), do: error

  # -- Shared decode plumbing --

  defp decode_as(text, expected_type, parser) do
    case decode_envelope(text) do
      {:ok, ^expected_type, payload} -> parser.(payload)
      {:ok, other, _payload} -> {:error, {:unexpected_type, expected_type, other}}
      {:error, _} = error -> error
    end
  end

  # -- Field-extraction helpers --

  defp fetch_string(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      {:ok, _other} -> {:error, {:invalid_field, key}}
      :error -> {:error, {:missing_field, key}}
    end
  end

  defp fetch_integer(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} when is_integer(value) -> {:ok, value}
      {:ok, value} when is_float(value) and trunc(value) == value -> {:ok, trunc(value)}
      {:ok, _other} -> {:error, {:invalid_field, key}}
      :error -> {:error, {:missing_field, key}}
    end
  end

  defp fetch_boolean(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} when is_boolean(value) -> {:ok, value}
      {:ok, _other} -> {:error, {:invalid_field, key}}
      :error -> {:error, {:missing_field, key}}
    end
  end

  defp fetch_map(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} when is_map(value) -> {:ok, value}
      {:ok, _other} -> {:error, {:invalid_field, key}}
      :error -> {:error, {:missing_field, key}}
    end
  end

  defp fetch_list(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} when is_list(value) -> {:ok, value}
      {:ok, _other} -> {:error, {:invalid_field, key}}
      :error -> {:error, {:missing_field, key}}
    end
  end

  defp fetch_string_list(map, key) do
    with {:ok, list} <- fetch_list(map, key) do
      if Enum.all?(list, &is_binary/1) do
        {:ok, list}
      else
        {:error, {:invalid_field, key}}
      end
    end
  end

  defp parse_optional_string_list(map, key) do
    case Map.fetch(map, key) do
      :error ->
        {:ok, nil}

      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1) do
          {:ok, list}
        else
          {:error, {:invalid_field, key}}
        end

      _other ->
        {:error, {:invalid_field, key}}
    end
  end

  defp check_name_bytes(field, text) do
    if byte_size(text) <= @max_name_bytes, do: :ok, else: {:error, {:out_of_range, field}}
  end

  defp truncate_name(text), do: truncate_utf8(text, @max_name_bytes)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp map_ok(list, fun) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  # -- Base64 helpers --
  #
  # Two distinct alphabets on purpose: everything except `codec_header` is
  # base64url without padding; `codec_header` alone is standard Base64 with
  # padding (ground truth §7) — don't reuse one helper for both.

  defp b64url_encode(data) when is_binary(data), do: Base.url_encode64(data, padding: false)

  defp b64url_decode(text) when is_binary(text) do
    case Base.url_decode64(text, padding: false) do
      {:ok, data} -> {:ok, data}
      :error -> {:error, :invalid_base64}
    end
  end

  defp base64_std_encode(data) when is_binary(data), do: Base.encode64(data)

  defp base64_std_decode(text) when is_binary(text) do
    case Base.decode64(text) do
      {:ok, data} -> {:ok, data}
      :error -> {:error, :invalid_base64}
    end
  end
end
