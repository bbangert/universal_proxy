defmodule UniversalProxy.Audio.Input.Store do
  @moduledoc """
  DETS-backed persistence for Sendspin audio-**input** (capture card)
  configuration and pairing records.

  Keyed by `{slot_sub, vendor_id, product_id}` — the same shape as
  `UniversalProxy.Audio.Store` and `UniversalProxy.UART.Store`. For
  built-in capture devices the VID/PID slots are `nil` and `slot_sub`
  is the long ALSA card name.

  Stored value shape:

      %{
        friendly_name: String.t(),
        client_keypair: {pub :: <<_::256>>, priv :: binary()} | nil,
        pairing_psk: <<_::256>> | nil,
        pairings: [
          %{
            psk: <<_::256>>,
            psk_id: String.t(),
            server_id: String.t(),
            paired_at: DateTime.t(),
            last_used: DateTime.t()
          }
        ],
        # only the fields a user set; absent until then (see below)
        line_sense: %{optional(:enabled) => boolean(), optional(:threshold_dbfs) => -90..-20}
      }

  Unlike `Audio.Store`'s `client_id` (generated eagerly on every save),
  `client_keypair` is generated **lazily** on first use via
  `ensure_client_keypair/2` — a config with no pairing yet has every
  pairing-related field `nil`, including the keypair, until something
  actually needs it (the connection FSM sending `client/init`). This
  mirrors the Sendspin ground-truth note that the static keypair is a
  long-lived identity, persisted across reboots, that must be stable
  across reconnections.

  `pairing_psk` is the input's Sendspin **pairing PSK** — the secret behind
  its pairing token (`pairing_token/2`), which an operator pastes into
  Music Assistant to pair over the Pairing PSK method. Like the keypair it is
  minted lazily from the CSPRNG (`ensure_pairing_psk/2`), long-lived, and
  not pairing *state*: a pairing does not consume it and `clear_pairing/2`
  leaves it alone. `regenerate_pairing_psk/2` replaces it (the operator's
  "Regenerate pairing token").

  `pairings` are the input's **pairing records** (`pairing.md` "Pairing
  Records"): one long-term PSK per server it has paired with, bound to that
  server's `server_id`. Up to 8 are kept; a new pairing replaces the record
  for the same server, else is added, evicting the least recently used record
  — never the one the caller marks as backing its open connection — so a
  pairing never fails for lack of storage.

  Rows written before Sendspin 1.0.0-rc1 held one flat record (`psk`,
  `psk_id`, `psk_category`, `server_id`, `paired_at`). They are converted on
  read: a record with a 32-byte PSK and a `server_id` becomes the first entry
  of `pairings` (its `psk_id` recomputed, not trusted), anything else is
  dropped, and the flat keys are discarded on the next write.

  `line_sense` is the input's signal-presence detection setting
  (`Audio.Input.LineSense`): on by default at a peak threshold of −60 dBFS,
  adjustable with `save_line_sense/3`. Reads (`get_config/2`,
  `all_configs/1`) always return both fields, but the row stores only the
  fields a user set through `save_line_sense/3` — `%{enabled: false}`,
  `%{threshold_dbfs: -50}` or both — and no `line_sense` key at all until
  then. Every other field resolves to the current default when it is read, so
  a change to a default reaches every input whose owner never set that field.
  Setting a field to the value it already defaults to still stores it: the
  user chose it, and a later change of default leaves it alone.

  Only `save_line_sense/3` writes the key. Every other write (`save_config/3`,
  which ignores a `line_sense` param, and the pairing and keypair writes)
  carries the stored value over exactly as it is. A stored field that is
  malformed reads as the default and is dropped at the next
  `save_line_sense/3`. Firmware older than line sensing drops the key on its
  first write to the row.

  The file holds private key material, so it is kept owner-only (`0600`).

  ## Client id changes

  Whenever a keypair is generated and persisted for a key (the first one, or
  one replacing a missing or malformed row, from whichever caller: a token
  request, the source's handshake, `ensure_client_id/3`), its public
  `client_id` is broadcast:

      "sendspin:input_client_id"  {:sendspin_input_client_id, %{key: key, client_id: id}}

  Only the key and the id: never key material. A read of an existing keypair
  broadcasts nothing.

  The DETS file lives on the writable data partition on Nerves
  (`/data/audio_inputs.dets`) and in `_build/` on the host for
  development. Tests can override via the `:dets_path`, `:table`, `:name`
  and `:pubsub` (default `UniversalProxy.PubSub`) options to `start_link/1`.
  """

  use GenServer

  require Logger

  alias UniversalProxy.Audio.Params
  alias UniversalProxy.Sendspin.Noise
  alias UniversalProxy.Sendspin.Pairing
  alias UniversalProxy.Sendspin.PairingToken

  @default_table :audio_inputs
  @pubsub UniversalProxy.PubSub
  @client_id_topic "sendspin:input_client_id"

  @type slot_sub :: String.t()
  @type vendor_id :: non_neg_integer() | nil
  @type product_id :: non_neg_integer() | nil
  @type input_key :: {slot_sub(), vendor_id(), product_id()}

  @type keypair :: {pub :: <<_::256>>, priv :: binary()}

  @type config :: %{
          optional(:last_playback_server) => String.t(),
          friendly_name: String.t(),
          client_keypair: keypair() | nil,
          pairing_psk: <<_::256>> | nil,
          pairings: [pairing_record()],
          line_sense: line_sense()
        }

  @type line_sense :: %{enabled: boolean(), threshold_dbfs: -90..-20}

  @type pairing_record :: %{
          psk: <<_::256>>,
          psk_id: String.t(),
          server_id: String.t(),
          paired_at: DateTime.t(),
          last_used: DateTime.t()
        }

  # `pairing.md`: a client MUST be able to store at least 5 records.
  @max_pairings 8

  @legacy_pairing_keys [:psk, :psk_id, :psk_category, :server_id, :paired_at]

  @line_sense_defaults %{enabled: true, threshold_dbfs: -60}
  @threshold_min -90
  @threshold_max -20

  defguardp is_threshold(value)
            when is_integer(value) and value >= @threshold_min and value <= @threshold_max

  # -- Client API --

  @doc "The PubSub topic a newly persisted keypair's `client_id` is broadcast on."
  @spec client_id_topic() :: String.t()
  def client_id_topic, do: @client_id_topic

  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Save or update an audio-input configuration keyed by
  `{slot_sub, vid, pid}`. Missing fields fall back to defaults
  (`friendly_name: slot_sub`, everything pairing-related `nil`) —
  explicit `nil`/`false` values supplied in `params` are preserved
  rather than clobbered (presence-check merge, see `pick/4`). Keys other
  than `friendly_name`, `client_keypair`, `pairing_psk` and `pairings` are
  ignored, `line_sense` included (atom or string key): only
  `save_line_sense/3` writes it, and this keeps its stored value as it is.

  Returns `:ok` on success or `{:error, reason}` if DETS rejects the
  write (e.g. `:system_limit` on a full data partition).
  """
  @spec save_config(GenServer.server(), input_key(), map()) :: :ok | {:error, term()}
  def save_config(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, params)
      when is_binary(slot_sub) and is_map(params) do
    GenServer.call(server, {:save, key, params})
  end

  @doc "Look up a saved configuration. Returns `{:ok, map}` or `:error`."
  @spec get_config(GenServer.server(), input_key()) :: {:ok, config()} | :error
  def get_config(server \\ __MODULE__, {slot_sub, _vid, _pid} = key) when is_binary(slot_sub) do
    GenServer.call(server, {:get, key})
  end

  @doc """
  Delete a saved configuration. Returns `:ok` on success or
  `{:error, reason}` if DETS rejects the write.
  """
  @spec delete_config(GenServer.server(), input_key()) :: :ok | {:error, term()}
  def delete_config(server \\ __MODULE__, {slot_sub, _vid, _pid} = key)
      when is_binary(slot_sub) do
    GenServer.call(server, {:delete, key})
  end

  @doc "Return every saved configuration as a `%{key => config}` map."
  @spec all_configs(GenServer.server()) :: %{input_key() => config()}
  def all_configs(server \\ __MODULE__) do
    GenServer.call(server, :all)
  end

  @doc """
  Get the persisted X25519 static keypair for `key`, generating and
  persisting one via `Noise.generate_static_keypair/0` if none exists
  yet. Stable across calls and across process restarts (the keypair is
  the Sendspin client's long-lived identity — see moduledoc).

  Returns `{:ok, {pub, priv}}` or `{:error, reason}` if DETS rejects a
  first-use write.
  """
  @spec ensure_client_keypair(GenServer.server(), input_key()) ::
          {:ok, keypair()} | {:error, term()}
  def ensure_client_keypair(server \\ __MODULE__, {slot_sub, _vid, _pid} = key)
      when is_binary(slot_sub) do
    GenServer.call(server, {:ensure_keypair, key})
  end

  @doc """
  The Sendspin `client_id` of `key`'s static keypair (see `client_id/1`),
  which is generated and persisted first exactly as
  `ensure_client_keypair/2` does: when none exists yet, or the stored one is
  malformed (logged as a warning; a new keypair is a new client id). Only
  the id leaves this process, so callers outside the input subsystem never
  hold the private key.

  Returns `{:ok, client_id}` or `{:error, reason}` if DETS rejects the
  write; exits if `server` doesn't answer within `timeout`.
  """
  @spec ensure_client_id(GenServer.server(), input_key(), timeout()) ::
          {:ok, String.t()} | {:error, term()}
  def ensure_client_id(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, timeout \\ 5_000)
      when is_binary(slot_sub) do
    GenServer.call(server, {:ensure_client_id, key}, timeout)
  end

  @doc """
  The Sendspin `client_id` of `key`'s stored keypair, without generating
  one: `:error` when there is none or it is malformed (`ensure_client_id/3`
  replaces it). Exits if `server` doesn't answer within `timeout`.
  """
  @spec fetch_client_id(GenServer.server(), input_key(), timeout()) ::
          {:ok, String.t()} | :error
  def fetch_client_id(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, timeout \\ 5_000)
      when is_binary(slot_sub) do
    GenServer.call(server, {:fetch_client_id, key}, timeout)
  end

  @doc """
  Get the persisted pairing PSK for `key`, minting and persisting a fresh
  32-byte CSPRNG one if none exists yet. Stable across calls and restarts.

  Returns `{:ok, psk}` or `{:error, reason}` if DETS rejects a first-use
  write. The PSK is a long-lived pairing secret: never log or broadcast it.
  """
  @spec ensure_pairing_psk(GenServer.server(), input_key()) ::
          {:ok, <<_::256>>} | {:error, term()}
  def ensure_pairing_psk(server \\ __MODULE__, {slot_sub, _vid, _pid} = key)
      when is_binary(slot_sub) do
    GenServer.call(server, {:ensure_pairing_psk, key})
  end

  @doc """
  The input's version-0 Sendspin pairing token (`"SP:0…"`), built from its
  static public key and pairing PSK — both minted on first use.

  `{:ok, token}` or `{:error, reason}`; the token never appears in any other
  return value, so it cannot leak through a logged error tuple.
  """
  @spec pairing_token(GenServer.server(), input_key()) :: {:ok, String.t()} | {:error, term()}
  def pairing_token(server \\ __MODULE__, {slot_sub, _vid, _pid} = key)
      when is_binary(slot_sub) do
    with {:ok, {pub, _priv}} <- ensure_client_keypair(server, key),
         {:ok, pairing_psk} <- ensure_pairing_psk(server, key) do
      {:ok, PairingToken.encode_psk_token(pub, pairing_psk)}
    end
  end

  @doc """
  The Sendspin `client_id` for a static public key: base64url encoding
  (no padding) of the raw 32-byte X25519 public key, per the
  ground-truth doc's `client_id` derivation (§10).
  """
  @spec client_id(<<_::256>>) :: String.t()
  def client_id(<<pub::binary-size(32)>>), do: Base.url_encode64(pub, padding: false)

  @doc """
  Persist a completed pairing: the new long-term `psk` for `server_id` (the
  server's static pubkey), `paired_at` defaulting to now. The record for the
  same server is replaced, else one is added, evicting the least recently
  used record at capacity but never the one whose `psk_id` is `opts[:protect]`
  (the record backing the caller's open connection). `friendly_name`, the
  keypair and the pairing PSK are untouched.
  """
  @spec save_pairing(GenServer.server(), input_key(), map(), keyword()) :: :ok | {:error, term()}
  def save_pairing(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, attrs, opts \\ [])
      when is_binary(slot_sub) and is_map(attrs) do
    psk = Params.get(attrs, :psk)
    paired_at = Params.get(attrs, :paired_at, DateTime.utc_now())

    record = %{
      psk: psk,
      psk_id: Pairing.psk_id_for(psk),
      server_id: Params.get(attrs, :server_id),
      paired_at: paired_at,
      last_used: paired_at
    }

    GenServer.call(server, {:save_pairing, key, record, Keyword.get(opts, :protect)})
  end

  @doc "The pairing records of a config (as `get_config/2` returns it), most recently used first."
  @spec pairings(map()) :: [pairing_record()]
  def pairings(config) when is_map(config) do
    config |> Map.get(:pairings, []) |> Enum.sort_by(& &1.last_used, {:desc, DateTime})
  end

  @doc """
  Note that the record with `psk_id` just authenticated a connection, for the
  least-recently-used eviction order. Best effort and asynchronous.
  """
  @spec touch_pairing(GenServer.server(), input_key(), String.t()) :: :ok
  def touch_pairing(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, psk_id)
      when is_binary(slot_sub) and is_binary(psk_id) do
    GenServer.cast(server, {:touch_pairing, key, psk_id})
  end

  @doc """
  Remove the pairing record matching `server_id: id` or `psk_id: id`.
  Removing a record that isn't there is `:ok`.
  """
  @spec remove_pairing(
          GenServer.server(),
          input_key(),
          [server_id: String.t()] | [psk_id: String.t()]
        ) ::
          :ok | {:error, term()}
  def remove_pairing(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, [{field, id}])
      when is_binary(slot_sub) and field in [:server_id, :psk_id] and is_binary(id) do
    GenServer.call(server, {:remove_pairing, key, field, id})
  end

  @doc """
  Clear every pairing record of a device, leaving `friendly_name`,
  `client_keypair` and `pairing_psk` untouched — the keypair is an identity
  and the pairing PSK a long-lived credential, not pairing state.
  """
  @spec clear_pairing(GenServer.server(), input_key()) :: :ok | {:error, term()}
  def clear_pairing(server \\ __MODULE__, {slot_sub, _vid, _pid} = key)
      when is_binary(slot_sub) do
    save_config(server, key, %{pairings: []})
  end

  @doc """
  Replace the input's pairing PSK with a fresh one, invalidating its pairing
  token. Existing pairing records are unaffected.
  """
  @spec regenerate_pairing_psk(GenServer.server(), input_key()) :: :ok | {:error, term()}
  def regenerate_pairing_psk(server \\ __MODULE__, {slot_sub, _vid, _pid} = key)
      when is_binary(slot_sub) do
    save_config(server, key, %{pairing_psk: Pairing.generate_psk()})
  end

  @doc "The line-sense setting of an input that has none stored."
  @spec default_line_sense() :: line_sense()
  def default_line_sense, do: @line_sense_defaults

  @doc """
  A stored `line_sense` value resolved the way reads resolve it: its valid
  user-set fields over `default_line_sense/0`, anything missing, malformed
  or unknown following the default.
  """
  @spec resolve_line_sense(term()) :: line_sense()
  def resolve_line_sense(stored),
    do: Map.merge(@line_sense_defaults, line_sense_overrides(stored))

  @doc """
  Check a line-sense update: a non-empty map with atom keys `:enabled` (a
  boolean) and/or `:threshold_dbfs` (an integer in −90..−20). Anything else,
  including an empty map, a struct, an unknown key or a float, is
  `{:error, :invalid_line_sense}`.
  """
  @spec validate_line_sense(term()) :: {:ok, map()} | {:error, :invalid_line_sense}
  def validate_line_sense(attrs)
      when is_map(attrs) and not is_struct(attrs) and map_size(attrs) > 0 do
    Enum.reduce_while(attrs, {:ok, %{}}, fn
      {:enabled, value}, {:ok, acc} when is_boolean(value) ->
        {:cont, {:ok, Map.put(acc, :enabled, value)}}

      {:threshold_dbfs, value}, {:ok, acc} when is_threshold(value) ->
        {:cont, {:ok, Map.put(acc, :threshold_dbfs, value)}}

      _other, _acc ->
        {:halt, {:error, :invalid_line_sense}}
    end)
  end

  def validate_line_sense(_attrs), do: {:error, :invalid_line_sense}

  @doc """
  Update an input's line-sense setting. `attrs` is checked by
  `validate_line_sense/1`; each field it holds is stored as the user's choice,
  even when it equals the default, and a field it leaves out keeps its stored
  value (or stays unset, following the default). Every other field of the row
  is untouched.

  `:ok`, `{:error, :invalid_line_sense}`, or `{:error, reason}` if DETS
  rejects the write.
  """
  @spec save_line_sense(GenServer.server(), input_key(), map()) :: :ok | {:error, term()}
  def save_line_sense(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, attrs)
      when is_binary(slot_sub) do
    with {:ok, patch} <- validate_line_sense(attrs) do
      GenServer.call(server, {:save_line_sense, key, patch})
    end
  end

  @doc "Remember the last admitted playback server for idle connection ties."
  @spec remember_playback(GenServer.server(), input_key(), String.t()) :: :ok
  def remember_playback(server, key, id) when is_binary(id) do
    GenServer.cast(server, {:remember_playback, key, id})
  end

  # -- Server Callbacks --

  @impl true
  def init(opts) do
    # Trap exits so terminate/2 runs on a supervisor shutdown too (not only
    # on a crash) and closes the DETS table cleanly.
    Process.flag(:trap_exit, true)

    table_name = Keyword.get(opts, :table, @default_table)
    path = Keyword.get(opts, :dets_path) || dets_path()

    case :dets.open_file(table_name, file: to_charlist(path), type: :set) do
      {:ok, table} ->
        restrict_permissions(path)
        Logger.info("Audio input store opened at #{path}")
        {:ok, %{table: table, pubsub: Keyword.get(opts, :pubsub, @pubsub)}}

      {:error, reason} ->
        Logger.error("Audio input store failed to open #{path}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{table: table}) do
    :dets.close(table)
  end

  @impl true
  def handle_call({:save, key, params}, _from, state) do
    existing = lookup(state.table, key)
    merged = merge_defaults(existing, params, key)

    with :ok <- :dets.insert(state.table, {key, merged}),
         :ok <- :dets.sync(state.table) do
      {:reply, :ok, state}
    else
      {:error, reason} ->
        Logger.error("Audio input store save failed for #{inspect(key)}: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:get, key}, _from, state) do
    result =
      case :dets.lookup(state.table, key) do
        [{^key, cfg}] when is_map(cfg) -> {:ok, resolve(cfg)}
        _ -> :error
      end

    {:reply, result, state}
  end

  def handle_call({:save_pairing, key, record, protect}, _from, state) do
    existing = lookup(state.table, key)
    pairings = upsert_pairing(Map.get(existing, :pairings, []), record, protect)
    {:reply, write(state.table, key, merge_defaults(existing, %{pairings: pairings}, key)), state}
  end

  def handle_call({:save_line_sense, key, patch}, _from, state) do
    existing = lookup(state.table, key)
    overrides = existing |> Map.get(:line_sense) |> line_sense_overrides() |> Map.merge(patch)
    row = merge_defaults(Map.put(existing, :line_sense, overrides), %{}, key)
    {:reply, write(state.table, key, row), state}
  end

  def handle_call({:remove_pairing, key, field, id}, _from, state) do
    existing = lookup(state.table, key)
    pairings = Enum.reject(Map.get(existing, :pairings, []), &(Map.fetch!(&1, field) == id))
    {:reply, write(state.table, key, merge_defaults(existing, %{pairings: pairings}, key)), state}
  end

  def handle_call({:delete, key}, _from, state) do
    with :ok <- :dets.delete(state.table, key),
         :ok <- :dets.sync(state.table) do
      {:reply, :ok, state}
    else
      {:error, reason} ->
        Logger.error("Audio input store delete failed for #{inspect(key)}: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:all, _from, state) do
    all =
      :dets.foldl(
        fn
          {{_slot, _vid, _pid} = key, cfg}, acc when is_map(cfg) ->
            Map.put(acc, key, resolve(cfg))

          _other, acc ->
            acc
        end,
        %{},
        state.table
      )

    {:reply, all, state}
  end

  def handle_call({:ensure_pairing_psk, key}, _from, state) do
    existing = lookup(state.table, key)

    case existing[:pairing_psk] do
      <<_::256>> = psk ->
        {:reply, {:ok, psk}, state}

      _ ->
        psk = Pairing.generate_psk()
        merged = merge_defaults(existing, %{pairing_psk: psk}, key)

        with :ok <- :dets.insert(state.table, {key, merged}),
             :ok <- :dets.sync(state.table) do
          {:reply, {:ok, psk}, state}
        else
          {:error, reason} ->
            Logger.error(
              "Audio input store pairing PSK generation failed for #{inspect(key)}: " <>
                inspect(reason)
            )

            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:ensure_keypair, key}, _from, state) do
    {:reply, ensure_keypair(state, key), state}
  end

  def handle_call({:fetch_client_id, key}, _from, state) do
    reply =
      case lookup(state.table, key)[:client_keypair] do
        {<<pub::binary-size(32)>>, <<_::256>>} -> {:ok, client_id(pub)}
        _missing_or_malformed -> :error
      end

    {:reply, reply, state}
  end

  def handle_call({:ensure_client_id, key}, _from, state) do
    reply =
      case ensure_keypair(state, key) do
        {:ok, {pub, _priv}} -> {:ok, client_id(pub)}
        {:error, _reason} = error -> error
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:remember_playback, key, id}, state) do
    existing = lookup(state.table, key)

    if Map.get(existing, :last_playback_server) != id do
      row = Map.put(existing, :last_playback_server, id)
      _ = write(state.table, key, merge_defaults(row, %{}, key))
    end

    {:noreply, state}
  end

  def handle_cast({:touch_pairing, key, psk_id}, state) do
    existing = lookup(state.table, key)
    now = DateTime.utc_now()

    pairings =
      Enum.map(Map.get(existing, :pairings, []), fn
        %{psk_id: ^psk_id} = record -> %{record | last_used: now}
        record -> record
      end)

    _ = write(state.table, key, merge_defaults(existing, %{pairings: pairings}, key))
    {:noreply, state}
  end

  # -- Private --

  defp ensure_keypair(%{table: table} = state, key) do
    existing = lookup(table, key)

    case existing[:client_keypair] do
      # Both halves must be exactly 32 bytes (X25519). A malformed row
      # (e.g. a truncated priv from some earlier bug) falls through to
      # the regenerate-and-persist branch below instead of being
      # returned forever — otherwise ensure_client_keypair/2 could
      # never heal a bad record and every later Noise setup using it
      # would fail.
      {<<_::256>>, <<_::256>>} = keypair ->
        {:ok, keypair}

      stored ->
        unless is_nil(stored), do: warn_malformed_keypair(key)
        keypair = Noise.generate_static_keypair()
        merged = merge_defaults(existing, %{client_keypair: keypair}, key)

        with :ok <- :dets.insert(table, {key, merged}),
             :ok <- :dets.sync(table) do
          broadcast_client_id(state, key, keypair)
          {:ok, keypair}
        else
          {:error, reason} = error ->
            Logger.error(
              "Audio input store keypair generation failed for #{inspect(key)}: #{inspect(reason)}"
            )

            error
        end
    end
  end

  # Only the public half's id is broadcast. A PubSub that isn't running
  # (its registry raises) doesn't fail the write that has been made.
  defp broadcast_client_id(state, key, {pub, _priv}) do
    Phoenix.PubSub.broadcast(
      state.pubsub,
      @client_id_topic,
      {:sendspin_input_client_id, %{key: key, client_id: client_id(pub)}}
    )
  rescue
    ArgumentError -> :ok
  end

  # Never inspect the row: it may hold half a private key.
  defp warn_malformed_keypair(key) do
    Logger.warning(
      "Audio input store: replacing a malformed client keypair for #{inspect(key)} " <>
        "(a new Sendspin client id)"
    )
  end

  # The row as stored, for a read-modify-write: pairings converted from the
  # pre-rc1 shape, `line_sense` left exactly as stored (absent, or the user's
  # overrides). Never resolve defaults into a row that is written back.
  defp lookup(table, key) do
    case :dets.lookup(table, key) do
      [{^key, cfg}] when is_map(cfg) -> normalize_pairings(cfg)
      _ -> %{}
    end
  end

  defp write(table, key, cfg) do
    with :ok <- :dets.insert(table, {key, cfg}),
         :ok <- :dets.sync(table) do
      :ok
    else
      {:error, reason} = error ->
        Logger.error("Audio input store write failed for #{inspect(key)}: #{inspect(reason)}")
        error
    end
  end

  # Replace the same server's record, else add one, evicting the least
  # recently used unprotected records past capacity.
  defp upsert_pairing(pairings, record, protect) do
    others = Enum.reject(pairings, &(&1.server_id == record.server_id))
    keep = [record | Enum.sort_by(others, & &1.last_used, {:desc, DateTime})]

    if length(keep) <= @max_pairings do
      keep
    else
      {protected, evictable} = Enum.split_with(tl(keep), &(&1.psk_id == protect))
      [record | protected] ++ Enum.take(evictable, @max_pairings - 1 - length(protected))
    end
  end

  # The row as callers see it, with every line-sense field resolved.
  defp resolve(cfg) do
    cfg
    |> normalize_pairings()
    |> Map.put(:line_sense, resolve_line_sense(Map.get(cfg, :line_sense)))
  end

  # Convert a row written before rc1 (one flat record) to the `pairings` list.
  defp normalize_pairings(%{pairings: pairings} = cfg) when is_list(pairings),
    do: Map.drop(cfg, @legacy_pairing_keys)

  defp normalize_pairings(cfg) do
    cfg |> Map.drop(@legacy_pairing_keys) |> Map.put(:pairings, legacy_pairings(cfg))
  end

  # The valid user-set fields of a stored `line_sense`; anything missing,
  # malformed or unknown is left out (and so follows the default).
  defp line_sense_overrides(%{} = stored) when not is_struct(stored) do
    Map.filter(stored, fn
      {:enabled, value} -> is_boolean(value)
      {:threshold_dbfs, value} -> is_threshold(value)
      _other -> false
    end)
  end

  defp line_sense_overrides(_missing_or_invalid), do: %{}

  defp legacy_pairings(%{psk: <<_::256>> = psk, server_id: server_id} = cfg)
       when is_binary(server_id) and byte_size(server_id) == 43 do
    paired_at =
      case Map.get(cfg, :paired_at) do
        %DateTime{} = at -> at
        _other -> DateTime.from_unix!(0)
      end

    [
      %{
        psk: psk,
        psk_id: Pairing.psk_id_for(psk),
        server_id: server_id,
        paired_at: paired_at,
        last_used: paired_at
      }
    ]
  end

  defp legacy_pairings(_cfg), do: []

  # The default `friendly_name` is the capture card's slot; users can
  # rename per input via the UI. The keypair and pairing PSK default to
  # `nil` and `pairings` to `[]` (unpaired) rather than being synthesised,
  # unlike `Audio.Store`'s eager `client_id` generation — they only come into
  # existence via `ensure_client_keypair/2`, `ensure_pairing_psk/2` and
  # `save_pairing/4`.
  #
  # `line_sense` never comes from `params`: the stored value (if any) is
  # carried over untouched, and no default is written in.
  defp merge_defaults(existing, params, {slot_sub, _vid, _pid}) do
    row = %{
      friendly_name: pick(params, existing, :friendly_name, slot_sub),
      client_keypair: pick(params, existing, :client_keypair, nil),
      pairing_psk: pick(params, existing, :pairing_psk, nil),
      pairings: pick(params, existing, :pairings, [])
    }

    Map.merge(row, Map.take(existing, [:line_sense, :last_playback_server]))
  end

  # Uses presence checks (via `Params.has_key?/2`) rather than `||`
  # chaining so that explicit `nil`/`false` values (e.g. clearing a
  # pairing field) are persisted instead of being silently overridden
  # by the default — `false || x` evaluates `x`, which is the bug
  # `pick` exists to avoid. `Params` handles the atom/string-key
  # fallback so this module doesn't reimplement it.
  defp pick(params, existing, key, default) do
    cond do
      Params.has_key?(params, key) ->
        Params.get(params, key)

      Map.has_key?(existing, key) ->
        Map.get(existing, key)

      is_function(default, 0) ->
        default.()

      true ->
        default
    end
  end

  # Owner-only: the table holds private keys and PSKs. Best effort — a
  # filesystem without POSIX modes keeps working.
  defp restrict_permissions(path) do
    case File.chmod(path, 0o600) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Audio input store chmod #{path} failed: #{inspect(reason)}")
    end
  end

  defp dets_path do
    if File.dir?("/data") do
      "/data/audio_inputs.dets"
    else
      Path.join([File.cwd!(), "_build", "audio_inputs.dets"])
    end
  end
end
