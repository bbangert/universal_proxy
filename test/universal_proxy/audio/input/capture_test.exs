defmodule UniversalProxy.Audio.Input.CaptureTest do
  # Each test writes its own uniquely-named fake capture script (no
  # shared global state — unlike Audio.PlayerTest's MdnsStub Agent),
  # so this suite is safe to run async.
  use ExUnit.Case, async: true

  alias UniversalProxy.Audio.Input.Capture

  @default_frame_bytes 3_840
  # 20 ms @ 48 kHz/S16/stereo: matches Capture's private frame_duration_us/1
  # for @default_frame_bytes (3_840 * 1_000_000 / (48_000 * 2 * 2)).
  @frame_duration_us 20_000
  # Upper bound for a message that includes fake-script (python) startup.
  @await_ms 5_000

  # Writes a tiny Python script standing in for `arecord`: it emits
  # `chunks` (a list of byte counts) as successive stdout writes —
  # each write flushed and, if `sleep_s > 0`, followed by a sleep so
  # the writes land as separate Port `{:data, _}` arrivals instead of
  # coalescing into one. The byte stream is a deterministic running
  # sequence (`byte[i] = i rem 256` across the WHOLE stream, not reset
  # per chunk) so tests can compute the expected content independent
  # of how it happened to be chunked. Exits with `exit_code`, unless
  # overridden at runtime via `--test-exit-code N` in argv — the
  # `:args` test seam uses that to prove Capture's argv actually
  # reaches the child process without colliding with the module's real
  # `-D`/`-f`/... flags (which the script otherwise ignores).
  defp write_fake_capture!(chunks, exit_code \\ 0, sleep_s \\ 0.0) do
    path =
      Path.join(
        System.tmp_dir!(),
        "capture_fake_#{System.unique_integer([:positive])}.py"
      )

    # NOT `inspect(chunks)`: Elixir's inspect renders lists of small
    # integers that fall in printable-ASCII range (e.g. 101 = "e") as
    # Erlang charlist literals (`~c"eee..."`), which is invalid Python.
    chunks_literal = "[" <> Enum.map_join(chunks, ", ", &Integer.to_string/1) <> "]"

    script = """
    #!/usr/bin/env python3
    import sys, time

    CHUNKS = #{chunks_literal}
    EXIT_CODE = #{exit_code}
    SLEEP_S = #{sleep_s}

    def main():
        exit_code = EXIT_CODE
        args = sys.argv[1:]
        if "--test-exit-code" in args:
            exit_code = int(args[args.index("--test-exit-code") + 1])

        pos = 0
        for size in CHUNKS:
            data = bytes((pos + i) % 256 for i in range(size))
            pos += size
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            if SLEEP_S > 0:
                time.sleep(SLEEP_S)

        sys.exit(exit_code)

    main()
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)

    on_exit(fn -> File.rm(path) end)

    path
  end

  # The same running sequence the fake script writes: byte i = i rem 256.
  defp expected_binary(total) do
    for i <- 0..(total - 1), into: <<>>, do: <<rem(i, 256)>>
  end

  defp start_capture!(opts) do
    opts =
      opts
      |> Keyword.put_new(:subscriber, self())
      |> Keyword.put_new(:alsa_device, "plughw:1,0")

    start_supervised!({Capture, opts})
  end

  # Collects `:capture_frame` messages (each tagged with its arrival
  # timestamp) until `pid`'s `:capture_exit` arrives, then returns both.
  # Only the 3-element (no `:peak`) frame shape is collected, so a frame
  # in any other shape is left unmatched and the drain times out.
  defp drain_until_exit(pid, timeout \\ 2_000), do: drain_until_exit(pid, [], timeout)

  defp drain_until_exit(pid, frames, timeout) do
    receive do
      {:capture_frame, ts_us, frame} -> drain_until_exit(pid, [{ts_us, frame} | frames], timeout)
      {:capture_exit, ^pid, status} -> {Enum.reverse(frames), status}
    after
      timeout -> flunk("timed out waiting for :capture_exit from #{inspect(pid)}")
    end
  end

  # Writes a fake `arecord` that emits each binary in `writes` as its own
  # flushed stdout write (followed by `sleep_s`, so writes tend to land as
  # separate Port arrivals), then exits with `exit_code` — or, with
  # `hold: true`, stays alive until killed.
  defp write_fake_pcm!(writes, opts \\ []) do
    exit_code = Keyword.get(opts, :exit_code, 0)
    sleep_s = Keyword.get(opts, :sleep_s, 0.0)
    hold = if Keyword.get(opts, :hold, false), do: "True", else: "False"

    path =
      Path.join(
        System.tmp_dir!(),
        "capture_fake_pcm_#{System.unique_integer([:positive])}.py"
      )

    writes_literal = "[" <> Enum.map_join(writes, ", ", &~s|"#{Base.encode16(&1)}"|) <> "]"

    script = """
    #!/usr/bin/env python3
    import sys, time

    WRITES = #{writes_literal}

    for chunk in WRITES:
        sys.stdout.buffer.write(bytes.fromhex(chunk))
        sys.stdout.buffer.flush()
        if #{sleep_s} > 0:
            time.sleep(#{sleep_s})

    if #{hold}:
        time.sleep(60)

    sys.exit(#{exit_code})
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)

    path
  end

  # Interleaved S16LE samples.
  defp pcm(samples), do: for(s <- samples, into: <<>>, do: <<s::signed-little-16>>)

  # A fake `arecord` the test drives: each line `N` written to its stdin
  # (`Port.command/2` on the capture's port) makes it write the next `N`
  # bytes of the running sequence `expected_binary/1` describes. It exits
  # when stdin closes, i.e. when the capture closes the port.
  defp write_driven_capture! do
    path =
      Path.join(
        System.tmp_dir!(),
        "capture_driven_#{System.unique_integer([:positive])}.py"
      )

    File.write!(path, """
    #!/usr/bin/env python3
    import sys

    pos = 0
    for line in sys.stdin.buffer:
        size = int(line)
        sys.stdout.buffer.write(bytes((pos + i) % 256 for i in range(size)))
        sys.stdout.buffer.flush()
        pos += size
    """)

    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp write_bytes!(pid, size), do: Port.command(:sys.get_state(pid).port, "#{size}\n")

  # Wait until `size` bytes of port data have reached `pid`'s mailbox
  # (`pid` is traced for `:receive`), whether or not it has handled them.
  defp await_port_bytes!(_pid, size) when size <= 0, do: :ok

  defp await_port_bytes!(pid, size) do
    receive do
      {:trace, ^pid, :receive, {port, {:data, data}}} when is_port(port) ->
        await_port_bytes!(pid, size - byte_size(data))
    after
      @await_ms -> flunk("#{size} more bytes never reached the capture")
    end
  end

  # The frames received before `pid`'s sync reply for `ref`, in order.
  defp frames_until_synced!(pid, ref, acc \\ []) do
    receive do
      {:capture_frame, _ts, frame} -> frames_until_synced!(pid, ref, [frame | acc])
      {:capture_synced, ^pid, ^ref} -> Enum.reverse(acc)
    after
      @await_ms -> flunk("no sync reply from #{inspect(pid)}")
    end
  end

  # Every `:capture_frame` message, whatever its shape, until `pid`'s exit.
  defp frame_messages_until_exit(pid, acc \\ []) do
    receive do
      message when is_tuple(message) and elem(message, 0) == :capture_frame ->
        frame_messages_until_exit(pid, [message | acc])

      {:capture_exit, ^pid, status} ->
        {Enum.reverse(acc), status}
    after
      @await_ms -> flunk("timed out waiting for :capture_exit from #{inspect(pid)}")
    end
  end

  # These describes' tests all rely on the write_fake_capture!/3 Python
  # fixture standing in for `arecord`; :python3 is excluded automatically
  # in test_helper.exs when python3 isn't on PATH.
  describe "framing" do
    @describetag :python3

    test "delivers exact frame_bytes-sized frames with correct content" do
      path = write_fake_capture!([@default_frame_bytes * 2])
      pid = start_capture!(arecord_path: path)

      {frames, status} = drain_until_exit(pid)

      assert status == 0
      assert length(frames) == 2
      assert Enum.all?(frames, fn {_ts, frame} -> byte_size(frame) == @default_frame_bytes end)

      expected = expected_binary(@default_frame_bytes * 2)
      <<expected_1::binary-size(@default_frame_bytes), expected_2::binary>> = expected
      assert [{_, ^expected_1}, {_, ^expected_2}] = frames
    end

    test "frames sliced from a single arrival are back-dated one frame_duration_us apart" do
      # No inter-write sleep — both frames come from the same write(2),
      # which lands as one Port {:data, _} message. The newest (last)
      # frame gets the arrival read verbatim; the older one is
      # back-dated by one frame_duration_us (20_000 for the default
      # frame_bytes) rather than sharing the same stamp.
      path = write_fake_capture!([@default_frame_bytes * 2])
      pid = start_capture!(arecord_path: path)

      {frames, _status} = drain_until_exit(pid)

      assert [{ts_1, _}, {ts_2, _}] = frames
      assert ts_2 - ts_1 == @frame_duration_us
    end

    test "a single delivery carrying 3 frames stamps them frame_duration_us apart, last == arrival" do
      # Custom (smaller) frame_bytes so 3 frames (720 bytes total) stay
      # well under the port's internal read-buffer size and are
      # guaranteed to land as one Port {:data, _} arrival -> one
      # monotonic read. (At the default frame_bytes, 3 frames = 11,520
      # bytes reliably split across two arrivals on this system, which
      # would defeat the point of this test.) Each earlier frame must
      # be exactly one frame_duration_us further back than the next.
      frame_bytes = 240
      frame_duration_us = 1_250

      path = write_fake_capture!([frame_bytes * 3])
      pid = start_capture!(arecord_path: path, frame_bytes: frame_bytes)

      {frames, _status} = drain_until_exit(pid)

      assert [{ts_1, _}, {ts_2, _}, {ts_3, _}] = frames
      assert ts_2 - ts_1 == frame_duration_us
      assert ts_3 - ts_2 == frame_duration_us
    end

    test "produces non-decreasing timestamps across separate port arrivals" do
      path = write_fake_capture!([@default_frame_bytes, @default_frame_bytes], 0, 0.05)
      pid = start_capture!(arecord_path: path)

      {frames, status} = drain_until_exit(pid, 3_000)

      assert status == 0
      assert [{ts_1, _}, {ts_2, _}] = frames
      assert ts_2 >= ts_1
    end

    test "reframes across arbitrary chunk splits and carries the remainder across arrivals" do
      # 1000 + 5000 = 6000 bytes: one complete 3,840-byte frame plus a
      # 2,160-byte remainder that is never emitted (the process exits
      # before it completes a frame). Sleep between writes forces two
      # separate arrivals so the split lands mid-frame.
      path = write_fake_capture!([1_000, 5_000], 3, 0.05)
      pid = start_capture!(arecord_path: path)

      {frames, status} = drain_until_exit(pid)

      assert status == 3
      assert [{_ts, frame}] = frames
      assert byte_size(frame) == @default_frame_bytes
      assert frame == binary_part(expected_binary(6_000), 0, @default_frame_bytes)
    end

    test "reframes across many small non-4-aligned-length chunks without corrupting content" do
      # 40 x 101-byte writes = 4,040 bytes: one complete 3,840-byte
      # frame plus a 200-byte remainder. 101 is not a multiple of 4, so
      # several of these writes split a 16-bit stereo sample across two
      # arrivals — output-frame alignment still holds because every
      # emitted slice offset is a multiple of frame_bytes (itself a
      # multiple of 4), independent of how the raw stream was chunked.
      chunks = List.duplicate(101, 40)
      path = write_fake_capture!(chunks, 0, 0.002)
      pid = start_capture!(arecord_path: path)

      {frames, status} = drain_until_exit(pid, 3_000)

      assert status == 0
      assert [{_ts, frame}] = frames
      assert frame == binary_part(expected_binary(4_040), 0, @default_frame_bytes)
    end

    test "supports a custom :frame_bytes size" do
      path = write_fake_capture!([250])
      pid = start_capture!(arecord_path: path, frame_bytes: 100)

      {frames, status} = drain_until_exit(pid)

      assert status == 0
      assert length(frames) == 2
      assert Enum.all?(frames, fn {_ts, frame} -> byte_size(frame) == 100 end)

      expected = binary_part(expected_binary(250), 0, 200)
      assert Enum.map(frames, fn {_ts, frame} -> frame end) |> IO.iodata_to_binary() == expected
    end
  end

  describe "exit propagation" do
    @describetag :python3

    test "propagates the exit status with no frames when no data is written" do
      path = write_fake_capture!([], 7)
      pid = start_capture!(arecord_path: path)

      {frames, status} = drain_until_exit(pid)

      assert frames == []
      assert status == 7
    end

    test "propagates a nonzero exit status alongside any complete frames" do
      path = write_fake_capture!([@default_frame_bytes], 9)
      pid = start_capture!(arecord_path: path)

      {frames, status} = drain_until_exit(pid)

      assert length(frames) == 1
      assert status == 9
    end
  end

  describe "exit message" do
    @describetag :python3

    test "a normal exit is tagged with the capture's pid" do
      pid = start_capture!(arecord_path: write_fake_capture!([], 0))
      assert_receive {:capture_exit, ^pid, 0}, @await_ms
    end

    test "a non-zero exit is tagged with the capture's pid" do
      pid = start_capture!(arecord_path: write_fake_capture!([], 5))
      assert_receive {:capture_exit, ^pid, 5}, @await_ms
    end

    test "arecord stopped by a signal is reported with the capture's pid" do
      pid =
        start_capture!(arecord_path: write_fake_pcm!([pcm([1, 2])], hold: true), frame_bytes: 4)

      # The first frame proves arecord is up before it is signalled.
      assert_receive {:capture_frame, _ts, _frame}, @await_ms

      os_pid = :sys.get_state(pid).os_pid
      {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)])

      # 128 + SIGTERM (15).
      assert_receive {:capture_exit, ^pid, 143}, @await_ms
    end

    test "stop/1 sends no capture_exit" do
      pid =
        start_capture!(arecord_path: write_fake_pcm!([pcm([1, 2])], hold: true), frame_bytes: 4)

      assert_receive {:capture_frame, _ts, _frame}, @await_ms
      mon = Process.monitor(pid)

      :ok = Capture.stop(pid)

      # The capture's own messages to us precede its DOWN, so once DOWN is
      # here any capture_exit it sent would be too.
      assert_receive {:DOWN, ^mon, :process, ^pid, :normal}, @await_ms
      refute_received {:capture_exit, _, _}
    end
  end

  describe ":peak option" do
    @describetag :python3

    # 8-byte frames (two stereo sample pairs) with known peaks, then 3
    # trailing bytes that never complete a frame. The trailing partial
    # holds the loudest sample in the stream, and shares the last arrival
    # with the tail of frame 3 and all of frame 4, so a peak taken over
    # anything but the emitted frame's own bytes reads 32_767.
    @frames [
      {[0, 0, 1_234, 0], 1_234},
      {[0, -32_768, 0, 0], 32_768},
      {[5, -7, 3, 0], 7},
      {[0, 0, 0, 0], 0}
    ]

    defp peak_stream do
      frames = Enum.map(@frames, fn {samples, _peak} -> pcm(samples) end)
      stream = IO.iodata_to_binary(frames) <> pcm([32_767]) <> <<0>>
      <<a::binary-size(5), b::binary-size(13), c::binary>> = stream
      {frames, [a, b, c]}
    end

    test "each frame carries the peak of exactly its own bytes" do
      {frames, writes} = peak_stream()
      path = write_fake_pcm!(writes, sleep_s: 0.02)
      pid = start_capture!(arecord_path: path, frame_bytes: 8, peak: true)

      {messages, status} = frame_messages_until_exit(pid)

      assert status == 0
      expected_peaks = Enum.map(@frames, fn {_samples, peak} -> peak end)

      assert [{:capture_frame, _, _, _} | _] = messages
      assert Enum.map(messages, fn {:capture_frame, _ts, frame, _peak} -> frame end) == frames

      assert Enum.map(messages, fn {:capture_frame, _ts, _frame, peak} -> peak end) ==
               expected_peaks
    end

    test "without :peak the same stream yields 3-element frames" do
      {frames, writes} = peak_stream()
      path = write_fake_pcm!(writes, sleep_s: 0.02)
      pid = start_capture!(arecord_path: path, frame_bytes: 8)

      {messages, status} = frame_messages_until_exit(pid)

      assert status == 0
      assert Enum.map(messages, &tuple_size/1) == [3, 3, 3, 3]
      assert Enum.map(messages, fn {:capture_frame, _ts, frame} -> frame end) == frames
    end

    test "peaks default-size frames" do
      silence = div(@default_frame_bytes, 2) - 1
      click = pcm(List.duplicate(0, silence) ++ [1_234])
      floor = pcm([-32_768 | List.duplicate(0, silence)])
      pid = start_capture!(arecord_path: write_fake_pcm!([click <> floor]), peak: true)

      assert_receive {:capture_frame, _, ^click, 1_234}, @await_ms
      assert_receive {:capture_frame, _, ^floor, 32_768}, @await_ms
      assert_receive {:capture_exit, ^pid, 0}, @await_ms
    end

    for bad <- [1, nil, "true"] do
      test "a non-boolean :peak (#{inspect(bad)}) is rejected at start" do
        Process.flag(:trap_exit, true)

        {result, _log} =
          ExUnit.CaptureLog.with_log(fn ->
            Capture.start_link(
              alsa_device: "plughw:1,0",
              subscriber: self(),
              arecord_path: "/bin/true",
              peak: unquote(bad)
            )
          end)

        assert {:error, {%ArgumentError{}, _stacktrace}} = result
      end
    end
  end

  describe "sync/2" do
    @describetag :python3

    test "replies after every frame from data that reached the capture before it" do
      pid = start_capture!(arecord_path: write_driven_capture!())
      1 = :erlang.trace(pid, true, [:receive])

      # Held, so the data queues inside the capture ahead of the sync.
      :ok = :sys.suspend(pid)
      write_bytes!(pid, 2 * @default_frame_bytes + 320)
      await_port_bytes!(pid, 2 * @default_frame_bytes + 320)
      ref = make_ref()
      :ok = Capture.sync(pid, ref)
      :ok = :sys.resume(pid)

      <<frame_1::binary-size(@default_frame_bytes), frame_2::binary-size(@default_frame_bytes),
        _partial::binary>> = expected_binary(2 * @default_frame_bytes + 320)

      assert frames_until_synced!(pid, ref) == [frame_1, frame_2]
      :erlang.trace(pid, false, [:receive])

      # The partial frame (320 bytes, sample-aligned) is gone and nothing
      # followed the reply.
      assert :sys.get_state(pid).buffer == <<>>
      refute_received {:capture_frame, _, _}
    end

    test "drops the partial frame but keeps the sample alignment" do
      pid = start_capture!(arecord_path: write_driven_capture!())
      expected = expected_binary(5_002 + @default_frame_bytes)

      # One frame and a 1,162-byte partial: 290 samples and 2 bytes of the
      # next one.
      write_bytes!(pid, 5_002)
      first = binary_part(expected, 0, @default_frame_bytes)
      assert_receive {:capture_frame, _, ^first}, @await_ms

      ref = make_ref()
      :ok = Capture.sync(pid, ref)
      assert_receive {:capture_synced, ^pid, ^ref}, @await_ms
      assert :sys.get_state(pid).buffer == binary_part(expected, 5_000, 2)

      # The next frame starts on the sample boundary at byte 5,000.
      write_bytes!(pid, @default_frame_bytes)
      next = binary_part(expected, 5_000, @default_frame_bytes)
      assert_receive {:capture_frame, _, ^next}, @await_ms
    end
  end

  describe "terminate/2 force_kill guard" do
    test "does not signal a retained os_pid once state.port is already nil" do
      # Simulates the post-exit_status state: the OS process already
      # exited on its own and handle_info cleared `port` (and, since
      # the fix, `os_pid` too) — but even if `os_pid` were somehow
      # still set, force_kill/1 must not fire once `port` is nil. Prove
      # it against a REAL, still-running OS process: if the guard were
      # broken, terminate/2 would `kill -9` it and it would die.
      port = Port.open({:spawn_executable, ~c"/bin/sleep"}, [:binary, :exit_status, args: ["5"]])
      {:os_pid, os_pid} = Port.info(port, :os_pid)

      state = %Capture{
        alsa_device: "plughw:1,0",
        subscriber: self(),
        arecord_path: "/bin/true",
        frame_bytes: @default_frame_bytes,
        args: nil,
        port: nil,
        os_pid: os_pid
      }

      assert :ok = Capture.terminate(:shutdown, state)

      # `kill -0` only checks liveness/permission, sending no signal —
      # confirms the sleep process is still alive, i.e. force_kill/1
      # never sent it a real signal.
      assert {_, 0} = System.cmd("kill", ["-0", Integer.to_string(os_pid)])

      Port.close(port)
    end
  end

  describe "binary_missing" do
    test "returns {:error, {:binary_missing, path}} instead of spawning a doomed port" do
      # trap_exit so start_link's {:stop, _} init return reports
      # {:error, _} to this test process instead of an :EXIT signal
      # tearing it down. ExUnit gives each test its own process, so
      # the flag dies with the test — no cleanup needed.
      Process.flag(:trap_exit, true)

      assert {:error, {:binary_missing, "/tmp/definitely-not-arecord"}} =
               Capture.start_link(
                 alsa_device: "plughw:9,0",
                 subscriber: self(),
                 arecord_path: "/tmp/definitely-not-arecord"
               )
    end
  end

  describe ":args test seam" do
    @describetag :python3

    test "overrides the built-in argv, proving argv reaches the child process" do
      path = write_fake_capture!([])
      pid = start_capture!(arecord_path: path, args: ["--test-exit-code", "42"])

      {frames, status} = drain_until_exit(pid)

      assert frames == []
      assert status == 42
    end

    test "default argv (no :args override) still runs the fake script normally" do
      path = write_fake_capture!([@default_frame_bytes], 0)
      pid = start_capture!(arecord_path: path)

      {frames, status} = drain_until_exit(pid)

      assert length(frames) == 1
      assert status == 0
    end
  end
end
