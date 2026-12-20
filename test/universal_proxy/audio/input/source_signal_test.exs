defmodule UniversalProxy.Audio.Input.SourceSignalTest do
  # The `signal` a line-sensing source reports in `client/state`: the initial
  # state's gate, transitions, capture loss, re-keying, toggles and the owner
  # notification. Every capture here is a driven fake whose frames the test
  # requests one batch at a time, loud or quiet, so each test decides exactly
  # what the detector sees. async: false for the same reason as `SourceTest`
  # (a constant DETS table atom).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias UniversalProxy.Audio.Input.LineSense
  alias UniversalProxy.Audio.Input.Source
  alias UniversalProxy.Audio.Input.Store
  alias UniversalProxy.Sendspin.Noise
  alias UniversalProxy.Sendspin.Pairing
  alias UniversalProxy.Sendspin.Wire
  alias UniversalProxy.SendspinSourcePeer, as: Peer

  @moduletag :python3

  @table :audio_input_source_signal_test
  @key {"USB Capture Card", 0x1D6B, 0x0105}
  @clock_offset_us 1_000_000_000
  @on %{enabled: true, threshold_dbfs: -60}
  @off %{enabled: false, threshold_dbfs: -60}
  # M, made small so a test needs few quiet frames. K stays at its default, 5.
  @absent_frames 3

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "audio_input_source_signal_test_#{System.unique_integer([:positive])}.dets"
      )

    on_exit(fn -> File.rm(path) end)
    store = start_supervised!({Store, name: nil, table: @table, dets_path: path})
    {:ok, store: store, fake: write_driven_arecord!()}
  end

  # A stand-in `arecord` the test drives: each stdin line `<kind> <n>` makes
  # it write `n` 20 ms frames of one kind: `L` loud (peak 16384), `Q` silent
  # (peak 0) or `M` medium (peak 100: loud at -60 dBFS, quiet at -50). It
  # exits when the capture closes the port.
  defp write_driven_arecord! do
    path =
      Path.join(System.tmp_dir!(), "signal_driven_#{System.unique_integer([:positive])}.py")

    File.write!(path, """
    #!/usr/bin/env python3
    import sys

    SAMPLES = 1920
    FRAMES = {
        "L": (16384).to_bytes(2, "little") * SAMPLES,
        "Q": bytes(2 * SAMPLES),
        "M": (100).to_bytes(2, "little") * SAMPLES,
    }

    for line in sys.stdin.buffer:
        kind, count = line.decode().split()
        for _ in range(int(count)):
            sys.stdout.buffer.write(FRAMES[kind])
        sys.stdout.buffer.flush()
    """)

    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)
    path
  end

  # The test is every timer: the respawn and the initial signal wait are
  # reported, and fired by the test sending the message itself.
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
      |> Keyword.put_new(:line_sense_detector, absent_frames: @absent_frames)
      |> Keyword.put_new(:capture_opts, arecord_path: ctx.fake)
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

  # Connected and handshaken, `client/hello` read, not yet activated.
  defp hello!(port, psk) do
    peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
    peer = peer |> Peer.handshake!() |> Peer.hello!()
    {_hello, peer} = Peer.await_json!(peer, "client/hello")
    peer
  end

  # Activate, complete one clock-sync burst and wait until the source has
  # handled it: the clock is measured and the capture spawned, so from here
  # only the signal holds the initial state back.
  defp activate_synced!(peer, source) do
    peer
    |> Peer.activate!()
    |> Peer.serve_time!(Peer.burst_size())
    |> Peer.barrier!(source)
  end

  # A paired source with sensing on, active, its clock measured and its
  # capture running, which has delivered nothing yet.
  defp synced!(ctx, opts \\ []) do
    psk = pair!(ctx)
    {source, port} = start_source!(ctx, opts)
    peer = port |> hello!(psk) |> activate_synced!(source)
    {source, peer, psk, port}
  end

  # As `synced!/2`, after the initial state went out as `signal`.
  defp settled!(ctx, signal, opts \\ []) do
    {source, peer, psk, port} = synced!(ctx, opts)
    kind = if signal == :present, do: "L", else: "Q"
    {[^signal], peer} = feed!(peer, source, kind, 5)
    {source, peer, psk, port}
  end

  defp capture_port(source), do: :sys.get_state(current_capture!(source)).port

  # The running capture, waiting for a replacement still behind the exit of
  # the one before it (`stopping_capture`). The trace is on before the state
  # is read: an exit already queued is handled by then, a later one is seen.
  defp current_capture!(source) do
    1 = :erlang.trace(source, true, [:receive])

    capture =
      case :sys.get_state(source) do
        %{capture: capture} when is_pid(capture) ->
          capture

        %{stopping_capture: stopping} when is_pid(stopping) ->
          receive do
            {:trace, ^source, :receive, {:EXIT, ^stopping, _reason}} -> :ok
          after
            5_000 -> flunk("the stopping capture never exited")
          end

          :sys.get_state(source).capture
      end

    :erlang.trace(source, false, [:receive])
    flush_traces(source)
    assert is_pid(capture)
    capture
  end

  # Have the current capture deliver `count` frames of `kind`, wait until the
  # source has handled them and everything they caused reached the peer, and
  # return the signals of the `client/state` messages sent meanwhile.
  defp feed!(peer, source, kind, count) do
    port = capture_port(source)
    # Traced before the frames are requested, so none can go unseen.
    1 = :erlang.trace(source, true, [:receive])
    Port.command(port, "#{kind} #{count}\n")
    await_frames!(source, count)
    :erlang.trace(source, false, [:receive])
    flush_traces(source)
    peer |> Peer.barrier!(source) |> take_signals()
  end

  defp await_frames!(_source, 0), do: :ok

  defp await_frames!(source, count) do
    receive do
      {:trace, ^source, :receive, {:capture_frame, _ts, _frame, _peak}} ->
        await_frames!(source, count - 1)
    after
      5_000 -> flunk("#{count} frames never reached the source")
    end
  end

  defp flush_traces(source) do
    receive do
      {:trace, ^source, :receive, _message} -> flush_traces(source)
    after
      0 -> :ok
    end
  end

  # The signals of the `client/state` messages pumped past so far, decoded as
  # a server would; any other message (bar `client/time`) flunks.
  defp take_signals(peer) do
    {stray, peer} = Peer.take_stray(peer)
    stray = Enum.reject(stray, &match?({:json, "client/time", _}, &1))
    assert Enum.all?(stray, &match?({:json, "client/state", _}, &1)), inspect(stray)
    {Enum.map(stray, fn {:json, _type, payload} -> decode_signal(payload) end), peer}
  end

  defp decode_signal(payload) do
    text = Jason.encode!(%{"type" => "client/state", "payload" => payload})
    {:ok, %{available: true, client: nil, source: source}} = Wire.decode_client_state(text)
    assert %{supported_commands: nil, name: nil} = source
    source.signal
  end

  # The `{:signal, _}` owner events received so far, oldest first.
  defp owner_signals(acc \\ []) do
    receive do
      {:source_event, @key, {:signal, signal}} -> owner_signals([signal | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp kill_capture!(source) do
    capture = current_capture!(source)

    {fire, _log} =
      with_log(fn ->
        Process.exit(capture, :kill)
        assert_receive {:respawn_armed, ^source, {:capture_respawn, _gen} = fire, _ms}, 5_000
        fire
      end)

    fire
  end

  describe "the initial state" do
    test "waits for K loud frames (the real default) and is present", ctx do
      {source, peer, _psk, _port} = synced!(ctx)
      assert :sys.get_state(source).fsm == :syncing

      assert {[], peer} = feed!(peer, source, "L", 4)
      assert :sys.get_state(source).fsm == :syncing
      assert {[:present], peer} = feed!(peer, source, "L", 1)
      assert {[], _peer} = feed!(peer, source, "L", 20)
      assert :sys.get_state(source).fsm == :ready
    end

    test "is absent when the first K frames are not all loud", ctx do
      {source, peer, _psk, _port} = synced!(ctx)

      assert {[], peer} = feed!(peer, source, "L", 3)
      assert {[], peer} = feed!(peer, source, "Q", 1)
      assert {[:absent], peer} = feed!(peer, source, "L", 1)
      # The run of loud frames goes on from there.
      assert {[], peer} = feed!(peer, source, "L", 3)
      assert {[:present], _peer} = feed!(peer, source, "L", 1)
    end

    test "waits for the clock measurement as well", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      peer = hello!(port, psk)

      # The first `client/time` goes unanswered: no measurement yet.
      {_time, peer} = peer |> Peer.activate!() |> Peer.await_unanswered_time!()
      _ = :sys.get_state(source)

      port = capture_port(source)
      1 = :erlang.trace(source, true, [:receive])
      Port.command(port, "L 5\n")
      await_frames!(source, 5)
      :erlang.trace(source, false, [:receive])
      flush_traces(source)

      peer = Peer.barrier!(peer, source, answer_time: false)
      assert {[], peer} = take_signals(peer)
      assert %{fsm: :syncing, sense: %{verdict: :present}} = :sys.get_state(source)

      {state, _peer} = Peer.await_client_state!(peer)
      assert state == %{"available" => true, "source" => %{"signal" => "present"}}
    end

    test "is absent at once when the capture cannot spawn", ctx do
      path = Path.join(System.tmp_dir!(), "signal_noexec_#{System.unique_integer()}")
      File.write!(path, "")
      File.chmod!(path, 0o644)
      on_exit(fn -> File.rm(path) end)

      capture_log(fn ->
        {_source, peer, _psk, _port} = synced!(ctx, capture_opts: [arecord_path: path])
        assert {[:absent], _peer} = take_signals(peer)
      end)
    end

    test "is absent at once for a missing binary", ctx do
      missing = Path.join(System.tmp_dir!(), "signal_missing_#{System.unique_integer()}")

      capture_log(fn ->
        {_source, peer, _psk, _port} = synced!(ctx, capture_opts: [arecord_path: missing])
        assert {[:absent], _peer} = take_signals(peer)
      end)
    end

    test "is absent when the capture dies before deciding, and a respawn corrects it", ctx do
      {source, peer, _psk, _port} = synced!(ctx)
      assert {[], peer} = feed!(peer, source, "L", 2)

      fire = kill_capture!(source)
      assert {[:absent], peer} = peer |> Peer.barrier!(source) |> take_signals()

      # The respawned capture's detector starts from nothing.
      send(source, fire)
      assert {[], peer} = feed!(peer, source, "L", 4)
      assert {[:present], _peer} = feed!(peer, source, "L", 1)
    end

    test "is absent after the 2 s wait when the capture delivers nothing", ctx do
      {source, peer, _psk, _port} = synced!(ctx)
      assert_received {:settle_armed, ^source, {:signal_settle_timeout, _gen} = fire, 2_000}
      assert {[], peer} = take_signals(peer)

      send(source, fire)
      assert {[:absent], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert {[], peer} = feed!(peer, source, "L", 4)
      assert {[:present], _peer} = feed!(peer, source, "L", 1)
    end

    test "ignores the wait of an earlier activation", ctx do
      {source, peer, _psk, _port} = synced!(ctx)
      assert_received {:settle_armed, ^source, stale, 2_000}

      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)
      peer = activate_synced!(peer, source)
      assert_received {:settle_armed, ^source, {:signal_settle_timeout, _gen} = fire, 2_000}
      assert fire != stale

      send(source, stale)
      assert {[], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert :sys.get_state(source).fsm == :syncing

      send(source, fire)
      assert {[:absent], _peer} = peer |> Peer.barrier!(source) |> take_signals()
    end

    test "a wait firing after the decision changes nothing", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)
      assert_received {:settle_armed, ^source, fire, 2_000}

      send(source, fire)
      assert {[], _peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert %{sense: %{verdict: :present, settle: nil}} = :sys.get_state(source)
    end

    test "a new session starts from nothing: the owner hears unknown, the detector is reset",
         ctx do
      {source, peer, psk, port} = settled!(ctx, :present)
      assert owner_signals() == [:present]

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert owner_signals() == [:unknown]
      assert %{sense: %{sent: nil, verdict: nil, detector: detector}} = :sys.get_state(source)
      refute LineSense.settled?(detector)

      # A detector left `present` would never decide again, so this would
      # never go out.
      peer = port |> hello!(psk) |> activate_synced!(source)
      assert {[], peer} = feed!(peer, source, "L", 4)
      assert {[:present], _peer} = feed!(peer, source, "L", 1)
      assert owner_signals() == [:present]
    end

    test "a new session does not count the last session's loud run", ctx do
      {source, peer, psk, port} = settled!(ctx, :absent)
      # Four loud frames: one short of flipping to present.
      assert {[], peer} = feed!(peer, source, "L", 4)

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      peer = port |> hello!(psk) |> activate_synced!(source)
      assert {[], peer} = feed!(peer, source, "L", 1)
      assert {[], peer} = feed!(peer, source, "L", 3)
      assert {[:present], _peer} = feed!(peer, source, "L", 1)
    end
  end

  describe "transitions" do
    test "absent after the production default of 250 quiet frames", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present, line_sense_detector: [])

      assert {[], peer} = feed!(peer, source, "Q", 249)
      assert {[:absent], _peer} = feed!(peer, source, "Q", 1)
    end

    test "a malformed peak is dropped without crashing or being logged", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)
      frame = :binary.copy(<<0, 0>>, 1_920)

      log =
        with_log_level(:debug, fn ->
          for peak <- [:bogus_peak, -1, 1.5, "loud", nil, {16_384}] do
            send(source, {:capture_frame, 0, frame, peak})
          end

          assert {[], _peer} = peer |> Peer.barrier!(source) |> take_signals()
        end)

      assert count(log, ~r/ignoring a malformed frame peak/) == 6
      refute log =~ "bogus_peak"
      refute log =~ "1.5"
      refute log =~ "16384"
      assert %{sense: %{verdict: :present}} = :sys.get_state(source)

      # The detector saw none of them: three quiet frames are still M.
      assert {[], peer} = feed!(peer, source, "Q", @absent_frames - 1)
      assert {[:absent], _peer} = feed!(peer, source, "Q", 1)
    end

    test "present after K loud frames, absent after M quiet ones, each sent once", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)
      assert owner_signals() == [:present]

      assert {[], peer} = feed!(peer, source, "Q", @absent_frames - 1)
      # A loud frame restarts the quiet run.
      assert {[], peer} = feed!(peer, source, "L", 1)
      assert {[], peer} = feed!(peer, source, "Q", @absent_frames - 1)
      assert {[:absent], peer} = feed!(peer, source, "Q", 1)
      assert {[], peer} = feed!(peer, source, "Q", 20)

      assert {[], peer} = feed!(peer, source, "L", 4)
      assert {[], peer} = feed!(peer, source, "Q", 1)
      assert {[], peer} = feed!(peer, source, "L", 4)
      assert {[:present], peer} = feed!(peer, source, "L", 1)
      assert {[], _peer} = feed!(peer, source, "L", 20)

      assert owner_signals() == [:absent, :present]
    end

    test "while streaming, and from frames before the stream's sync reply", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)

      # Suspended with quiet frames queued inside the capture, which reach
      # the source ahead of its sync reply and are never sent.
      %{capture: capture} = :sys.get_state(source)
      port = capture_port(source)
      1 = :erlang.trace(capture, true, [:receive])
      :ok = :sys.suspend(capture)
      Port.command(port, "Q #{@absent_frames}\n")
      await_capture_data!(capture, @absent_frames * 3_840)
      :erlang.trace(capture, false, [:receive])
      flush_traces(capture)

      peer = Peer.command!(peer, "start")
      {_start, peer} = Peer.await_json!(peer, "client-stream/start")
      1 = :erlang.trace(source, true, [:receive])
      :ok = :sys.resume(capture)
      await_frames!(source, @absent_frames)
      :erlang.trace(source, false, [:receive])
      flush_traces(source)

      assert {[:absent], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert peer.audio == []

      # Sent frames feed it too.
      assert {[:present], peer} = feed!(peer, source, "L", 5)
      assert length(peer.audio) == 5
      assert :sys.get_state(source).fsm == :streaming
    end

    test "losing the capture makes it absent; a respawn corrects it", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)
      _ = owner_signals()

      fire = kill_capture!(source)
      assert {[:absent], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert owner_signals() == [:absent]

      send(source, fire)
      assert {[], peer} = feed!(peer, source, "L", 4)
      assert {[:present], _peer} = feed!(peer, source, "L", 1)
      assert owner_signals() == [:present]
    end

    test "losing the capture while absent sends nothing; a quiet respawn neither", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :absent)

      fire = kill_capture!(source)
      assert {[], peer} = peer |> Peer.barrier!(source) |> take_signals()

      send(source, fire)
      assert {[], _peer} = feed!(peer, source, "Q", 5)
    end
  end

  describe "deactivation" do
    test "removing the role tells the owner unknown; the next activation starts afresh", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)
      assert owner_signals() == [:present]

      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)
      assert {[], peer} = take_signals(peer)
      assert owner_signals() == [:unknown]
      assert :sys.get_state(source).fsm == :awaiting_activate

      peer = activate_synced!(peer, source)
      assert {[], peer} = take_signals(peer)
      assert owner_signals() == []
      assert {[], peer} = feed!(peer, source, "L", 4)
      assert {[:present], _peer} = feed!(peer, source, "L", 1)
      assert owner_signals() == [:present]
    end
  end

  describe "re-keying" do
    test "a change is held until the activation that ends the window", ctx do
      {source, peer, psk, _port} = settled!(ctx, :present)

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      feed_rekeying!(source, "Q", @absent_frames, :absent)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      peer = peer |> Peer.activate!() |> Peer.barrier!(source)
      assert {[:absent], _peer} = take_signals(peer)
    end

    test "a change that reverted before the activation is not sent", ctx do
      {source, peer, psk, _port} = settled!(ctx, :present)

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      feed_rekeying!(source, "Q", @absent_frames, :absent)
      feed_rekeying!(source, "L", 5, :present)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      peer = peer |> Peer.activate!() |> Peer.barrier!(source)
      assert {[], _peer} = take_signals(peer)
    end

    test "a re-key below trust user resets the signal at once and sends nothing", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)
      assert owner_signals() == [:present]

      sentinel = Noise.sentinel_psk()
      peer = Peer.rehandshake!(peer, sentinel, category: :sentinel, tolerate_time: true)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert owner_signals() == [:unknown]

      assert %{conn: %{rekeying: true}, sense: %{sent: nil, verdict: nil}} =
               :sys.get_state(source)

      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)
      assert {[], _peer} = take_signals(peer)
      assert :sys.get_state(source).fsm == :awaiting_activate
      assert owner_signals() == []
    end

    test "with sensing off, a re-key below trust user tells the owner unknown", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = port |> hello!(psk) |> Peer.activate!()
      {_state, peer} = Peer.await_client_state!(peer)
      peer = Peer.barrier!(peer, source)
      assert owner_signals() == [:present]

      peer = downgrade!(peer, source)
      assert owner_signals() == [:unknown]
      assert %{fsm: :ready, trust: :none, conn: %{rekeying: true}} = :sys.get_state(source)

      end_downgraded_window!(peer, source)
    end

    test "sensing turned off after a re-key below trust user keeps the owner at unknown",
         ctx do
      {source, peer, _psk, _port} = settled!(ctx, :present)
      assert owner_signals() == [:present]

      peer = downgrade!(peer, source)
      assert owner_signals() == [:unknown]

      :ok = Source.set_line_sense(source, @off)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert owner_signals() == []

      end_downgraded_window!(peer, source)
    end

    test "with sensing off, a re-key keeping trust user leaves the owner at present", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = port |> hello!(psk) |> Peer.activate!()
      {_state, peer} = Peer.await_client_state!(peer)
      peer = Peer.barrier!(peer, source)
      assert owner_signals() == [:present]

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert %{trust: :user, conn: %{rekeying: true}} = :sys.get_state(source)
      assert owner_signals() == []

      peer = peer |> Peer.activate!() |> Peer.barrier!(source)
      assert {[], _peer} = take_signals(peer)
      assert :sys.get_state(source).fsm == :ready
      assert owner_signals() == []
    end

    test "the initial state is held while syncing too", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      peer = port |> hello!(psk) |> activate_synced!(source)

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      feed_rekeying!(source, "L", 5, :present)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert :sys.get_state(source).fsm == :syncing

      peer = peer |> Peer.activate!() |> Peer.barrier!(source)
      assert {[:present], _peer} = take_signals(peer)
    end
  end

  describe "sensing off" do
    test "reports a constant present with no detector and no capture", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = port |> hello!(psk) |> Peer.activate!()
      {state, peer} = Peer.await_client_state!(peer)
      assert state == %{"available" => true, "source" => %{"signal" => "present"}}

      assert %{capture: nil, sense: %{detector: nil}} = :sys.get_state(source)
      refute_received {:settle_armed, _, _, _}

      # The stream's capture carries no peaks; nothing changes.
      peer = Peer.command!(peer, "start")
      {_start, peer} = Peer.await_json!(peer, "client-stream/start")
      Port.command(capture_port(source), "Q 5\n")
      {_ts, _audio, peer} = Peer.await_audio!(peer)
      assert {[], _peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert owner_signals() == [:present]
    end

    test "turned off while idle sends present; turned on keeps it until decided", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :absent)

      :ok = Source.set_line_sense(source, @off)
      assert {[:present], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert :sys.get_state(source).sense.detector == nil

      :ok = Source.set_line_sense(source, @on)
      assert {[], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert {[], peer} = feed!(peer, source, "Q", 4)
      assert {[:absent], _peer} = feed!(peer, source, "Q", 1)
    end

    test "turned on, the owner sees unknown until the new detector decides", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :absent)
      :ok = Source.set_line_sense(source, @off)
      assert {[:present], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert owner_signals() == [:absent, :present]

      :ok = Source.set_line_sense(source, @on)
      assert {[], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert owner_signals() == [:unknown]

      assert {[], peer} = feed!(peer, source, "Q", 4)
      assert owner_signals() == []
      assert {[:absent], _peer} = feed!(peer, source, "Q", 1)
      assert owner_signals() == [:absent]
    end

    test "turned off while the initial state waits for the detector, it goes out present",
         ctx do
      {source, peer, _psk, _port} = synced!(ctx)
      assert_received {:settle_armed, ^source, {:signal_settle_timeout, _gen} = fire, 2_000}
      assert :sys.get_state(source).fsm == :syncing
      assert owner_signals() == []

      :ok = Source.set_line_sense(source, @off)
      assert {[:present], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert %{fsm: :ready, sense: %{settle: nil}} = :sys.get_state(source)
      assert owner_signals() == [:present]

      send(source, fire)
      assert {[], _peer} = peer |> Peer.barrier!(source) |> take_signals()
    end

    test "turned on keeping present, a loud decision sends nothing", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :absent)
      :ok = Source.set_line_sense(source, @off)
      assert {[:present], peer} = peer |> Peer.barrier!(source) |> take_signals()

      :ok = Source.set_line_sense(source, @on)
      assert {[], _peer} = feed!(peer, source, "L", 5)
    end

    test "toggled while streaming", ctx do
      {source, peer, _psk, _port} = settled!(ctx, :absent)
      peer = Peer.command!(peer, "start")
      {_start, peer} = Peer.await_json!(peer, "client-stream/start")

      :ok = Source.set_line_sense(source, @off)
      assert {[:present], peer} = peer |> Peer.barrier!(source) |> take_signals()

      # The stream's capture has peaks, so the new detector reads it at once.
      :ok = Source.set_line_sense(source, @on)
      assert {[], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert {[], peer} = feed!(peer, source, "Q", 4)
      assert {[:absent], _peer} = feed!(peer, source, "Q", 1)
      assert :sys.get_state(source).fsm == :streaming
    end

    test "turned on while syncing, the initial state waits for the new detector", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, line_sense: @off)
      peer = hello!(port, psk)
      {_time, peer} = peer |> Peer.activate!() |> Peer.await_unanswered_time!()

      :ok = Source.set_line_sense(source, @on)
      assert_receive {:settle_armed, ^source, _fire, 2_000}, 2_000
      peer = Peer.barrier!(peer, source, answer_time: false)
      assert :sys.get_state(source).fsm == :syncing

      peer = peer |> Peer.serve_time!(Peer.burst_size()) |> Peer.barrier!(source)
      assert {[], peer} = take_signals(peer)
      assert {[:absent], _peer} = feed!(peer, source, "Q", 5)
    end
  end

  describe "degraded" do
    # Sensing off, active, its initial state sent, and degraded by a stream
    # start that found no capture binary.
    defp degraded!(ctx) do
      missing = Path.join(System.tmp_dir!(), "signal_missing_#{System.unique_integer()}")
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, line_sense: @off, capture_opts: [arecord_path: missing])

      peer = port |> hello!(psk) |> Peer.activate!()
      {state, peer} = Peer.await_client_state!(peer)
      assert state == %{"available" => true, "source" => %{"signal" => "present"}}

      {{_end, peer}, _log} =
        with_log(fn ->
          peer |> Peer.command!("start") |> Peer.await_json!("client-stream/end")
        end)

      peer = Peer.barrier!(peer, source)
      assert %{fsm: :degraded, conn: %{degraded_by: :binary_missing}} = :sys.get_state(source)
      assert owner_signals() == [:present]
      {source, peer}
    end

    test "turning sensing on reports absent at once; off reports present again", ctx do
      {source, peer} = degraded!(ctx)

      :ok = Source.set_line_sense(source, @on)
      assert {[:absent], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert owner_signals() == [:absent]
      assert :sys.get_state(source).fsm == :degraded

      :ok = Source.set_line_sense(source, @off)
      assert {[:present], _peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert owner_signals() == [:present]
    end

    test "turned on while degraded, the next activation is absent too", ctx do
      {source, peer} = degraded!(ctx)
      :ok = Source.set_line_sense(source, @on)
      assert {[:absent], peer} = peer |> Peer.barrier!(source) |> take_signals()

      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)
      assert {[], peer} = take_signals(peer)

      capture_log(fn ->
        peer = peer |> Peer.activate!() |> Peer.barrier!(source)
        assert {[:absent], _peer} = take_signals(peer)
      end)

      assert owner_signals() == [:absent, :unknown, :absent]
    end

    test "sensing turned on after a re-key below trust user keeps the owner at unknown",
         ctx do
      {source, peer} = degraded!(ctx)

      peer = downgrade!(peer, source)
      assert owner_signals() == [:unknown]

      :ok = Source.set_line_sense(source, @on)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert %{fsm: :degraded, trust: :none} = :sys.get_state(source)
      assert owner_signals() == []

      end_downgraded_window!(peer, source)
    end

    test "with sensing on, degrading keeps the absent already sent", ctx do
      missing = Path.join(System.tmp_dir!(), "signal_missing_#{System.unique_integer()}")

      capture_log(fn ->
        {source, peer, _psk, _port} = synced!(ctx, capture_opts: [arecord_path: missing])
        assert {[:absent], peer} = take_signals(peer)

        {_end, peer} = peer |> Peer.command!("start") |> Peer.await_json!("client-stream/end")
        assert {[], _peer} = peer |> Peer.barrier!(source) |> take_signals()
        assert :sys.get_state(source).fsm == :degraded
      end)

      assert owner_signals() == [:absent]
    end
  end

  describe "threshold" do
    test "a live change flips the verdict only through the normal counting", ctx do
      {source, peer, _psk, _port} = synced!(ctx)
      # Peak 100 is loud at -60 dBFS (33) and quiet at -50 dBFS (104).
      assert {[:present], peer} = feed!(peer, source, "M", 5)

      :ok = Source.set_line_sense(source, %{enabled: true, threshold_dbfs: -50})
      assert {[], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert {[], peer} = feed!(peer, source, "M", @absent_frames - 1)
      assert {[:absent], peer} = feed!(peer, source, "M", 1)

      :ok = Source.set_line_sense(source, @on)
      assert {[], peer} = peer |> Peer.barrier!(source) |> take_signals()
      assert {[], peer} = feed!(peer, source, "M", 4)
      assert {[:present], _peer} = feed!(peer, source, "M", 1)
    end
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

  defp await_capture_data!(_capture, bytes) when bytes <= 0, do: :ok

  defp await_capture_data!(capture, bytes) do
    receive do
      {:trace, ^capture, :receive, {port, {:data, data}}} when is_port(port) ->
        await_capture_data!(capture, bytes - byte_size(data))
    after
      5_000 -> flunk("the frames never reached the capture")
    end
  end

  # Re-key the session below trust `user` and wait until the source has
  # handled it; nothing crosses the wire but the handshake.
  defp downgrade!(peer, source) do
    sentinel = Noise.sentinel_psk()
    peer = Peer.rehandshake!(peer, sentinel, category: :sentinel, tolerate_time: true)
    peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
  end

  # The activation that ends a downgraded window leaves the role inactive,
  # with nothing sent and the owner already at `:unknown`.
  defp end_downgraded_window!(peer, source) do
    peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)
    assert {[], _peer} = take_signals(peer)
    assert :sys.get_state(source).fsm == :awaiting_activate
    assert owner_signals() == []
  end

  # Have the capture deliver frames while re-keying, without pumping the peer
  # (only the handshake may cross the wire), and check the source's verdict.
  defp feed_rekeying!(source, kind, count, verdict) do
    port = capture_port(source)
    1 = :erlang.trace(source, true, [:receive])
    Port.command(port, "#{kind} #{count}\n")
    await_frames!(source, count)
    :erlang.trace(source, false, [:receive])
    flush_traces(source)
    assert :sys.get_state(source).sense.verdict == verdict
  end
end
