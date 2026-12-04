defmodule UniversalProxy.LedStream.Store do
  @moduledoc """
  Persistence for the LED stream: its settings (DETS) and the durable
  pre-stream snapshot (its own files). Separate from the mesh's
  `UniversalProxy.TuyaMesh.Store`, which holds the mesh keys.

  **Snapshot.** A snapshot write is synced before it is answered `:ok`,
  so the Hub sends its first music frame only once the bulbs' prior
  state survives a power cut (they come back solid red in music mode,
  and only this snapshot restores them). It is cleared after the
  restore is confirmed. Requests are served in order, so a write whose
  caller gave up on it (a timeout) still lands before any later clear
  or write.

  The snapshot lives apart from the settings, in two slot files
  (`<base>.snapshot.0` and `.1`, created at start) written alternately,
  each record carrying a sequence number and a CRC: a write (a clear is
  a write of "none") rewrites the older slot in place and `fsync`s it,
  so a power cut mid-write tears only that slot and the other still
  holds the previous snapshot; reads take the newest intact slot. The
  settings file can't take the snapshot with it: the power cut the
  snapshot exists for is also what most likely corrupts a file. Slots
  that are both unreadable are logged at error level as a lost snapshot
  and read as none.

  A new file's name is durable only once its directory is synced too
  (`fsync` on the directory, `sync_dir/1`). The directory is synced at
  every start, after creating any missing slot, and again on a write
  that creates a slot (one gone missing since). Until a sync has
  succeeded, every snapshot write syncs it again after the slot's own,
  and fails (`{:error, {:dir_sync, reason}}`) if it fails.

  **Settings** (`settings/1`, merged over the defaults):

    * `enabled?` (`false`): whether the UDP receivers run;
    * `protocols` (`[:ddp, :e131]`);
    * `pixel_map` (`%{mode: :mirror, pixels: []}`, a
      `UniversalProxy.LedStream.PixelMap` config);
    * `delay_ms` (0, 0..500): the fixed playout delay;
    * `silence_ms` (2 500, 500..60 000): the stream ends after this long
      without a frame;
    * `window_ms` (`nil`, or 20..3 000): overrides the scheduler's frame
      window;
    * `allowed_sources` (`[]`): the receivers' source allowlist, IPv4
      addresses and CIDR prefixes as strings (`"192.168.1.0/24"`, at most
      32, see `UniversalProxy.LedStream.SourceFilter`); empty = any host.

  `put_settings/2` validates and merges a partial map, writes it and
  broadcasts `{:led_stream_store, :settings_changed}` on `topic/0`.

  **Never blocking the Hub.** `request/2` sends any operation without
  waiting (`:gen_server.send_request/2`) and `response/2` recognises its
  answer: the Hub writes, clears and reads through those. The blocking
  functions are for everything else (the UI, tests).

  **Degraded.** A file that can't be opened never stops the Store (or
  the application): a settings file DETS can't read (a corrupt one) is
  repaired if DETS can (`repair: :force`), else moved aside to
  `<path>.bad` (replacing any earlier one) and a fresh one opened, its
  settings back to the defaults; any other failure
  (a read-only or missing `/data`) leaves the Store running without a
  table, retrying the open with a backoff (1 s, doubling to 60 s).
  Meanwhile `settings/1` reads the defaults, `fetch_settings/1` and the
  snapshot `{:error, :unavailable}` (never "none": a stream reading it
  then starts no session) and writes fail.

  The files are `/data/led_stream.dets` and `/data/led_stream.snapshot.*`
  on a device, under `_build/` on the host. Every public function is also safe while the Store
  process is down (CLAUDE.md `catch :exit` idiom): `settings/1` returns
  the defaults, the other reads and the writes `{:error, :unavailable}`
  (or `{:error, :timeout}` for a wedged store, which may still write).

  The time of the last restore the Hub issued (`note_restore/2`) is kept
  in memory only and handed back with the recovery read, so a restarting
  Hub keeps its restore spacing.
  """

  use GenServer

  require Logger

  alias UniversalProxy.LedStream.{PixelMap, Playout, SourceFilter}

  @topic "led_stream:store"
  @settings_key :settings
  @magic "LEDSNAP1"
  @call_timeout 5_000
  @reopen_ms 1_000
  @max_reopen_ms 60_000

  @defaults %{
    enabled?: false,
    protocols: [:ddp, :e131],
    pixel_map: %{mode: :mirror, pixels: []},
    delay_ms: 0,
    silence_ms: 2_500,
    window_ms: nil,
    allowed_sources: []
  }

  @type settings :: %{
          enabled?: boolean(),
          protocols: [:ddp | :e131],
          pixel_map: PixelMap.config(),
          delay_ms: non_neg_integer(),
          silence_ms: pos_integer(),
          window_ms: 20..3000 | nil,
          allowed_sources: [String.t()]
        }

  @typedoc "What `recovery/1` (or a `:recovery` request) answers on success."
  @type recovery :: %{
          settings: settings(),
          snapshot: term() | nil,
          last_restore_at: integer() | nil
        }

  @typedoc "An operation for `request/2`."
  @type operation ::
          {:put_snapshot, term()}
          | :clear_snapshot
          | :snapshot
          | :settings
          | :fetch_settings
          | :recovery

  # -- Client API --

  @doc """
  Starts the store. `opts`: `:name`, `:table`, `:dets_path`,
  `:snapshot_path` (the slots' base, default the DETS path's), `:pubsub`,
  `:reopen_ms` (first retry while degraded), `:sync_dir` (`dir -> :ok |
  {:error, reason}`, default `sync_dir/1`; tests).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "The PubSub topic of `{:led_stream_store, :settings_changed}`."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "The default settings."
  @spec defaults() :: settings()
  def defaults, do: @defaults

  @doc "The settings (the defaults while the store is down or degraded)."
  @spec settings(GenServer.server()) :: settings()
  def settings(server \\ __MODULE__) do
    case call(server, :settings) do
      %{} = settings -> settings
      {:error, _reason} -> @defaults
    end
  end

  @doc """
  Merges `changes` into the settings after validating them;
  `{:error, {:bad_setting, key}}` names the first bad one;
  `{:error, :timeout}` when the store doesn't answer within `timeout`
  (the write may still land).
  """
  @spec put_settings(map(), GenServer.server(), timeout()) :: :ok | {:error, term()}
  def put_settings(changes, server \\ __MODULE__, timeout \\ @call_timeout)
      when is_map(changes),
      do: call(server, {:put_settings, changes}, timeout)

  @doc """
  The persisted snapshot: `{:ok, snapshot}`, `{:ok, nil}` when there is
  none, or `{:error, reason}` when it can't be read (the store is down,
  degraded or wedged): never mistaken for "none".
  """
  @spec snapshot(GenServer.server()) :: {:ok, term() | nil} | {:error, term()}
  def snapshot(server \\ __MODULE__), do: call(server, :snapshot)

  @doc "Writes and syncs `snapshot`; `:ok` only once it is durable."
  @spec put_snapshot(term(), GenServer.server()) :: :ok | {:error, term()}
  def put_snapshot(snapshot, server \\ __MODULE__),
    do: call(server, {:put_snapshot, snapshot})

  @doc "Deletes the snapshot (and syncs)."
  @spec clear_snapshot(GenServer.server()) :: :ok | {:error, term()}
  def clear_snapshot(server \\ __MODULE__), do: call(server, :clear_snapshot)

  @doc "What a starting Hub needs: settings, snapshot and last restore time."
  @spec recovery(GenServer.server()) :: {:ok, recovery()} | {:error, term()}
  def recovery(server \\ __MODULE__), do: call(server, :recovery)

  @doc """
  Sends `operation` without waiting and returns its request id; pass
  each message the caller receives to `response/2`. The answer is what
  the blocking function of the same name returns.
  """
  @spec request(operation(), GenServer.server()) :: :gen_server.request_id()
  def request(operation, server \\ __MODULE__), do: :gen_server.send_request(server, operation)

  @doc """
  `{:reply, result}` when `message` answers `request` (a store that died
  or wasn't running answers `{:error, :unavailable}`), else `:no_reply`.
  """
  @spec response(term(), :gen_server.request_id()) :: {:reply, term()} | :no_reply
  def response(message, request) do
    case :gen_server.check_response(message, request) do
      {:reply, reply} -> {:reply, reply}
      {:error, {_reason, _server}} -> {:reply, {:error, :unavailable}}
      :no_reply -> :no_reply
    end
  end

  @doc "Stops waiting for `request` (a late answer is then never delivered)."
  @spec abandon(:gen_server.request_id()) :: :ok
  def abandon(request) when is_reference(request) do
    Process.demonitor(request, [:flush])
    :ok
  end

  def abandon(_request), do: :ok

  @doc "Remembers (in memory) that the Hub issued a restore at `at`."
  @spec note_restore(integer(), GenServer.server()) :: :ok
  def note_restore(at, server \\ __MODULE__) when is_integer(at),
    do: GenServer.cast(server, {:note_restore, at})

  @doc """
  The settings, telling a failed read from the defaults:
  `{:error, :unavailable}` while the store is down or degraded,
  `{:error, :timeout}` when it doesn't answer within `timeout` (5 s by
  default).
  """
  @spec fetch_settings(GenServer.server(), timeout()) ::
          {:ok, settings()} | {:error, :unavailable | :timeout}
  def fetch_settings(server \\ __MODULE__, timeout \\ @call_timeout),
    do: call(server, :fetch_settings, timeout)

  @doc """
  Validates `changes` against the settings keys; `{:ok, merged}` over
  `base` or `{:error, {:bad_setting, key}}`.
  """
  @spec validate(map(), settings()) :: {:ok, settings()} | {:error, {:bad_setting, atom()}}
  def validate(changes, base \\ @defaults) when is_map(changes) do
    Enum.reduce_while(changes, {:ok, base}, fn {key, value}, {:ok, acc} ->
      if valid?(key, value),
        do: {:cont, {:ok, Map.put(acc, key, value)}},
        else: {:halt, {:error, {:bad_setting, key}}}
    end)
  end

  defp valid?(:enabled?, v), do: is_boolean(v)

  defp valid?(:protocols, v),
    do: is_list(v) and v != [] and Enum.all?(v, &(&1 in [:ddp, :e131])) and v == Enum.uniq(v)

  defp valid?(:pixel_map, v), do: match?({:ok, _}, PixelMap.new(v))
  defp valid?(:delay_ms, v), do: is_integer(v) and v in 0..Playout.max_delay_ms()
  defp valid?(:silence_ms, v), do: is_integer(v) and v in 500..60_000
  defp valid?(:window_ms, v), do: is_nil(v) or (is_integer(v) and v in 20..3000)
  defp valid?(:allowed_sources, v), do: match?({:ok, _}, SourceFilter.new(v))
  defp valid?(_key, _v), do: false

  # A timed-out write may still land (the CLAUDE.md wedged-vs-off split).
  defp call(server, request, timeout \\ @call_timeout) do
    GenServer.call(server, request, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Syncs directory `dir` (`fsync(2)` on it), making the names of files
  created in it durable.
  """
  @spec sync_dir(Path.t()) :: :ok | {:error, term()}
  def sync_dir(dir) do
    with {:ok, io} <- :file.open(dir, [:read, :raw, :directory]) do
      try do
        :file.sync(io)
      after
        :file.close(io)
      end
    end
  end

  # -- Server --

  @impl GenServer
  def init(opts) do
    # terminate/2 closes the file on a supervisor shutdown too.
    Process.flag(:trap_exit, true)

    path = Keyword.get(opts, :dets_path) || dets_path()
    base = Keyword.get(opts, :snapshot_path) || Path.rootname(path)

    state = %{
      name: Keyword.get(opts, :table, :led_stream),
      path: path,
      slots: {"#{base}.snapshot.0", "#{base}.snapshot.1"},
      sync_dir: Keyword.get(opts, :sync_dir, &sync_dir/1),
      # Whether the slots' names are known durable (see the moduledoc).
      dir_synced?: false,
      seq: 0,
      pubsub: Keyword.get(opts, :pubsub, UniversalProxy.PubSub),
      table: nil,
      reopen_ms: Keyword.get(opts, :reopen_ms, @reopen_ms),
      next_reopen_ms: nil,
      last_restore_at: nil
    }

    {:ok, open(state, true)}
  end

  @impl GenServer
  def terminate(_reason, %{table: nil}), do: :ok
  def terminate(_reason, %{table: table}), do: :dets.close(table)

  @impl GenServer
  def handle_call(:settings, _from, %{table: nil} = state), do: {:reply, @defaults, state}
  def handle_call(_request, _from, %{table: nil} = state), do: {:reply, degraded(), state}

  def handle_call(:settings, _from, state), do: {:reply, read_settings(state.table), state}

  def handle_call(:fetch_settings, _from, state),
    do: {:reply, lookup_settings(state.table), state}

  # Merged onto what is stored: a failed read refuses the write rather
  # than overwriting the stored settings with the defaults.
  def handle_call({:put_settings, changes}, _from, state) do
    with {:ok, stored} <- lookup_settings(state.table),
         {:ok, merged} <- validate(changes, stored),
         :ok <- write(state.table, {@settings_key, merged}) do
      broadcast(state.pubsub)
      {:reply, :ok, state}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call(:snapshot, _from, state) do
    {reply, state} = read_snapshot(state)
    {:reply, reply, state}
  end

  def handle_call(:recovery, _from, state) do
    {read, state} = read_snapshot(state)

    reply =
      with {:ok, snapshot} <- read do
        {:ok,
         %{
           settings: read_settings(state.table),
           snapshot: snapshot,
           last_restore_at: state.last_restore_at
         }}
      end

    {:reply, reply, state}
  end

  def handle_call({:put_snapshot, snapshot}, _from, state) do
    {reply, state} = write_snapshot(state, snapshot)
    {:reply, reply, state}
  end

  def handle_call(:clear_snapshot, _from, state) do
    {reply, state} = write_snapshot(state, nil)
    {:reply, reply, state}
  end

  @impl GenServer
  def handle_cast({:note_restore, at}, state), do: {:noreply, %{state | last_restore_at: at}}

  @impl GenServer
  def handle_info(:reopen, %{table: nil} = state), do: {:noreply, open(state, false)}
  def handle_info(_message, state), do: {:noreply, state}

  defp degraded, do: {:error, :unavailable}

  # -- File --

  defp open(state, first?) do
    _ = File.mkdir_p(Path.dirname(state.path))

    case open_file(state, true) do
      {:ok, table} ->
        if not first?, do: Logger.info("LedStream.Store: #{state.path} open")
        prepare_slots(%{state | table: table, next_reopen_ms: nil})

      {:error, reason} ->
        if unreadable?(reason) and File.exists?(state.path),
          do: repair(state, reason),
          else: degrade(state, reason)
    end
  end

  defp open_file(state, repair),
    do: :dets.open_file(state.name, file: to_charlist(state.path), type: :set, repair: repair)

  # A file error (EACCES, EROFS, ENOENT, …) is about the file system; any
  # other reason means DETS can't read the file itself.
  defp unreadable?({:file_error, _path, _posix}), do: false
  defp unreadable?(_reason), do: true

  defp repair(state, reason) do
    case open_file(state, :force) do
      {:ok, table} ->
        Logger.error(
          "LedStream.Store: #{state.path} unreadable (#{inspect(reason)}); repaired, " <>
            "settings may have fallen back to defaults"
        )

        prepare_slots(%{state | table: table, next_reopen_ms: nil})

      {:error, _again} ->
        move_aside(state, reason)
    end
  end

  # One copy of a bad file is kept, so a recurring fault can't fill /data.
  defp move_aside(state, reason) do
    bad = "#{state.path}.bad"

    Logger.error(
      "LedStream.Store: #{state.path} unreadable (#{inspect(reason)}); moved to #{bad}, " <>
        "settings back to the defaults (the snapshot is kept apart and unaffected)"
    )

    with :ok <- File.rename(state.path, bad),
         {:ok, table} <- open_file(state, true) do
      prepare_slots(%{state | table: table, next_reopen_ms: nil})
    else
      {:error, again} -> degrade(state, again)
    end
  end

  defp degrade(state, reason) do
    delay = state.next_reopen_ms || state.reopen_ms

    Logger.error(
      "LedStream.Store: can't open #{state.path} (#{inspect(reason)}); " <>
        "running without it, retrying in #{delay} ms"
    )

    Process.send_after(self(), :reopen, delay)
    %{state | table: nil, next_reopen_ms: min(delay * 2, @max_reopen_ms)}
  end

  defp write(table, entry) do
    with :ok <- :dets.insert(table, entry), do: :dets.sync(table)
  end

  # -- Snapshot slots --

  # Both slots exist from the start, their names synced, so a write only
  # rewrites a file whose name is durable. Synced on every start: slots
  # found there may have been created by a Store that crashed before its
  # own sync landed.
  defp prepare_slots(state) do
    for slot <- Tuple.to_list(state.slots), not File.exists?(slot), do: File.touch(slot)
    state = dir_sync(state)

    case read_snapshot(state) do
      {_read, state} -> state
    end
  end

  # A failure leaves the next write to sync it.
  defp dir_sync(state) do
    case durable_name(%{state | dir_synced?: false}) do
      :ok ->
        %{state | dir_synced?: true}

      {:error, reason} ->
        Logger.error("LedStream.Store: can't sync #{slot_dir(state)}: #{inspect(reason)}")
        %{state | dir_synced?: false}
    end
  end

  defp slot_dir(state), do: state.slots |> elem(0) |> Path.dirname()

  # The newest intact slot; with none intact but some data present the
  # snapshot is lost, which is said loudly and read as none (an error
  # here would keep the Hub from ever starting).
  defp read_snapshot(state) do
    reads = Enum.map(Tuple.to_list(state.slots), &read_slot/1)

    case Enum.find(reads, &match?({:error, _}, &1)) do
      {:error, reason} ->
        Logger.error("LedStream.Store: snapshot unreadable: #{inspect(reason)}")
        {{:error, reason}, state}

      nil ->
        newest(reads, state)
    end
  end

  defp newest(reads, state) do
    case reads
         |> Enum.filter(&match?({:ok, _, _}, &1))
         |> Enum.max_by(&elem(&1, 1), fn -> nil end) do
      {:ok, seq, snapshot} ->
        {{:ok, snapshot}, %{state | seq: max(state.seq, seq)}}

      nil ->
        if Enum.member?(reads, :corrupt) and Enum.all?(reads, &(&1 in [:corrupt, :empty])) do
          Logger.error(
            "LedStream.Store: both snapshot slots are unreadable; any pending snapshot " <>
              "is lost (bulbs that were streaming may stay in music mode until commanded)"
          )
        end

        {{:ok, nil}, state}
    end
  end

  defp read_slot(path) do
    case File.read(path) do
      {:ok, ""} -> :empty
      {:ok, data} -> decode_slot(data)
      {:error, :enoent} -> :empty
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_slot(<<@magic, seq::64, crc::32, size::32, payload::binary-size(size)>>) do
    with true <- :erlang.crc32([<<seq::64>>, payload]) == crc,
         {:snapshot, snapshot} <- safe_term(payload) do
      {:ok, seq, snapshot}
    else
      _ -> :corrupt
    end
  end

  defp decode_slot(_data), do: :corrupt

  defp safe_term(payload) do
    Plug.Crypto.non_executable_binary_to_term(payload, [:safe])
  rescue
    ArgumentError -> :corrupt
  end

  defp write_snapshot(state, snapshot) do
    seq = state.seq + 1
    payload = :erlang.term_to_binary({:snapshot, snapshot})
    crc = :erlang.crc32([<<seq::64>>, payload])
    record = [@magic, <<seq::64, crc::32, byte_size(payload)::32>>, payload]

    slot = elem(state.slots, rem(seq, 2))
    state = if File.exists?(slot), do: state, else: %{state | dir_synced?: false}

    with {:ok, io} <- :file.open(slot, [:write, :binary, :raw]),
         :ok <- write_sync(io, record),
         :ok <- durable_name(state) do
      {:ok, %{state | seq: seq, dir_synced?: true}}
    else
      {:error, reason} = error ->
        Logger.error("LedStream.Store: snapshot write failed: #{inspect(reason)}")
        {error, state}
    end
  end

  defp durable_name(%{dir_synced?: true}), do: :ok

  defp durable_name(state) do
    case state.sync_dir.(slot_dir(state)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:dir_sync, reason}}
    end
  end

  defp write_sync(io, record) do
    with :ok <- :file.write(io, record), :ok <- :file.sync(io), do: :file.close(io)
  after
    :file.close(io)
  end

  defp read_settings(table) do
    case lookup_settings(table) do
      {:ok, settings} -> settings
      {:error, :unavailable} -> @defaults
    end
  end

  # Unknown or invalid stored keys (an older or newer build) fall back to
  # their defaults one by one; a lookup error (I/O on the open table) is
  # `{:error, :unavailable}`.
  defp lookup_settings(table) do
    case :dets.lookup(table, @settings_key) do
      [{@settings_key, stored}] when is_map(stored) ->
        kept =
          for {key, value} <- stored,
              Map.has_key?(@defaults, key),
              valid?(key, value),
              do: {key, value}

        {:ok, Map.merge(@defaults, Map.new(kept))}

      {:error, reason} ->
        Logger.error("LedStream.Store: can't read the settings: #{inspect(reason)}")
        {:error, :unavailable}

      _none_or_not_a_map ->
        {:ok, @defaults}
    end
  end

  defp broadcast(pubsub) do
    Phoenix.PubSub.broadcast(pubsub, @topic, {:led_stream_store, :settings_changed})
  rescue
    ArgumentError -> :ok
  end

  defp dets_path do
    if File.dir?("/data"),
      do: "/data/led_stream.dets",
      else: Path.join([File.cwd!(), "_build", "led_stream.dets"])
  end
end
