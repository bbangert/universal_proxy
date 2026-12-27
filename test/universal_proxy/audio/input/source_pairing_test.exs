defmodule UniversalProxy.Audio.Input.SourcePairingTest do
  # async: false for the same reason as `Audio.Input.SourceTest` — the DETS
  # table name must be an atom, so one constant atom is reused rather than
  # growing the atom table per test.
  # Every test runs with line sensing off and again on (the product default);
  # see `LineSenseFixture`.
  use ExUnit.Case, async: false, parameterize: UniversalProxy.LineSenseFixture.parameters()

  import ExUnit.CaptureLog

  alias UniversalProxy.Audio.Input.Source
  alias UniversalProxy.Audio.Input.Store
  alias UniversalProxy.LineSenseFixture
  alias UniversalProxy.Sendspin.Noise
  alias UniversalProxy.Sendspin.Pairing
  alias UniversalProxy.SendspinSourcePeer, as: Peer

  @table :audio_input_source_pairing_test
  @key {"USB Capture Card", 0x1D6B, 0x0105}

  # The `pairing` objects a server sends alongside the `pairing` activity.
  @pairing_params %{"method" => "dynamic_pairing_code", "format" => "digits"}
  @psk_pairing_params %{"method" => "pairing_psk"}

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "audio_input_source_pairing_test_#{System.unique_integer([:positive])}.dets"
      )

    on_exit(fn -> File.rm(path) end)

    store =
      start_supervised!(
        {UniversalProxy.Audio.Input.Store, name: nil, table: @table, dets_path: path}
      )

    {:ok, store: store}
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
      |> Keyword.put_new(:time_burst_ms, 20)
      # A later attempt on one connection opens at once instead of after the
      # production backoff, so no test races that timer; one test sets it back.
      |> Keyword.put_new(:pairing_backoff_ms, 0)
      |> LineSenseFixture.source_opts(ctx)

    pid = start_supervised!({Source, opts})
    port = Source.port(pid)
    assert_receive {:source_event, @key, {:listener_bound, ^port}}, 2_000

    {pid, port}
  end

  # A `client/time` reply wait no test run outlasts.
  @no_reply_timeout 60_000

  # Connect and get as far as `client/hello`.
  defp connect_hello!(port, opts \\ []) do
    peer = port |> Peer.connect!(opts) |> Peer.handshake!() |> Peer.hello!()
    {hello, peer} = Peer.await_json!(peer, "client/hello")
    {hello, peer}
  end

  # Activate with `source@v1` withheld and the pairing activity granted, then
  # answer the `client/pair-init` that follows. Assumes the operator consent
  # window is already open (`Source.allow_pairing/1`).
  defp offer_pairing!(peer) do
    peer =
      Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

    assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
    assert_receive {:source_event, @key, :pairing_started}, 2_000

    Peer.await_pair_init!(peer)
  end

  # A stand-in socket process for a challenger: it reports every message the
  # source sends it, so a test sees exactly what (if anything) it was told.
  defp open_challenger!(source) do
    test = self()
    challenger = spawn(fn -> forward_to(test) end)
    on_exit(fn -> Process.exit(challenger, :kill) end)
    send(source, {:sendspin_ws_open, challenger})
    _ = :sys.get_state(source)
    challenger
  end

  defp forward_to(test) do
    receive do
      message ->
        send(test, {:challenger, self(), message})
        forward_to(test)
    end
  end

  # Everything the stand-in `challenger` was sent, in order, once the source
  # has handled every message before this call. The stand-in relays a probe of
  # ours behind the source's messages, so its echo marks the end.
  defp drain_challenger!(source, challenger) do
    _ = :sys.get_state(source)
    ref = make_ref()
    send(challenger, {:drained, ref})
    collect_challenger(challenger, ref, [])
  end

  defp collect_challenger(challenger, ref, acc) do
    receive do
      {:challenger, ^challenger, {:drained, ^ref}} -> Enum.reverse(acc)
      {:challenger, ^challenger, message} -> collect_challenger(challenger, ref, [message | acc])
    after
      2_000 -> flunk("the challenger stand-in did not relay its probe")
    end
  end

  defp pair_abort_reasons(frames) do
    for {:json, "pair/abort", %{"reason" => reason}} <- frames, do: reason
  end

  defp time?(frame), do: match?({:json, "client/time", _payload}, frame)
  defp pending?(frame), do: match?({:json, "client/pair-pending", _payload}, frame)

  defp await_pin! do
    assert_receive {:source_event, @key, {:pairing_pin, pin}}, 2_000
    assert pin =~ ~r/\A[0-9]{6}\z/
    pin
  end

  # After the in-band re-handshake the server's next message is server/activate
  # (no hellos are replayed); activate source@v1 and report the initial state.
  defp activate_ready!(peer, source) do
    peer = Peer.activate!(peer)
    assert_receive {:source_event, @key, :activated}, 2_000
    {initial, peer} = Peer.await_client_state!(peer)
    assert initial == %{"available" => true, "source" => %{"signal" => "present"}}
    assert Source.status(source) == :ready

    # Exactly one: the activation adds the role once.
    {stray, peer} = peer |> Peer.barrier!(source) |> Peer.take_stray()
    refute Enum.any?(stray, &match?({:json, "client/state", _}, &1))
    peer
  end

  # The keypair record exists from the first `client/init`, so "not paired"
  # means the pairing fields are still blank rather than no record at all.
  defp refute_paired!(store) do
    assert {:ok, config} = Store.get_config(store, @key)
    assert config.pairings == []
  end

  defp records(store) do
    {:ok, config} = Store.get_config(store, @key)
    config.pairings
  end

  defp other_server_id, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  # A different PIN of the same length — what a mistyped digit produces.
  defp mistype(pin) do
    <<first::binary-size(1), rest::binary>> = pin
    wrong = first |> String.to_integer() |> Kernel.+(1) |> rem(10) |> Integer.to_string()
    wrong <> rest
  end

  describe "pairing consent gate" do
    test "a pairing offer without consent HOLDS the offer instead of aborting", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      refute_receive {:source_event, @key, :pairing_started}, 300

      # We neither open an attempt nor send `pair/abort`: the offer is held for
      # the operator — the server is told so with `client/pair-pending` — and the
      # `client/time` keepalive keeps the connection up.
      {pending, peer} = Peer.await_json!(peer, "client/pair-pending")
      assert pending["pairing_index"] == 1
      assert pending["message"] =~ "Allow pairing"
      peer = Peer.serve_time!(peer, 2)
      refute Enum.any?(peer.messages, &match?({:json, "pair/abort", _}, &1))

      assert Source.status(source) == :pairing_required
      refute_paired!(ctx.store)
    end

    test "opening the consent window drives the held offer straight to pairing", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000

      # No abort was sent while holding; operator consent now acts on the offer
      # the source is already holding.
      peer = Peer.serve_time!(peer, 1)
      refute Enum.any?(peer.messages, &match?({:json, "pair/abort", _}, &1))

      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {index, _peer} = Peer.await_pair_init!(peer)
      assert index == 1
    end

    test "a held offer that never gets consent aborts on the consent-wait timeout", ctx do
      # Tiny consent window so the wait elapses in the test.
      {source, port} = start_source!(ctx, pairing_window_ms: 40)
      {_hello, peer} = connect_hello!(port)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000

      # The operator never consents: the consent-wait timeout fires, we abort the
      # held offer and fall back to connected-idle.
      {reason, _peer} = Peer.await_pair_abort!(peer)
      assert reason == "user_cancelled"
      assert_receive {:source_event, @key, :pairing_declined}, 2_000
      assert Source.status(source) == :awaiting_activate
      refute_paired!(ctx.store)
    end

    test "a peer abort during a HELD offer tears the hold down; later consent can't resurrect it",
         ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)

      # Offer held without consent: :pairing_required, no attempt open.
      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000

      # MA withdraws the offer while we are still holding it for the operator.
      peer = Peer.abort_pairing!(peer, "user_cancelled")

      # The hold is torn down (not left live): back to connected-idle with the
      # offer params forgotten, and the UI drops its "Allow pairing" affordance.
      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      assert_receive {:source_event, @key, :pairing_left}, 2_000
      assert Source.status(source) == :awaiting_activate

      # A LATER operator "Allow pairing" must NOT drive `client/pair-init` for the
      # offer MA already withdrew: nothing pairs and no pair-init is emitted.
      :ok = Source.allow_pairing(source)
      refute_receive {:source_event, @key, :pairing_started}, 300
      peer = Peer.serve_time!(peer, 1)
      refute Enum.any?(peer.messages, &match?({:json, "client/pair-init", _}, &1))
      refute_paired!(ctx.store)
    end

    test "held pairing offers are bounded across reconnects (budget survives teardown)", ctx do
      # A large consent window so a genuinely-held offer never self-declines
      # quickly: only exhausting the hold budget produces an immediate decline.
      {source, port} = start_source!(ctx, pairing_window_ms: 5_000)

      # Burn the whole hold budget, each hold on a FRESH connection. A
      # per-connection counter zeroed at teardown would never trip here.
      Enum.each(1..3, fn _i ->
        {_hello, peer} = connect_hello!(port)

        peer =
          Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

        assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
        # HELD, not declined: the prompt stays up (no immediate decline).
        refute_receive {:source_event, @key, :pairing_declined}, 200

        :ok = Peer.close!(peer)
        assert_receive {:source_event, @key, :disconnected}, 2_000
      end)

      # The next held offer, again on a fresh connection, exceeds the budget and
      # is declined outright instead of re-arming the prompt — proving the budget
      # was NOT zeroed by the intervening teardowns.
      {_hello, peer} = connect_hello!(port)
      _peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      assert_receive {:source_event, @key, :pairing_declined}, 1_000
      assert Source.status(source) == :awaiting_activate
      refute_paired!(ctx.store)
    end

    test "a consented code pairing adds a record beside another server's", ctx do
      {source, port} = start_source!(ctx)
      other = other_server_id()
      :ok = Store.save_pairing(ctx.store, @key, %{psk: Pairing.generate_psk(), server_id: other})

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000

      ids = ctx.store |> records() |> Enum.map(& &1.server_id) |> Enum.sort()
      assert ids == Enum.sort([other, Peer.default_server_id()])
      assert Enum.any?(records(ctx.store), &(&1.psk == psk))
    end

    test "re-pairing the same server by code replaces its record", ctx do
      {source, port} = start_source!(ctx)
      old = Pairing.generate_psk()
      :ok = Store.save_pairing(ctx.store, @key, %{psk: old, server_id: Peer.default_server_id()})

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000

      assert [%{psk: ^psk}] = records(ctx.store)
    end

    test "pairing attempts are capped at three per connection", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)

      # Three failed attempts, indices 1..3. The window survives a failed
      # attempt, so one consent covers all three.
      peer =
        Enum.reduce(1..3, peer, fn expected_index, peer ->
          {index, peer} = offer_pairing!(peer)
          assert index == expected_index

          _pin = await_pin!()
          peer = Peer.abort_pairing!(peer, "user_cancelled")

          assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                         2_000

          peer
        end)

      # The fourth offer exceeds the cap: the client closes the connection.
      _peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:error, :pairing_attempts_exhausted}}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening
    end
  end

  describe "PIN pairing" do
    test "pairs, persists the PSK, re-handshakes at trust user and reaches :ready", ctx do
      {source, port} = start_source!(ctx)

      {_hello, peer} = connect_hello!(port)
      assert :sys.get_state(source).trust == :none

      :ok = Source.allow_pairing(source)
      {index, peer} = offer_pairing!(peer)
      assert index == 1

      # We derive and display the code; the operator types it into MA.
      pin = await_pin!()

      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, peer} = Peer.serve_pair_finalize!(peer)

      assert_receive {:source_event, @key, :paired}, 2_000

      # The server unwrapped exactly the PSK we minted, and it is persisted.
      assert [record] = records(ctx.store)
      assert record.psk == psk
      assert record.psk_id == Pairing.psk_id_for(psk)
      assert record.server_id == peer.server_id
      assert %DateTime{} = record.paired_at

      assert Source.status(source) == :awaiting_rehandshake

      # The server re-runs the handshake in band under the new PSK; its next
      # message is a fresh server/activate, now at trust user.
      peer = peer |> Peer.rehandshake!(psk) |> Peer.barrier!(source)
      assert %{trust: :user, psk_category: :long_term} = :sys.get_state(source)
      _peer = activate_ready!(peer, source)
    end

    # The bring-up timer only covers the time to the first `server/activate`,
    # which the pairing offer is: a slow PIN entry after it is not cut off.
    test "the bring-up timer does not cut off a PIN pairing", ctx do
      {source, port} = start_source!(ctx)

      {_hello, peer} = connect_hello!(port)
      %{conn: %{bring_up: {timer, gen}}} = :sys.get_state(source)

      :ok = Source.allow_pairing(source)
      {_index, peer} = offer_pairing!(peer)
      assert %{conn: %{bring_up: nil, activated: true}} = :sys.get_state(source)
      assert Process.read_timer(timer) == false
      pin = await_pin!()

      # The timeout lands while the operator is still reading the code.
      send(source, {:bring_up_timeout, gen})
      _ = :sys.get_state(source)
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :pairing_required

      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000

      peer = Peer.rehandshake!(peer, psk)
      _peer = activate_ready!(peer, source)
      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}
    end

    test "no client/time is emitted during the active pairing exchange", ctx do
      # A fast keepalive cadence, so a tick would certainly fire mid-exchange if
      # it were not suppressed. `serve_pair_auth!`/`serve_pair_finalize!` are
      # strict: they flunk on any frame interleaved with the exchange, so a
      # completed pairing is proof that only pairing frames flowed.
      {source, port} = start_source!(ctx, time_burst_ms: 10)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      # Snapshot the answered-`client/time` count: `submit_pin!` onward is strict,
      # so this must not move. A second signal to the strict-helper flunk, closing
      # a small CI-load window where a stray tick could slip in unnoticed.
      time_exchanges_before = peer.time_exchanges

      # Keepalive ticks land while the attempt is live (delivered directly, as
      # the timer would). Without the fix a `client/time` would land between
      # `client/pair-init` and `client/pair-auth` — the exact interleave that
      # made real MA raise "malformed message awaiting ClientPairAuthMessage".
      for _tick <- 1..3, do: send(source, :time_tick)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, peer} = Peer.serve_pair_finalize!(peer)

      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^psk}] = records(ctx.store)
      assert Source.status(source) == :awaiting_rehandshake
      assert peer.time_exchanges == time_exchanges_before
    end

    test "a reply timeout during the exchange drops the burst without backoff", ctx do
      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      {_hello, peer} = connect_hello!(port)
      # Idle-activated, the burst's first client/time goes unanswered.
      peer = Peer.activate!(peer, roles: [], activities: [])
      {pending, peer} = Peer.await_unanswered_time!(peer)

      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      send(source, {:time_reply_timeout, pending["client_transmitted"]})
      sync = :sys.get_state(source).time_sync
      assert sync.burst == nil
      assert sync.retry_ms == @no_reply_timeout
      # The loop re-arms one interval out, as a tick during the exchange does.
      left = Process.read_timer(sync.timer)
      assert is_integer(left) and left > 300_000

      # Strict from here: any client/time interleaved with the exchange flunks.
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {_psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
    end

    test "a reply during the exchange drops the burst instead of sending on", ctx do
      {source, port} =
        start_source!(ctx, time_burst_ms: 600_000, time_reply_timeout_ms: @no_reply_timeout)

      {_hello, peer} = connect_hello!(port)
      # Idle-activated, the burst's first client/time goes unanswered.
      peer = Peer.activate!(peer, roles: [], activities: [])
      {pending, peer} = Peer.await_unanswered_time!(peer)

      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      peer =
        peer
        |> Peer.answer_time!(pending)
        |> Peer.barrier!(source, answer_time: false)
        |> Peer.assert_no_stray!()

      sync = :sys.get_state(source).time_sync
      assert sync.burst == nil
      assert sync.retry_ms == @no_reply_timeout
      left = Process.read_timer(sync.timer)
      assert is_integer(left) and left > 300_000

      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {_psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
    end

    test "no client/time is emitted during the re-handshake window", ctx do
      # A fast keepalive cadence so a tick would certainly fire inside the
      # :awaiting_rehandshake window if it were not suppressed. `rehandshake!` is
      # strict — it flunks on any frame interleaved with the in-band re-handshake
      # — so a completed re-handshake is proof only handshake frames flowed.
      {source, port} = start_source!(ctx, time_burst_ms: 10)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert Source.status(source) == :awaiting_rehandshake

      # Keepalive ticks land inside the window before the re-handshake
      # (delivered directly, as a tick queued when the loop was cancelled
      # would be): none may emit `client/time`.
      for _tick <- 1..3, do: send(source, :time_tick)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      time_exchanges_before = peer.time_exchanges
      peer = Peer.rehandshake!(peer, psk)
      assert peer.time_exchanges == time_exchanges_before

      # Nor between message 2 and the server/activate that follows it: the
      # client may send nothing but the handshake until that activation.
      peer = Peer.refute_frames!(peer, 100)

      # The connection is healthy afterward, at trust user.
      _peer = activate_ready!(peer, source)
    end

    test "client/time keepalive resumes after an aborted pairing attempt", ctx do
      {source, port} = start_source!(ctx, time_burst_ms: 20)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)

      # Abort the live attempt from the server side: the source returns to
      # :pairing_required with no attempt open, so the `client/time` loop that was
      # suppressed during the exchange must start sending again.
      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      assert Source.status(source) == :pairing_required

      # If keepalive had not resumed, `serve_time!` would block and flunk; two
      # answered exchanges prove the loop is sending once more.
      time_exchanges_before = peer.time_exchanges
      peer = Peer.serve_time!(peer, 2)
      assert peer.time_exchanges >= time_exchanges_before + 2
    end

    test "a mistyped code retries in a second round of the same attempt", ctx do
      {source, port} = start_source!(ctx)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      # The server's CPace share is built from the wrong code, so its own MCF
      # tag fails our check: we ask for another round (strict — nothing else
      # interleaves) rather than revealing nonce_B or aborting.
      peer = peer |> Peer.submit_pin!(mistype(pin)) |> Peer.serve_pair_auth!()
      peer = Peer.serve_pair_retry!(peer)

      # Same attempt, same code, shown again for the second round.
      assert ^pin = await_pin!()
      refute_received {:source_event, @key, {:pairing_failed, _}}
      refute_paired!(ctx.store)

      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, _peer} = Peer.serve_pair_finalize!(peer)

      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^psk}] = records(ctx.store)
      assert Source.status(source) == :awaiting_rehandshake
      # A successful pairing consumes the consent window, round count and all.
      assert :sys.get_state(source).pairing_window == nil
    end

    test "an activation without pairing cancels a live attempt", ctx do
      {source, port} = start_source!(ctx)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      _peer = Peer.activate!(peer, roles: [], activities: [])

      assert_receive {:source_event, @key, {:pairing_failed, :cancelled}}, 2_000
      assert %{pairing: nil, fsm: :awaiting_activate} = :sys.get_state(source)
      refute_received {:source_event, @key, :disconnected}
    end

    test "a pair/abort from the server ends the attempt without dropping the connection",
         ctx do
      {source, port} = start_source!(ctx)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)

      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :pairing_required
      refute_paired!(ctx.store)

      # The connection is still usable: another offer starts a fresh attempt.
      {2, _peer} = offer_pairing!(peer)
      assert await_pin!()
    end

    test "an attempt that outlives its window aborts with attempt_timeout", ctx do
      {source, port} = start_source!(ctx, pairing_timeout_ms: 50)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {_payload, peer} = Peer.await_json!(peer, "client/pair-init")

      # The server never answers; the client's own 120 s attempt timeout
      # (50 ms here) is what ends the attempt.
      {reason, _peer} = Peer.await_pair_abort!(peer)
      assert reason == "attempt_timeout"

      assert_receive {:source_event, @key, {:pairing_failed, :attempt_timeout}}, 2_000
      assert Source.status(source) == :pairing_required
    end

    test "a disconnect mid-attempt returns cleanly to :listening", ctx do
      {source, port} = start_source!(ctx)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)

      :ok = Peer.close!(peer)

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening
      refute_paired!(ctx.store)

      # No orphaned attempt: the pairing window timer must not fire a
      # pairing_failed event at a connection that no longer exists.
      refute_receive {:source_event, @key, {:pairing_failed, _reason}}, 200

      # And the listener still accepts a fresh connection.
      {_hello, _peer} = connect_hello!(port)
      assert_receive {:source_event, @key, :connected}, 2_000
    end

    test "a challenger parked mid-pairing does not promote past a slow human PIN entry",
         ctx do
      # A short liveness-probe window so the "slow human" gap below decisively
      # exceeds it: if the probe ran during pairing it would fire and promote.
      {source, port} = start_source!(ctx, incumbent_probe_ms: 100)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      # Real MA opens several concurrent connections during interactive PIN
      # pairing. This one arrives mid-exchange: the pairing incumbent (still
      # trust `none`) must NOT be torn down for it — the challenger is parked.
      challenger = Peer.connect!(port)
      assert Source.status(source) == :pairing_required

      # The operator takes their time reading and typing the PIN — the exchange
      # is legitimately silent for far longer than the probe window. Without the
      # fix (an armed liveness probe) this silence would fire the 100 ms timeout,
      # promote the challenger, and tear the live pairing down. It must not.
      refute_receive {:source_event, @key, :disconnected}, 400
      assert Source.status(source) == :pairing_required

      # The operator finally submits: the exchange resumes and completes. The
      # incumbent's first pairing frame proves it alive, dropping the challenger.
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert Peer.closed?(challenger, 2_000)
      assert Source.status(source) == :awaiting_rehandshake

      # The re-handshake completes at trust user and the source reaches :ready.
      peer = Peer.rehandshake!(peer, psk)
      _peer = activate_ready!(peer, source)
    end

    test "a challenger during the consent-hold replaces the un-consented held offer", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      assert_receive {:source_event, @key, :connected}, 2_000

      # A pairing offer with no consent window open: held in :pairing_required,
      # still trust `none`. The operator has consented to nothing, so this hold
      # carries no state worth protecting.
      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000

      # A concurrent MA connection arrives while the offer is merely held. Unlike a
      # consented, live pairing exchange, the un-consented hold is REPLACED by the
      # challenger (un-authenticated self-heal) rather than parked — an unpaired
      # peer must not be able to squat the single connection slot and block legit
      # MA from pairing.
      challenger = Peer.connect!(port)

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000

      # A displaced pairing connection hears `pair/abort` `concurrent_attempt`
      # once, as the last frame before the close (`connection.md` "Multiple
      # servers").
      {frames, {1000, _reason}, _peer} = Peer.await_close!(peer)

      assert List.last(frames) ==
               {:json, "pair/abort", %{"reason" => "concurrent_attempt", "pairing_index" => 1}}

      assert pair_abort_reasons(frames) == ["concurrent_attempt"]
      assert Enum.all?(Enum.drop(frames, -1), &(time?(&1) or pending?(&1)))

      # The promoted challenger is a live connection that hears nothing meant for
      # the displaced one: client/init flows, it completes a fresh handshake and
      # can be offered pairing itself.
      challenger = challenger |> Peer.handshake!() |> Peer.hello!()
      {_hello, challenger} = Peer.await_json!(challenger, "client/hello")

      _challenger =
        challenger |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      assert Source.status(source) == :awaiting_activate

      # One disconnect, and no pairing failure: nothing was attempted.
      refute_received {:source_event, @key, :disconnected}
      refute_received {:source_event, @key, {:pairing_failed, _reason}}
      refute_received {:source_event, @key, {:pairing_pin, _pin}}
    end

    test "a dead pairing incumbent yields to a challenger once the attempt times out", ctx do
      # Every timer is delivered by hand, so the path taken never depends on
      # how long a connect takes.
      {source, port} =
        start_source!(ctx,
          pairing_timeout_ms: @no_reply_timeout,
          incumbent_probe_ms: @no_reply_timeout,
          time_reply_timeout_ms: @no_reply_timeout
        )

      {_hello, peer} = connect_hello!(port)
      assert_receive {:source_event, @key, :connected}, 2_000
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      # The pairing incumbent goes silent mid-exchange (half-open TCP: the MA
      # container restarted). A concurrent connection is parked WITHOUT arming the
      # promote-on-silence probe, so it does not tear the (possibly live) exchange
      # down.
      challenger =
        port
        |> Peer.connect!()
        |> Peer.barrier!(source, answer_time: false)
        |> Peer.assert_no_stray!()

      assert %{parked_socket: parked, liveness_timer: nil, pairing_timer_gen: attempt_gen} =
               :sys.get_state(source)

      assert is_pid(parked)

      # Only once the attempt itself times out, leaving a held offer after our
      # own abort, is the still-parked challenger's incumbent probed.
      send(source, {:pairing_timeout, attempt_gen})

      assert %{
               socket: incumbent,
               parked_socket: ^parked,
               pairing: nil,
               liveness_timer: timer,
               liveness_gen: probe_gen,
               conn: %{activated: true, pairing_discard: true, activities: activities}
             } = :sys.get_state(source)

      assert incumbent != parked
      assert :pairing in activities
      left = Process.read_timer(timer)
      assert is_integer(left) and left > 0

      # The probe goes unanswered: the challenger is promoted by the liveness
      # path, not replaced in on its own open.
      send(source, {:incumbent_liveness_timeout, probe_gen})
      assert %{socket: ^parked, parked_socket: nil, liveness_gen: nil} = :sys.get_state(source)

      assert_receive {:source_event, @key, {:pairing_failed, :attempt_timeout}}, 2_000
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000

      # The incumbent still had `pairing` in its activities: its own timeout
      # abort is followed by `concurrent_attempt` as the last frame before the
      # close. Anything else it heard is the liveness probe's `client/time`.
      {frames, {1000, _reason}, _peer} = Peer.await_close!(peer)

      assert List.last(frames) ==
               {:json, "pair/abort", %{"reason" => "concurrent_attempt", "pairing_index" => 1}}

      assert pair_abort_reasons(frames) == ["attempt_timeout", "concurrent_attempt"]
      assert frames |> Enum.reject(&time?/1) |> length() == 2

      # The promoted challenger is a live connection: it gets client/init,
      # completes a fresh handshake and hears nothing else.
      challenger = challenger |> Peer.handshake!() |> Peer.hello!()
      {_hello, challenger} = Peer.await_json!(challenger, "client/hello")

      _challenger =
        challenger |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      assert Source.status(source) == :awaiting_activate

      # One disconnect and one failure (the timeout's), none for the displacement.
      refute_received {:source_event, @key, :disconnected}
      refute_received {:source_event, @key, {:pairing_failed, _reason}}
    end

    test "a liveness timeout during a pairing attempt never displaces it", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      challenger = open_challenger!(source)

      assert %{parked_socket: ^challenger, liveness_timer: nil, liveness_gen: nil} =
               :sys.get_state(source)

      # No probe is armed during an attempt, so no timeout can match one today:
      # force a matching gen to reach the handler's own check.
      :sys.replace_state(source, &%{&1 | liveness_gen: -1})
      send(source, {:incumbent_liveness_timeout, -1})

      assert %{socket: socket, parked_socket: ^challenger, liveness_gen: nil, pairing: pairing} =
               :sys.get_state(source)

      assert is_pid(socket) and socket != challenger
      assert %Pairing{} = pairing
      assert drain_challenger!(source, challenger) == []
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      refute_received {:source_event, @key, :disconnected}

      # The attempt completes; its first frame drops the challenger.
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {_psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert drain_challenger!(source, challenger) == [{:sendspin_ws_close, :discarded}]
      refute_received {:source_event, @key, :disconnected}
    end

    test "a displaced connection without the pairing activity hears nothing", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      assert_receive {:source_event, @key, :connected}, 2_000

      # An idle Sentinel activation: trust `none`, activated, no `pairing`.
      # (Any other activity needs unpaired access at trust `none`; the trusted
      # test below covers `playback`.)
      peer = Peer.activate!(peer, roles: [], activities: [])
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      assert %{conn: %{activated: true}} = :sys.get_state(source)

      challenger = Peer.connect!(port)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000

      # Only the idle `client/time` keepalive came before the close.
      {frames, {1000, _reason}, _peer} = Peer.await_close!(peer)
      assert Enum.all?(frames, &time?/1)

      challenger = challenger |> Peer.handshake!() |> Peer.hello!()
      {_hello, challenger} = Peer.await_json!(challenger, "client/hello")

      _challenger =
        challenger |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
    end

    test "a displaced connection before its first activation hears nothing", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      assert_receive {:source_event, @key, :connected}, 2_000
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert %{conn: %{activated: false}} = :sys.get_state(source)

      challenger = Peer.connect!(port)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000

      assert {[], {1000, _reason}, _peer} = Peer.await_close!(peer)

      challenger = challenger |> Peer.handshake!() |> Peer.hello!()
      {_hello, _challenger} = Peer.await_json!(challenger, "client/hello")
    end

    test "a declined held offer displaced after our own abort hears concurrent_attempt too",
         ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      assert_receive {:source_event, @key, :connected}, 2_000

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      peer = Peer.barrier!(peer, source)

      # The consent wait expires: we abort the held offer ourselves and discard
      # the server's in-flight pairing frames until its next activation, whose
      # activities still include `pairing`.
      %{consent_wait_gen: gen} = :sys.get_state(source)
      send(source, {:consent_wait_timeout, gen})
      assert_receive {:source_event, @key, :pairing_declined}, 2_000

      assert %{fsm: :awaiting_activate, conn: %{pairing_discard: true, activities: activities}} =
               :sys.get_state(source)

      assert :pairing in activities

      # The abort is keyed on the declared activity, as aiosendspin's client
      # does; a second one for an attempt the server already ended has no
      # effect there (`pairing.md` `pair/abort`).
      _challenger = Peer.connect!(port)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000

      {frames, {1000, _reason}, _peer} = Peer.await_close!(peer)

      assert List.last(frames) ==
               {:json, "pair/abort", %{"reason" => "concurrent_attempt", "pairing_index" => 1}}

      assert pair_abort_reasons(frames) == ["user_cancelled", "concurrent_attempt"]
      assert frames |> Enum.reject(&(time?(&1) or pending?(&1))) |> length() == 2
    end

    test "a trusted incumbent that fails the liveness probe is closed without a message",
         ctx do
      {source, port} =
        start_source!(ctx,
          incumbent_probe_ms: @no_reply_timeout,
          time_reply_timeout_ms: @no_reply_timeout
        )

      psk = Pairing.generate_psk()

      :ok =
        Store.save_pairing(ctx.store, @key, %{
          psk: psk,
          psk_id: Pairing.psk_id_for(psk),
          psk_category: :long_term,
          server_id: Peer.default_server_id()
        })

      {_hello, peer} = connect_hello!(port, psk: psk)
      assert_receive {:source_event, @key, :connected}, 2_000

      peer =
        peer
        |> Peer.activate!(roles: [], activities: ["playback"])
        |> Peer.barrier!(source, answer_time: false)

      assert %{trust: :user, conn: %{activated: true, activities: [:playback]}} =
               :sys.get_state(source)

      # A trust-`user` session cannot hold the `pairing` activity (one offered
      # it is closed `unauthorized`), so displacing it sends no `pair/abort`:
      # the parked challenger is promoted only when the probe goes unanswered.
      challenger =
        port
        |> Peer.connect!()
        |> Peer.barrier!(source, answer_time: false)
        |> Peer.assert_no_stray!()

      assert %{parked_socket: parked, liveness_gen: gen} = :sys.get_state(source)
      assert is_pid(parked) and is_integer(gen)

      send(source, {:incumbent_liveness_timeout, gen})
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert_receive {:source_event, @key, :connected}, 2_000

      {frames, {1000, _reason}, _peer} = Peer.await_close!(peer)
      assert Enum.all?(frames, &time?/1)

      challenger = challenger |> Peer.handshake!() |> Peer.hello!()
      {_hello, challenger} = Peer.await_json!(challenger, "client/hello")

      _challenger =
        challenger |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()

      refute_received {:source_event, @key, :disconnected}
    end

    test "a held offer displaced between a re-handshake and its activation hears nothing",
         ctx do
      {source, port} = start_source!(ctx)
      {:ok, pairing_psk} = Store.ensure_pairing_psk(ctx.store, @key)
      {_hello, peer} = connect_hello!(port)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      {_message, peer} = Peer.await_pair_pending!(peer)
      {_earlier, peer} = Peer.take_stray(peer)

      # After Noise message 1 the client sends nothing but the handshake until
      # the next `server/activate`, so a displacement in that gap is silent even
      # though the last activation declared `pairing`. `client/time` sent before
      # message 1 is tolerated; once message 2 is in, the barrier does not
      # answer one, so any later frame would show up below.
      peer = Peer.rehandshake!(peer, pairing_psk, category: :pairing, tolerate_time: true)
      peer = Peer.barrier!(peer, source, answer_time: false)
      assert %{conn: %{rekeying: true, activities: activities}} = :sys.get_state(source)
      assert :pairing in activities

      _challenger = Peer.connect!(port)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      assert {[], {1000, _reason}, _peer} = Peer.await_close!(peer)
    end

    test "a challenger during a pairing attempt is closed without a message", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      # A challenger has no Noise session (it is parked before its handshake),
      # so nothing can carry `pair/abort` to it: it gets no frame at all, only
      # the close. A second one while the first is parked is refused the same way.
      first = open_challenger!(source)
      second = open_challenger!(source)
      assert drain_challenger!(source, second) == [{:sendspin_ws_close, :busy}]
      assert drain_challenger!(source, first) == []
      assert %{parked_socket: ^first} = :sys.get_state(source)

      # The incumbent's attempt is untouched: it hears no `concurrent_attempt`
      # and completes; its first pairing frame drops the parked challenger.
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!()
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^psk}] = records(ctx.store)

      assert drain_challenger!(source, first) == [{:sendspin_ws_close, :discarded}]
      assert drain_challenger!(source, second) == []
      refute_received {:source_event, @key, :disconnected}
    end

    test "a server pair/abort concurrent_attempt ends the attempt without an echo", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      # A client-only reason (`pairing.md` `pair/abort`): taken like any other
      # peer abort; the source answers with no `pair/abort` of its own.
      peer = Peer.abort_pairing!(peer, "concurrent_attempt")

      # `pairing_failed` is the event that clears the shown PIN; the source
      # keeps none.
      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :concurrent_attempt}}},
                     2_000

      peer = Peer.barrier!(peer, source)
      {frames, _peer} = Peer.take_stray(peer)
      assert pair_abort_reasons(frames) == []
      assert Source.status(source) == :pairing_required
      assert %{pairing: nil} = :sys.get_state(source)
      refute_received {:source_event, @key, :disconnected}
    end

    test "a paired reconnect uses the stored PSK, lands at trust user and never pairs", ctx do
      {source, port} = start_source!(ctx)
      psk = Pairing.generate_psk()

      :ok =
        Store.save_pairing(ctx.store, @key, %{
          psk: psk,
          psk_id: Pairing.psk_id_for(psk),
          psk_category: :long_term,
          server_id: Peer.default_server_id()
        })

      {_hello, peer} = connect_hello!(port, psk: psk)
      assert :sys.get_state(source).trust == :user

      _peer = Peer.activate!(peer)
      assert_receive {:source_event, @key, :activated}, 2_000

      refute_received {:source_event, @key, {:pairing_required, _params}}
      refute_received {:source_event, @key, :pairing_started}
    end
  end

  describe "rc2 pairing window and sequence" do
    test "client/pair-pending carries the server's pairing_index and a short message", ctx do
      {_source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)

      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000

      {message, _peer} = Peer.await_pair_pending!(peer)
      assert message =~ "Allow pairing"
      assert byte_size(message) <= 200
    end

    test "a failed attempt consumes its activation; the next one pairs on the same connection",
         ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      # A fresh gesture opens a window but cannot reopen the aborted attempt:
      # its `server/activate` admitted one attempt only, and nothing is queued.
      :ok = Source.allow_pairing(source)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}

      assert %{fsm: :pairing_required, last_pairing_params: nil, pairing_attempt_timer: nil} =
               :sys.get_state(source)

      # aiosendspin leaves pairing, then offers again: the open window admits
      # that activation's attempt, the connection's second, which the client
      # schedules itself (no stale `client/pair-init` for the first one).
      peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)
      assert_receive {:source_event, @key, :pairing_left}, 2_000
      assert Source.status(source) == :awaiting_activate

      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {2, peer} = Peer.await_pair_init!(peer, strict: true)

      # It pairs, and the record is stored.
      pin = await_pin!()
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^psk}] = records(ctx.store)
    end

    test "a second attempt on a connection backs off before it opens", ctx do
      {source, port} =
        start_source!(ctx, pairing_backoff_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      peer = Peer.abort_pairing!(peer, "user_cancelled")
      assert_receive {:source_event, @key, {:pairing_failed, _}}, 2_000

      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000

      # The attempt is scheduled, not sent.
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}

      assert %{pairing_attempt_timer: {timer, _gen}, conn: %{pairing_attempts: 2}} =
               :sys.get_state(source)

      left = Process.read_timer(timer)
      assert is_integer(left) and left > 0
    end

    test "the pairing window survives a failed attempt and a dropped connection", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      peer = Peer.abort_pairing!(peer, "user_cancelled")
      assert_receive {:source_event, @key, {:pairing_failed, _}}, 2_000
      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert %{pairing_window: %{}} = :sys.get_state(source)

      # A new connection's offer opens at once: no second gesture.
      {_hello, peer} = connect_hello!(port)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^psk}] = records(ctx.store)
    end

    test "a failed attempt, a re-handshake, then an activation without pairing leave pairing",
         ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      peer = Peer.abort_pairing!(peer, "user_cancelled")
      assert_receive {:source_event, @key, {:pairing_failed, _}}, 2_000
      assert Source.status(source) == :pairing_required

      # The re-handshake ends pairing even though the failed attempt left no
      # offer behind.
      peer =
        peer
        |> Peer.rehandshake!(Noise.sentinel_psk(), category: :sentinel, tolerate_time: true)
        |> Peer.barrier!(source)

      assert_receive {:source_event, @key, :pairing_left}, 2_000

      assert %{fsm: :awaiting_activate, pairing: nil, last_pairing_params: nil} =
               :sys.get_state(source)

      peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)
      assert Source.status(source) == :awaiting_activate
      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}

      # The connection pairs again from the start of the new session's count.
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {1, _peer} = Peer.await_pair_init!(peer, strict: true)
    end

    test "a server pairing message outside an attempt is a protocol error", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)

      # Held for a gesture: the server must not start a round before our
      # `client/pair-init`.
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, peer} = Peer.await_pair_pending!(peer)
      nonce = Base.url_encode64(Pairing.generate_nonce(), padding: false)
      _peer = Peer.send_message!(peer, "server/pair-init", %{"nonce_A" => nonce})

      assert_receive {:source_event, @key,
                      {:error,
                       {:pairing_error,
                        {:unexpected_message, :server_pair_init, :pairing_required}}}},
                     2_000

      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert Source.status(source) == :listening
      refute_paired!(ctx.store)
    end

    test "a server pairing message on an idle connection that never paired is an error", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)
      _peer = stray_pair_init!(peer)

      assert_receive {:source_event, @key,
                      {:error,
                       {:pairing_error,
                        {:unexpected_message, :server_pair_init, :awaiting_activate}}}},
                     2_000

      assert_receive {:source_event, @key, :disconnected}, 2_000
    end

    test "after our pair/abort, server pairing messages are dropped until server/activate",
         ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      # The attempt timeout fires (delivered directly) and we abort.
      send(source, {:pairing_timeout, :sys.get_state(source).pairing_timer_gen})
      {"attempt_timeout", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :attempt_timeout}}, 2_000

      # The operator had already typed the code: that `server/pair-auth` was in
      # flight before the server saw our abort, so it is silently dropped.
      peer = peer |> Peer.submit_pin!(pin) |> Peer.barrier!(source)
      refute_received {:source_event, @key, {:error, _}}
      assert Source.status(source) == :pairing_required

      # Once the server has left pairing, the same message is out of sequence.
      peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)
      assert_receive {:source_event, @key, :pairing_left}, 2_000
      _peer = Peer.submit_pin!(peer, pin)

      assert_receive {:source_event, @key,
                      {:error,
                       {:pairing_error,
                        {:unexpected_message, :server_pair_auth, :awaiting_activate}}}},
                     2_000

      assert_receive {:source_event, @key, :disconnected}, 2_000
      refute_paired!(ctx.store)
    end

    test "a window at the round limit is exhausted until the operator opens a new one", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      # 19 failed rounds ask for another round, each showing the same code.
      peer =
        Enum.reduce(1..(Pairing.round_limit() - 1), peer, fn _round, peer ->
          peer = peer |> Peer.submit_pin!(mistype(pin)) |> Peer.serve_pair_auth!()
          peer = Peer.serve_pair_retry!(peer)
          assert ^pin = await_pin!()
          peer
        end)

      # The 20th failed round in the window aborts instead of retrying (the
      # key-confirmation failure that ends an attempt), and no 21st round starts.
      peer = peer |> Peer.submit_pin!(mistype(pin)) |> Peer.serve_pair_auth!()
      {"pairing_code_mismatch", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :pairing_code_mismatch}}, 2_000
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_paired!(ctx.store)

      # The server's next round and its own `pair/abort` crossed ours: both are
      # dropped without effect.
      peer =
        peer |> Peer.send_message!("server/pair-init") |> Peer.abort_pairing!("user_cancelled")

      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, {:pairing_failed, _}}
      assert Source.status(source) == :pairing_required

      # The window stays open but exhausted: the next offer is held, with no
      # `client/pair-init`.
      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      {_message, peer} = Peer.await_pair_pending!(peer)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}

      # A new gesture opens a fresh window, which admits the held attempt with
      # a full round budget: a mistyped code retries instead of aborting.
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {2, peer} = Peer.await_pair_init!(peer, strict: true)
      pin = await_pin!()
      peer = peer |> Peer.submit_pin!(mistype(pin)) |> Peer.serve_pair_auth!()
      _peer = Peer.serve_pair_retry!(peer)
      assert ^pin = await_pin!()
      refute_received {:source_event, @key, {:pairing_failed, _}}
    end
  end

  describe "pairing window lifetime and cancel" do
    test "the window and a held offer's consent wait both run 5 minutes", ctx do
      # No `:pairing_window_ms` override: the production default.
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)

      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, _peer} = Peer.await_pair_pending!(peer)
      assert_window_timer!(:sys.get_state(source).consent_wait_timer)

      # The gesture opens the window (and admits the held offer's attempt).
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, expires}}, 2_000
      assert (expires - System.system_time(:second)) in 290..300
      assert_window_timer!(:sys.get_state(source).pairing_window.timer)
    end

    test "cancelling an open window with no attempt closes it and sends nothing", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)

      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, expires}}, 2_000
      assert is_integer(expires)
      %{pairing_window: %{timer: timer}} = :sys.get_state(source)

      :ok = Source.cancel_pairing(source)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])

      assert_received {:source_event, @key, {:pairing_window, nil}}
      refute_received {:source_event, @key, {:pairing_failed, _}}
      assert Process.read_timer(timer) == false

      assert %{fsm: :awaiting_activate, pairing_window: nil, conn: %{pairing_discard: false}} =
               :sys.get_state(source)
    end

    test "cancelling during an attempt aborts it with user_cancelled and closes the window",
         ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      %{pairing_timer: attempt_timer, pairing_window: %{timer: window_timer}} =
        :sys.get_state(source)

      # config/test.exs logs at :warning only, which would capture nothing.
      {peer, log} =
        with_log_level(:debug, fn ->
          :ok = Source.cancel_pairing(source)
          {"user_cancelled", peer} = Peer.await_pair_abort!(peer)

          # The card drops the PIN on `:user_cancelled`, then the window
          # closes; that event follows the handler's last log line.
          assert_receive {:source_event, @key, {:pairing_failed, :user_cancelled}}, 2_000
          assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
          peer
        end)

      assert log =~ "pairing window cancelled"
      refute log =~ pin

      assert %{
               fsm: :pairing_required,
               pairing: nil,
               pairing_window: nil,
               pairing_timer: nil,
               pairing_attempt_timer: nil,
               consent_wait_timer: nil,
               conn: %{pairing_discard: true}
             } = :sys.get_state(source)

      assert Process.read_timer(attempt_timer) == false
      assert Process.read_timer(window_timer) == false

      # The code the operator had already typed crossed our abort: dropped,
      # and the connection survives.
      peer =
        peer
        |> Peer.submit_pin!(pin)
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!(["client/time"])

      refute_received {:source_event, @key, {:error, _}}
      refute_received {:source_event, @key, :disconnected}

      # aiosendspin leaves pairing on our abort. Its next offer is held for a
      # new gesture: no attempt, no code.
      peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)
      assert_receive {:source_event, @key, :pairing_left}, 2_000
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      {_message, peer} = Peer.await_pair_pending!(peer)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}
      refute_received {:source_event, @key, {:pairing_pin, _}}
      assert Source.status(source) == :pairing_required
      refute_paired!(ctx.store)
    end

    test "cancelling ends an attempt queued behind the retry backoff", ctx do
      {source, port} =
        start_source!(ctx, pairing_backoff_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      peer = Peer.barrier!(peer, source)
      %{pairing_attempt_timer: {queued, _gen}} = :sys.get_state(source)
      assert is_reference(queued)

      :ok = Source.cancel_pairing(source)
      {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :user_cancelled}}, 2_000
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
      assert Process.read_timer(queued) == false

      assert %{pairing_attempt_timer: nil, pairing_window: nil, last_pairing_params: nil} =
               :sys.get_state(source)

      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}
    end

    test "a queued retry left in the mailbox by a cancel cannot open an attempt", ctx do
      {source, port} =
        start_source!(ctx, pairing_backoff_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      peer = Peer.barrier!(peer, source)
      stale = queued_attempt_message(:sys.get_state(source))

      :ok = Source.cancel_pairing(source)
      {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :user_cancelled}}, 2_000
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000

      # The retry fired before the cancel could retract it: with no window open
      # it does nothing.
      send(source, stale)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}

      # Nor once the operator opens a new window: the cancelled offer stays
      # withdrawn.
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, expires}}, 2_000
      assert is_integer(expires)
      send(source, stale)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}
      assert %{pairing: nil, pairing_attempt_timer: nil} = :sys.get_state(source)
    end

    test "cancelling with no window open does nothing, even with an offer held", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)

      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      {_message, peer} = Peer.await_pair_pending!(peer)
      held = :sys.get_state(source)

      :ok = Source.cancel_pairing(source)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])

      refute_received {:source_event, @key, {:pairing_window, _}}
      refute_received {:source_event, @key, {:pairing_failed, _}}
      refute_received {:source_event, @key, :pairing_declined}

      # Still held for the operator, its consent wait still running.
      assert %{
               fsm: :pairing_required,
               pairing_window: nil,
               consent_wait_timer: timer,
               last_pairing_params: %{}
             } = :sys.get_state(source)

      assert timer == held.consent_wait_timer
      left = Process.read_timer(timer)
      assert is_integer(left) and left > 0
    end

    test "Allow pairing after a cancel opens a fresh window that pairs", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()
      %{pairing_window: %{gen: old_gen}} = :sys.get_state(source)

      :ok = Source.cancel_pairing(source)
      {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :user_cancelled}}, 2_000
      peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)
      assert_receive {:source_event, @key, :pairing_left}, 2_000

      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, expires}}, 2_000
      assert is_integer(expires)
      assert %{pairing_window: %{rounds: 0, gen: gen}} = :sys.get_state(source)
      refute gen == old_gen

      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _params}}, 2_000
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {2, peer} = Peer.await_pair_init!(peer, strict: true)
      pin = await_pin!()
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {psk, _peer} = Peer.serve_pair_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^psk}] = records(ctx.store)
    end

    test "a window timeout left over from a cancelled window is ignored", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)

      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, _expires}}, 2_000
      %{pairing_window: %{gen: stale}} = :sys.get_state(source)
      :ok = Source.cancel_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000

      # With no window open, the stale timeout does nothing.
      send(source, {:pairing_window_timeout, stale})
      _ = :sys.get_state(source)
      refute_received {:source_event, @key, {:pairing_window, _}}

      # Nor does it close the next window.
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, expires}}, 2_000
      assert is_integer(expires)
      send(source, {:pairing_window_timeout, stale})
      _peer = Peer.barrier!(peer, source)
      refute_received {:source_event, @key, {:pairing_window, nil}}
      assert %{pairing_window: %{gen: live}} = :sys.get_state(source)

      # The live window's own timeout still closes it.
      send(source, {:pairing_window_timeout, live})
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
      assert :sys.get_state(source).pairing_window == nil
    end

    test "a queued retry superseded by a new activation or a reconnect cannot open an attempt",
         ctx do
      {source, port} =
        start_source!(ctx, pairing_backoff_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      peer = Peer.barrier!(peer, source)
      first = queued_attempt_message(:sys.get_state(source))

      # The server leaves pairing and offers again: a new retry is queued.
      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      peer = Peer.barrier!(peer, source)
      %{pairing_attempt_timer: queued} = :sys.get_state(source)
      second = queued_attempt_message(:sys.get_state(source))
      refute first == second

      send(source, first)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}
      assert %{pairing: nil, pairing_attempt_timer: ^queued} = :sys.get_state(source)

      # A dropped connection ends the queued retry; neither message opens an
      # attempt on the next connection.
      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert %{pairing_attempt_timer: nil} = :sys.get_state(source)

      {_hello, peer} = connect_hello!(port)
      send(source, first)
      send(source, second)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}

      # The window is still open, so the new connection's offer opens its own
      # first attempt at once.
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {1, _peer} = Peer.await_pair_init!(peer, strict: true)
    end

    test "the hold budget spans five windows", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      window = 300_000

      # Three holds four and a half windows ago still count: the next offer is
      # declined outright.
      now = System.monotonic_time(:millisecond)
      holds = List.duplicate(now - div(9 * window, 2), 3)
      :sys.replace_state(source, &%{&1 | hold_times: holds})

      {_hello, peer} = connect_hello!(port)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, :pairing_declined}, 2_000

      # Just past five windows they have aged out: the next offer is held.
      now = System.monotonic_time(:millisecond)
      holds = List.duplicate(now - 5 * window - 1_000, 3)
      :sys.replace_state(source, &%{&1 | hold_times: holds})

      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, peer} = Peer.await_pair_pending!(peer)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_declined}
      assert Source.status(source) == :pairing_required
    end

    test "a second Allow pairing replaces an open window; the old timeout is ignored", ctx do
      {source, _port} = start_source!(ctx)

      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, first}}, 2_000
      assert is_integer(first)
      %{pairing_window: %{gen: old, timer: old_timer}} = :sys.get_state(source)

      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, second}}, 2_000
      assert is_integer(second)
      %{pairing_window: %{gen: live}} = :sys.get_state(source)
      refute live == old
      assert Process.read_timer(old_timer) == false

      send(source, {:pairing_window_timeout, old})
      assert %{pairing_window: %{gen: ^live}} = :sys.get_state(source)
      refute_received {:source_event, @key, {:pairing_window, nil}}

      send(source, {:pairing_window_timeout, live})
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
      assert :sys.get_state(source).pairing_window == nil
    end

    test "the window survives a dropped connection and its own timeout still closes it", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, _expires}}, 2_000
      %{pairing_window: %{gen: gen}} = :sys.get_state(source)

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      assert %{fsm: :listening, pairing_window: %{gen: ^gen}} = :sys.get_state(source)
      refute_received {:source_event, @key, {:pairing_window, nil}}

      send(source, {:pairing_window_timeout, gen})
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
      assert :sys.get_state(source).pairing_window == nil
    end

    test "a second cancel does nothing", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      peer = end_by_client!(:user_cancelled, source, peer)

      :ok = Source.cancel_pairing(source)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, {:pairing_failed, _}}
      refute_received {:source_event, @key, {:pairing_window, _}}
      assert %{fsm: :pairing_required, pairing_window: nil} = :sys.get_state(source)
    end

    test "a cancel after the server's own pair/abort only closes the window", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      :ok = Source.cancel_pairing(source)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      assert_received {:source_event, @key, {:pairing_window, nil}}
      refute_received {:source_event, @key, {:pairing_failed, _}}
      refute_received {:source_event, @key, :disconnected}

      assert %{fsm: :pairing_required, pairing_window: nil, conn: %{pairing_discard: false}} =
               :sys.get_state(source)
    end

    test "a server pair/abort crossing our cancel is dropped", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      peer = end_by_client!(:user_cancelled, source, peer)

      peer = Peer.abort_pairing!(peer, "user_cancelled")
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, {:pairing_failed, _}}
      refute_received {:source_event, @key, :disconnected}
      assert Source.status(source) == :pairing_required
    end

    test "a cancel then a reconnect carries no window or discard over", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      peer = end_by_client!(:user_cancelled, source, peer)

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      {_hello, peer} = connect_hello!(port)
      assert %{pairing_window: nil, conn: %{pairing_discard: false}} = :sys.get_state(source)

      # The new connection's offer is held for a gesture.
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, peer} = Peer.await_pair_pending!(peer)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}
    end

    test "cancelling a held offer behind an exhausted window aborts it; the next is held",
         ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()
      peer = fail_rounds!(peer, pin, Pairing.round_limit() - 1)
      peer = peer |> Peer.submit_pin!(mistype(pin)) |> Peer.serve_pair_auth!()
      {"pairing_code_mismatch", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :pairing_code_mismatch}}, 2_000

      # The next offer is held behind the exhausted window.
      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, peer} = Peer.await_pair_pending!(peer)
      assert %{pairing_window: %{rounds: 20}, consent_wait_timer: wait} = :sys.get_state(source)

      :ok = Source.cancel_pairing(source)
      {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :user_cancelled}}, 2_000
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
      assert Process.read_timer(wait) == false

      assert %{pairing_window: nil, last_pairing_params: nil, consent_wait_timer: nil} =
               :sys.get_state(source)

      # With no window, the server's next offer is held again.
      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, peer} = Peer.await_pair_pending!(peer)
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}
      assert Source.status(source) == :pairing_required
    end

    test "rounds reset only when the operator allows pairing again after a cancel", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()
      peer = fail_rounds!(peer, pin, 3)
      assert %{pairing_window: %{rounds: 4}} = :sys.get_state(source)

      :ok = Source.cancel_pairing(source)
      {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000

      # The cancel itself grants nothing: the server's next offer is held.
      peer = Peer.leave_pairing!(peer)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, peer} = Peer.await_pair_pending!(peer)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, :pairing_started}

      # A new gesture opens a new window with the full round budget, and the
      # attempt it admits may use all of it, no more.
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {2, _peer} = Peer.await_pair_init!(peer, strict: true)
      limit = Pairing.round_limit()

      assert %{pairing_window: %{rounds: 0}, pairing: %Pairing{max_rounds: ^limit}} =
               :sys.get_state(source)
    end

    test "cancel ends a code attempt still running after its window expired", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, expires}}, 2_000
      assert is_integer(expires)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()

      send(source, {:pairing_window_timeout, :sys.get_state(source).pairing_window.gen})
      assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
      assert %{pairing_window: nil, pairing: %Pairing{}} = :sys.get_state(source)

      :ok = Source.cancel_pairing(source)
      {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
      assert_receive {:source_event, @key, {:pairing_failed, :user_cancelled}}, 2_000
      _peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      refute_received {:source_event, @key, {:pairing_window, _}}

      assert %{pairing: nil, pairing_timer: nil, conn: %{pairing_discard: true}} =
               :sys.get_state(source)
    end

    test "a cancel after client/pair-finalize lets the pairing finish", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()
      peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
      {ack, peer} = Peer.await_pair_finalize!(peer)

      # The server may already have stored the pairing: no pair/abort, and only
      # the window closes.
      :ok = Source.cancel_pairing(source)
      peer = peer |> Peer.barrier!(source, answer_time: false) |> Peer.assert_no_stray!()
      assert_received {:source_event, @key, {:pairing_window, nil}}
      refute_received {:source_event, @key, {:pairing_failed, _}}
      assert %{pairing: %Pairing{}, pairing_window: nil} = :sys.get_state(source)

      {psk, _peer} = Peer.ack_pair_finalize!(peer, ack)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^psk}] = records(ctx.store)
      assert Source.status(source) == :awaiting_rehandshake
    end

    test "a cancel leaves a running Pairing PSK attempt to finish; the window closes", ctx do
      {:ok, pairing_psk} = Store.ensure_pairing_psk(ctx.store, @key)
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port, psk: pairing_psk, psk_category: :pairing)
      :ok = Source.allow_pairing(source)
      assert_receive {:source_event, @key, {:pairing_window, _expires}}, 2_000

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)

      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {1, peer} = Peer.await_pair_init!(peer, method: :pairing_psk)

      :ok = Source.cancel_pairing(source)

      assert %{pairing: %Pairing{method: :pairing_psk}, pairing_window: nil} =
               :sys.get_state(source)

      assert_received {:source_event, @key, {:pairing_window, nil}}
      refute_received {:source_event, @key, {:pairing_failed, _}}

      # Strict: a pair/abort ahead of client/pair-finalize would flunk here.
      {long_term, _peer} = Peer.serve_pairing_psk_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      assert [%{psk: ^long_term}] = records(ctx.store)
    end

    test "a cancel leaves a Pairing PSK attempt queued behind the backoff", ctx do
      {:ok, pairing_psk} = Store.ensure_pairing_psk(ctx.store, @key)

      {source, port} =
        start_source!(ctx, pairing_backoff_ms: 60_000, time_reply_timeout_ms: @no_reply_timeout)

      {_hello, peer} = connect_hello!(port, psk: pairing_psk, psk_category: :pairing)
      :ok = Source.allow_pairing(source)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)

      {1, peer} = Peer.await_pair_init!(peer, method: :pairing_psk)
      {_finalize, peer} = Peer.await_pairing_json!(peer, "client/pair-finalize")
      peer = Peer.abort_pairing!(peer, "user_cancelled")

      assert_receive {:source_event, @key, {:pairing_failed, {:peer_abort, :user_cancelled}}},
                     2_000

      peer = Peer.leave_pairing!(peer)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)

      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      %{pairing_attempt_timer: {timer, _gen}} = queued = :sys.get_state(source)

      :ok = Source.cancel_pairing(source)
      peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
      assert_received {:source_event, @key, {:pairing_window, nil}}
      refute_received {:source_event, @key, {:pairing_failed, _}}
      assert %{pairing_attempt_timer: {^timer, _gen}} = :sys.get_state(source)

      # Its retry still opens when it fires (delivered directly).
      send(source, queued_attempt_message(queued))
      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {2, _peer} = Peer.await_pair_init!(peer, method: :pairing_psk)
    end
  end

  # Fail `count` code rounds in a row, each showing the same code again.
  defp fail_rounds!(peer, pin, count) do
    Enum.reduce(1..count, peer, fn _round, peer ->
      peer = peer |> Peer.submit_pin!(mistype(pin)) |> Peer.serve_pair_auth!()
      peer = Peer.serve_pair_retry!(peer)
      assert ^pin = await_pin!()
      peer
    end)
  end

  # `with_log/2` at `level`, with the global level raised to match for the
  # call only (the module is `async: false`).
  defp with_log_level(level, fun) do
    previous = Logger.level()
    Logger.configure(level: level)

    try do
      with_log([level: level], fun)
    after
      Logger.configure(level: previous)
    end
  end

  # The message a queued backoff retry delivers when its timer fires, rebuilt
  # from the state that armed it.
  defp queued_attempt_message(%{
         pairing_attempt_timer: {_timer, gen},
         last_pairing_params: params
       }) do
    {:open_pairing_attempt, gen, params}
  end

  # A timer read just after it was armed for the 5-minute window: within a
  # second of its full length, which no other length would be.
  defp assert_window_timer!(timer) do
    left = Process.read_timer(timer)
    assert is_integer(left)
    assert left > 299_000 and left <= 300_000
  end

  describe "silent discard after our own pair/abort" do
    # Every way the client ends an attempt (or declines a held offer) by
    # sending `pair/abort` while the connection stays up. The round limit (the
    # only key-confirmation failure that ends an attempt) is covered above.
    @client_endings [
      :consent_wait_timeout,
      :hold_budget_exhausted,
      :attempt_timeout,
      :method_not_supported,
      :user_cancelled
    ]

    for ending <- @client_endings do
      test "after #{ending}, late server pairing messages and pair/abort are dropped", ctx do
        {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
        {_hello, peer} = connect_hello!(port)
        peer = end_by_client!(unquote(ending), source, peer)
        peer = peer |> Peer.barrier!(source) |> Peer.assert_no_stray!(["client/time"])
        status = Source.status(source)

        # Sent before the server saw our abort: dropped, the connection survives.
        peer =
          peer
          |> stray_pair_init!()
          |> Peer.send_message!("server/pair-finalize")
          |> Peer.abort_pairing!("user_cancelled")
          |> Peer.barrier!(source)
          |> Peer.assert_no_stray!(["client/time"])

        refute_received {:source_event, @key, {:error, _}}
        refute_received {:source_event, @key, {:pairing_failed, _}}
        refute_received {:source_event, @key, :pairing_left}
        refute_received {:source_event, @key, :disconnected}
        assert Source.status(source) == status

        # Still live: the next activation is handled.
        _peer = peer |> Peer.leave_pairing!() |> Peer.barrier!(source)
        assert Source.status(source) == :awaiting_activate
        refute_received {:source_event, @key, :disconnected}
      end
    end

    test "the discard ends at the next pairing server/activate", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      peer = end_by_client!(:method_not_supported, source, peer)

      # A new code offer, held for a gesture: no attempt is open, so a server
      # pairing message is out of sequence again.
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      {_message, peer} = Peer.await_pair_pending!(peer)
      _peer = stray_pair_init!(peer)

      assert_receive {:source_event, @key,
                      {:error,
                       {:pairing_error,
                        {:unexpected_message, :server_pair_init, :pairing_required}}}},
                     2_000

      assert_receive {:source_event, @key, :disconnected}, 2_000
    end

    test "the discard ends at a re-handshake", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      peer = end_by_client!(:attempt_timeout, source, peer)

      # After Noise message 1 the server may send only the handshake and
      # `server/activate`, so nothing from before our abort is still due.
      peer =
        peer
        |> Peer.rehandshake!(Noise.sentinel_psk(), category: :sentinel, tolerate_time: true)
        |> Peer.barrier!(source)

      assert %{fsm: :awaiting_activate, conn: %{pairing_discard: false}} = :sys.get_state(source)
      _peer = stray_pair_init!(peer)

      assert_receive {:source_event, @key,
                      {:error,
                       {:pairing_error,
                        {:unexpected_message, :server_pair_init, :awaiting_activate}}}},
                     2_000

      assert_receive {:source_event, @key, :disconnected}, 2_000
    end

    test "the discard does not carry over a reconnect", ctx do
      {source, port} = start_source!(ctx, time_reply_timeout_ms: @no_reply_timeout)
      {_hello, peer} = connect_hello!(port)
      peer = end_by_client!(:method_not_supported, source, peer)
      assert %{conn: %{pairing_discard: true}} = :sys.get_state(source)

      :ok = Peer.close!(peer)
      assert_receive {:source_event, @key, :disconnected}, 2_000

      # Before its first activation a new connection rejects any pairing message
      # anyway; the flag itself must start clear.
      {_hello, _peer} = connect_hello!(port)
      assert %{conn: %{pairing_discard: false, activated: false}} = :sys.get_state(source)
    end

    test "a persist failure aborts and closes the connection", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      pin = await_pin!()

      # The store goes away before the new record can be written.
      :ok = stop_supervised(Store)

      {{psk, peer}, log} =
        with_log(fn ->
          peer = peer |> Peer.submit_pin!(pin) |> Peer.serve_pair_auth!()
          {psk, peer} = Peer.serve_pair_finalize!(peer)
          {"user_cancelled", peer} = Peer.await_pair_abort!(peer)

          # Only the exit's atom reason: the failed call carried the new PSK.
          assert_receive {:source_event, @key,
                          {:error, {:persist_failed, {:store_unavailable, :noproc}}}},
                         2_000

          {psk, peer}
        end)

      assert log =~ "pairing persist failed"
      refute log =~ inspect(psk)
      assert_receive {:source_event, @key, :disconnected}, 2_000
      refute_received {:source_event, @key, :paired}
      assert Peer.closed?(peer, 2_000)
    end
  end

  # Have the client end the pairing attempt (or decline a held offer) with its
  # own `pair/abort`, consuming the events that produces.
  defp end_by_client!(:consent_wait_timeout, source, peer) do
    peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
    {_message, peer} = Peer.await_pair_pending!(peer)
    send(source, {:consent_wait_timeout, :sys.get_state(source).consent_wait_gen})
    {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
    assert_receive {:source_event, @key, :pairing_declined}, 2_000
    peer
  end

  # Three held offers use up the budget; the fourth is declined at once.
  defp end_by_client!(:hold_budget_exhausted, _source, peer) do
    peer =
      Enum.reduce(1..3, peer, fn _hold, peer ->
        peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
        {_message, peer} = Peer.await_pair_pending!(peer)
        Peer.leave_pairing!(peer)
      end)

    peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
    {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
    assert_receive {:source_event, @key, :pairing_declined}, 2_000
    flush_pairing_left()
    peer
  end

  defp end_by_client!(:attempt_timeout, source, peer) do
    :ok = Source.allow_pairing(source)
    {1, peer} = offer_pairing!(peer)
    _pin = await_pin!()
    send(source, {:pairing_timeout, :sys.get_state(source).pairing_timer_gen})
    {"attempt_timeout", peer} = Peer.await_pair_abort!(peer)
    assert_receive {:source_event, @key, {:pairing_failed, :attempt_timeout}}, 2_000
    peer
  end

  defp end_by_client!(:user_cancelled, source, peer) do
    :ok = Source.allow_pairing(source)

    assert_receive {:source_event, @key, {:pairing_window, expires}} when is_integer(expires),
                   2_000

    {1, peer} = offer_pairing!(peer)
    _pin = await_pin!()
    :ok = Source.cancel_pairing(source)
    {"user_cancelled", peer} = Peer.await_pair_abort!(peer)
    assert_receive {:source_event, @key, {:pairing_failed, :user_cancelled}}, 2_000
    assert_receive {:source_event, @key, {:pairing_window, nil}}, 2_000
    peer
  end

  defp end_by_client!(:method_not_supported, _source, peer) do
    peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)
    {"method_not_supported", peer} = Peer.await_pair_abort!(peer)

    assert_receive {:source_event, @key, {:pairing_failed, {:unsupported_method, :pairing_psk}}},
                   2_000

    peer
  end

  defp flush_pairing_left do
    receive do
      {:source_event, @key, :pairing_left} -> flush_pairing_left()
    after
      0 -> :ok
    end
  end

  # A `server/pair-init` opening a round, as a server that had not yet seen
  # our `pair/abort` would send it.
  defp stray_pair_init!(peer) do
    nonce = Base.url_encode64(Pairing.generate_nonce(), padding: false)
    Peer.send_message!(peer, "server/pair-init", %{"nonce_A" => nonce})
  end

  describe "Pairing PSK" do
    # The operator pasted the input's pairing token into MA: no consent
    # gesture, no code — the handshake under the pairing PSK authenticated both
    # sides already.
    defp pairing_psk!(ctx) do
      {:ok, psk} = Store.ensure_pairing_psk(ctx.store, @key)
      psk
    end

    defp serve_pairing_psk!(peer) do
      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)

      assert_receive {:source_event, @key, :pairing_started}, 2_000
      {index, peer} = Peer.await_pair_init!(peer, method: :pairing_psk)
      {long_term, peer} = Peer.serve_pairing_psk_finalize!(peer)
      assert_receive {:source_event, @key, :paired}, 2_000
      {index, long_term, peer}
    end

    test "a pairing dial pairs without consent and re-handshakes to the new record", ctx do
      {source, port} = start_source!(ctx)
      pairing_psk = pairing_psk!(ctx)

      {_hello, peer} = connect_hello!(port, psk: pairing_psk, psk_category: :pairing)
      assert %{trust: :none, psk_category: :pairing} = :sys.get_state(source)

      {1, long_term, peer} = serve_pairing_psk!(peer)
      refute_received {:source_event, @key, {:pairing_required, _}}

      # A fresh long-term PSK — never the pairing PSK itself — is persisted,
      # bound to this server, and the pairing PSK survives (it is long-lived).
      assert long_term != pairing_psk
      assert {:ok, config} = Store.get_config(ctx.store, @key)
      assert [%{psk: ^long_term, server_id: server_id}] = config.pairings
      assert server_id == peer.server_id
      assert config.pairing_psk == pairing_psk

      peer = Peer.rehandshake!(peer, long_term)
      assert %{trust: :user, psk_category: :long_term} = :sys.get_state(source)
      _peer = activate_ready!(peer, source)
    end

    test "a connected unpaired session re-handshakes to the pairing PSK, then pairs", ctx do
      {source, port} = start_source!(ctx)
      pairing_psk = pairing_psk!(ctx)

      {_hello, peer} = connect_hello!(port)
      peer = Peer.activate!(peer, roles: [], activities: [])
      assert :sys.get_state(source).psk_category == :sentinel

      peer = Peer.rehandshake!(peer, pairing_psk, category: :pairing, tolerate_time: true)
      assert %{psk_category: :pairing, pairing_index: 0} = :sys.get_state(source)

      {1, long_term, peer} = serve_pairing_psk!(peer)
      peer = Peer.rehandshake!(peer, long_term)
      _peer = activate_ready!(peer, source)
    end

    test "a token pairing succeeds after a failed code attempt on the same connection", ctx do
      {source, port} = start_source!(ctx)
      pairing_psk = pairing_psk!(ctx)

      {_hello, peer} = connect_hello!(port)
      :ok = Source.allow_pairing(source)
      {1, peer} = offer_pairing!(peer)
      _pin = await_pin!()
      peer = Peer.abort_pairing!(peer, "user_cancelled")
      assert_receive {:source_event, @key, {:pairing_failed, _}}, 2_000

      # The operator pastes the token instead: MA leaves pairing, re-keys to
      # the pairing PSK and offers `pairing_psk`, the connection's second attempt.
      peer =
        peer
        |> Peer.leave_pairing!()
        |> Peer.rehandshake!(pairing_psk, category: :pairing, tolerate_time: true)

      {1, long_term, peer} = serve_pairing_psk!(peer)
      assert [%{psk: ^long_term}] = records(ctx.store)

      peer = Peer.rehandshake!(peer, long_term)
      _peer = activate_ready!(peer, source)
    end

    # aiosendspin 14 re-keys a token pairing into the pairing PSK between the
    # hellos and its first `server/activate`: the one message besides that
    # activation the source accepts before it.
    test "a re-handshake to the pairing PSK before the first activation is accepted", ctx do
      {source, port} = start_source!(ctx)
      pairing_psk = pairing_psk!(ctx)

      {_hello, peer} = connect_hello!(port)

      peer =
        peer
        |> Peer.rehandshake!(pairing_psk, category: :pairing)
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!()

      assert %{psk_category: :pairing, conn: %{activated: false}} = :sys.get_state(source)

      {1, long_term, peer} = serve_pairing_psk!(peer)
      peer = Peer.rehandshake!(peer, long_term)
      _peer = activate_ready!(peer, source)
    end

    test "a token pairing replaces the same server's record and keeps the others", ctx do
      {source, port} = start_source!(ctx)
      other = other_server_id()
      :ok = Store.save_pairing(ctx.store, @key, %{psk: Pairing.generate_psk(), server_id: other})

      :ok =
        Store.save_pairing(ctx.store, @key, %{
          psk: Pairing.generate_psk(),
          server_id: Peer.default_server_id()
        })

      {_hello, peer} = connect_hello!(port, psk: pairing_psk!(ctx), psk_category: :pairing)
      {1, long_term, _peer} = serve_pairing_psk!(peer)

      records = records(ctx.store)
      assert length(records) == 2
      assert Enum.find(records, &(&1.server_id == Peer.default_server_id())).psk == long_term
      assert Enum.any?(records, &(&1.server_id == other))
      assert Source.status(source) == :awaiting_rehandshake
    end

    test "refusing an offer supersedes a live hold without changing its activities", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)
      assert_receive {:source_event, @key, {:pairing_required, _}}, 2_000
      %{consent_wait_timer: timer, consent_wait_gen: gen} = :sys.get_state(source)
      assert is_reference(timer) and is_integer(gen)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)

      {abort, peer} = Peer.await_json!(peer, "pair/abort")
      assert abort == %{"reason" => "method_not_supported", "pairing_index" => 2}

      assert %{conn: %{activities: [:pairing]}, consent_wait_timer: nil, consent_wait_gen: nil} =
               :sys.get_state(source)

      assert Process.read_timer(timer) == false

      send(source, {:consent_wait_timeout, gen})

      _peer =
        peer
        |> Peer.barrier!(source)
        |> Peer.assert_no_stray!(["client/time", "client/pair-pending"])

      refute_received {:source_event, @key, :pairing_declined}
    end

    test "refused offers advance the index without claiming the pairing activity", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      peer = Peer.activate!(peer, roles: [], activities: [])

      for index <- 1..2, reduce: peer do
        peer ->
          peer =
            Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)

          {abort, peer} = Peer.await_json!(peer, "pair/abort")
          assert abort == %{"reason" => "method_not_supported", "pairing_index" => index}
          assert :sys.get_state(source).conn.activities == []
          peer
      end
    end

    test "pairing_psk on a Sentinel session is method_not_supported", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)

      peer =
        Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @psk_pairing_params)

      {reason, _peer} = Peer.await_pair_abort!(peer)
      assert reason == "method_not_supported"

      assert_receive {:source_event, @key,
                      {:pairing_failed, {:unsupported_method, :pairing_psk}}},
                     2_000

      assert Source.status(source) == :pairing_required
      refute_paired!(ctx.store)
    end

    test "pairing PSK does not offer any emission format", ctx do
      {_source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port, psk: pairing_psk!(ctx), psk_category: :pairing)
      params = Map.put(@psk_pairing_params, "format", "qr_code")
      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: params)

      assert {%{"reason" => "method_not_supported", "pairing_index" => 1}, _} =
               Peer.await_json!(peer, "pair/abort")
    end

    test "a code method on a pairing-PSK session is method_not_supported", ctx do
      {_source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port, psk: pairing_psk!(ctx), psk_category: :pairing)

      peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: @pairing_params)

      {reason, _peer} = Peer.await_pair_abort!(peer)
      assert reason == "method_not_supported"
      refute_paired!(ctx.store)
    end

    test "an unknown method or the qr_code format is method_not_supported", ctx do
      {_source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)

      for params <- [
            %{"method" => "dynamic_pin", "pin_length" => 6},
            %{"method" => "dynamic_pairing_code", "format" => "qr_code"}
          ],
          reduce: peer do
        peer ->
          peer = Peer.activate!(peer, roles: [], activities: ["pairing"], pairing: params)
          {reason, peer} = Peer.await_pair_abort!(peer)
          assert reason == "method_not_supported"
          peer
      end
    end

    test "unpaired re-handshakes are capped per connection", ctx do
      {source, port} = start_source!(ctx)
      {_hello, peer} = connect_hello!(port)
      peer = Peer.activate!(peer, roles: [], activities: [])

      sentinel = Noise.sentinel_psk()
      pairing_psk = pairing_psk!(ctx)

      # Three token attempts that each switch to the pairing PSK and are
      # cancelled back, plus the post-pairing re-key, stay within the cap.
      peer =
        Enum.reduce(1..8, peer, fn i, peer ->
          {psk, category} =
            if rem(i, 2) == 1, do: {pairing_psk, :pairing}, else: {sentinel, :sentinel}

          peer = Peer.rehandshake!(peer, psk, category: category, tolerate_time: true)
          Peer.activate!(peer, roles: [], activities: [])
        end)

      refute_received {:source_event, @key, {:error, _}}

      _peer =
        Peer.send_message!(peer, "noise/handshake", %{
          "data" => Base.url_encode64(:crypto.strong_rand_bytes(48), padding: false)
        })

      assert_receive {:source_event, @key, {:error, {:unexpected_rehandshake, _, :none}}}, 2_000
      assert Source.status(source) == :listening
    end
  end
end
