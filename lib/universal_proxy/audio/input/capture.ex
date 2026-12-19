defmodule UniversalProxy.Audio.Input.Capture do
  @moduledoc """
  GenServer wrapping a single `arecord` OS process capturing PCM from
  one ALSA capture device.

  One `Audio.Input.Capture` per enabled capture card, supervised under
  a `DynamicSupervisor` (mirrors `UniversalProxy.Audio.Player`'s
  relationship to `Audio.PlayerSupervisor`). The process owns:

    * A `Port` opened with `{:spawn_executable, arecord_path}` in raw
      *stream* mode (no `{:line, _}` packet framing) — stdout is a
      continuous interleaved PCM byte stream, not line-delimited text.
    * Byte-accumulation across port messages so the subscriber always
      receives exact `frame_bytes`-sized chunks regardless of how the
      pipe happened to coalesce `arecord`'s writes.

  This is capture's sibling to `Audio.Player`'s playback Port, and
  much simpler: no bidirectional JSON IPC, no stdin commands, no mDNS
  — just a one-way PCM stream and an exit signal. See `Audio.Player`'s
  moduledoc ("Why raw Port (no MuonTrap)") for the shared rationale:
  `MuonTrap.Daemon` routes stdout through Logger, which would corrupt
  a binary PCM stream exactly as it would corrupt playback JSON.

  ## Wire format

  `arecord -D <alsa_device> -f S16_LE -r 48000 -c 2 -t raw -q -B 40000
  -F 20000` — 48 kHz stereo 16-bit little-endian, matching both native
  ALSA byte order on our ARM/x86 targets (no conversion) and the
  Sendspin `source@v1` PCM payload's wire order (only the binary
  frame's 8-byte timestamp header is big-endian, not the audio
  payload) — so no byte swap is needed anywhere in this path.
  `-B`/`-F` set a 40 ms buffer / 20 ms period, matching the 3,840-byte
  (20 ms @ 48k/16-bit stereo) default `frame_bytes`.

  `-q` silences arecord's own stderr chatter; deliberately NOT piped
  anywhere near stdout (see "No `:stderr_to_stdout`" below).

  ## Subscriber messages

  The `:subscriber` pid configured at `start_link/1` receives:

      {:capture_frame, ts_us, frame_binary}
      {:capture_exit, capture_pid, exit_status}
      {:capture_synced, capture_pid, ref}

  With `peak: true` each frame message instead carries the frame's peak
  sample magnitude (`LineSense.peak_s16le/1` over exactly
  `frame_binary`, `0..32_768`), computed here so the cost lands on this
  process rather than the subscriber:

      {:capture_frame, ts_us, frame_binary, peak}

  `{:capture_synced, capture_pid, ref}` answers `sync/2` (see "Sync
  boundary" below).

  `capture_pid` is this process, so a subscriber that replaces its
  capture can tell a stale exit from the current one by pid. The exit
  message is sent when `arecord` exits on its own. Stopping the capture
  (`stop/1` or its supervisor) sends none: `terminate/2` does not. But
  if `arecord` had already exited and its port message was queued ahead
  of the stop request, the exit is still reported. A subscriber must
  therefore treat a `:capture_exit` from a pid it has stopped or
  replaced as stale.

  `ts_us` is derived from a single `System.monotonic_time(:microsecond)`
  read per *port message arrival*, not one clock read per emitted
  frame. Monotonic (not `System.os_time/1`) so the stamp can never jump
  or slew on an NTP sync mid-capture — the downstream
  `Sendspin.ClockFilter` basis is monotonic, so frames feed it directly
  with no clock conversion. Note BEAM monotonic time legitimately
  starts negative; downstream must not assume a positive value. A
  single port message routinely contains several `frame_bytes` chunks
  (arecord's period writes coalesce up to the pipe buffer); that one
  read corresponds to roughly when the *last* buffered sample arrived,
  so instead of every frame sharing it verbatim, each frame is
  back-dated by one `frame_duration_us` per position from the end — the
  newest (last) frame in the delivery gets the arrival read verbatim
  and earlier frames get progressively earlier stamps. This is still
  exactly one clock read no matter how many frames the arrival
  contains; only the arithmetic changed, not the read count.

  ## Framing / alignment

  `frame_bytes` must be a multiple of 4 (2 channels × 2 bytes/sample
  for S16 stereo). Incoming bytes are accumulated onto an internal
  buffer; only complete `frame_bytes`-sized chunks are sliced off and
  emitted, and the byte remainder (0..frame_bytes-1 bytes) carries
  over to the next arrival. Because every slice offset is a multiple
  of `frame_bytes` (itself a multiple of 4), 4-byte sample alignment
  is preserved automatically — no separate alignment bookkeeping is
  needed.

  ## Sync boundary

  `sync/2` gives the subscriber a freshness boundary in the byte stream.
  This process handles its mailbox in order, so by the time it handles
  the sync every port message queued ahead of it has been turned into
  frames, all sent before the `{:capture_synced, self(), ref}` reply; and
  messages between two processes arrive in the order sent, so the
  subscriber sees all of those frames before the reply. Everything it
  receives after the reply was read from `arecord` after the sync.

  The sync also discards the buffered partial frame, which holds audio
  read before it, except for its last `rem(byte_size, 4)` bytes: the
  buffer always starts on a sample boundary, and those few bytes (less
  than one stereo sample) are the start of a sample whose rest is still
  to come. Dropping them too would shift every later frame by a byte or
  two, swapping bytes and channels into loud noise.

  What the boundary cannot cover is audio already produced but not yet
  in this process's mailbox when it handles the sync: the ALSA buffer
  (`-B 40000`, 40 ms), the period `arecord` is writing (20 ms) and
  whatever sits in the pipe. The VM reads the pipe as data arrives,
  whatever this process is doing, so the pipe normally holds at most a
  period; only if the VM stopped reading it could it fill (64 KiB on
  Linux, about 340 ms at 192 kB/s). So the first audio after the reply
  may have been captured up to about 60–80 ms before the sync.

  ## No `:stderr_to_stdout`

  Unlike some Port-wrapped tools, this port is opened WITHOUT
  `:stderr_to_stdout`. arecord's diagnostic text (xrun notices, etc.)
  would interleave into the raw PCM byte stream, corrupting audio
  data with no way to recover framing. Diagnostics are simply
  discarded (`-q` mostly silences them anyway); the observable failure
  signal is `{:exit_status, _}`.

  ## Binary-missing contract

  Mirrors `Audio.Player`: if `arecord_path` doesn't exist at `init/1`,
  `start_link/1` returns `{:error, {:binary_missing, path}}` instead
  of spawning a doomed Port. The owner (`Audio.Input.Server`, a later
  task) can remember this and skip retrying a capture card whose
  target has no arecord (see `research/capture-path.md` — x86_64 ships
  no arecord today).
  """

  # `:temporary` — mirrors `Audio.Player`: the parent DynamicSupervisor
  # never auto-restarts us. Respawn policy belongs to the owner
  # GenServer, which holds the per-card state (alsa_device, subscriber)
  # needed to spawn a sensible replacement; a supervisor-driven restart
  # would produce a fresh PID the owner doesn't know about.
  use GenServer, restart: :temporary

  require Logger

  alias UniversalProxy.Audio.Input.LineSense

  @default_arecord_path "/usr/bin/arecord"
  # 20 ms @ 48 kHz / 16-bit / stereo: 48_000 * 2 * 2 * 0.020
  @default_frame_bytes 3_840
  # One interleaved S16 stereo sample: 2 channels x 2 bytes.
  @sample_bytes 4

  defstruct [
    :alsa_device,
    :subscriber,
    :arecord_path,
    :frame_bytes,
    :args,
    peak: false,
    port: nil,
    os_pid: nil,
    buffer: <<>>
  ]

  @type t :: %__MODULE__{
          alsa_device: String.t(),
          subscriber: pid(),
          arecord_path: String.t(),
          frame_bytes: pos_integer(),
          args: [String.t()] | nil,
          peak: boolean(),
          port: port() | nil,
          os_pid: pos_integer() | nil,
          buffer: binary()
        }

  # -- Client API --

  @doc """
  Start a capture process for one ALSA capture device.

  Opts:

    * `:alsa_device` (required) — e.g. `"plughw:1,0"`.
    * `:subscriber` (required) — pid to receive `:capture_frame` /
      `:capture_exit` messages.
    * `:arecord_path` — defaults to `#{@default_arecord_path}`.
    * `:frame_bytes` — defaults to `#{@default_frame_bytes}` (20 ms @
      48k/16/2). Must be a multiple of 4.
    * `:peak` — when `true`, each frame message carries the frame's
      peak (see moduledoc). Defaults to `false`, which keeps the
      3-element frame message.
    * `:args` — test seam: full CLI argv override. When omitted the
      standard arecord argv is built from `:alsa_device`. Fake capture
      scripts used in tests ignore argv entirely, but this lets a test
      assert on/replace the exact argv without touching production
      argument-building logic.

  Returns `{:error, {:binary_missing, path}}` (not an exception) if
  `arecord_path` doesn't exist — see moduledoc.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @doc """
  Ask for a sync boundary: discard the buffered partial frame (keeping
  sample alignment) and reply `{:capture_synced, capture_pid, ref}` to the
  subscriber after every frame from data received before this request.
  See "Sync boundary" in the moduledoc.
  """
  @spec sync(GenServer.server(), reference()) :: :ok
  def sync(server, ref) when is_reference(ref), do: GenServer.cast(server, {:sync, ref})

  @doc "Stop the capture process, running the terminate/2 cleanup."
  @spec stop(GenServer.server()) :: :ok
  def stop(server), do: GenServer.stop(server)

  # -- Server callbacks --

  @impl true
  def init(opts) do
    # Trap exits so a supervisor's :shutdown signal runs terminate/2
    # (Port.close + SIGKILL backstop) instead of killing us before we
    # can reap the OS process — same reasoning as Audio.Player.
    Process.flag(:trap_exit, true)

    alsa_device = Keyword.fetch!(opts, :alsa_device)
    subscriber = Keyword.fetch!(opts, :subscriber)
    arecord_path = Keyword.get(opts, :arecord_path) || @default_arecord_path
    frame_bytes = Keyword.get(opts, :frame_bytes, @default_frame_bytes)
    args = Keyword.get(opts, :args)
    peak = Keyword.get(opts, :peak, false)

    unless is_boolean(peak) do
      raise ArgumentError, ":peak must be a boolean, got: #{inspect(peak)}"
    end

    state = %__MODULE__{
      alsa_device: alsa_device,
      subscriber: subscriber,
      arecord_path: arecord_path,
      frame_bytes: frame_bytes,
      args: args,
      peak: peak
    }

    if File.exists?(arecord_path) do
      port = open_port(state)

      # Port.info/2 returns nil if the port already closed between open
      # and this call (binary exited immediately — bad device, missing
      # libasound). force_kill/1 guards os_pid: nil, so pattern-match
      # instead of crashing init with a misleading error.
      os_pid =
        case Port.info(port, :os_pid) do
          {:os_pid, pid} -> pid
          nil -> nil
        end

      {:ok, %{state | port: port, os_pid: os_pid}}
    else
      Logger.error(
        "Audio.Input.Capture arecord binary missing at #{arecord_path}; " <>
          "refusing to start capture for #{alsa_device}"
      )

      {:stop, {:binary_missing, arecord_path}}
    end
  end

  @impl true
  def handle_cast({:sync, ref}, state) do
    keep = rem(byte_size(state.buffer), @sample_bytes)
    buffer = binary_part(state.buffer, byte_size(state.buffer) - keep, keep)
    send(state.subscriber, {:capture_synced, self(), ref})
    {:noreply, %{state | buffer: buffer}}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    # One monotonic read per arrival, then back-dated per frame — see
    # moduledoc "Subscriber messages". Monotonic so the stamp matches
    # the clock filter's basis and never jumps/slews on an NTP sync.
    ts_us = System.monotonic_time(:microsecond)
    buffer = state.buffer <> data
    {frames, remainder} = slice_frames(buffer, state.frame_bytes)

    frame_count = length(frames)
    frame_duration_us = frame_duration_us(state.frame_bytes)

    frames
    |> Enum.with_index()
    |> Enum.each(fn {frame, index} ->
      # `index` counts up from the oldest frame in this delivery; the
      # last (newest) frame gets the arrival read verbatim, and each
      # frame before it is back-dated by one more frame_duration_us —
      # the arrival read corresponds to roughly when the last buffered
      # sample arrived, not the first.
      frame_ts_us = ts_us - (frame_count - 1 - index) * frame_duration_us
      send(state.subscriber, frame_message(state.peak, frame_ts_us, frame))
    end)

    {:noreply, %{state | buffer: remainder}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    send(state.subscriber, {:capture_exit, self(), status})
    # Owner decides respawn policy (mirrors Audio.Player's
    # {:binary_exited, status} stop reason / Audio.Server convergence
    # pattern) — stop normally here since the exit was already
    # reported via the message, not the supervision tree. Clear
    # os_pid alongside port: the OS process has already exited (this
    # message only arrives after it does), so retaining a stale os_pid
    # would let terminate/2's SIGKILL backstop later signal a PID the
    # kernel may have since reused for an unrelated process.
    {:stop, :normal, %{state | port: nil, os_pid: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.port do
      safe_port_close(state.port)
    end

    force_kill(state)
    :ok
  end

  # -- Private --

  defp open_port(%__MODULE__{args: args} = state) when is_list(args) do
    Port.open(
      {:spawn_executable, String.to_charlist(state.arecord_path)},
      [:binary, :exit_status, {:args, args}]
    )
  end

  defp open_port(%__MODULE__{} = state) do
    Port.open(
      {:spawn_executable, String.to_charlist(state.arecord_path)},
      [:binary, :exit_status, {:args, build_args(state)}]
    )
  end

  defp build_args(%__MODULE__{alsa_device: alsa_device}) do
    [
      "-D",
      alsa_device,
      "-f",
      "S16_LE",
      "-r",
      "48000",
      "-c",
      "2",
      "-t",
      "raw",
      "-q",
      "-B",
      "40000",
      "-F",
      "20000"
    ]
  end

  defp frame_message(false, ts_us, frame), do: {:capture_frame, ts_us, frame}

  defp frame_message(true, ts_us, frame),
    do: {:capture_frame, ts_us, frame, LineSense.peak_s16le(frame)}

  # Slices complete frame_bytes-sized chunks off the front of `buffer`,
  # returning `{frames, remainder}`. Every slice offset is a multiple
  # of frame_bytes, which callers guarantee is itself a multiple of 4
  # — so 4-byte sample alignment falls out for free.
  defp slice_frames(buffer, frame_bytes) do
    frame_count = div(byte_size(buffer), frame_bytes)
    take = frame_count * frame_bytes
    <<complete::binary-size(^take), remainder::binary>> = buffer

    frames = for <<frame::binary-size(^frame_bytes) <- complete>>, do: frame

    {frames, remainder}
  end

  # Microseconds per frame_bytes-sized chunk at 48 kHz/S16/stereo (4
  # bytes per sample-pair): e.g. 3,840 bytes -> 20,000 µs. Derived from
  # frame_bytes rather than hardcoded so a custom :frame_bytes (the
  # test seam) still back-dates frames by the correct amount.
  defp frame_duration_us(frame_bytes), do: div(frame_bytes * 1_000_000, 48_000 * 2 * 2)

  # No-op once the port is gone — whether because the OS process
  # already exited normally (handle_info's exit_status path clears
  # both port and os_pid together) or because init/1 never got one.
  # Guarding on `port: nil` here too (not just `os_pid: nil`) means a
  # stale os_pid alone can never trigger a signal: only a genuine
  # terminate/2 while the port is still open (crash/shutdown
  # mid-capture) reaches the kill -9 below.
  defp force_kill(%__MODULE__{port: nil}), do: :ok
  defp force_kill(%__MODULE__{os_pid: nil}), do: :ok

  defp force_kill(%__MODULE__{os_pid: pid}) do
    # SIGKILL via :os.cmd is portable and doesn't require muontrap.
    # The kernel reaps; we don't care about the result.
    # `pid` is the integer OS pid from Port.info/2, so nothing user-controlled
    # reaches the shell; the shell's `kill` builtin avoids depending on a
    # separate kill binary in the rootfs.
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeExec
    _ = :os.cmd(~c"kill -9 #{pid} 2>/dev/null")
    :ok
  end

  defp safe_port_close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end
end
