defmodule UniversalProxy.Audio.Store do
  @moduledoc """
  DETS-backed persistence for Sendspin audio-output configuration.

  Keyed by `{slot_sub, vendor_id, product_id}` — the same shape as
  `UniversalProxy.UART.Store`. For built-in SoC cards on v1 hardware
  the VID/PID slots are `nil` and `slot_sub` is the long ALSA card
  name (e.g. `"bcm2835 Headphones"`).

  Stored value shape:

      %{
        friendly_name: String.t(),
        enabled: boolean(),
        client_id: String.t(),
        volume: 0..100,
        muted: boolean(),
        static_delay_ms: 0..5000,
        cec_auto_wake: boolean() | nil,
        cec_volume: boolean() | nil,
        cec_volume_max: 1..100 | nil,
        display_mode: String.t() | nil
      }

  `cec_auto_wake` is the HDMI-CEC auto-wake choice for this output (wake
  the receiver when a stream starts); `nil` until the user sets it, which
  means the `UniversalProxy.Cec` `auto_wake` default applies.
  `cec_volume` likewise chooses whether the output's volume follows the
  receiver's (`UniversalProxy.Cec.VolumeLink`), `nil` meaning the
  `volume_link` default. `cec_volume_max` caps the volume sent to the
  receiver (`nil`: no cap); values outside 1..100 are clamped into it.
  `display_mode` is the TV UI mode the user last picked for an HDMI
  output (one of `UniversalProxy.Display.Mode.options/0`; `nil` until
  picked, and anything else is stored as `nil`). `"MilkDrop"` is an
  option only while `UniversalProxy.MilkDrop.enabled?/0`: otherwise it is
  stored as `nil` (the default mode), and one stored before the flag went
  off reads back as the default too (`Mode.parse/2` refuses it).

  `client_id` is generated once per output the first time it is sighted
  and persists across reboots. It is no longer the Sendspin `client_id`:
  since sendspin-cpp v0.9.0 the library derives that from an X25519
  keypair it stores itself, and this value only names the per-output
  directory holding that keypair (`Audio.Player`'s `--state-dir`), which
  keeps the derived identity stable. The field keeps its name so existing
  DETS rows need no migration. Volume defaults to `50` and `muted` to
  `false`. These defaults are applied at the `save_config/2` boundary
  so callers can pass partial maps.

  The DETS file lives on the writable data partition on Nerves
  (`/data/audio_outputs.dets`) and in `_build/` on the host for
  development. Tests can override via the `:dets_path`, `:table`, and
  `:name` options to `start_link/1`.
  """

  use GenServer

  require Logger

  alias UniversalProxy.Audio.Params
  alias UniversalProxy.Display.Mode

  @default_table :audio_outputs
  # Not an output key (those are 3-tuples), so `get_all/1` skips it.
  @home_assistant_pairing :home_assistant_pairing

  @type slot_sub :: String.t()
  @type vendor_id :: non_neg_integer() | nil
  @type product_id :: non_neg_integer() | nil
  @type output_key :: {slot_sub(), vendor_id(), product_id()}

  @type config :: %{
          friendly_name: String.t(),
          enabled: boolean(),
          client_id: String.t(),
          volume: 0..100,
          muted: boolean(),
          static_delay_ms: 0..5000,
          cec_auto_wake: boolean() | nil,
          cec_volume: boolean() | nil,
          cec_volume_max: 1..100 | nil,
          display_mode: String.t() | nil
        }

  # -- Client API --

  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Save or update an audio-output configuration keyed by
  `{slot_sub, vid, pid}`. Missing fields fall back to defaults
  (`volume: 50`, `muted: false`, `enabled: true`,
  `client_id: <generated>`, `friendly_name: slot_sub`).

  Returns `:ok` on success or `{:error, reason}` if DETS rejects the
  write (e.g. `:system_limit` on a full data partition). Callers must
  handle the error path — `Audio.Server` does so via `with` chains so
  a transient DETS failure surfaces instead of crashing the GenServer
  on the immediate read-back.
  """
  @spec save_config(GenServer.server(), output_key(), map()) :: :ok | {:error, term()}
  def save_config(server \\ __MODULE__, {slot_sub, _vid, _pid} = key, params)
      when is_binary(slot_sub) and is_map(params) do
    GenServer.call(server, {:save, key, params})
  end

  @doc "Look up a saved configuration. Returns `{:ok, map}` or `:error`."
  @spec get_config(GenServer.server(), output_key()) :: {:ok, config()} | :error
  def get_config(server \\ __MODULE__, {slot_sub, _vid, _pid} = key) when is_binary(slot_sub) do
    GenServer.call(server, {:get, key})
  end

  @doc """
  Delete a saved configuration. Returns `:ok` on success or
  `{:error, reason}` if DETS rejects the write.
  """
  @spec delete_config(GenServer.server(), output_key()) :: :ok | {:error, term()}
  def delete_config(server \\ __MODULE__, {slot_sub, _vid, _pid} = key)
      when is_binary(slot_sub) do
    GenServer.call(server, {:delete, key})
  end

  @doc "Return every saved configuration as a `%{key => config}` map."
  @spec get_all(GenServer.server()) :: %{output_key() => config()}
  def get_all(server \\ __MODULE__) do
    GenServer.call(server, :all)
  end

  @typedoc """
  The Sendspin client reported to Home Assistant for auto-pairing (see
  `UniversalProxy.Audio.HomeAssistantPairing`): an audio output's player or
  an audio input's source (`kind`; an output and an input of one device
  share a key), its key, the last Sendspin `client_id` seen for it (`nil`
  until known) and its name when last seen (`nil` until then), shown while
  it is away.
  """
  @type home_assistant_pairing :: %{
          kind: :output | :input,
          key: output_key(),
          client_id: String.t() | nil,
          name: String.t() | nil
        }

  @typedoc """
  What `put_home_assistant_pairing/2` accepts: a `t:home_assistant_pairing/0`,
  where a missing `kind` means `:output` and a missing `name` means `nil`.
  """
  @type home_assistant_pairing_params :: %{
          required(:key) => output_key(),
          required(:client_id) => String.t() | nil,
          optional(:kind) => :output | :input,
          optional(:name) => String.t() | nil
        }

  @doc """
  The persisted Home Assistant pairing selection: `{:ok, nil}` when none is
  set (a malformed row is logged and reads as none), `{:error, reason}` when
  DETS can't be read. Kept in the same table as the output rows, under a
  non-tuple key that `get_all/1` skips. A row written before inputs could be
  selected (no `kind`, no `name`) reads as an output selection.

  An input's row stores its key as `input_key`, not `key`: firmware from
  before inputs could be selected reads any row with a `key` as an output
  selection, so after a rollback it would report the output that shares the
  input's key. Without `key` it reads the row as malformed, which is none.
  """
  @spec get_home_assistant_pairing(GenServer.server()) ::
          {:ok, home_assistant_pairing() | nil} | {:error, term()}
  def get_home_assistant_pairing(server \\ __MODULE__) do
    GenServer.call(server, :get_home_assistant_pairing)
  end

  @doc """
  Persist the Home Assistant pairing selection; `nil` clears it. Returns
  `{:error, reason}` if DETS rejects the write; raises `ArgumentError` for a
  malformed selection.
  """
  @spec put_home_assistant_pairing(GenServer.server(), home_assistant_pairing_params() | nil) ::
          :ok | {:error, term()}
  def put_home_assistant_pairing(server \\ __MODULE__, selection)

  def put_home_assistant_pairing(server, nil),
    do: GenServer.call(server, {:put_home_assistant_pairing, nil})

  def put_home_assistant_pairing(server, selection) when is_map(selection) do
    case normalize_home_assistant_pairing(selection) do
      {:ok, selection} ->
        GenServer.call(
          server,
          {:put_home_assistant_pairing, home_assistant_pairing_row(selection)}
        )

      :error ->
        raise ArgumentError, "malformed Home Assistant pairing selection"
    end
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
        Logger.info("Audio output store opened at #{path}")
        {:ok, %{table: table}}

      {:error, reason} ->
        Logger.error("Audio output store failed to open #{path}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{table: table}) do
    :dets.close(table)
  end

  @impl true
  def handle_call({:save, key, params}, _from, state) do
    existing =
      case :dets.lookup(state.table, key) do
        [{^key, cfg}] when is_map(cfg) -> cfg
        _ -> %{}
      end

    merged = merge_defaults(existing, params, key)

    with :ok <- :dets.insert(state.table, {key, merged}),
         :ok <- :dets.sync(state.table) do
      {:reply, :ok, state}
    else
      {:error, reason} ->
        Logger.error("Audio store save failed for #{inspect(key)}: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:get, key}, _from, state) do
    result =
      case :dets.lookup(state.table, key) do
        [{^key, cfg}] when is_map(cfg) -> {:ok, cfg}
        _ -> :error
      end

    {:reply, result, state}
  end

  def handle_call({:delete, key}, _from, state) do
    with :ok <- :dets.delete(state.table, key),
         :ok <- :dets.sync(state.table) do
      {:reply, :ok, state}
    else
      {:error, reason} ->
        Logger.error("Audio store delete failed for #{inspect(key)}: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:get_home_assistant_pairing, _from, state) do
    result =
      case :dets.lookup(state.table, @home_assistant_pairing) do
        [] ->
          {:ok, nil}

        {:error, reason} ->
          Logger.error("Audio store Home Assistant pairing read failed: #{inspect(reason)}")
          {:error, reason}

        [{_, row}] ->
          case read_home_assistant_pairing_row(row) do
            {:ok, selection} ->
              {:ok, selection}

            :error ->
              Logger.warning("Audio store: ignoring a malformed Home Assistant pairing row")
              {:ok, nil}
          end
      end

    {:reply, result, state}
  end

  def handle_call({:put_home_assistant_pairing, selection}, _from, state) do
    write =
      case selection do
        nil -> :dets.delete(state.table, @home_assistant_pairing)
        _ -> :dets.insert(state.table, {@home_assistant_pairing, selection})
      end

    with :ok <- write,
         :ok <- :dets.sync(state.table) do
      {:reply, :ok, state}
    else
      {:error, reason} ->
        Logger.error("Audio store Home Assistant pairing save failed: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:all, _from, state) do
    all =
      :dets.foldl(
        fn
          {{_slot, _vid, _pid} = key, cfg}, acc when is_map(cfg) -> Map.put(acc, key, cfg)
          _other, acc -> acc
        end,
        %{},
        state.table
      )

    {:reply, all, state}
  end

  # -- Private --

  # The default `friendly_name` is the long ALSA card name. Users can
  # rename per output via the UI; until they do, "bcm2835 Headphones"
  # is more informative than a synthesised slot. The one exception is
  # the Pi's KMS HDMI audio card, whose ALSA name is the driver name
  # (`vc4-hdmi`, or `vc4-hdmi-0`/`-1` on the two-port Pi 4 and Pi 5): that
  # becomes "HDMI" / "HDMI 0" / "HDMI 1" — see `default_friendly_name/1`.
  defp merge_defaults(existing, params, {slot_sub, _vid, _pid}) do
    %{
      friendly_name: pick(params, existing, :friendly_name, default_friendly_name(slot_sub)),
      enabled: pick(params, existing, :enabled, true),
      client_id: pick(params, existing, :client_id, &generate_client_id/0),
      volume: clamp_volume(pick(params, existing, :volume, 50)),
      muted: !!pick(params, existing, :muted, false),
      static_delay_ms: clamp_static_delay(pick(params, existing, :static_delay_ms, 0)),
      cec_auto_wake: tri_state(pick(params, existing, :cec_auto_wake, nil)),
      cec_volume: tri_state(pick(params, existing, :cec_volume, nil)),
      cec_volume_max: clamp_ceiling(pick(params, existing, :cec_volume_max, nil)),
      display_mode: display_mode(pick(params, existing, :display_mode, nil))
    }
  end

  @doc false
  @spec default_friendly_name(String.t()) :: String.t()
  def default_friendly_name("vc4-hdmi"), do: "HDMI"

  def default_friendly_name("vc4-hdmi-" <> port) do
    case Integer.parse(port) do
      {_n, ""} -> "HDMI " <> port
      _ -> "vc4-hdmi-" <> port
    end
  end

  def default_friendly_name(slot_sub), do: slot_sub

  @doc """
  Whether an output (key or `slot_sub`) is the Pi's KMS HDMI audio card:
  `vc4-hdmi`, or `vc4-hdmi-0`/`-1` on the two-port Pi 4 and Pi 5.
  """
  @spec hdmi?(output_key() | slot_sub()) :: boolean()
  def hdmi?(key_or_slot_sub), do: hdmi_port(key_or_slot_sub) != nil

  @doc """
  The HDMI port number of an HDMI output (`vc4-hdmi` is port 0), or `nil`
  for any other output.
  """
  @spec hdmi_port(output_key() | slot_sub()) :: non_neg_integer() | nil
  def hdmi_port({slot_sub, _vid, _pid}), do: hdmi_port(slot_sub)
  def hdmi_port("vc4-hdmi"), do: 0

  def hdmi_port("vc4-hdmi-" <> port) do
    case Integer.parse(port) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  def hdmi_port(_), do: nil

  # Uses presence checks (via `Params.has_key?/2`) rather than `||`
  # chaining so that explicit `false` values (e.g. `enabled: false`,
  # `muted: false`) are persisted instead of being silently overridden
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

  defp clamp_volume(v) when is_integer(v) and v >= 0 and v <= 100, do: v
  defp clamp_volume(v) when is_integer(v) and v < 0, do: 0
  defp clamp_volume(v) when is_integer(v) and v > 100, do: 100
  defp clamp_volume(_), do: 50

  defp tri_state(v) when is_boolean(v), do: v
  defp tri_state(_), do: nil

  defp clamp_ceiling(v) when is_integer(v), do: v |> max(1) |> min(100)
  defp clamp_ceiling(_), do: nil

  defp display_mode(v) when is_binary(v) do
    if v in Mode.options(), do: v
  end

  defp display_mode(_), do: nil

  # Server-adjustable static output delay (multi-room sync). The sendspin
  # library caps this at 5000 ms (`MAX_STATIC_DELAY_MS`); mirror that here.
  defp clamp_static_delay(v) when is_integer(v) and v >= 0 and v <= 5000, do: v
  defp clamp_static_delay(v) when is_integer(v) and v < 0, do: 0
  defp clamp_static_delay(v) when is_integer(v) and v > 5000, do: 5000
  defp clamp_static_delay(_), do: 0

  # 16 random bytes is 128 bits of entropy, more than enough to identify
  # a player to a Sendspin server. Hex-encoded for human-greppable logs.
  defp generate_client_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end

  # See `get_home_assistant_pairing/1` for why an input's key is renamed.
  defp home_assistant_pairing_row(%{kind: :input, key: key} = selection),
    do: selection |> Map.delete(:key) |> Map.put(:input_key, key)

  defp home_assistant_pairing_row(selection), do: selection

  defp read_home_assistant_pairing_row(%{kind: :input, input_key: key} = row)
       when not is_map_key(row, :key),
       do:
         row |> Map.delete(:input_key) |> Map.put(:key, key) |> normalize_home_assistant_pairing()

  # An input row with a `key` would read as an output on older firmware.
  defp read_home_assistant_pairing_row(%{kind: :input}), do: :error
  defp read_home_assistant_pairing_row(row), do: normalize_home_assistant_pairing(row)

  # A row without `kind` was written when only outputs could be selected.
  defp normalize_home_assistant_pairing(%{key: {slot_sub, _, _} = key, client_id: id} = row)
       when is_binary(slot_sub) and (is_binary(id) or is_nil(id)) do
    kind = Map.get(row, :kind, :output)
    name = Map.get(row, :name)

    if kind in [:output, :input] and (is_binary(name) or is_nil(name)),
      do: {:ok, %{kind: kind, key: key, client_id: id, name: name}},
      else: :error
  end

  defp normalize_home_assistant_pairing(_row), do: :error

  defp dets_path do
    if File.dir?("/data") do
      "/data/audio_outputs.dets"
    else
      Path.join([File.cwd!(), "_build", "audio_outputs.dets"])
    end
  end
end
