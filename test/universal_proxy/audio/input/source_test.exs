defmodule UniversalProxy.Audio.Input.SourceTest do
  # async: false for the same reason as `Audio.Input.StoreTest` — the DETS
  # table name must be an atom, and reusing one constant atom across tests
  # keeps the atom table from growing. Listener ports are ephemeral (`port:
  # 0`), so nothing else here is globally shared.
  # Every test runs with line sensing off and again on (the product default);
  # see `LineSenseFixture`.
  use ExUnit.Case, async: false, parameterize: UniversalProxy.LineSenseFixture.parameters()

  import ExUnit.CaptureLog

  alias UniversalProxy.Audio.Input.Source
  alias UniversalProxy.Audio.Input.Store
  alias UniversalProxy.LineSenseFixture
  alias UniversalProxy.Sendspin.Pairing
  alias UniversalProxy.Sendspin.Wire
  alias UniversalProxy.SendspinSourcePeer, as: Peer

  @table :audio_input_source_test
  @key {"USB Capture Card", 0x1D6B, 0x0105}
  @frame_bytes 3_840

  # A server clock deliberately ~1000 s away from any client clock: an audio
  # timestamp that landed in this domain can only have come through the
  # clock filter, never from passing the capture timestamp straight out.
  @clock_offset_us 1_000_000_000

  # A `client/time` reply wait no test run outlasts.
  @no_reply_timeout 60_000

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "audio_input_source_test_#{System.unique_integer([:positive])}.dets"
      )

    on_exit(fn -> File.rm(path) end)

    store =
      start_supervised!(
        {UniversalProxy.Audio.Input.Store, name: nil, table: @table, dets_path: path}
      )

    {:ok, store: store, dets_path: path}
  end

  # Emits `count` distinct 3,840-byte frames (20 ms of 48k/16/2 PCM) with a
  # short gap between writes, then idles so the capture stays open for a
  # stop/start round trip — or, with `:exit_code`, exits with that status
  # right after the last frame. Content is a per-frame running byte pattern so
  # a test could tell frames apart; without `:exit_code` the exit path is never
  # reached in practice because `Capture` kills the process on teardown.
  defp write_fake_arecord!(opts \\ []) do
    count = Keyword.get(opts, :count, 200)
    sleep_s = Keyword.get(opts, :sleep_s, 0.005)

    finish =
      case Keyword.fetch(opts, :exit_code) do
        {:ok, code} -> "sys.exit(#{code})"
        :error -> "time.sleep(30)"
      end

    path =
      Path.join(
        System.tmp_dir!(),
        "source_fake_arecord_#{System.unique_integer([:positive])}.py"
      )

    script = """
    #!/usr/bin/env python3
    import sys, time

    FRAME = #{@frame_bytes}

    for i in range(#{count}):
        sys.stdout.buffer.write(bytes((i + j) % 256 for j in range(FRAME)))
        sys.stdout.buffer.flush()
        time.sleep(#{sleep_s})

    #{finish}
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)

    path
  end

  defp start_source!(ctx, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:key, @key)
      |> Keyword.put_new(:alsa_device, "plughw:9,0")
      |> Keyword.put_new(:name, "USB Capture")
      |> Keyword.put_new(:store, ctx.store)
      |> Keyword.put_new(:owner, self())
      |> Keyword.put_new(:port, 0)
      # Bursts 20 ms apart give the filter its measurements fast enough for a
      # test without changing any behaviour. A burst takes longer than that, so
      # unless a test sets its own interval the next one starts as soon as the
      # last ends.
      |> Keyword.put_new(:time_burst_ms, 20)
      |> LineSenseFixture.source_opts(ctx)

    pid = start_supervised!({Source, opts})
    {pid, Source.port(pid)}
  end

  # Persist a long-term pairing so a handshake with this PSK lands at trust
  # `user` — the prerequisite for activating `source@v1` (B1). Streaming tests
  # connect with the returned PSK.
  defp pair!(ctx) do
    psk = Pairing.generate_psk()

    :ok =
      Store.save_pairing(ctx.store, @key, %{psk: psk, server_id: Peer.default_server_id()})

    psk
  end

  # Connect, handshake, hello, activate — the point every streaming test starts
  # from. `source@v1` only activates at trust `user`, so callers pass the
  # long-term PSK from `pair!/1`.
  defp connect_activated!(port, opts) do
    peer = Peer.connect!(port, Keyword.put_new(opts, :clock_offset_us, @clock_offset_us))
    peer = Peer.handshake!(peer)
    peer = Peer.hello!(peer)
    {_hello, peer} = Peer.await_json!(peer, "client/hello")
    Peer.activate!(peer)
  end

  # Activate and wait for the initial `client/state`, which the source holds
  # until its clock filter has a measurement: `await_client_state!/1` answers
  # each `client/time` until a full burst has landed.
  defp connect_available!(port, opts) do
    peer = connect_activated!(port, opts)
    {state, peer} = Peer.await_client_state!(peer)
    assert state["available"] == true
    peer
  end

  # Open a stream, then stop it and start again while the old capture cannot
  # exit (suspended), so the new start waits on that exit. Returns the old
  # capture, still suspended, for `release_capture!/2`.
  defp start_then_defer_restart!(peer, source) do
    peer = Peer.command!(peer, "start")
    {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
    assert_receive {:source_event, @key, :streaming}, 2_000
    {_ts, _payload, peer} = Peer.await_audio!(peer)

    cap1 = :sys.get_state(source).capture
    true = :erlang.suspend_process(cap1)
    on_exit(fn -> Process.exit(cap1, :kill) end)

    peer = Peer.command!(peer, "stop")
    {_end, peer} = Peer.await_json!(peer, "client-stream/end")
    assert_receive {:source_event, @key, :stopped}, 2_000

    peer = peer |> Peer.command!("start") |> Peer.barrier!(source) |> Peer.assert_no_stray!()
    refute_received {:source_event, @key, :streaming}
    {cap1, peer}
  end

  # Let the suspended capture finish stopping and wait until its exit signal
  # is in the source's mailbox, so the next `Source` call (e.g. a barrier)
  # queues behind it.
  defp release_capture!(source, cap1) do
    1 = :erlang.trace(source, true, [:receive])
    true = :erlang.resume_process(cap1)
    assert_receive {:trace, ^source, :receive, {:EXIT, ^cap1, _reason}}, 5_000
    :erlang.trace(source, false, [:receive])
    flush_traces(source)
  end

  defp flush_traces(source) do
    receive do
      {:trace, ^source, :receive, _message} -> flush_traces(source)
    after
      0 -> :ok
    end
  end

  defp time_sync(source), do: :sys.get_state(source).time_sync

  # Milliseconds until the source's clock-sync timer fires.
  defp timer_left(source) do
    left = Process.read_timer(time_sync(source).timer)
    assert is_integer(left)
    left
  end

  # Deliver the reply timeout for `payload`'s `client_transmitted` now, and
  # wait until the source has handled it.
  defp time_out!(source, %{"client_transmitted" => transmitted}) do
    send(source, {:time_reply_timeout, transmitted})
    _ = :sys.get_state(source)
    :ok
  end

  # A stand-in challenger socket: the source only monitors it and sends it
  # `{:sendspin_ws_close, reason}`. Returns once the source has handled it.
  defp open_challenger!(source) do
    challenger =
      spawn(fn ->
        receive do
          {:sendspin_ws_close, _reason} -> :ok
        end
      end)

    on_exit(fn -> Process.exit(challenger, :kill) end)
    send(source, {:sendspin_ws_open, challenger})
    _ = :sys.get_state(source)
    challenger
  end

  # A valid `group/update` `group_id`, as aiosendspin 14 makes them
  # (`secrets.token_urlsafe(32)`).
  @group_id Base.url_encode64(:binary.copy(<<0xFB>>, 32), padding: false)

  defp group_update(group_id) do
    %{"playback_state" => "stopped", "group_id" => group_id, "group_name" => "Kitchen"}
  end

  # Connect with a long-term PSK and stop after the hellos: a provisional
  # connection that has not had its first `server/activate`.
  defp bring_up!(ctx, opts \\ []) do
    psk = pair!(ctx)

    {source, port} =
      start_source!(ctx, Keyword.put_new(opts, :time_reply_timeout_ms, @no_reply_timeout))

    assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

    peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()
    {_hello, peer} = Peer.await_json!(peer, "client/hello")
    {source, peer}
  end

  # `bring_up!/2`, then a first `server/activate` that activates no role.
  defp activated_idle!(ctx) do
    {source, peer} = bring_up!(ctx)

    peer =
      peer
      |> Peer.activate!(roles: [], activities: [])
      |> Peer.barrier!(source)
      |> Peer.assert_no_stray!(["client/time"])

    assert %{conn: %{activated: true}} = :sys.get_state(source)
    {source, peer}
  end

  # One valid message of every client-to-server type `Wire` recognizes, and
  # the cleartext-only `server/init`: none may reach the source in transport
  # mode.
  @misdirected_tags [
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
    :client_pair_finalize,
    :server_init
  ]

  defp misdirected_message(tag) do
    id = Base.url_encode64(:binary.copy(<<1>>, 32), padding: false)
    bytes = :binary.copy(<<7>>, 32)

    json =
      case tag do
        :client_init ->
          Wire.encode_client_init(id, 1, "25519_ChaChaPoly_SHA256")

        :client_hello ->
          Wire.encode_client_hello(%{
            name: "x",
            supported_roles: ["source@v1"],
            supported_pair_methods: %{},
            unpaired_access: %{enabled: false}
          })

        :client_time ->
          Wire.encode_client_time(1)

        :client_state ->
          Wire.encode_client_state(true)

        :client_stream_start ->
          Wire.encode_client_stream_start(%{
            codec: :pcm,
            channels: 2,
            sample_rate: 48_000,
            bit_depth: 16
          })

        :client_stream_end ->
          Wire.encode_client_stream_end()

        :client_command ->
          Wire.encode_message("client/command", %{"controller" => %{"command" => "play"}})

        :client_leave ->
          Wire.encode_message("client/leave", %{})

        :client_goodbye ->
          Wire.encode_client_goodbye(:shutdown)

        :client_pair_pending ->
          Wire.encode_client_pair_pending(0)

        :client_pair_init ->
          Wire.encode_client_pair_init(0)

        :client_pair_retry ->
          Wire.encode_client_pair_retry()

        :client_pair_auth ->
          Wire.encode_client_pair_auth(bytes)

        :client_pair_confirm ->
          Wire.encode_client_pair_confirm(bytes)

        :client_pair_finalize ->
          {:ok, json} = Wire.encode_client_pair_finalize(%{long_term_psk: bytes})
          json

        :server_init ->
          Wire.encode_server_init(id, 1)
      end

    # The message is recognized, so the rule it breaks is direction or
    # sequencing, not an unknown type.
    assert {:ok, {^tag, _payload}} = Wire.decode_message(json)
    json
  end

  # Request a websocket upgrade carrying `headers`; returns the status.
  defp upgrade_status(port, headers) do
    {:ok, conn} =
      Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])

    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, Source.default_path(), headers)
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 2_000)
    {:ok, _conn} = Mint.HTTP.close(conn)
    Enum.find_value(responses, fn response -> match_status(response, ref) end)
  end

  defp match_status({:status, ref, status}, ref), do: status
  defp match_status(_response, _ref), do: nil

  # A protocol error: reported, the connection closed, and the source back to
  # listening.
  defp assert_protocol_close!(peer, source, reason) do
    assert_receive {:source_event, @key, {:error, ^reason}}, 2_000
    assert_receive {:source_event, @key, :disconnected}, 2_000
    assert Peer.closed?(peer, 2_000)
    assert Source.status(source) == :listening
  end

  # An active role's `server/command` object is validated: a malformed one
  # closes the connection as a protocol error.
  defp assert_malformed_command_fails!(peer, source) do
    peer = Peer.send_message!(peer, "server/command", %{"source" => %{"command" => 42}})

    assert_receive {:source_event, @key, {:error, {:invalid_field, "command"}}}, 2_000
    assert_receive {:source_event, @key, :disconnected}, 2_000
    assert Peer.closed?(peer, 2_000)
    assert Source.status(source) == :listening
  end

  describe "stop_capture_process/2" do
    # Stands in for a Capture whose terminate/2 hangs past the stop timeout.
    defmodule SlowStop do
      use GenServer

      def start(ms), do: GenServer.start(__MODULE__, ms)

      @impl true
      def init(ms) do
        Process.flag(:trap_exit, true)
        {:ok, ms}
      end

      @impl true
      def terminate(_reason, ms), do: Process.sleep(ms)
    end

    # Stands in for a Capture that goes away on its own once the stop has
    # begun: its terminate/2 waits for the test's go-ahead, then exits with
    # the given reason instead of the requested :normal, which makes
    # GenServer.stop/3 exit in the caller.
    defmodule ExitsDuringStop do
      use GenServer

      def start(test_pid, reason), do: GenServer.start(__MODULE__, {test_pid, reason})

      @impl true
      def init(state) do
        Process.flag(:trap_exit, true)
        {:ok, state}
      end

      @impl true
      def terminate(_reason, {test_pid, exit_reason}) do
        send(test_pid, {:stopping, self()})

        receive do
          :go -> exit(exit_reason)
        end
      end
    end

    test "an already-exited capture is fine" do
      {:ok, pid} = Agent.start(fn -> :ok end)
      Agent.stop(pid)
      assert :ok = Source.stop_capture_process(pid, 100)
    end

    for reason <- [:shutdown, {:shutdown, :gone}, :noproc] do
      test "a capture that exits with #{inspect(reason)} mid-stop is fine" do
        {:ok, pid} = ExitsDuringStop.start(self(), unquote(Macro.escape(reason)))
        ref = Process.monitor(pid)
        stopper = Task.async(fn -> Source.stop_capture_process(pid, 1_000) end)

        assert_receive {:stopping, ^pid}
        send(pid, :go)

        assert Task.await(stopper) == :ok
        assert_receive {:DOWN, ^ref, :process, ^pid, _}
      end
    end

    test "a live capture is stopped" do
      {:ok, pid} = Agent.start(fn -> :ok end)
      assert :ok = Source.stop_capture_process(pid, 1_000)
      refute Process.alive?(pid)
    end

    test "a stop that times out is logged and the capture killed" do
      {:ok, pid} = SlowStop.start(5_000)
      ref = Process.monitor(pid)

      log = capture_log(fn -> assert :ok = Source.stop_capture_process(pid, 50) end)

      assert log =~ "did not stop within 50ms; killing it"
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
    end
  end

  describe "listener" do
    test "binds an ephemeral port and reports it before any connection", ctx do
      {source, port} = start_source!(ctx)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      assert port > 0
      assert Source.status(source) == :listening

      # The reported port is genuinely bound, not just allocated.
      assert {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [active: false], 1_000)
      :gen_tcp.close(socket)
    end

    test "serves only the sendspin path", ctx do
      {_source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)
      {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", "/nope", [], nil)
      {:ok, _conn, responses} = Mint.HTTP.recv(conn, 0, 2_000)

      assert Enum.any?(responses, &match?({:status, ^ref, 404}, &1))
    end

    # `connection.md`: the client MUST reject an upgrade carrying `Origin`,
    # whatever the header name's case and even with an empty value.
    for {label, header} <- [
          {"an Origin header", {"origin", "http://192.168.1.20"}},
          {"a capitalised Origin header", {"Origin", "http://192.168.1.20"}},
          {"an empty Origin header", {"origin", ""}}
        ] do
      test "refuses a websocket upgrade that carries #{label}", ctx do
        {source, port} = start_source!(ctx)
        assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

        assert upgrade_status(port, [unquote(Macro.escape(header))]) == 403
        assert Source.status(source) == :listening
        refute_received {:source_event, @key, :connected}
      end
    end

    test "accepts a websocket upgrade without an Origin header", ctx do
      {_source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      assert upgrade_status(port, []) == 101
      assert_receive {:source_event, @key, :connected}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
    end

    test "stopping the source frees the port", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      :ok = GenServer.stop(source)

      assert {:error, :econnrefused} =
               :gen_tcp.connect(~c"127.0.0.1", port, [active: false], 1_000)
    end
  end

  describe "happy path" do
    # Streaming tests drive the write_fake_arecord!/1 Python fixture standing
    # in for `arecord`; :python3 is excluded in test_helper.exs when python3
    # isn't on PATH (matches capture_test.exs).
    @describetag :python3

    test "handshakes, syncs, and streams 20 ms frames in the server clock domain", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
      assert_receive {:source_event, @key, :connected}, 2_000

      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)

      {hello, peer} = Peer.await_json!(peer, "client/hello")
      assert hello["name"] == "USB Capture"
      assert hello["supported_roles"] == ["source@v1"]
      # rc2: no trust_level; supported_pair_methods is an object that always
      # offers pairing_psk, beside the dynamic code shown on the Audio tab.
      refute Map.has_key?(hello, "trust_level")
      # rc2: no source@v1_support in client/hello (aiosendspin 14 strict mode
      # rejects it); formats live in client-stream/start.
      refute Map.has_key?(hello, "source@v1_support")
      assert hello["unpaired_access"] == %{"enabled" => false}

      assert hello["supported_pair_methods"] == %{
               "pairing_psk" => %{},
               "dynamic_pairing_code" => %{"out_channels" => ["display"], "formats" => ["digits"]}
             }

      assert hello["device_info"]["manufacturer"] == "Universal Proxy"

      peer = Peer.activate!(peer)
      assert_receive {:source_event, @key, :activated}, 2_000

      # Full state only: the activation's required update carries the source
      # object, and so does every later one. It is the first state, available.
      {initial, peer} = Peer.await_client_state!(peer)
      assert initial == %{"available" => true, "source" => %{"signal" => "present"}}
      refute Map.has_key?(initial, "client")
      assert Source.status(source) == :ready

      # Nothing streams until the server asks (source@v1 defaults to stopped).
      peer = Peer.command!(peer, "start")
      {stream, peer} = Peer.await_json!(peer, "client-stream/start")

      assert stream["source"] == %{
               "codec" => "pcm",
               "channels" => 2,
               "sample_rate" => 48_000,
               "bit_depth" => 16
             }

      assert_receive {:source_event, @key, :streaming}, 2_000

      {timestamp_us, payload, peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      assert_in_delta timestamp_us, Peer.server_now_us(peer), 2_000_000

      {next_timestamp_us, next_payload, _peer} = Peer.await_audio!(peer)
      assert byte_size(next_payload) == @frame_bytes
      assert next_timestamp_us >= timestamp_us
    end
  end

  describe "connection-level time sync" do
    # The interop fix (PR #170): the client/time loop is connection-level, not
    # tied to role activation, so an unpaired-and-idle MA connection stays
    # alive (Cowboy idle timeout) long enough to reach the pairing controls, and
    # the filter is already converged when the role finally activates. rc1 lets
    # it start only once the first server/activate has arrived.
    test "sends nothing between client/hello and the first server/activate", ctx do
      psk = pair!(ctx)
      {_source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port, psk: psk)
      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      # 20 ms burst cadence: several ticks would have fired by now.
      peer = Peer.refute_frames!(peer, 100)

      peer = Peer.activate!(peer, roles: [], activities: [])
      {_time, _peer} = Peer.await_json!(peer, "client/time")
    end

    test "time-syncs while idle-activated and activates already-converged", ctx do
      psk = pair!(ctx)
      # No second burst within the test: that keeps the exchange count exact for
      # the "no further exchange after activation" assertion below.
      {source, port} =
        start_source!(ctx, time_burst_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, roles: [], activities: [])

      # No role has activated, yet the source already sends client/time and
      # processes server/time: the periodic exchange keeps MA's connection alive
      # while it sits unpaired. One burst gives the filter its measurement.
      assert Source.status(source) == :awaiting_activate
      peer = Peer.serve_time!(peer, Peer.burst_size())
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert time_sync(source).burst == nil
      assert :sys.get_state(source).filter.count == 1
      refute_received {:source_event, @key, :activated}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :awaiting_activate

      # Activating now reports available with NO further time exchange: the
      # filter synced during :awaiting_activate and activation does not reset
      # it (before the fix the loop only started here, forcing a re-converge).
      before = peer.time_exchanges
      peer = Peer.activate!(peer)
      assert_receive {:source_event, @key, :activated}, 2_000

      {initial, peer} = Peer.await_client_state!(peer)
      assert initial["available"] == true
      assert peer.time_exchanges == before
      assert Source.status(source) == :ready
    end
  end

  # `messaging.md` "Clock synchronization" (1.0.0-rc2). Each test sets a reply
  # wait no run can outlast, so a burst ends early only when the test delivers
  # its `{:time_reply_timeout, t1}` itself (`time_out!/2`).
  describe "client/time bursts" do
    test "each client/time waits for the previous reply", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_activated!(port, psk: psk)
      {first, peer} = Peer.await_unanswered_time!(peer)

      # Unanswered, nothing more is sent.
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      peer = Peer.answer_time!(peer, first)
      {second, _peer} = Peer.await_unanswered_time!(peer)
      assert second["client_transmitted"] > first["client_transmitted"]
    end

    test "a full burst feeds the filter once, from its lowest max_error, timed at the socket",
         ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      # Each reply observes offset `offset` with `max_error` `delay`, via the T4
      # the test hands in as the socket's receive time. The first two carry
      # max_error 0 and -2, which never count as best. The fifth has the lowest
      # max_error; the seventh ties it, and the earlier sample stays best.
      samples = [
        {0, 5_000_000},
        {-2, 6_000_000},
        {900, 1_000_000},
        {500, 1_000_000},
        {40, 777_777},
        {600, 1_000_000},
        {40, 888_888},
        {800, 1_000_000}
      ]

      {peer, best_t4} =
        samples
        |> Enum.with_index(1)
        |> Enum.reduce({peer, nil}, fn {{delay, offset}, index}, {peer, best_t4} ->
          {payload, peer} = Peer.await_unanswered_time!(peer)
          t1 = payload["client_transmitted"]
          t4 = t1 + 2 * delay

          peer =
            Peer.inject_time_reply!(peer, source, payload,
              server_received: t1 + offset + delay,
              server_transmitted: t1 + offset + delay,
              received_us: t4
            )

          # The status call queues behind the injected reply: no client/state
          # may have left before the burst's last reply.
          if index < Peer.burst_size(), do: assert(Source.status(source) == :syncing)

          {peer, if(offset == 777_777, do: t4, else: best_t4)}
        end)

      # The initial client/state follows the burst's last reply, and the burst
      # ends there: no ninth client/time.
      {state, peer} = Peer.await_client_state!(peer)
      assert state["available"] == true
      _peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert time_sync(source).burst == nil

      filter = :sys.get_state(source).filter
      assert filter.count == 1
      assert filter.offset == 777_777.0
      assert filter.last_update == best_t4
      assert filter.offset_covariance == 400.0
    end

    test "a valid burst whose samples all have max_error <= 0 feeds nothing", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)
      Logger.put_module_level(Source, :debug)
      on_exit(fn -> Logger.delete_module_level(Source) end)

      {peer, log} =
        with_log([level: :debug], fn ->
          peer =
            Enum.reduce([0, -1, -2, 0, -3, 0, -1, 0], peer, fn delay, peer ->
              {payload, peer} = Peer.await_unanswered_time!(peer)
              t1 = payload["client_transmitted"]

              Peer.inject_time_reply!(peer, source, payload,
                server_received: t1 + delay,
                server_transmitted: t1 + delay,
                received_us: t1 + 2 * delay
              )
            end)

          Peer.barrier!(peer, source, answer_time: false)
        end)

      assert log =~ "fed the clock filter nothing"

      # The burst was valid (no retry backoff) but the first state stays
      # withheld, and the next burst waits for the interval.
      _peer = Peer.assert_no_stray!(peer)
      assert Source.status(source) == :syncing
      assert :sys.get_state(source).filter.count == 0
      sync = time_sync(source)
      assert sync.burst == nil
      assert sync.retry_ms == @no_reply_timeout
      assert timer_left(source) <= 60_000
    end

    test "seven replies and a timeout feed nothing", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      peer = Peer.serve_time!(peer, Peer.burst_size() - 1)
      {last, peer} = Peer.await_unanswered_time!(peer)
      time_out!(source, last)

      _peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert Source.status(source) == :syncing
      assert :sys.get_state(source).filter.count == 0
      assert time_sync(source).burst == nil
    end

    test "a timed-out reply drops the burst and its late reply is ignored", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      # The server answers three, then drops the fourth. The burst ends with
      # nothing sent, and the next one waits for the (doubled) retry delay.
      peer = Peer.serve_time!(peer, 3)
      {lost, peer} = Peer.await_unanswered_time!(peer)
      time_out!(source, lost)

      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      sync = time_sync(source)
      assert sync.burst == nil
      assert sync.retry_ms == 2 * @no_reply_timeout
      assert timer_left(source) <= @no_reply_timeout
      assert :sys.get_state(source).filter.count == 0

      # The lost one's reply turns up late: it feeds nothing and sends nothing.
      peer = peer |> Peer.answer_time!(lost) |> Peer.barrier!(source, answer_time: false)
      peer = Peer.assert_no_stray!(peer)
      assert time_sync(source).burst == nil
      assert :sys.get_state(source).filter.count == 0

      # Nor does it stand in for the reply the next burst is waiting for.
      send(source, :time_tick)
      {first, peer} = Peer.await_unanswered_time!(peer)
      peer = peer |> Peer.answer_time!(lost) |> Peer.barrier!(source, answer_time: false)
      peer = Peer.assert_no_stray!(peer)
      assert %{answered: 0, pending: pending} = time_sync(source).burst
      assert pending == first["client_transmitted"]

      # The new burst completes, only it feeds the filter, and a valid burst
      # resets the retry delay.
      peer = peer |> Peer.answer_time!(first) |> Peer.serve_time!(Peer.burst_size() - 1)
      {_state, _peer} = Peer.await_client_state!(peer)
      state = :sys.get_state(source)
      assert state.filter.count == 1
      assert state.time_sync.retry_ms == @no_reply_timeout
    end

    test "a duplicate or unmatched reply neither advances nor stalls the burst", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      {first, peer} = Peer.await_unanswered_time!(peer)
      peer = Peer.answer_time!(peer, first)
      {second, peer} = Peer.await_unanswered_time!(peer)

      # The first one's reply again, then a reply to a message never sent.
      peer =
        peer
        |> Peer.answer_time!(first)
        |> Peer.answer_time!(%{"client_transmitted" => second["client_transmitted"] - 1})
        |> Peer.barrier!(source, answer_time: false)
        |> Peer.assert_no_stray!()

      assert %{answered: 1, pending: pending} = time_sync(source).burst
      assert pending == second["client_transmitted"]

      # The real reply still moves the burst on.
      peer = Peer.answer_time!(peer, second)
      {third, _peer} = Peer.await_unanswered_time!(peer)
      assert %{answered: 2, pending: pending} = time_sync(source).burst
      assert pending == third["client_transmitted"]
    end

    test "the retry delay doubles per invalid burst up to the interval, and resets", ctx do
      psk = pair!(ctx)
      interval = 300_000
      timeout = @no_reply_timeout

      {source, port} =
        start_source!(ctx, time_burst_ms: interval, time_reply_timeout_ms: timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      # {retry_ms after the abandon, the delay that abandon schedules}. The
      # delay is the retry before doubling, or the interval's remainder once
      # that is sooner.
      steps = [{2 * timeout, timeout}, {4 * timeout, 2 * timeout}, {interval, 4 * timeout}]

      peer =
        Enum.reduce(steps ++ [{interval, interval}], peer, fn {retry_ms, delay}, peer ->
          {pending, peer} = Peer.await_unanswered_time!(peer)
          time_out!(source, pending)

          sync = time_sync(source)
          assert sync.burst == nil
          assert sync.retry_ms == retry_ms
          left = timer_left(source)
          assert left <= delay
          assert left > div(delay, 2)

          # Start the next burst now rather than wait the delay out.
          send(source, :time_tick)
          peer
        end)

      {_state, _peer} = Peer.await_client_state!(peer)
      assert time_sync(source).retry_ms == timeout
    end

    test "bursts are scheduled from the start of the previous burst", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      # Make the running burst 30 s old, as if its replies had been slow.
      {first, peer} = Peer.await_unanswered_time!(peer)

      :sys.replace_state(source, fn state ->
        update_in(state.time_sync.burst.started_ms, &(&1 - 30_000))
      end)

      peer = peer |> Peer.answer_time!(first) |> Peer.serve_time!(Peer.burst_size() - 1)
      {_state, _peer} = Peer.await_client_state!(peer)

      # Measured from the burst's end the next one would be ~60 s away.
      assert timer_left(source) <= 30_000
    end

    test "a re-handshake drops the burst in flight without counting a timeout", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      peer = Peer.serve_time!(peer, 3)
      {in_flight, peer} = Peer.await_unanswered_time!(peer)

      # Nothing but Noise message 2 until the activation (`rehandshake!` is
      # strict). The burst and its timer are gone, the old message's timeout
      # counts nothing, and a stray tick sends nothing.
      peer = Peer.rehandshake!(peer, psk)
      assert %{burst: nil, timer: nil} = time_sync(source)
      time_out!(source, in_flight)
      send(source, :time_tick)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert time_sync(source) == %{burst: nil, timer: nil, retry_ms: @no_reply_timeout}

      # The activation starts a fresh burst at once; the old message's reply,
      # arriving now, is ignored.
      peer = Peer.activate!(peer)
      {first, peer} = Peer.await_unanswered_time!(peer)
      assert first["client_transmitted"] > in_flight["client_transmitted"]

      peer = peer |> Peer.answer_time!(in_flight) |> Peer.barrier!(source, answer_time: false)
      peer = Peer.assert_no_stray!(peer)

      peer = peer |> Peer.answer_time!(first) |> Peer.serve_time!(Peer.burst_size() - 1)
      {state, _peer} = Peer.await_client_state!(peer)
      assert state["available"] == true
      assert :sys.get_state(source).filter.count == 1
    end

    test "a disconnect clears the burst; a reconnect starts afresh", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)

      # One invalid burst (retry doubled), then a second burst in flight.
      {lost, peer} = Peer.await_unanswered_time!(peer)
      time_out!(source, lost)
      send(source, :time_tick)
      {_in_flight, peer} = Peer.await_unanswered_time!(peer)
      old_socket = :sys.get_state(source).socket

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      state = :sys.get_state(source)
      assert state.time_sync == %{timer: nil, burst: nil, retry_ms: @no_reply_timeout}
      assert state.received_us == nil
      assert state.filter.count == 0

      peer = connect_activated!(port, psk: psk)
      {first, peer} = Peer.await_unanswered_time!(peer)

      # A frame from the old socket is ignored, whatever it carries.
      send(source, {:sendspin_ws_in, old_socket, :binary, "stale", 0})
      assert Source.status(source) == :syncing
      assert %{answered: 0, pending: pending} = time_sync(source).burst
      assert pending == first["client_transmitted"]

      peer = peer |> Peer.answer_time!(first) |> Peer.serve_time!(Peer.burst_size() - 1)
      {state, _peer} = Peer.await_client_state!(peer)
      assert state["available"] == true
    end

    test "a liveness probe during a burst sends nothing more", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx,
          time_burst_ms: 600_000,
          time_reply_timeout_ms: @no_reply_timeout,
          incumbent_probe_ms: @no_reply_timeout
        )

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)
      {first, peer} = Peer.await_unanswered_time!(peer)

      # The pending client/time already is the probe.
      challenger = open_challenger!(source)
      state = :sys.get_state(source)
      assert state.parked_socket == challenger
      assert state.liveness_timer != nil
      assert state.time_sync.burst.pending == first["client_transmitted"]
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      # Its reply proves the incumbent alive: the challenger is dropped and the
      # burst carries on.
      ref = Process.monitor(challenger)
      peer = Peer.answer_time!(peer, first)
      {_second, _peer} = Peer.await_unanswered_time!(peer)
      assert_receive {:DOWN, ^ref, :process, ^challenger, _reason}, 2_000
      assert :sys.get_state(source).parked_socket == nil
      assert time_sync(source).burst.answered == 1
    end

    test "a liveness probe between bursts starts the next burst early", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx,
          time_burst_ms: 600_000,
          time_reply_timeout_ms: @no_reply_timeout,
          incumbent_probe_ms: @no_reply_timeout
        )

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_available!(port, psk: psk)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert time_sync(source).burst == nil

      _challenger = open_challenger!(source)
      {probe, peer} = Peer.await_unanswered_time!(peer)
      assert %{answered: 0, pending: pending, started_ms: started_ms} = time_sync(source).burst
      assert pending == probe["client_transmitted"]
      assert is_integer(started_ms)

      # The early burst runs to completion and leaves one tick, one interval
      # after its own start, with no retry backoff.
      peer = peer |> Peer.answer_time!(probe) |> Peer.serve_time!(Peer.burst_size() - 1)
      _peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      sync = time_sync(source)
      assert sync.burst == nil
      assert sync.retry_ms == @no_reply_timeout
      assert timer_left(source) <= 600_000
      assert :sys.get_state(source).filter.count == 2
    end

    test "a malformed server/time closes the connection", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      peer = connect_activated!(port, psk: psk)
      {pending, peer} = Peer.await_unanswered_time!(peer)

      peer =
        Peer.send_message!(peer, "server/time", %{
          "client_transmitted" => pending["client_transmitted"]
        })

      assert_receive {:source_event, @key, {:error, {:missing_field, "server_received"}}}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Peer.closed?(peer, 2_000)
      assert Source.status(source) == :listening
    end

    test "the socket stamps the receive time before handing the frame on" do
      before = System.monotonic_time(:microsecond)
      state = %{source: self(), monitor: nil}
      assert {:ok, ^state} = Source.Socket.handle_in({"frame", opcode: :binary}, state)
      after_us = System.monotonic_time(:microsecond)

      assert_received {:sendspin_ws_in, socket, :binary, "frame", received_us}
      assert socket == self()
      assert received_us >= before and received_us <= after_us
    end
  end

  describe "server/command" do
    # Only the streaming tests below shell to Python; the ":degraded" test uses
    # a missing binary path and never spawns it, so tag per-test rather than
    # the whole describe.
    @tag :python3
    test "stop ends the stream and start resumes it", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, _payload, peer} = Peer.await_audio!(peer)

      peer = Peer.command!(peer, "stop")
      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      assert_receive {:source_event, @key, :stopped}, 2_000
      assert Source.status(source) == :ready

      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000

      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      assert Source.status(source) == :streaming
    end

    # The capture is replaced across the stop/start (with sensing on it is kept).
    @tag :python3
    @tag sensing_off_only: true
    test "a stop immediately followed by start never opens a second arecord", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, _payload, peer} = Peer.await_audio!(peer)

      cap1 = :sys.get_state(source).capture
      assert is_pid(cap1)
      mon = Process.monitor(cap1)

      # Race a stop and an immediate start. The W-elixir-2 async stop must not
      # let the restart open a second arecord while the first still holds the
      # ALSA device — the new capture is deferred until the old one's EXIT.
      peer = Peer.command!(peer, "stop")
      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")

      # The restart's client-stream/start is only sent after the old capture's
      # EXIT is processed, so by the time it reaches the peer the old arecord is
      # already gone — proving the two never overlap.
      assert_received {:DOWN, ^mon, :process, ^cap1, _}

      cap2 = :sys.get_state(source).capture
      assert is_pid(cap2) and cap2 != cap1
      refute Process.alive?(cap1)

      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      assert Source.status(source) == :streaming
    end

    @tag :python3
    test "set_name and unknown source commands are ignored, not a protocol error", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)

      peer =
        Peer.send_message!(peer, "server/command", %{
          "source" => %{"command" => "set_name", "name" => "Record player"}
        })

      peer = Peer.send_message!(peer, "server/command", %{"source" => %{"command" => "rewind"}})

      # Frames are consumed in order: a start sent after the two ignored
      # commands still opens the stream, so the connection is alive and the
      # ignored commands neither crashed nor wedged the FSM.
      peer = Peer.command!(peer, "start")
      {_stream, _peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      refute_received {:source_event, @key, :disconnected}
      refute_received {:source_event, @key, {:error, _}}
      assert Source.status(source) == :streaming
    end

    @tag :python3
    test "a stop with unsupported_format ends the stream like a plain stop", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000

      {{_end, peer}, log} =
        with_log(fn ->
          peer
          |> Peer.command!("stop", %{"unsupported_format" => true})
          |> Peer.await_json!("client-stream/end")
        end)

      assert log =~ "server rejected the pcm 48000/16/2 input format"
      assert_receive {:source_event, @key, :stopped}, 2_000
      assert_receive {:source_event, @key, {:error, :unsupported_format}}, 2_000
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :ready

      # Our format is within the set every server MUST accept, which is what
      # rc2 asks a source to announce after this stop: a new start reopens it.
      peer = Peer.command!(peer, "start")
      {stream, _peer} = Peer.await_json!(peer, "client-stream/start")
      assert stream["source"]["codec"] == "pcm"
      assert_receive {:source_event, @key, :streaming}, 2_000
    end

    test "a start with no arecord binary is declined and parks the FSM in :degraded", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, capture_opts: [arecord_path: "/tmp/definitely-not-arecord"])

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")

      # Declined: exactly one client-stream/end that opens no stream, so MA is
      # not left waiting on the start.
      {decline, peer} = Peer.await_json!(peer, "client-stream/end")
      assert decline == %{}
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()

      assert_receive {:source_event, @key, {:capture_missing, "/tmp/definitely-not-arecord"}},
                     2_000

      assert Source.status(source) == :degraded

      # Every later start is declined the same way, and the connection stays up.
      peer = Peer.command!(peer, "start")
      {_decline, peer} = Peer.await_json!(peer, "client-stream/end")
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :disconnected}
    end

    test "a start whose capture fails to open is declined", ctx do
      # Present but not executable, so spawning `arecord` fails outright.
      path = Path.join(System.tmp_dir!(), "source_noexec_#{System.unique_integer([:positive])}")
      File.write!(path, "")
      File.chmod!(path, 0o644)
      on_exit(fn -> File.rm(path) end)

      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: path])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")

      {decline, peer} = Peer.await_json!(peer, "client-stream/end")
      assert decline == %{}
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      assert_receive {:source_event, @key, {:error, {:capture_failed, _reason}}}, 2_000

      # With sensing on the failure is a line-sense one: retried, not parked
      # (`source_line_sense_test.exs` covers that path).
      expected = if ctx.line_sense == :on, do: :ready, else: :degraded
      assert Source.status(source) == expected
    end
  end

  describe "activities, initial state and declined starts" do
    @tag :python3
    test "the initial client/state waits for a clock measurement; an early start is dropped",
         ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx,
          capture_opts: [arecord_path: arecord],
          time_reply_timeout_ms: @no_reply_timeout
        )

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_activated!(port, psk: psk)
      assert_receive {:source_event, @key, :activated}, 2_000

      # With the burst's first client/time unanswered the filter stays empty,
      # so no client/state.
      {pending, peer} = Peer.await_unanswered_time!(peer, 2_000)

      # A start before the server has our state is a non-conforming server:
      # ignored, visibly, and not remembered.
      {peer, log} =
        with_log(fn ->
          peer |> Peer.command!("start") |> Peer.barrier!(source, answer_time: false)
        end)

      assert log =~ "ignoring start: the initial client/state has not been sent"
      peer = Peer.assert_no_stray!(peer)
      assert Source.status(source) == :syncing

      {state, peer} = peer |> Peer.answer_time!(pending) |> Peer.await_client_state!()
      assert state == %{"available" => true, "source" => %{"signal" => "present"}}
      assert Source.status(source) == :ready

      # Synced: more measurements send no further state, and nothing auto-starts.
      peer = peer |> Peer.serve_time!(2) |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :streaming}

      # A real start is not swallowed by a latched early one: it opens.
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
    end

    test "the source object rides one client/state per activation that adds the role", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)

      # Re-affirmations keeping the role, with or without active_roles: none.
      peer =
        peer
        |> Peer.set_activities!(["playback"])
        |> Peer.activate!()
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      assert Source.status(source) == :ready

      # Dropping the role sends none; re-adding it sends exactly one.
      peer =
        peer
        |> Peer.activate!(roles: [], activities: [])
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      assert Source.status(source) == :awaiting_activate

      peer = Peer.activate!(peer)
      {state, peer} = Peer.await_client_state!(peer)
      assert state == %{"available" => true, "source" => %{"signal" => "present"}}
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()

      # The activation after an in-band re-handshake keeps the role: none.
      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      _peer = peer |> Peer.activate!() |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      assert Source.status(source) == :ready
    end

    @tag :python3
    test "a start is ignored until playback is among the activities", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      # aiosendspin 14's usual first activation: the role, no activity.
      peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
      peer = peer |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, activities: [])
      {_state, peer} = Peer.await_client_state!(peer)

      peer = peer |> Peer.command!("start") |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :streaming}

      # Declared, then dropped again before the start: still ignored.
      peer =
        peer
        |> Peer.set_activities!(["playback"])
        |> Peer.set_activities!([])
        |> Peer.command!("start")
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, :streaming}

      # Declaring playback does not act on an ignored start: it takes a new one.
      peer =
        peer
        |> Peer.set_activities!(["playback"])
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, :streaming}

      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      assert Source.status(source) == :streaming
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
    end

    @tag :python3
    test "an activation dropping playback ends the stream", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, _payload, peer} = Peer.await_audio!(peer)

      peer = Peer.set_activities!(peer, [])
      {end_payload, peer} = Peer.await_json!(peer, "client-stream/end")
      assert end_payload == %{}
      assert_receive {:source_event, @key, :stopped}, 2_000
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :ready
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()

      # Streaming does not resume on its own once playback is back: it takes a
      # new start, which opens exactly one stream.
      peer =
        peer
        |> Peer.set_activities!(["playback"])
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, :streaming}

      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
    end

    @tag :python3
    test "a start is declined when server/hello does not offer pcm", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)

      peer =
        peer |> Peer.handshake!() |> Peer.hello!("Music Assistant", supported_codecs: ["flac"])

      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer)
      {_state, peer} = Peer.await_client_state!(peer)

      peer = Peer.command!(peer, "start")
      {decline, peer} = Peer.await_json!(peer, "client-stream/end")
      assert decline == %{}
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :streaming}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :ready
    end

    @tag :python3
    test "a start is declined when server/hello omits source@v1_support", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port, clock_offset_us: @clock_offset_us, psk: psk)
      peer = peer |> Peer.handshake!() |> Peer.hello!("Music Assistant", supported_codecs: nil)
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer)
      {_state, peer} = Peer.await_client_state!(peer)

      {peer, log} =
        with_log(fn ->
          peer = Peer.command!(peer, "start")
          {decline, peer} = Peer.await_json!(peer, "client-stream/end")
          assert decline == %{}
          Peer.barrier!(peer, source)
        end)

      assert log =~ "declining start: :source_role_not_supported"
      _peer = Peer.assert_no_stray!(peer)
      refute_received {:source_event, @key, :streaming}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :ready
    end

    test "an unsupported_format stop with no stream open only reports it", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)

      {peer, log} =
        with_log(fn ->
          peer
          |> Peer.command!("stop", %{"unsupported_format" => true})
          |> Peer.barrier!(source)
        end)

      assert log =~ "server rejected the pcm 48000/16/2 input format"
      assert_receive {:source_event, @key, {:error, :unsupported_format}}, 2_000
      _peer = Peer.assert_no_stray!(peer)
      refute_received {:source_event, @key, :stopped}
      assert Source.status(source) == :ready
    end

    # The capture is replaced across the stop/start (with sensing on it is kept).
    @tag :python3
    @tag sensing_off_only: true
    test "removing the role cancels a start deferred behind the old capture's exit", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      {cap1, peer} = start_then_defer_restart!(peer, source)

      peer =
        peer
        |> Peer.activate!(roles: [], activities: [])
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      release_capture!(source, cap1)

      # The old capture is gone and the deferred start was cancelled with the
      # role: no capture, no client-stream/start.
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :streaming}
      assert Source.status(source) == :awaiting_activate

      # Re-activating needs a new start too.
      peer = Peer.activate!(peer)
      {_state, peer} = Peer.await_client_state!(peer)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :streaming}

      peer = Peer.command!(peer, "start")
      {_stream, _peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
    end

    # The capture is replaced across the stop/start (with sensing on it is kept).
    @tag :python3
    @tag sensing_off_only: true
    test "the stopping capture's exit report does not cancel a start deferred behind it",
         ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      {cap1, peer} = start_then_defer_restart!(peer, source)

      # What the old capture reports before its exit signal when its arecord
      # ends while it is being stopped: stop → start → capture_exit → EXIT.
      send(source, {:capture_exit, cap1, 0})
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, {:error, {:capture_exit, _}}}

      release_capture!(source, cap1)

      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, payload, peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :stopped}
      assert Source.status(source) == :streaming
    end
  end

  describe "malformed source command objects" do
    test "are ignored while the role is inactive", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, roles: [], activities: [])

      peer = Peer.send_message!(peer, "server/command", %{"source" => %{"command" => 42}})
      peer = Peer.send_message!(peer, "server/command", %{"source" => "garbage"})

      # The connection survives: activating the role still works.
      peer = Peer.activate!(peer)
      {_state, _peer} = Peer.await_client_state!(peer)
      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :ready
    end

    test "are ignored during a pairing-only activation", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!() |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      peer =
        Peer.activate!(peer,
          roles: [],
          activities: ["pairing"],
          pairing: %{"method" => "dynamic_pairing_code", "format" => "digits"}
        )

      {_pending, peer} = Peer.await_json!(peer, "client/pair-pending")

      _peer =
        peer
        |> Peer.send_message!("server/command", %{"source" => %{"command" => 42}})
        |> Peer.send_message!("server/command", %{"source" => "garbage"})
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :pairing_required
    end

    test "are a protocol error while syncing", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      # No server/time is ever answered, so the source is still :syncing.
      peer = connect_activated!(port, psk: psk)
      assert_receive {:source_event, @key, :activated}, 2_000
      assert_malformed_command_fails!(peer, source)
    end

    test "are a protocol error while ready", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      assert_malformed_command_fails!(peer, source)
    end

    @tag :python3
    test "are a protocol error while streaming", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      assert_malformed_command_fails!(peer, source)
    end

    test "are a protocol error while degraded", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, capture_opts: [arecord_path: "/tmp/definitely-not-arecord"])

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_decline, peer} = Peer.await_json!(peer, "client-stream/end")
      assert Source.status(source) == :degraded
      assert_malformed_command_fails!(peer, source)
    end
  end

  describe "role removal" do
    @tag :python3
    test "server/activate dropping source@v1 mid-stream stops capture and can re-activate", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, _payload, peer} = Peer.await_audio!(peer)

      capture = :sys.get_state(source).capture
      assert is_pid(capture)
      mon = Process.monitor(capture)

      # MA revokes source@v1 mid-stream (another source took the target, an
      # admin disabled it, …). We must stop capturing and sending audio, send
      # client-stream/end, and hold the connection so MA can re-activate later.
      peer = Peer.activate!(peer, roles: [])
      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      assert_receive {:source_event, @key, :stopped}, 2_000

      # Capture is torn down (async), the connection stays up, and the FSM has
      # left :streaming for a re-activatable state.
      assert_receive {:DOWN, ^mon, :process, ^capture, _}, 2_000
      refute Process.alive?(capture)
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :awaiting_activate

      # A later server/activate WITH source@v1 re-activates without a reconnect.
      # The `client/time` loop kept running while the role was gone, so the
      # filter is still converged: the source reports available again without
      # re-running convergence, then a fresh start resumes streaming.
      peer = Peer.activate!(peer, roles: ["source@v1"])
      assert_receive {:source_event, @key, :activated}, 2_000

      {state, peer} = Peer.await_client_state!(peer)
      assert state["available"] == true

      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000

      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      assert Source.status(source) == :streaming
    end
  end

  describe "pairing" do
    test "activate without source@v1 plus a pairing activity holds in :pairing_required", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port)
      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      _peer =
        Peer.activate!(peer,
          roles: [],
          activities: ["pairing"],
          pairing: %{"method" => "dynamic_pairing_code", "format" => "digits"}
        )

      assert_receive {:source_event, @key, {:pairing_required, params}}, 2_000
      assert params == %{method: :dynamic_pairing_code, format: :digits}

      refute_received {:source_event, @key, :activated}
      assert Source.status(source) == :pairing_required
    end
  end

  describe "connection lifecycle" do
    test "an idle activate (no role, no pairing) holds the connection open and idle", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port)
      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      # MA's steady state before the operator initiates pairing: it dials every
      # discovered source and sends an activate with neither a source@v1 role
      # nor a pairing activity. We must stay connected and idle (not close), so
      # MA keeps a stable connection and can later escalate to pairing.
      peer = Peer.activate!(peer, roles: [], activities: [])

      refute_receive {:source_event, @key, {:error, _}}, 500
      refute_received {:source_event, @key, :disconnected}
      refute_received {:source_event, @key, :activated}
      assert Source.status(source) == :awaiting_activate

      # A later pairing activate on the SAME connection still works.
      _peer =
        Peer.activate!(peer,
          roles: [],
          activities: ["pairing"],
          pairing: %{"method" => "dynamic_pairing_code", "format" => "digits"}
        )

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      assert Source.status(source) == :pairing_required
    end

    test "a dropped connection is reported and the listener keeps accepting", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_activated!(port, psk: psk)
      assert_receive {:source_event, @key, :activated}, 2_000
      :ok = Peer.close!(peer)

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening

      # MA redials the same listener; the client identity (and therefore the
      # Noise static key) is the persisted one, so a fresh handshake works.
      _peer = connect_activated!(port, psk: psk)
      assert_receive {:source_event, @key, :connected}, 2_000
      assert_receive {:source_event, @key, :activated}, 2_000
      assert Source.status(source) == :syncing
    end

    test "a second inbound connection replaces the first", ctx do
      psk = pair!(ctx)
      {_source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      # The incumbent is only handshaked at trust `none` (Sentinel) — an
      # un-authenticated session, so it is replaced rather than protected.
      first = Peer.connect!(port)
      first = Peer.handshake!(first)
      assert_receive {:source_event, @key, :connected}, 2_000

      _second = connect_activated!(port, psk: psk)

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000
      assert_receive {:source_event, @key, :activated}, 2_000

      # The replaced socket really was closed, not merely forgotten.
      assert Peer.closed?(first, 2_000)
    end

    @tag :python3
    test "a streaming trust-user session is not evicted by an un-handshaked peer", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000

      # An attacker merely opens a socket (no handshake). The authenticated,
      # streaming session must NOT be torn down for it (W5).
      challenger = Peer.connect!(port)
      refute_receive {:source_event, @key, :disconnected}, 500
      assert Source.status(source) == :streaming

      # The incumbent answers the liveness probe, so the parked challenger is
      # dropped and the stream continues uninterrupted.
      peer = Peer.serve_time!(peer, 1)
      assert Peer.closed?(challenger, 2_000)
      assert Source.status(source) == :streaming
      {_ts, _payload, _peer} = Peer.await_audio!(peer)
    end
  end

  describe "keys and admissibility" do
    test "an unpaired session asking for source@v1 gets goodbye pairing_required (B1)", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      # Sentinel PSK and no unpaired access: activating source@v1 would only be
      # admissible with unpaired access, so we say so and close — never opening
      # capture.
      peer = Peer.connect!(port)
      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer)

      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "pairing_required"}
      assert_receive {:source_event, @key, {:error, {:goodbye, :pairing_required}}}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      refute_received {:source_event, @key, :activated}
      assert Source.status(source) == :listening
    end

    test "a long-term session offered pairing gets goodbye unauthorized", ctx do
      psk = pair!(ctx)
      {_source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port, psk: psk)
      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      peer =
        Peer.activate!(peer,
          roles: [],
          activities: ["pairing"],
          pairing: %{"method" => "dynamic_pairing_code", "format" => "digits"}
        )

      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "unauthorized"}
      assert_receive {:source_event, @key, :disconnected}, 2_000
    end

    test "a psk_id we don't hold falls back to the Sentinel in the initial handshake", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      # The server references a long-term record we never had (or lost): we
      # complete message 2 under the Sentinel instead of failing.
      peer =
        Peer.connect!(port,
          psk: UniversalProxy.Sendspin.Noise.sentinel_psk(),
          psk_id: Pairing.psk_id_for(Pairing.generate_psk()),
          psk_category: :long_term
        )

      peer = Peer.handshake!(peer)
      peer = Peer.hello!(peer)
      {_hello, _peer} = Peer.await_json!(peer, "client/hello")
      assert %{trust: :none, psk_category: :sentinel} = :sys.get_state(source)
    end

    test "a PSK held only under another category is a miss, not a match", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      {:ok, pairing_psk} = Store.ensure_pairing_psk(ctx.store, @key)

      # Our pairing PSK's id, declared as a long-term one.
      peer =
        Peer.connect!(port,
          psk: UniversalProxy.Sendspin.Noise.sentinel_psk(),
          psk_id: Pairing.psk_id_for(pairing_psk),
          psk_category: :long_term
        )

      _peer = Peer.handshake!(peer)
      assert %{trust: :none, psk_category: :sentinel} = :sys.get_state(source)
    end

    test "the pairing PSK keys a session at its own category, still untrusted", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      {:ok, pairing_psk} = Store.ensure_pairing_psk(ctx.store, @key)

      peer = Peer.connect!(port, psk: pairing_psk, psk_category: :pairing)
      _peer = Peer.handshake!(peer)
      assert %{trust: :none, psk_category: :pairing} = :sys.get_state(source)
    end

    test "a long-term PSK presented by a different server fails the handshake", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer =
        Peer.connect!(port,
          psk: psk,
          server_keypair: UniversalProxy.Sendspin.Noise.generate_static_keypair()
        )

      # A misbinding, not a miss: no Sentinel Fallback, no message 2.
      assert catch_error(Peer.handshake!(peer, 1_000))
      assert_receive {:source_event, @key, {:error, :pairing_record_server_mismatch}}, 2_000
      assert Source.status(source) == :listening
    end

    test "a message 1 payload without psk_category is a silent failure", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port)
      {client_init, peer} = Peer.expect_client_init!(peer)
      {:ok, %{client_id: client_id, suite: suite}} = Wire.decode_client_init(client_init)
      server_init = Wire.encode_server_init(peer.server_id, 1)
      peer = Peer.send_text!(peer, server_init)

      {:ok, protocol} = UniversalProxy.Sendspin.Noise.protocol_name(suite)

      noise =
        Decibel.new(protocol, :ini, %{
          s: peer.server_keypair,
          rs: Base.url_decode64!(client_id, padding: false),
          psks: [UniversalProxy.Sendspin.Noise.sentinel_psk()],
          prologue: client_init <> server_init
        })

      message_1 =
        noise
        |> Decibel.handshake_encrypt(Jason.encode!(%{"psk_id" => peer.psk_id}))
        |> IO.iodata_to_binary()

      _peer = Peer.send_text!(peer, Wire.encode_noise_handshake(message_1))

      assert_receive {:source_event, @key, {:error, :malformed_handshake_payload}}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening
    end
  end

  describe "pairing records and revocation" do
    defp other_server_id, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    defp records(ctx) do
      {:ok, config} = Store.get_config(ctx.store, @key)
      config.pairings
    end

    test "server/unpair in a paired session drops that record, says goodbye and closes", ctx do
      psk = pair!(ctx)
      other = other_server_id()
      :ok = Store.save_pairing(ctx.store, @key, %{psk: Pairing.generate_psk(), server_id: other})
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_activated!(port, psk: psk)
      assert_receive {:source_event, @key, :activated}, 2_000
      peer = Peer.send_message!(peer, "server/unpair")

      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "unpaired"}
      assert_receive {:source_event, @key, :unpaired}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening
      assert [%{server_id: ^other}] = records(ctx)
    end

    test "server/unpair in an unpaired session is ignored", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!() |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, roles: [], activities: [])
      _peer = Peer.send_message!(peer, "server/unpair")

      refute_receive {:source_event, @key, :disconnected}, 300
      assert Source.status(source) == :awaiting_activate
    end

    test "pairings_changed/1 closes only a session whose record is gone", ctx do
      psk = pair!(ctx)
      other = other_server_id()
      :ok = Store.save_pairing(ctx.store, @key, %{psk: Pairing.generate_psk(), server_id: other})
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_activated!(port, psk: psk)
      assert_receive {:source_event, @key, :activated}, 2_000

      :ok = Store.remove_pairing(ctx.store, @key, server_id: other)
      :ok = Source.pairings_changed(source)
      refute_receive {:source_event, @key, :disconnected}, 300

      :ok = Store.remove_pairing(ctx.store, @key, server_id: Peer.default_server_id())
      :ok = Source.pairings_changed(source)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Peer.closed?(peer, 2_000)
    end

    test "regenerating the pairing PSK closes a session keyed by the old one", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      {:ok, pairing_psk} = Store.ensure_pairing_psk(ctx.store, @key)

      _peer = port |> Peer.connect!(psk: pairing_psk, psk_category: :pairing) |> Peer.handshake!()
      :ok = Store.regenerate_pairing_psk(ctx.store, @key)
      :ok = Source.pairings_changed(source)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      # The old token's PSK is no longer ours: a new handshake under it misses
      # and falls back to the Sentinel.
      peer =
        port
        |> Peer.connect!(
          psk: UniversalProxy.Sendspin.Noise.sentinel_psk(),
          psk_id: Pairing.psk_id_for(pairing_psk),
          psk_category: :pairing
        )

      _peer = Peer.handshake!(peer)
      assert %{psk_category: :sentinel} = :sys.get_state(source)
    end

    test "a migrated pre-rc1 record still authenticates its server", ctx do
      psk = Pairing.generate_psk()
      {:ok, keypair} = Store.ensure_client_keypair(ctx.store, @key)
      stop_supervised(UniversalProxy.Audio.Input.Store)
      path = ctx.dets_path
      {:ok, table} = :dets.open_file(:legacy_source_seed, file: to_charlist(path), type: :set)

      :ok =
        :dets.insert(
          table,
          {@key,
           %{
             friendly_name: "Old",
             client_keypair: keypair,
             psk: psk,
             psk_id: "stale",
             psk_category: :long_term,
             server_id: Peer.default_server_id(),
             paired_at: ~U[2026-08-17 00:00:00Z]
           }}
        )

      :ok = :dets.close(table)
      store = start_supervised!({Store, name: nil, table: @table, dets_path: path}, id: :reopened)
      ctx = %{ctx | store: store}

      {_source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      _peer = connect_activated!(port, psk: psk)
      assert_receive {:source_event, @key, :activated}, 2_000
    end
  end

  describe "re-handshake on an active session" do
    @describetag :python3

    test "a key rotation keeps the stream and the clock filter", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, _payload, peer} = Peer.await_audio!(peer)
      filter = :sys.get_state(source).filter
      capture = :sys.get_state(source).capture

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      # Nothing — not even captured audio — until the activation.
      peer = Peer.refute_frames!(peer, 150)
      peer = Peer.activate!(peer)

      {_ts, payload, peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      refute Enum.any?(peer.messages, &match?({:json, "client-stream/end", _}, &1))
      state = :sys.get_state(source)
      assert state.fsm == :streaming
      assert state.capture == capture
      assert state.filter.count >= filter.count
      refute_received {:source_event, @key, :stopped}
    end

    test "a downgrade stops capture at once and ends the stream after the activation", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      {_ts, _payload, peer} = Peer.await_audio!(peer)

      sentinel = UniversalProxy.Sendspin.Noise.sentinel_psk()
      peer = Peer.rehandshake!(peer, sentinel, category: :sentinel, tolerate_time: true)
      assert_receive {:source_event, @key, :stopped}, 2_000
      assert :sys.get_state(source).capture == nil
      peer = Peer.refute_frames!(peer, 150)

      peer = Peer.activate!(peer, roles: [], activities: [])
      {end_payload, _peer} = Peer.await_json!(peer, "client-stream/end")
      assert end_payload == %{}
      assert Source.status(source) == :awaiting_activate
      assert :sys.get_state(source).trust == :none
    end
  end

  describe "a start inside the re-handshake window" do
    # Between Noise message 1 and the next server/activate the server may send
    # nothing but that activation, and we nothing but the handshake.

    @tag :python3
    test "is ignored, and the activation after it does not act on it", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)

      {peer, log} =
        with_log(fn -> peer |> Peer.command!("start") |> Peer.barrier!(source) end)

      assert log =~ "ignoring start: a re-handshake is in progress"
      peer = Peer.assert_no_stray!(peer)

      peer = peer |> Peer.activate!() |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :streaming}
      assert Source.status(source) == :ready

      peer = Peer.command!(peer, "start")
      {_stream, _peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
    end

    test "is not declined until a start after the activation", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx, capture_opts: [arecord_path: "/tmp/definitely-not-arecord"])

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_decline, peer} = Peer.await_json!(peer, "client-stream/end")
      assert Source.status(source) == :degraded

      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)

      peer =
        peer
        |> Peer.command!("start")
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()
        |> Peer.activate!()
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      peer = Peer.command!(peer, "start")
      {decline, peer} = Peer.await_json!(peer, "client-stream/end")
      assert decline == %{}
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :disconnected}
    end

    # The capture is replaced across the stop/start (with sensing on it is kept).
    @tag :python3
    @tag sensing_off_only: true
    test "a start deferred behind the old capture opens only after the activation", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      {cap1, peer} = start_then_defer_restart!(peer, source)

      # The old capture exits while re-keying: the held start must not open.
      peer = Peer.rehandshake!(peer, psk, tolerate_time: true)
      release_capture!(source, cap1)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :streaming}

      # The activation keeps playback and the role, so the authorization stands.
      peer = Peer.activate!(peer)
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, payload, peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
    end
  end

  describe "re-handshake during a held offer" do
    test "cancels the consent wait so nothing fires into the re-keyed session", ctx do
      {source, port} = start_source!(ctx, pairing_window_ms: 100)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000
      {:ok, pairing_psk} = Store.ensure_pairing_psk(ctx.store, @key)

      peer = port |> Peer.connect!() |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")

      peer =
        Peer.activate!(peer,
          roles: [],
          activities: ["pairing"],
          pairing: %{"method" => "dynamic_pairing_code", "format" => "digits"}
        )

      {_pending, peer} = Peer.await_json!(peer, "client/pair-pending")
      peer = Peer.rehandshake!(peer, pairing_psk, category: :pairing, tolerate_time: true)

      # Well past the 100 ms consent wait: no pair/abort (or anything) leaks.
      peer = Peer.refute_frames!(peer, 300)
      _peer = Peer.activate!(peer, roles: [], activities: [])
      assert %{last_pairing_params: nil, consent_wait_timer: nil} = :sys.get_state(source)
    end
  end

  describe "activities" do
    test "repeating an advertised role is valid on activation and reaffirmation", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      roles = ["source@v1", "source@v1"]
      {_state, peer} = peer |> Peer.activate!(roles: roles) |> Peer.await_client_state!()
      _peer = peer |> Peer.activate!(roles: roles) |> Peer.barrier!(source)
      assert Source.status(source) == :ready
    end

    test "a mixed activation containing an unadvertised role is unauthorized", ctx do
      psk = pair!(ctx)
      {_source, port} = start_source!(ctx)
      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, roles: ["source@v1", "player@v1"])
      assert {%{"reason" => "unauthorized"}, _} = Peer.await_json!(peer, "client/goodbye")
    end

    test "an unknown activity value is not an allowed set: goodbye unauthorized", ctx do
      psk = pair!(ctx)
      {_source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, activities: ["playback", "dancing"])

      {goodbye, _peer} = Peer.await_json!(peer, "client/goodbye")
      assert goodbye == %{"reason" => "unauthorized"}
      assert_receive {:source_event, @key, :disconnected}, 2_000
    end
  end

  # `messaging.md` "Communication": the server's first message after the
  # handshake is `server/hello`, it sends nothing else until the first
  # `server/activate`, and the direction and sequencing rules of a recognized
  # message hold even where an unknown one would be ignored. The rule to
  # ignore an unknown type applies only after the first `server/activate`.
  describe "transport sequencing" do
    for tag <- @misdirected_tags do
      test "#{tag} from the server before the first activation is a protocol error", ctx do
        {source, peer} = bring_up!(ctx)
        peer = Peer.send_json!(peer, misdirected_message(unquote(tag)))

        assert_protocol_close!(
          peer,
          source,
          {:unexpected_message, unquote(tag), :awaiting_activate}
        )
      end

      test "#{tag} from the server after the first activation is a protocol error", ctx do
        {source, peer} = activated_idle!(ctx)
        peer = Peer.send_json!(peer, misdirected_message(unquote(tag)))

        assert_protocol_close!(
          peer,
          source,
          {:unexpected_message, unquote(tag), :awaiting_activate}
        )
      end
    end

    test "anything but server/hello first is a protocol error", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.activate!()

      assert_protocol_close!(
        peer,
        source,
        {:unexpected_message, :server_activate, :awaiting_server_hello}
      )
    end

    test "a client message while awaiting server/hello is a protocol error", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!()
      peer = Peer.send_json!(peer, misdirected_message(:client_state))

      assert_protocol_close!(
        peer,
        source,
        {:unexpected_message, :client_state, :awaiting_server_hello}
      )
    end

    test "a second server/hello before the first activation is a protocol error", ctx do
      {source, peer} = bring_up!(ctx)
      peer = Peer.hello!(peer)

      assert_protocol_close!(
        peer,
        source,
        {:unexpected_message, :server_hello, :awaiting_activate}
      )
    end

    test "a second server/hello after the first activation is a protocol error", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> connect_available!(psk: psk) |> Peer.hello!()

      assert_protocol_close!(peer, source, {:unexpected_message, :server_hello, :ready})
    end

    for {type, tag, json} <- [
          {"server/command", :server_command, quote(do: Wire.encode_server_command())},
          {"server/time", :server_time, quote(do: Wire.encode_server_time(1, 2, 3))},
          {"group/update", :group_update,
           quote(do: Wire.encode_group_update("stopped", @group_id, "Kitchen"))}
        ] do
      test "#{type} before the first activation is a protocol error", ctx do
        {source, peer} = bring_up!(ctx)
        peer = Peer.send_json!(peer, unquote(json))

        assert_protocol_close!(
          peer,
          source,
          {:unexpected_message, unquote(tag), :awaiting_activate}
        )
      end
    end

    test "an unknown message type before the first activation is a protocol error", ctx do
      {source, peer} = bring_up!(ctx)
      peer = Peer.send_message!(peer, "future/thing", %{})

      assert_protocol_close!(
        peer,
        source,
        {:unexpected_message, "future/thing", :awaiting_activate}
      )
    end

    test "an unknown message type before server/hello is a protocol error", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!()
      peer = Peer.send_message!(peer, "future/thing", %{})

      assert_protocol_close!(
        peer,
        source,
        {:unexpected_message, "future/thing", :awaiting_server_hello}
      )
    end

    test "an unknown binary type before the first activation is a protocol error", ctx do
      {source, peer} = bring_up!(ctx)
      peer = Peer.send_plaintext!(peer, <<200, 1, 2, 3>>)

      assert_protocol_close!(peer, source, {:unexpected_binary, 200, :awaiting_activate})
    end

    test "source audio from the server before the first activation is a protocol error", ctx do
      {source, peer} = bring_up!(ctx)
      peer = Peer.send_plaintext!(peer, Wire.encode_audio_frame(1, <<0, 0>>))

      assert_protocol_close!(
        peer,
        source,
        {:unexpected_binary, :source_audio, :awaiting_activate}
      )
    end

    test "source audio from the server after the first activation is a protocol error", ctx do
      {source, peer} = activated_idle!(ctx)
      peer = Peer.send_plaintext!(peer, Wire.encode_audio_frame(1, <<0, 0>>))

      assert_protocol_close!(
        peer,
        source,
        {:unexpected_binary, :source_audio, :awaiting_activate}
      )
    end

    @tag :python3
    test "source audio from the server while streaming is a protocol error", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx,
          capture_opts: [arecord_path: arecord],
          time_reply_timeout_ms: @no_reply_timeout
        )

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> connect_available!(psk: psk) |> Peer.command!("start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000

      peer = Peer.send_plaintext!(peer, Wire.encode_audio_frame(1, <<0, 0>>))

      assert_protocol_close!(peer, source, {:unexpected_binary, :source_audio, :streaming})
    end

    # Player audio (4), artwork (8), the source block's reserved 13, and
    # visualizer data (16) flow server-to-client for roles this client does
    # not hold, so it does not implement them.
    test "binary types the client does not implement are ignored after activation", ctx do
      {source, peer} = activated_idle!(ctx)

      peer =
        Enum.reduce([4, 8, 13, 16], peer, fn type, peer ->
          Peer.send_plaintext!(peer, <<type, 1, 2, 3, 4, 5, 6, 7, 8, 9>>)
        end)

      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :awaiting_activate
    end

    test "unknown message and binary types after the first activation are ignored", ctx do
      {source, peer} = activated_idle!(ctx)

      _peer =
        peer
        |> Peer.send_message!("future/thing", %{"x" => 1})
        |> Peer.send_plaintext!(<<200, 1, 2, 3>>)
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!(["client/time"])

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :awaiting_activate
    end

    test "hello, activate, then ordinary server messages keep the connection up", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      assert_receive {:source_event, @key, :activated}, 2_000

      peer =
        peer
        |> Peer.send_message!("group/update", group_update(@group_id))
        |> Peer.set_activities!(["playback"])
        |> Peer.send_json!(Wire.encode_server_command())
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :ready
      # A receive that only times out is not a close.
      refute Peer.closed?(peer, 50)
    end
  end

  # `messaging.md` `group/update`: a core message every client handles, whose
  # `group_id` MUST be 43 base64url characters or the client closes.
  describe "group/update" do
    test "a valid one is accepted and changes nothing", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)

      _peer =
        peer
        |> Peer.send_message!("group/update", group_update(@group_id))
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :ready
    end

    test "a group_id that is not 43 base64url characters closes the connection", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      uuid = "550e8400-e29b-41d4-a716-446655440000"
      peer = Peer.send_message!(peer, "group/update", group_update(uuid))

      assert_protocol_close!(peer, source, {:invalid_field, "group_id"})
    end

    @tag :python3
    test "is accepted while streaming", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx,
          capture_opts: [arecord_path: arecord],
          time_reply_timeout_ms: @no_reply_timeout
        )

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk) |> Peer.command!("start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000

      _peer =
        peer
        |> Peer.send_message!("group/update", group_update(@group_id))
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :streaming
    end

    test "is validated and otherwise ignored while degraded", ctx do
      psk = pair!(ctx)

      {source, port} =
        start_source!(ctx,
          capture_opts: [arecord_path: "/tmp/definitely-not-arecord"],
          time_reply_timeout_ms: @no_reply_timeout
        )

      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk) |> Peer.command!("start")
      {_decline, peer} = Peer.await_json!(peer, "client-stream/end")
      assert_receive {:source_event, @key, {:capture_missing, _path}}, 2_000
      assert Source.status(source) == :degraded

      peer =
        peer
        |> Peer.send_message!("group/update", group_update(@group_id))
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, {:error, _}}
      assert Source.status(source) == :degraded

      peer = Peer.send_message!(peer, "group/update", group_update(""))
      assert_protocol_close!(peer, source, {:invalid_field, "group_id"})
    end

    test "is validated even when no role is active", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = port |> Peer.connect!(psk: psk) |> Peer.handshake!() |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = Peer.activate!(peer, roles: [], activities: [])
      long_name = String.duplicate("a", 65)

      peer =
        Peer.send_message!(peer, "group/update", %{
          group_update(@group_id)
          | "group_name" => long_name
        })

      assert_protocol_close!(peer, source, {:out_of_range, "group_name"})
    end
  end

  # `connection.md` "Multiple servers": a provisional connection that has not
  # sent `server/activate` within 30 seconds is dropped. The tests deliver the
  # armed timer's message themselves rather than wait for it.
  describe "bring-up timeout" do
    test "is armed for 30 s from the accept", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      _peer = Peer.connect!(port, psk: psk)
      assert_receive {:source_event, @key, :connected}, 2_000
      %{conn: %{bring_up: {timer, _gen}}} = :sys.get_state(source)
      left = Process.read_timer(timer)
      assert left > 29_000 and left <= 30_000
    end

    test "drops a connection without an error and goes back to listening", ctx do
      {source, peer} = bring_up!(ctx)
      %{conn: %{bring_up: {_timer, gen}}} = :sys.get_state(source)

      log =
        capture_log(fn ->
          send(source, {:bring_up_timeout, gen})
          assert_receive {:source_event, @key, :disconnected}, 2_000
        end)

      refute log =~ "connection failed"
      refute_received {:source_event, @key, {:error, _}}
      assert Peer.closed?(peer, 2_000)
      assert Source.status(source) == :listening
      assert %{conn: %{bring_up: nil}} = :sys.get_state(source)

      # The listener takes the server's redial.
      port = Source.port(source)
      _peer = Peer.connect!(port)
      assert_receive {:source_event, @key, :connected}, 2_000
    end

    test "the first server/activate disarms it", ctx do
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port, psk: psk)
      assert_receive {:source_event, @key, :connected}, 2_000
      %{conn: %{bring_up: {timer, gen}}} = :sys.get_state(source)

      peer = Peer.handshake!(peer) |> Peer.hello!()
      {_hello, peer} = Peer.await_json!(peer, "client/hello")
      peer = peer |> Peer.activate!(roles: [], activities: []) |> Peer.barrier!(source)

      assert %{conn: %{bring_up: nil, activated: true}} = :sys.get_state(source)
      assert Process.read_timer(timer) == false

      # The timer's message, had it already been queued, is now stale.
      send(source, {:bring_up_timeout, gen})
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :awaiting_activate
    end

    test "teardown cancels it", ctx do
      {source, peer} = bring_up!(ctx)
      %{conn: %{bring_up: {timer, _gen}}} = :sys.get_state(source)

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      assert %{conn: %{bring_up: nil}} = :sys.get_state(source)
      assert Process.read_timer(timer) == false
    end

    test "a timeout left over from an earlier connection is ignored", ctx do
      {source, peer} = bring_up!(ctx)
      %{conn: %{bring_up: {_timer, old_gen}}} = :sys.get_state(source)

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      psk = peer.psk
      peer = source |> Source.port() |> Peer.connect!(psk: psk) |> Peer.handshake!()
      %{conn: %{bring_up: {_timer, gen} = armed}} = :sys.get_state(source)
      assert gen != old_gen

      send(source, {:bring_up_timeout, old_gen})
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
      assert %{fsm: :awaiting_server_hello, conn: %{bring_up: ^armed}} = :sys.get_state(source)
    end

    # The client may send nothing but `client/goodbye` before the first
    # `server/activate`, so a challenger cannot make the source probe a
    # provisional incumbent; the incumbent's activation proves it alive and
    # drops the challenger, as any inbound frame does.
    test "a challenger before the first activation sends no liveness probe", ctx do
      {source, peer} = bring_up!(ctx, incumbent_probe_ms: @no_reply_timeout)
      %{conn: %{bring_up: armed}} = :sys.get_state(source)

      challenger = open_challenger!(source)
      ref = Process.monitor(challenger)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      assert %{
               parked_socket: ^challenger,
               liveness_timer: nil,
               time_sync: %{burst: nil},
               conn: %{activated: false, bring_up: ^armed}
             } = :sys.get_state(source)

      _peer =
        peer
        |> Peer.activate!(roles: [], activities: [])
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!(["client/time"])

      assert_receive {:DOWN, ^ref, :process, ^challenger, _reason}, 2_000
      refute_received {:source_event, @key, :disconnected}
      refute_received {:source_event, @key, {:error, _}}

      assert %{parked_socket: nil, liveness_timer: nil, conn: %{activated: true}} =
               :sys.get_state(source)
    end

    # A challenger parked behind a provisional incumbent is not adopted, so it
    # gets no timer of its own: the incumbent's stays armed, and when it fires
    # the challenger takes the slot as a fresh connection.
    test "a parked challenger arms no timer and is promoted when it fires", ctx do
      {source, peer} = bring_up!(ctx, incumbent_probe_ms: @no_reply_timeout)
      assert_receive {:source_event, @key, :connected}, 2_000
      %{conn: %{bring_up: {_timer, gen} = armed}} = :sys.get_state(source)

      challenger =
        source
        |> Source.port()
        |> Peer.connect!(psk: peer.psk)
        |> Peer.barrier!(source, answer_time: false)
        |> Peer.assert_no_stray!()

      assert %{parked_socket: parked, liveness_timer: nil, conn: %{bring_up: ^armed}} =
               :sys.get_state(source)

      assert is_pid(parked)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      send(source, {:bring_up_timeout, gen})
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000
      refute_received {:source_event, @key, {:error, _}}

      # Never activated, so it is closed without a message.
      assert {[], {1000, _reason}, _peer} = Peer.await_close!(peer)

      assert %{socket: ^parked, parked_socket: nil, conn: %{bring_up: {_timer2, new_gen}}} =
               :sys.get_state(source)

      assert new_gen != gen

      challenger = challenger |> Peer.handshake!() |> Peer.hello!()
      {_hello, _challenger} = Peer.await_json!(challenger, "client/hello")
      assert Source.status(source) == :awaiting_activate
    end
  end

  describe "hostile peer" do
    test "garbage ciphertext in transport mode drops the connection", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port)
      peer = Peer.handshake!(peer)

      # A binary frame that isn't a valid Noise transport message.
      _peer = Peer.send_raw_binary!(peer, :crypto.strong_rand_bytes(64))

      assert_receive {:source_event, @key, {:error, _reason}}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening
    end

    test "an oversized websocket frame is rejected at the listener before decrypt", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = Peer.connect!(port)
      peer = Peer.handshake!(peer)

      # One WS binary frame carries exactly one Noise transport message
      # (≤ 65_535 bytes), so a larger frame can never be legitimate. Cowboy
      # rejects it at the WS layer via `max_frame_size` BEFORE any reassembly
      # or decrypt work, so the connection drops with no protocol `{:error}`
      # reaching the FSM (an uncapped default would let it through to Noise).
      _peer = Peer.send_raw_binary!(peer, :crypto.strong_rand_bytes(70_000))

      assert_receive {:source_event, @key, :disconnected}, 2_000
      refute_received {:source_event, @key, {:error, _}}
      assert Source.status(source) == :listening
    end

    test "an out-of-order server/hello before the handshake is a protocol error", ctx do
      {source, port} = start_source!(ctx)
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      # A text frame where the client is still waiting for server/init.
      peer = Peer.connect!(port)
      {_client_init, peer} = Peer.expect_client_init!(peer)
      _peer = Peer.send_text!(peer, ~s({"type":"server/hello","payload":{}}))

      assert_receive {:source_event, @key, {:error, _reason}}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening
    end
  end

  describe "capture exit reports" do
    @describetag :python3

    test "the current capture's exit ends the stream and reports its status", ctx do
      arecord = write_fake_arecord!(count: 3, exit_code: 3)
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)

      {peer, log} =
        with_log(fn ->
          peer = Peer.command!(peer, "start")
          {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
          assert_receive {:source_event, @key, :streaming}, 2_000
          assert_receive {:source_event, @key, {:error, {:capture_exit, 3}}}, 2_000
          assert_receive {:source_event, @key, :stopped}, 2_000
          peer
        end)

      assert log =~ "capture exited with status 3"
      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()

      assert %{fsm: :ready, capture: nil, stopping_capture: nil} = :sys.get_state(source)
    end

    # The capture is replaced across the stop/start (with sensing on it is kept).
    @tag sensing_off_only: true
    test "an exit report from a replaced or unknown capture leaves the stream open", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      cap1 = :sys.get_state(source).capture
      mon = Process.monitor(cap1)

      peer = Peer.command!(peer, "stop")
      {_end, peer} = Peer.await_json!(peer, "client-stream/end")
      assert_receive {:source_event, @key, :stopped}, 2_000
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      assert_receive {:DOWN, ^mon, :process, ^cap1, _}, 2_000

      cap2 = :sys.get_state(source).capture
      assert is_pid(cap2) and cap2 != cap1

      stranger = spawn(fn -> :ok end)
      send(source, {:capture_exit, cap1, 0})
      send(source, {:capture_exit, stranger, 1})
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, {:error, {:capture_exit, _}}}
      refute_received {:source_event, @key, :stopped}
      assert %{fsm: :streaming, capture: ^cap2} = :sys.get_state(source)

      # Audio read after the reports were handled: the stream is still live.
      {_ts, payload, _peer} = Peer.await_audio!(peer)
      assert byte_size(payload) == @frame_bytes
    end
  end

  describe "capture crash" do
    @describetag :python3

    test "a capture crash mid-stream ends the stream but keeps the connection", ctx do
      arecord = write_fake_arecord!()
      psk = pair!(ctx)
      {source, port} = start_source!(ctx, capture_opts: [arecord_path: arecord])
      assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

      peer = connect_available!(port, psk: psk)
      peer = Peer.command!(peer, "start")
      {_stream, peer} = Peer.await_json!(peer, "client-stream/start")
      assert_receive {:source_event, @key, :streaming}, 2_000
      {_ts, _payload, _peer} = Peer.await_audio!(peer)

      # Kill the capture process out from under the FSM.
      capture = :sys.get_state(source).capture
      assert is_pid(capture)

      log =
        capture_log(fn ->
          Process.exit(capture, :kill)
          assert_receive {:source_event, @key, {:error, {:capture_crashed, :killed}}}, 2_000
          assert_receive {:source_event, @key, :stopped}, 2_000
        end)

      assert log =~ "capture crashed (:killed)"
      assert Source.status(source) == :ready
    end
  end
end
