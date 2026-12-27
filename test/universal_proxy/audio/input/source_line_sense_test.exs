defmodule UniversalProxy.Audio.Input.SourceLineSenseTest do
  # The capture lifetime with line sensing on: started at activation, kept
  # across stop/start, respawned after an exit, stopped on every teardown.
  # async: false for the same reason as `SourceTest` (a constant DETS table
  # atom).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias UniversalProxy.Audio.Input.Source
  alias UniversalProxy.Audio.Input.Store
  alias UniversalProxy.Sendspin.Noise
  alias UniversalProxy.Sendspin.Pairing
  alias UniversalProxy.SendspinSourcePeer, as: Peer

  @moduletag :python3

  @table :audio_input_source_line_sense_test
  @key {"USB Capture Card", 0x1D6B, 0x0105}
  @frame_bytes 3_840
  @clock_offset_us 1_000_000_000
  @on %{enabled: true, threshold_dbfs: -60}
  @off %{enabled: false, threshold_dbfs: -60}

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "audio_input_source_line_sense_test_#{System.unique_integer([:positive])}.dets"
      )

    on_exit(fn -> File.rm(path) end)

    store =
      start_supervised!({Store, name: nil, table: @table, dets_path: path})

    {:ok, store: store, fake: write_fake_arecord!()}
  end

  # A stand-in `arecord` that appends a line to `marker` as soon as it starts
  # (so every spawn is counted, and is on disk before its first frame), then
  # writes 20 ms frames at about real-time pace until `trigger` appears, which
  # it deletes before exiting with `exit_code` (so only the capture running at
  # the time exits). With `frames: n` it exits after `n` frames instead, and
  # with `pace: false` writes them back to back. Each frame starts with its
  # 32-bit big-endian index (`frame_index/1`).
  defp write_fake_arecord!(opts \\ []) do
    id = System.unique_integer([:positive])
    dir = System.tmp_dir!()
    path = Path.join(dir, "line_sense_fake_arecord_#{id}.py")
    marker = Path.join(dir, "line_sense_fake_arecord_#{id}.spawns")
    trigger = Path.join(dir, "line_sense_fake_arecord_#{id}.exit")
    limit = opts |> Keyword.get(:frames) |> inspect() |> String.replace("nil", "None")
    pause = if Keyword.get(opts, :pace, true), do: 0.01, else: 0

    script = """
    #!/usr/bin/env python3
    import os, sys, time

    FRAME = #{@frame_bytes}
    LIMIT = #{limit}
    PAD = bytes(j % 256 for j in range(FRAME - 4))

    with open(#{inspect(marker)}, "a") as marker:
        marker.write("spawn\\n")

    i = 0
    while LIMIT is None or i < LIMIT:
        if os.path.exists(#{inspect(trigger)}):
            os.remove(#{inspect(trigger)})
            sys.exit(#{Keyword.get(opts, :exit_code, 3)})
        sys.stdout.buffer.write(i.to_bytes(4, "big") + PAD)
        sys.stdout.buffer.flush()
        time.sleep(#{pause})
        i += 1

    sys.exit(#{Keyword.get(opts, :exit_code, 3)})
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    on_exit(fn -> Enum.each([path, marker, trigger], &File.rm/1) end)

    %{path: path, marker: marker, trigger: trigger}
  end

  # A stand-in `arecord` the test drives: each line `N` written to its stdin
  # (`write_frames!/2`) makes it write the next `N` frames, indexed as
  # `write_fake_arecord!/1`'s. It exits when the capture closes the port.
  defp write_driven_arecord! do
    path =
      Path.join(System.tmp_dir!(), "line_sense_driven_#{System.unique_integer([:positive])}.py")

    File.write!(path, """
    #!/usr/bin/env python3
    import sys

    FRAME = #{@frame_bytes}
    PAD = bytes(j % 256 for j in range(FRAME - 4))

    i = 0
    for line in sys.stdin.buffer:
        for _ in range(int(line)):
            sys.stdout.buffer.write(i.to_bytes(4, "big") + PAD)
            i += 1
        sys.stdout.buffer.flush()
    """)

    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)
    path
  end

  # `port` is the capture's, read before it was suspended.
  defp write_frames!(port, count), do: Port.command(port, "#{count}\n")

  # Wait until `bytes` of port data have reached the traced `capture`'s
  # mailbox, handled or not.
  defp await_capture_bytes!(_capture, bytes) when bytes <= 0, do: :ok

  defp await_capture_bytes!(capture, bytes) do
    receive do
      {:trace, ^capture, :receive, {port, {:data, data}}} when is_port(port) ->
        await_capture_bytes!(capture, bytes - byte_size(data))
    after
      5_000 -> flunk("the frames never reached the capture")
    end
  end

  # A paired, active, idle source on a driven capture whose first frame has
  # been delivered (and dropped), and decided the signal on its own (K = 1),
  # so the initial state has gone out. Returns the capture and its port.
  defp driven!(ctx) do
    psk = pair!(ctx)

    {source, port} =
      start_source!(ctx,
        capture_opts: [arecord_path: write_driven_arecord!()],
        line_sense_detector: [present_frames: 1]
      )

    peer = activate_unsettled!(port, psk, source)
    %{capture: capture} = :sys.get_state(source)
    assert is_pid(capture)
    capture_port = :sys.get_state(capture).port

    # Traced before the frame is requested: the driven capture sends nothing
    # else, so a frame delivered before the trace was on would never show.
    1 = :erlang.trace(source, true, [:receive])
    write_frames!(capture_port, 1)
    await_source_frame!(source)
    {state, peer} = Peer.await_client_state!(peer)
    assert state == %{"available" => true, "source" => %{"signal" => "present"}}
    {source, peer, capture, capture_port}
  end

  # Connect and activate, and return once the source has handled the
  # activation (its capture spawned), without waiting for the initial state.
  defp activate_unsettled!(port, psk, source) do
    peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
    peer = peer |> Peer.handshake!() |> Peer.hello!()
    {_hello, peer} = Peer.await_json!(peer, "client/hello")
    peer |> Peer.activate!() |> Peer.barrier!(source)
  end

  # Send `start` while the capture is suspended with `queued` frames inside
  # it, then wait for the source's sync request to reach the capture (still
  # suspended). Returns the sync ref.
  defp start_behind_queued!(peer, capture, capture_port, queued) do
    1 = :erlang.trace(capture, true, [:receive])
    :ok = :sys.suspend(capture)
    write_frames!(capture_port, queued)
    await_capture_bytes!(capture, queued * @frame_bytes)

    peer = Peer.command!(peer, "start")
    {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
    assert_receive {:source_event, @key, :streaming}, 2_000
    ref = await_sync_request!(capture)
    :erlang.trace(capture, false, [:receive])
    flush_traces(capture)
    {peer, ref}
  end

  defp await_sync_request!(capture) do
    receive do
      {:trace, ^capture, :receive, {:"$gen_cast", {:sync, ref}}} -> ref
    after
      5_000 -> flunk("the source never asked the capture to sync")
    end
  end

  defp frame_index(<<index::32, _rest::binary>>), do: index

  defp spawns(%{marker: marker}) do
    case File.read(marker) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  # The test is the respawn timer: each arm is reported, and the test fires it
  # by sending the message itself. The initial signal wait shares the seam; it
  # is reported as `{:settle_armed, ...}` instead.
  defp start_source!(ctx, opts \\ []) do
    test = self()

    opts =
      opts
      |> Keyword.put_new(:key, @key)
      |> Keyword.put_new(:alsa_device, "plughw:9,0")
      |> Keyword.put_new(:name, "USB Capture")
      |> Keyword.put_new(:store, ctx.store)
      |> Keyword.put_new(:owner, self())
      |> Keyword.put_new(:port, 0)
      |> Keyword.put_new(:time_burst_ms, 20)
      |> Keyword.put_new(:line_sense, @on)
      |> Keyword.put_new(:capture_opts, arecord_path: ctx.fake.path)
      |> Keyword.put_new(:send_after, &report_timer(test, &1, &2, &3))

    pid = start_supervised!({Source, opts})
    port = Source.port(pid)
    assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
    {pid, port}
  end

  defp report_timer(test, dest, {:signal_settle_timeout, _gen} = message, ms) do
    send(test, {:settle_armed, dest, message, ms})
    make_ref()
  end

  defp report_timer(test, dest, message, ms) do
    send(test, {:respawn_armed, dest, message, ms})
    make_ref()
  end

  defp pair!(ctx) do
    psk = Pairing.generate_psk()
    :ok = Store.save_pairing(ctx.store, @key, %{psk: psk, server_id: Peer.default_server_id()})
    psk
  end

  # `signal` is the initial state's: `present` for the loud fakes, `absent`
  # where the capture cannot deliver.
  defp connect_available!(port, psk, signal \\ "present") do
    peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
    peer = peer |> Peer.handshake!() |> Peer.hello!()
    {_hello, peer} = Peer.await_json!(peer, "client/hello")
    peer = Peer.activate!(peer)
    {state, peer} = Peer.await_client_state!(peer)
    assert state == %{"available" => true, "source" => %{"signal" => signal}}
    peer
  end

  # A paired, active, idle source with its line-sense capture delivering.
  defp sensing!(ctx, opts \\ []) do
    psk = pair!(ctx)
    {source, port} = start_source!(ctx, opts)
    peer = connect_available!(port, psk)
    await_source_frame!(source)
    capture = :sys.get_state(source).capture
    assert is_pid(capture)
    {source, peer, psk, capture}
  end

  # Wait until a capture frame reaches the source's mailbox. Returns the
  # message, so a test can tell a peak-carrying frame from a plain one. The
  # trace is (re-)enabled here, so the trigger must be one that keeps producing
  # frames, or the source must already be traced.
  defp await_source_frame!(source) do
    1 = :erlang.trace(source, true, [:receive])

    frame =
      receive do
        {:trace, ^source, :receive, {:capture_frame, _, _, _} = frame} -> frame
        {:trace, ^source, :receive, {:capture_frame, _, _} = frame} -> frame
      after
        5_000 -> flunk("no capture frame reached the source")
      end

    :erlang.trace(source, false, [:receive])
    flush_traces(source)
    frame
  end

  defp flush_traces(source) do
    receive do
      {:trace, ^source, :receive, _message} -> flush_traces(source)
    after
      0 -> :ok
    end
  end

  # The indexes of the frames whose trace messages are already here.
  defp queued_frame_indexes(source, acc) do
    receive do
      {:trace, ^source, :receive, {:capture_frame, _, frame, _}} ->
        queued_frame_indexes(source, [frame_index(frame) | acc])

      {:trace, ^source, :receive, _other} ->
        queued_frame_indexes(source, acc)
    after
      0 -> acc
    end
  end

  defp await_traced_frame_index!(source) do
    receive do
      {:trace, ^source, :receive, {:capture_frame, _, frame, _}} -> frame_index(frame)
    after
      5_000 -> flunk("no capture frame reached the source")
    end
  end

  # Collect frame indexes until the peer's next frame reaches the source.
  defp await_traced_ws_in!(source, acc) do
    receive do
      {:trace, ^source, :receive, {:capture_frame, _, frame, _}} ->
        await_traced_ws_in!(source, [frame_index(frame) | acc])

      {:trace, ^source, :receive, {:sendspin_ws_in, _, _, _, _}} ->
        acc

      {:trace, ^source, :receive, _other} ->
        await_traced_ws_in!(source, acc)
    after
      5_000 -> flunk("the peer's frame never reached the source")
    end
  end

  defp open_stream!(peer) do
    peer = Peer.command!(peer, "start")
    {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
    assert_receive {:source_event, @key, :streaming}, 2_000
    {_ts, payload, peer} = Peer.await_audio!(peer)
    assert byte_size(payload) == @frame_bytes
    peer
  end

  # Close the stream and forget any audio read on the way: whatever arrives
  # after the `client-stream/end` was sent outside the stream.
  defp close_stream!(peer) do
    peer = Peer.command!(peer, "stop")
    {_end, peer} = Peer.await_json!(peer, "client-stream/end")
    assert_receive {:source_event, @key, :stopped}, 2_000
    %{peer | audio: []}
  end

  # The idle source has had a frame in its mailbox and handled it, and every
  # frame it sent since reached the peer: none of them was audio.
  defp assert_idle_frames_dropped!(peer, source) do
    await_source_frame!(source)
    peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
    assert peer.audio == []
    peer
  end

  defp exit_capture!(%{trigger: trigger}), do: File.write!(trigger, "")

  # Put the source mid-way through a failure streak, with the backoff grown.
  defp failing!(source, backoff_ms) do
    :sys.replace_state(source, fn state ->
      %{state | sense: %{state.sense | backoff_ms: backoff_ms, failing: true, frames: 0}}
    end)
  end

  defp count(log, regex), do: regex |> Regex.scan(log) |> length()

  # `capture_log/2` at `level`, with the primary level lowered so the lines
  # are emitted at all.
  defp with_log_level(level, fun) do
    previous = Logger.level()
    Logger.configure(level: level)

    try do
      capture_log([level: level], fun)
    after
      Logger.configure(level: previous)
    end
  end

  defp assert_stopped!(capture) do
    ref = Process.monitor(capture)
    assert_receive {:DOWN, ^ref, :process, ^capture, _reason}, 5_000
  end

  describe "capture lifetime" do
    test "starts at activation, with peaks, and frames while idle are not sent", ctx do
      {source, peer, _psk, _capture} = sensing!(ctx)

      assert {:capture_frame, _ts, _frame, peak} = await_source_frame!(source)
      assert is_integer(peak)
      assert Source.status(source) == :ready
      assert spawns(ctx.fake) == 1
      assert_idle_frames_dropped!(peer, source)
    end

    test "with sensing off nothing captures until a start", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = port |> connect_available!(psk) |> Peer.barrier!(source)

      assert %{fsm: :ready, capture: nil} = :sys.get_state(source)

      peer = open_stream!(peer)
      assert {:capture_frame, _ts, _frame} = await_source_frame!(source)
      assert spawns(ctx.fake) == 1
      # A capture spawned for the stream has no earlier frames to hold back,
      # so the stream waits for no sync.
      assert :sys.get_state(source).sense.sync_ref == nil
      close_stream!(peer)
    end

    test "stop then start reuses the one capture and audio flows again", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)

      peer = peer |> open_stream!() |> close_stream!()
      assert %{fsm: :ready, capture: ^capture, stopping_capture: nil} = :sys.get_state(source)
      peer = assert_idle_frames_dropped!(peer, source)

      # The start opens at once on the running capture.
      peer = open_stream!(peer)
      assert %{fsm: :streaming, capture: ^capture} = :sys.get_state(source)
      peer = close_stream!(peer)
      _peer = open_stream!(peer)

      assert :sys.get_state(source).capture == capture
    end

    test "a start on the running capture sends no frame captured before it", ctx do
      {source, peer, _psk, _capture} = sensing!(ctx)

      # Hold the source with the `start` in its mailbox and at least one frame
      # queued behind it (captured before the stream can open), noting every
      # frame queued before the source runs again.
      1 = :erlang.trace(source, true, [:receive])
      :ok = :sys.suspend(source)
      peer = Peer.command!(peer, "start")
      queued = await_traced_ws_in!(source, [])
      queued = [await_traced_frame_index!(source) | queued]
      :erlang.trace(source, false, [:receive])
      queued = queued_frame_indexes(source, queued)
      :ok = :sys.resume(source)

      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert frame_index(payload) > Enum.max(queued)
    end

    test "a start sends no frame read before it, even one still queued in the capture", ctx do
      {_source, peer, capture, capture_port} = driven!(ctx)

      # Frames 1-3 are read before the start but handled by the capture only
      # after it; frames 4-5 are read once the stream is open.
      1 = :erlang.trace(capture, true, [:receive])
      :ok = :sys.suspend(capture)
      write_frames!(capture_port, 3)
      await_capture_bytes!(capture, 3 * @frame_bytes)
      :erlang.trace(capture, false, [:receive])
      flush_traces(capture)

      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      :ok = :sys.resume(capture)
      write_frames!(capture_port, 2)

      {_ts, payload, peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      assert frame_index(payload) == 4
      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert frame_index(payload) == 5
    end

    test "a sync reply from another capture or for another start is ignored", ctx do
      {source, peer, capture, capture_port} = driven!(ctx)
      {peer, ref} = start_behind_queued!(peer, capture, capture_port, 2)
      assert :sys.get_state(source).sense.sync_ref == ref

      # A second start while waiting changes nothing either.
      send(source, {:capture_synced, self(), ref})
      send(source, {:capture_synced, capture, make_ref()})
      peer = peer |> Peer.command!("start") |> Peer.barrier!(source)
      assert %{fsm: :streaming, sense: %{sync_ref: ^ref}} = :sys.get_state(source)

      write_frames!(capture_port, 1)
      :ok = :sys.resume(capture)
      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert frame_index(payload) == 3
    end

    test "a stop before the sync reply ends the wait; the next start syncs afresh", ctx do
      {source, peer, capture, capture_port} = driven!(ctx)
      {peer, ref} = start_behind_queued!(peer, capture, capture_port, 2)

      peer = close_stream!(peer)
      assert %{fsm: :ready, capture: ^capture, sense: %{sync_ref: nil}} = :sys.get_state(source)

      # The capture sends its frames and the stale reply; none of it is audio.
      :ok = :sys.resume(capture)
      _ = :sys.get_state(capture)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      assert peer.audio == []
      assert :sys.get_state(source).sense.sync_ref == nil

      {peer, ref2} = start_behind_queued!(peer, capture, capture_port, 1)
      assert ref2 != ref
      write_frames!(capture_port, 1)
      :ok = :sys.resume(capture)
      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert frame_index(payload) == 4
    end

    test "a capture lost before the sync reply ends the wait", ctx do
      {source, peer, capture, capture_port} = driven!(ctx)
      {peer, _ref} = start_behind_queued!(peer, capture, capture_port, 2)

      {fire, _log} =
        with_log(fn ->
          Process.exit(capture, :kill)
          assert_receive {:source_event, @key, {:error, {:capture_crashed, :killed}}}, 5_000
          assert_receive {:source_event, @key, :stopped}, 2_000
          assert_receive {:respawn_armed, ^source, fire, 1_000}, 2_000
          fire
        end)

      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      assert %{capture: nil, sense: %{sync_ref: nil}} = :sys.get_state(source)

      # The respawned capture streams from its own sync.
      send(source, fire)
      %{capture: capture2} = :sys.get_state(source)
      assert is_pid(capture2) and capture2 != capture
      port2 = :sys.get_state(capture2).port
      {peer, _ref} = start_behind_queued!(%{peer | audio: []}, capture2, port2, 1)
      write_frames!(port2, 1)
      :ok = :sys.resume(capture2)
      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert frame_index(payload) == 1
    end

    test "nothing captures while listening, during pairing or idle-activated", ctx do
      {source, port} = start_source!(ctx)
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)

      # An unpaired session offered pairing: held for the operator.
      peer = port |> Peer.connect!() |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      peer =
        Peer.activate!(peer,
          roles: [],
          activities: ["pairing"],
          pairing: %{"method" => "dynamic_pairing_code", "format" => "digits"}
        )

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      _peer = Peer.barrier!(peer, source)
      assert %{fsm: :pairing_required, capture: nil} = :sys.get_state(source)

      # A paired session whose activation carries no role.
      psk = pair!(ctx)
      peer = Peer.connect!(port, psk: psk)
      peer = peer |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, roles: [], activities: [])
      assert_receive {:source_event, @key, :disconnected}, 2_000
      _peer = Peer.barrier!(peer, source)
      assert %{fsm: :awaiting_activate, capture: nil} = :sys.get_state(source)
    end

    test "an unpaired session asking for the role is refused without capturing", ctx do
      {source, port} = start_source!(ctx)
      peer = port |> Peer.connect!() |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer)

      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "pairing_required"}
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)
    end

    test "turning sensing on in a session re-keyed below trust user starts nothing", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = connect_available!(port, psk)

      sentinel = Noise.sentinel_psk()
      peer = Peer.rehandshake!(peer, sentinel, category: :sentinel, tolerate_time: true)
      assert %{conn: %{rekeying: true}, trust: :none, capture: nil} = :sys.get_state(source)

      # Held by the re-handshake window, then by the activation leaving the
      # role (`deactivate_source`), and a later one asking for it is refused:
      # the spawn's own trust check is never reached.
      :ok = Source.set_line_sense(source, @on)
      peer = Peer.barrier!(peer, source, answer_time: false)
      assert %{capture: nil, sense: %{enabled: true}} = :sys.get_state(source)

      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)
      assert %{fsm: :awaiting_activate, capture: nil, trust: :none} = :sys.get_state(source)

      peer = Peer.activate!(peer)
      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "pairing_required"}
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)
      refute_received {:source_event, @key, {:error, {:capture_requires_trust, _}}}
      refute_received {:respawn_armed, _, _, _}
    end

    test "the trust check refuses a line-sense capture below trust user (forced)", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      _peer = connect_available!(port, psk)

      # Defense in depth, on a state the FSM cannot reach (only trust `user`
      # activates the role): force it to prove the spawn itself is guarded.
      :sys.replace_state(source, &%{&1 | trust: :none})

      log =
        capture_log(fn ->
          :ok = Source.set_line_sense(source, @on)
          assert_receive {:source_event, @key, {:error, {:capture_requires_trust, :none}}}, 2_000
        end)

      assert log =~ "refusing to capture at trust :none"
      assert %{capture: nil, fsm: :ready} = :sys.get_state(source)
    end

    test "a malformed setting is logged and ignored", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)

      log =
        capture_log(fn ->
          GenServer.cast(source, {:set_line_sense, %{enabled: "no", threshold_dbfs: -60}})
          GenServer.cast(source, {:set_line_sense, :off})
          _ = :sys.get_state(source)
        end)

      assert log =~ "ignoring a malformed line-sense setting"
      assert %{capture: ^capture, sense: %{enabled: true}} = :sys.get_state(source)
      _peer = assert_idle_frames_dropped!(peer, source)
    end
  end

  describe "teardown stops the capture" do
    test "when the connection drops", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      :ok = Peer.close!(peer)

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_stopped!(capture)
      assert %{fsm: :listening, capture: nil, sense: %{respawn: nil}} = :sys.get_state(source)
    end

    test "on a client/goodbye", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)

      # A long-term session offered pairing is told `unauthorized` and closed.
      peer =
        Peer.activate!(peer,
          activities: ["pairing"],
          roles: [],
          pairing: %{"method" => "pairing_psk"}
        )

      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "unauthorized"}

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_stopped!(capture)
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)
    end

    test "when the pairing is revoked", ctx do
      {source, _peer, _psk, capture} = sensing!(ctx)
      :ok = Store.remove_pairing(ctx.store, @key, server_id: Peer.default_server_id())
      :ok = Source.pairings_changed(source)

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_stopped!(capture)
      assert %{fsm: :listening, capture: nil, sense: %{respawn: nil}} = :sys.get_state(source)
    end

    test "on a server/unpair, which we answer with a client/goodbye", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      peer = Peer.send_message!(peer, "server/unpair")

      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "unpaired"}
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_stopped!(capture)
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)
    end

    test "on a client/goodbye from the server, a protocol error", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      _peer = Peer.send_message!(peer, "client/goodbye", %{"reason" => "shutdown"})

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_stopped!(capture)
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)
    end

    test "on a protocol error", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      _peer = Peer.send_message!(peer, "server/command", %{"source" => %{"command" => 42}})

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_stopped!(capture)
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)
    end

    test "when the role is removed, and starts again when it returns", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)

      assert_stopped!(capture)
      assert %{fsm: :awaiting_activate, capture: nil} = :sys.get_state(source)

      # Started at this activation, or at the old capture's `{:EXIT, _}` if
      # that arrives later; delivering either way. The new activation's initial
      # state waits for the new capture to decide the signal.
      {state, _peer} = peer |> Peer.activate!() |> Peer.await_client_state!()
      assert state == %{"available" => true, "source" => %{"signal" => "present"}}
      assert %{fsm: :ready, capture: capture2} = :sys.get_state(source)
      assert is_pid(capture2) and capture2 != capture
      assert spawns(ctx.fake) == 2
    end

    test "when a re-handshake drops the session below trust user", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)

      sentinel = Noise.sentinel_psk()
      peer = Peer.rehandshake!(peer, sentinel, category: :sentinel, tolerate_time: true)
      assert_stopped!(capture)
      assert %{conn: %{rekeying: true}, capture: nil, trust: :none} = :sys.get_state(source)

      _peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)
      assert %{fsm: :awaiting_activate, capture: nil} = :sys.get_state(source)
    end

    test "a provisional downgrade cannot cancel an incumbent settle timer", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx,
          capture_opts: [arecord_path: write_driven_arecord!()],
          send_after: fn dest, msg, _ -> Process.send_after(dest, msg, 60_000) end
        )

      _first = activate_unsettled!(port, psk, source)
      %{sense: %{settle: {timer, _}}} = :sys.get_state(source)
      next = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()
      {_hello, next} = Peer.await_json!(next, "client/hello")
      next = Peer.rehandshake!(next, Noise.sentinel_psk(), category: :sentinel)
      next = Peer.activate!(next)
      assert {%{"reason" => "pairing_required"}, _} = Peer.await_json!(next, "client/goodbye")
      assert is_integer(Process.read_timer(timer))
    end

    test "a returning server releases the old capture only on admission", ctx do
      {source, _peer, psk, capture} = sensing!(ctx)

      next =
        source |> Source.port() |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()

      {_hello, next} = Peer.await_json!(next, "client/hello")
      assert Process.alive?(capture)
      _next = Peer.leave_pairing!(next)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_stopped!(capture)
      assert %{capture: nil} = :sys.get_state(source)
    end

    test "when the source shuts down", ctx do
      {source, _peer, _psk, capture} = sensing!(ctx)
      ref = Process.monitor(capture)

      :ok = stop_supervised(Source)
      refute Process.alive?(source)
      assert_receive {:DOWN, ^ref, :process, ^capture, _reason}, 5_000
    end
  end

  describe "capture loss" do
    test "an idle exit is reported, ends no stream and is respawned on the timer", ctx do
      {source, _peer, _psk, capture} = sensing!(ctx)

      log =
        capture_log(fn ->
          exit_capture!(ctx.fake)
          assert_receive {:respawn_armed, ^source, {:capture_respawn, _gen} = fire, 1_000}, 5_000
          send(source, fire)
          _ = :sys.get_state(source)
        end)

      assert log =~ "line-sense capture exited with status 3"
      assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}
      refute_received {:source_event, @key, :stopped}

      assert %{fsm: :ready, capture: capture2, sense: %{respawn: nil}} = :sys.get_state(source)
      assert is_pid(capture2) and capture2 != capture
      assert {:capture_frame, _, _, _} = await_source_frame!(source)
      assert spawns(ctx.fake) == 2
    end

    test "the backoff doubles while captures fail, up to the cap; the streak is reported once",
         ctx do
      fake = write_fake_arecord!(frames: 0)
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, capture_opts: [arecord_path: fake.path])

      log =
        with_log_level(:debug, fn ->
          _peer = connect_available!(port, psk, "absent")

          delays =
            for _n <- 1..7 do
              assert_receive {:respawn_armed, ^source, fire, delay}, 5_000
              send(source, fire)
              delay
            end

          assert delays == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]
          assert_receive {:respawn_armed, ^source, _fire, 30_000}, 5_000
        end)

      assert spawns(fake) == 8

      # Each arm follows its exit's report, so all eight have been handled.
      assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}
      refute_received {:source_event, @key, {:error, _}}
      assert count(log, ~r/\[warning\].*line-sense capture exited with status 3/) == 1
      assert count(log, ~r/\[debug\].*line-sense capture exited with status 3 \(still/) == 7
    end

    test "a capture that delivered a sustained run of frames resets the backoff and streak",
         ctx do
      fake = write_fake_arecord!(frames: 250, pace: false)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: fake.path])
      failing!(source, 16_000)

      log =
        capture_log(fn ->
          _peer = connect_available!(port, pair!(ctx))
          assert_receive {:respawn_armed, ^source, _fire, 1_000}, 5_000
        end)

      assert :sys.get_state(source).sense.backoff_ms == 2_000
      assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}
      assert log =~ "line-sense capture exited with status 3"
    end

    test "a capture that dies sooner keeps both", ctx do
      fake = write_fake_arecord!(frames: 249, pace: false)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: fake.path])
      failing!(source, 16_000)

      log =
        capture_log(fn ->
          _peer = connect_available!(port, pair!(ctx))
          assert_receive {:respawn_armed, ^source, _fire, 16_000}, 5_000
        end)

      assert :sys.get_state(source).sense.backoff_ms == 30_000
      refute_received {:source_event, @key, {:error, _}}
      refute log =~ "line-sense capture exited"
    end

    test "a spawn failure is retried after the backoff, and reported once", ctx do
      # Present but not executable: `Capture` fails to open the port, which is
      # not a missing binary.
      path = Path.join(System.tmp_dir!(), "line_sense_noexec_#{System.unique_integer()}")
      File.write!(path, "")
      File.chmod!(path, 0o644)
      on_exit(fn -> File.rm(path) end)

      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: path])

      log =
        capture_log(fn ->
          _peer = connect_available!(port, psk, "absent")
          assert_receive {:respawn_armed, ^source, fire, 1_000}, 5_000
          send(source, fire)
          assert_receive {:respawn_armed, ^source, _fire, 2_000}, 5_000
        end)

      assert_received {:source_event, @key, {:error, {:capture_failed, _reason}}}
      refute_received {:source_event, @key, {:error, _}}
      assert count(log, ~r/could not start the line-sense capture/) == 1
      assert %{fsm: :ready, capture: nil} = :sys.get_state(source)
    end

    test "a missing binary is reported at activation and not retried", ctx do
      missing = Path.join(System.tmp_dir!(), "line_sense_missing_#{System.unique_integer()}")
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: missing])

      capture_log(fn ->
        _peer = port |> connect_available!(psk, "absent") |> Peer.barrier!(source)
      end)

      assert_received {:source_event, @key, {:capture_missing, ^missing}}
      refute_received {:respawn_armed, _, _, _}
      assert %{fsm: :ready, capture: nil, sense: %{respawn: nil}} = :sys.get_state(source)
    end

    test "leaving the session or turning sensing off ends the streak and resets the backoff",
         ctx do
      fake = write_fake_arecord!(frames: 0)
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: fake.path])

      capture_log(fn ->
        peer = connect_available!(port, psk, "absent")
        assert_receive {:respawn_armed, ^source, fire, 1_000}, 5_000
        send(source, fire)
        assert_receive {:respawn_armed, ^source, _fire, 2_000}, 5_000
        assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}
        refute_received {:source_event, @key, {:error, _}}

        :ok = Source.set_line_sense(source, @off)
        :ok = Source.set_line_sense(source, @on)
        assert_receive {:respawn_armed, ^source, _fire, 1_000}, 5_000
        assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}

        :ok = Peer.close!(peer)
        assert_receive {:source_event, @key, :disconnected}, 2_000
        assert %{sense: %{backoff_ms: 1_000, failing: false}} = :sys.get_state(source)

        _peer = connect_available!(port, psk, "absent")
        assert_receive {:respawn_armed, ^source, _fire, 1_000}, 5_000
        assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}
      end)
    end

    test "an exit while syncing is respawned the same way", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      peer = port |> Peer.connect!(clock_offset_us: @clock_offset_us, psk: psk)
      peer = peer |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      # Unanswered, the first `client/time` holds the clock filter empty.
      {_time, _peer} = peer |> Peer.activate!() |> Peer.await_unanswered_time!()
      await_source_frame!(source)
      assert %{fsm: :syncing, capture: capture} = :sys.get_state(source)
      assert is_pid(capture)

      capture_log(fn ->
        exit_capture!(ctx.fake)
        assert_receive {:respawn_armed, ^source, fire, 1_000}, 5_000
        send(source, fire)
      end)

      assert {:capture_frame, _, _, _} = await_source_frame!(source)
      assert %{fsm: :syncing, capture: capture2} = :sys.get_state(source)
      assert is_pid(capture2) and capture2 != capture
    end

    test "a stale respawn timer is ignored", ctx do
      {source, _peer, _psk, _capture} = sensing!(ctx)

      capture_log(fn ->
        exit_capture!(ctx.fake)
        assert_receive {:respawn_armed, ^source, {:capture_respawn, gen} = fire, _}, 5_000
        send(source, fire)
        await_source_frame!(source)
        exit_capture!(ctx.fake)
        assert_receive {:respawn_armed, ^source, {:capture_respawn, gen2}, _}, 5_000
        assert gen2 != gen

        # The first arm's message again, from a timer since replaced.
        send(source, fire)
        assert %{capture: nil, sense: %{respawn: {_timer, ^gen2}}} = :sys.get_state(source)
      end)

      assert spawns(ctx.fake) == 2
    end

    test "no respawn after a teardown", ctx do
      {source, peer, _psk, _capture} = sensing!(ctx)

      {fire, _log} =
        with_log(fn ->
          exit_capture!(ctx.fake)
          assert_receive {:respawn_armed, ^source, fire, _}, 5_000
          fire
        end)

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert :sys.get_state(source).sense.respawn == nil

      send(source, fire)
      assert %{fsm: :listening, capture: nil} = :sys.get_state(source)
    end

    test "no respawn after sensing is turned off", ctx do
      {source, _peer, _psk, _capture} = sensing!(ctx)

      {fire, _log} =
        with_log(fn ->
          exit_capture!(ctx.fake)
          assert_receive {:respawn_armed, ^source, fire, _}, 5_000
          fire
        end)

      :ok = Source.set_line_sense(source, @off)
      assert :sys.get_state(source).sense.respawn == nil

      send(source, fire)
      assert %{fsm: :ready, capture: nil} = :sys.get_state(source)
    end

    test "a respawn waits for a capture still releasing the device", ctx do
      {source, _peer, _psk, _capture} = sensing!(ctx)

      {fire, _log} =
        with_log(fn ->
          exit_capture!(ctx.fake)
          assert_receive {:respawn_armed, ^source, fire, _}, 5_000
          fire
        end)

      releasing = spawn(fn -> :ok end)
      :sys.replace_state(source, &%{&1 | stopping_capture: releasing})
      send(source, fire)
      assert %{capture: nil, stopping_capture: ^releasing} = :sys.get_state(source)

      send(source, {:EXIT, releasing, :normal})
      assert %{capture: capture2, stopping_capture: nil} = :sys.get_state(source)
      assert is_pid(capture2)
    end

    test "a streaming exit keeps today's events, then respawns", ctx do
      {source, peer, _psk, _capture} = sensing!(ctx)
      peer = open_stream!(peer)

      log =
        capture_log(fn ->
          exit_capture!(ctx.fake)
          assert_receive {:source_event, @key, {:error, {:capture_exit, 3}}}, 5_000
          assert_receive {:source_event, @key, :stopped}, 2_000
          assert_receive {:respawn_armed, ^source, fire, 1_000}, 2_000
          send(source, fire)
        end)

      assert log =~ ~r/\} capture exited with status 3/
      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      # The lost capture took the signal with it; the respawned one restores it.
      {lost, peer} = Peer.await_client_state!(peer)
      assert lost["source"] == %{"signal" => "absent"}
      {back, peer} = Peer.await_client_state!(peer)
      assert back["source"] == %{"signal" => "present"}
      peer = %{peer | audio: []}
      assert %{fsm: :ready, capture: capture2} = :sys.get_state(source)
      assert is_pid(capture2)
      peer = assert_idle_frames_dropped!(peer, source)

      # The next start opens on the respawned capture.
      _peer = open_stream!(peer)
      assert :sys.get_state(source).capture == capture2
      assert spawns(ctx.fake) == 2
    end

    test "with sensing off a streaming exit is reported and nothing respawns", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = port |> connect_available!(psk) |> open_stream!()

      capture_log(fn ->
        exit_capture!(ctx.fake)
        assert_receive {:source_event, @key, {:error, {:capture_exit, 3}}}, 5_000
        assert_receive {:source_event, @key, :stopped}, 2_000
      end)

      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      _peer = Peer.barrier!(peer, source)
      refute_received {:respawn_armed, _, _, _}
      assert %{fsm: :ready, capture: nil, sense: %{respawn: nil}} = :sys.get_state(source)
    end

    test "an idle capture killed without an exit report is reported once per streak", ctx do
      {source, _peer, _psk, capture} = sensing!(ctx)

      log =
        with_log_level(:debug, fn ->
          Process.exit(capture, :kill)
          assert_receive {:respawn_armed, ^source, fire, 1_000}, 5_000
          send(source, fire)
          await_source_frame!(source)
          capture2 = :sys.get_state(source).capture
          assert is_pid(capture2) and capture2 != capture

          Process.exit(capture2, :kill)
          assert_receive {:respawn_armed, ^source, _fire, 2_000}, 5_000
        end)

      # Each arm follows its loss's report, so both have been handled.
      assert_received {:source_event, @key, {:error, {:capture_crashed, :killed}}}
      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :stopped}
      assert count(log, ~r/\[warning\].*line-sense capture crashed \(:killed\)$/m) == 1
      assert count(log, ~r/\[debug\].*line-sense capture crashed \(:killed\) \(still/) == 1
      assert %{fsm: :ready, capture: nil, sense: %{failing: true}} = :sys.get_state(source)
    end

    test "a streaming capture killed without an exit report is reported every time", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      peer = open_stream!(peer)

      log =
        with_log_level(:debug, fn ->
          Process.exit(capture, :kill)
          assert_receive {:source_event, @key, {:error, {:capture_crashed, :killed}}}, 5_000
          assert_receive {:source_event, @key, :stopped}, 2_000
          assert_receive {:respawn_armed, ^source, fire, 1_000}, 2_000
          send(source, fire)
        end)

      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      await_source_frame!(source)
      peer = open_stream!(%{peer | audio: []})
      capture2 = :sys.get_state(source).capture
      assert is_pid(capture2) and capture2 != capture

      log2 =
        with_log_level(:debug, fn ->
          Process.exit(capture2, :kill)
          assert_receive {:source_event, @key, {:error, {:capture_crashed, :killed}}}, 5_000
          assert_receive {:source_event, @key, :stopped}, 2_000
          assert_receive {:respawn_armed, ^source, _fire, 2_000}, 2_000
        end)

      {_end, _peer} = Peer.await_json!(peer, "client-stream/end")

      for log <- [log, log2] do
        assert count(log, ~r/\[warning\].*\} capture crashed \(:killed\)$/m) == 1
        refute log =~ "still failing"
      end
    end

    test "an exit report followed by the process exit is reported once", ctx do
      {source, _peer, _psk, capture} = sensing!(ctx)
      1 = :erlang.trace(source, true, [:receive])

      log =
        capture_log(fn ->
          exit_capture!(ctx.fake)
          assert_receive {:trace, ^source, :receive, {:EXIT, ^capture, :normal}}, 5_000
          :erlang.trace(source, false, [:receive])
          flush_traces(source)
          _ = :sys.get_state(source)
        end)

      assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}
      refute_received {:source_event, @key, {:error, _}}
      assert_received {:respawn_armed, ^source, _fire, 1_000}
      refute_received {:respawn_armed, _, _, _}
      refute log =~ "crashed"
    end

    test "a start during a spawn-failure backoff is declined, keeping the respawn armed",
         ctx do
      # Not executable yet, so every spawn fails until the test fixes it.
      fake = write_fake_arecord!()
      File.chmod!(fake.path, 0o644)
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: fake.path])

      {{peer, fire}, log} =
        with_log(fn ->
          peer = connect_available!(port, psk, "absent")
          assert_receive {:respawn_armed, ^source, {:capture_respawn, gen} = fire, 1_000}, 5_000
          assert_received {:source_event, @key, {:error, {:capture_failed, _reason}}}

          peer = Peer.command!(peer, "start")
          {decline, peer} = Peer.await_json!(peer, "client-stream/end")
          assert decline == %{}
          peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()

          assert %{
                   fsm: :ready,
                   capture: nil,
                   start_requested: false,
                   sense: %{respawn: {_timer, ^gen}, failing: true}
                 } = :sys.get_state(source)

          {peer, fire}
        end)

      # The start's failed spawn continues the streak: declined, not reported.
      assert log =~ "declining start: :capture_unavailable"
      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, {:capture_missing, _}}
      refute_received {:respawn_armed, _, _, _}

      # The device problem clears; the pending respawn recovers.
      File.chmod!(fake.path, 0o755)
      send(source, fire)
      assert {:capture_frame, _, _, _} = await_source_frame!(source)
      assert %{fsm: :ready, capture: capture} = :sys.get_state(source)
      assert is_pid(capture)

      _peer = open_stream!(peer)
      assert spawns(fake) == 1
    end

    test "a start during a spawn-failure backoff streams once the capture can spawn", ctx do
      fake = write_fake_arecord!()
      File.chmod!(fake.path, 0o644)
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: fake.path])

      {peer, _log} =
        with_log(fn ->
          peer = connect_available!(port, psk, "absent")
          assert_receive {:respawn_armed, ^source, _fire, 1_000}, 5_000
          peer
        end)

      File.chmod!(fake.path, 0o755)
      peer = open_stream!(peer)
      assert %{fsm: :streaming, capture: capture, sense: %{respawn: nil}} = :sys.get_state(source)
      assert is_pid(capture)
      assert spawns(fake) == 1
      _peer = close_stream!(peer)
    end
  end

  describe "turning sensing on while degraded" do
    test "after a spawn failure, retries the capture and recovers", ctx do
      # Not executable yet, so every spawn fails until the test fixes it.
      fake = write_fake_arecord!()
      File.chmod!(fake.path, 0o644)
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, line_sense: @off, capture_opts: [arecord_path: fake.path])

      peer = connect_available!(port, psk)

      {{peer, fire}, log} =
        with_log(fn ->
          peer = Peer.command!(peer, "start")
          {decline, peer} = Peer.await_json!(peer, "client-stream/end")
          assert decline == %{}
          assert_receive {:source_event, @key, {:error, {:capture_failed, _reason}}}, 2_000
          assert Source.status(source) == :degraded

          # The enable tries a spawn at once; it fails, starting a streak.
          :ok = Source.set_line_sense(source, @on)
          assert_receive {:respawn_armed, ^source, fire, 1_000}, 5_000
          assert_received {:source_event, @key, {:error, {:capture_failed, _reason}}}
          {peer, fire}
        end)

      assert log =~ "could not start the line-sense capture"

      assert %{fsm: :ready, capture: nil, conn: %{degraded_by: nil}, sense: %{failing: true}} =
               :sys.get_state(source)

      File.chmod!(fake.path, 0o755)
      send(source, fire)
      assert {:capture_frame, _, _, _} = await_source_frame!(source)
      _peer = open_stream!(peer)
      assert spawns(fake) == 1
    end

    test "for a missing binary, changes nothing", ctx do
      missing = Path.join(System.tmp_dir!(), "line_sense_missing_#{System.unique_integer()}")
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off, capture_opts: [arecord_path: missing])
      peer = connect_available!(port, psk)

      capture_log(fn ->
        peer = Peer.command!(peer, "start")
        {_decline, peer} = Peer.await_json!(peer, "client-stream/end")
        assert_receive {:source_event, @key, {:capture_missing, ^missing}}, 2_000

        :ok = Source.set_line_sense(source, @on)
        peer = Peer.barrier!(peer, source)

        assert %{
                 fsm: :degraded,
                 capture: nil,
                 conn: %{degraded_by: :binary_missing},
                 sense: %{enabled: true, respawn: nil}
               } = :sys.get_state(source)

        peer = Peer.command!(peer, "start")
        {decline, _peer} = Peer.await_json!(peer, "client-stream/end")
        assert decline == %{}
      end)

      refute_received {:respawn_armed, _, _, _}
      refute_received {:source_event, @key, {:capture_missing, _}}
      refute_received {:source_event, @key, {:error, _}}
    end
  end

  describe "toggling live" do
    test "off then on while idle stops and restarts the capture", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)

      :ok = Source.set_line_sense(source, @off)
      assert_stopped!(capture)
      _peer = Peer.barrier!(peer, source)
      assert %{fsm: :ready, capture: nil} = :sys.get_state(source)

      :ok = Source.set_line_sense(source, @on)
      assert {:capture_frame, _, _, _} = await_source_frame!(source)
      assert %{capture: capture2} = :sys.get_state(source)
      assert is_pid(capture2) and capture2 != capture
      assert spawns(ctx.fake) == 2
    end

    test "off mid-stream leaves the stream; the capture stops when it ends", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      peer = open_stream!(peer)

      :ok = Source.set_line_sense(source, @off)
      {_ts, _payload, peer} = Peer.await_audio!(peer)
      assert %{fsm: :streaming, capture: ^capture} = :sys.get_state(source)

      _peer = close_stream!(peer)
      assert_stopped!(capture)
      assert %{fsm: :ready, capture: nil} = :sys.get_state(source)
    end

    test "off mid-stream ends the failure streak, so a later enable starts a fresh one", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)
      # A stream opened during a streak, stopped long before 250 frames.
      failing!(source, 16_000)
      peer = open_stream!(peer)

      :ok = Source.set_line_sense(source, @off)
      {_ts, _payload, peer} = Peer.await_audio!(peer)

      assert %{fsm: :streaming, capture: ^capture, sense: sense} = :sys.get_state(source)
      assert %{failing: false, backoff_ms: 1_000, respawn: nil} = sense

      _peer = close_stream!(peer)
      assert_stopped!(capture)

      log =
        capture_log(fn ->
          :ok = Source.set_line_sense(source, @on)
          await_source_frame!(source)
          exit_capture!(ctx.fake)
          assert_receive {:respawn_armed, ^source, _fire, 1_000}, 5_000
        end)

      assert_received {:source_event, @key, {:error, {:capture_exit, 3}}}
      assert log =~ "line-sense capture exited with status 3"
    end

    test "on mid-stream changes nothing until the stream ends, then captures with peaks",
         ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = port |> connect_available!(psk) |> open_stream!()
      capture = :sys.get_state(source).capture

      :ok = Source.set_line_sense(source, @on)
      {_ts, _payload, peer} = Peer.await_audio!(peer)
      assert %{fsm: :streaming, capture: ^capture} = :sys.get_state(source)
      assert {:capture_frame, _, _} = await_source_frame!(source)

      # The stream's capture has no peaks and cannot gain them: it is replaced.
      _peer = close_stream!(peer)
      assert_stopped!(capture)
      assert {:capture_frame, _, _, _} = await_source_frame!(source)
      assert %{fsm: :ready, capture: capture2} = :sys.get_state(source)
      assert capture2 != capture
      assert spawns(ctx.fake) == 2
    end

    test "on while the role is inactive waits for the activation", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
      peer = peer |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)

      :ok = Source.set_line_sense(source, @on)
      peer = Peer.barrier!(peer, source)
      assert %{fsm: :awaiting_activate, capture: nil} = :sys.get_state(source)

      _peer = Peer.activate!(peer)
      assert {:capture_frame, _, _, _} = await_source_frame!(source)
      assert spawns(ctx.fake) == 1
    end

    test "a threshold change only updates the setting", ctx do
      {source, peer, _psk, capture} = sensing!(ctx)

      :ok = Source.set_line_sense(source, %{enabled: true, threshold_dbfs: -40})
      _peer = Peer.barrier!(peer, source)

      assert %{capture: ^capture, sense: %{enabled: true, threshold_dbfs: -40}} =
               :sys.get_state(source)
    end
  end

  describe "re-handshake" do
    test "nothing but the handshake goes out while re-keying, and the capture is kept", ctx do
      {source, peer, psk, capture} = sensing!(ctx)

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      await_source_frame!(source)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert peer.audio == []

      peer = peer |> Peer.activate!() |> Peer.barrier!(source)
      assert %{fsm: :ready, capture: ^capture, conn: %{rekeying: false}} = :sys.get_state(source)
      _peer = open_stream!(peer)
    end

    test "a respawn due while re-keying waits for the activation", ctx do
      {source, peer, psk, _capture} = sensing!(ctx)

      {fire, _log} =
        with_log(fn ->
          exit_capture!(ctx.fake)
          assert_receive {:respawn_armed, ^source, fire, _}, 5_000
          fire
        end)

      # The loss was reported before the re-key began.
      {lost, peer} = Peer.await_client_state!(peer)
      assert lost["source"] == %{"signal" => "absent"}

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      send(source, fire)
      assert %{capture: nil, sense: %{respawn: nil}} = :sys.get_state(source)

      _peer = peer |> Peer.activate!() |> Peer.barrier!(source)
      assert %{fsm: :ready, capture: capture2, trust: :user} = :sys.get_state(source)
      assert is_pid(capture2)
      await_source_frame!(source)
      assert spawns(ctx.fake) == 2
    end
  end
end
