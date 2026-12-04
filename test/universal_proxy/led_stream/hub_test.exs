defmodule UniversalProxy.LedStream.HubTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log
  @moduletag :tmp_dir

  import ExUnit.CaptureLog

  alias UniversalProxy.LedStream.{Hub, Store}

  # A back end that reports every call to the test and answers from an
  # Agent (`up?`, `send` replies: `:ok` or `{:error, reason}`, and an
  # optional `restorer` pid whose death loses a restore).
  defmodule FakeBackend do
    @behaviour UniversalProxy.LedStream.Backend

    @impl true
    def check_available({pid, tag}, c) do
      # `check: :hold` hands the question to the test to answer.
      case Agent.get(c.agent, &Map.get(&1, :check, :answer)) do
        :hold -> tell(c, {:check, {pid, tag}})
        :answer -> Kernel.send(pid, {tag, Agent.get(c.agent, & &1.up?)})
      end

      :ok
    end

    @impl true
    # `subscribe: {:error, reason}` in the Agent fails it.
    def subscribe(c) do
      tell(c, :subscribe)
      Agent.get(c.agent, &Map.get(&1, :subscribe, :ok))
    end

    @impl true
    def availability({:fake_mesh, up?}, _c), do: {:available, up?}
    def availability(_message, _c), do: :ignore

    @impl true
    def dests(_c), do: []

    @impl true
    def snapshot(dests, reply_to, c), do: tell(c, {:snapshot, dests, reply_to})

    # The persisted snapshot rides along, to check it was durable first.
    @impl true
    def send(dest, dps, window_ms, {_pid, ref}, c) do
      case Agent.get(c.agent, & &1.send) do
        :ok ->
          request = make_ref()
          durable = Store.snapshot(c.store)
          tell(c, {:send, dest, dps, window_ms, ref, request, durable})
          {:ok, request}

        {:error, _reason} = error ->
          tell(c, {:send_refused, dest})
          error
      end
    end

    @impl true
    def send_response({:fake_reply, request, result}, request, _c), do: {:reply, result}
    def send_response(_message, _request, _c), do: :no_reply

    @impl true
    def abandon(request, c), do: tell(c, {:abandon, request})

    @impl true
    def restore(snapshot, reply_to, c) do
      tell(c, {:restore, snapshot, reply_to})

      case Agent.get(c.agent, &Map.get(&1, :restorer)) do
        pid when is_pid(pid) -> {:ok, Process.monitor(pid)}
        nil -> {:ok, nil}
      end
    end

    @impl true
    def cancel_restore(reply_to, c), do: tell(c, {:cancel_restore, reply_to})

    @impl true
    def keepalive(c), do: tell(c, :keepalive)

    @impl true
    def streaming(overlay, c), do: tell(c, {:streaming, overlay})

    defp tell(c, message) do
      Kernel.send(c.test, {:backend, message})
      :ok
    end
  end

  @group {:group, 1}
  @node {:node, "A"}
  @map %{mode: :map, pixels: [@group, @node]}

  @state_a %{1 => true, 2 => 0, 3 => 500, 4 => 200}
  @state_b %{1 => true, 2 => 1, 11 => <<120::16, 100, 80>>}
  @state_c %{1 => false, 2 => 0}
  @snapshot %{
    bulbs: %{"A" => @state_a, "B" => @state_b, "C" => @state_c},
    dests: %{@group => ["B", "C"], @node => ["A"]}
  }

  setup %{tmp_dir: tmp_dir} = ctx do
    pubsub = :"led_hub_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub})

    store_opts = [
      name: nil,
      table: :"led_hub_#{System.unique_integer([:positive])}",
      dets_path: Path.join(tmp_dir, "led.dets"),
      pubsub: pubsub,
      reopen_ms: 20
    ]

    store_opts = Keyword.merge(store_opts, Map.get(ctx, :store_opts, []))
    store = start_supervised!({Store, store_opts})
    # (An unopenable Store refuses this; that test never snapshots.)
    _ = Store.put_settings(%{pixel_map: @map}, store)
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, 1_000_000)
    agent = start_supervised!({Agent, fn -> %{up?: true, send: :ok} end})
    Process.put(:led_store, store)

    %{store: store, store_opts: store_opts, pubsub: pubsub, clock: clock, agent: agent}
  end

  defp start_hub(ctx, opts \\ []) do
    config = %{test: self(), agent: ctx.agent, store: ctx.store}

    defaults = [
      # Frames reach a Hub by its name (`Hub.frame/2`).
      name: :"led_hub_#{System.unique_integer([:positive])}",
      backend: {FakeBackend, config},
      store: ctx.store,
      pubsub: ctx.pubsub,
      clock: fn -> :atomics.get(ctx.clock, 1) end
    ]

    {:ok, hub} = Hub.start_link(Keyword.merge(defaults, opts))
    on_exit(fn -> if Process.alive?(hub), do: Process.exit(hub, :kill) end)
    assert_receive {:backend, :subscribe}, 1_000
    sync(hub)
    hub
  end

  defp advance(ctx, ms), do: :atomics.add(ctx.clock, 1, ms)

  # The Hub answers calls in order, and it talks to the Store by message:
  # a few rounds of Hub, then Store, flush everything already started
  # (including the frame the Hub sends itself after a cast).
  defp sync(hub) do
    store = Process.get(:led_store)

    Enum.reduce(1..3, nil, fn _, _ ->
      Hub.status(hub)
      if is_pid(store) and Process.alive?(store), do: :sys.get_state(store)
      Hub.status(hub)
    end)
  end

  # Fires the Hub's current timer now (the clock decides what is due);
  # there must be one.
  defp wake(hub) do
    case :sys.get_state(hub).timer do
      {ref, _tref} -> send(hub, {:wake, ref})
      nil -> flunk("the Hub has no timer armed")
    end

    sync(hub)
  end

  defp name_of(hub), do: elem(Process.info(hub, :registered_name), 1)

  # How many frame notices wait in the Hub's mailbox (real timers may
  # add other messages).
  defp notices(hub) do
    {:messages, messages} = Process.info(hub, :messages)
    Enum.count(messages, &(&1 == :frames))
  end

  defp until(hub, fun, tries \\ 200) do
    cond do
      fun.(:sys.get_state(hub)) -> :ok
      tries == 0 -> flunk("Hub state never matched")
      true -> Process.sleep(5) && until(hub, fun, tries - 1)
    end
  end

  defp frame(hub, rgb) do
    Hub.frame(rgb, name_of(hub))
    sync(hub)
  end

  defp release(hub, macs) do
    tag = make_ref()
    :ok = Hub.release(macs, {self(), tag}, hub)
    sync(hub)
    assert_receive {^tag, {:ok, states}}, 1_000
    states
  end

  defp red_green, do: <<255, 0, 0, 0, 255, 0>>

  # Frame → snapshot request → snapshot taken → persisted → first send.
  defp enter(ctx, hub, snapshot \\ @snapshot) do
    frame(hub, red_green())
    assert_receive {:backend, {:snapshot, [@group, @node], {^hub, tag}}}, 1_000
    send(hub, {tag, {:ok, snapshot}})
    sync(hub)
    assert_receive {:backend, {:send, dest, dps, 100, ref, request, durable}}, 1_000
    assert durable == {:ok, snapshot}
    assert Store.snapshot(ctx.store) == {:ok, snapshot}
    {dest, dps, ref, request}
  end

  # Answers the frame in flight, then lets the frame spacing pass.
  defp air(ctx, hub, {_dest, _dps, ref, request}) do
    send(hub, {:fake_reply, request, {:ok, 7}})
    send(hub, {:radio_tx, ref, :aired})
    sync(hub)
    advance(ctx, 120)
    wake(hub)
  end

  # Streams both dests once, so neither has a change pending.
  defp settled(ctx, hub) do
    first = enter(ctx, hub)
    air(ctx, hub, first)
    assert_receive {:backend, {:send, @node, dps, _, ref, request, _}}, 1_000
    air(ctx, hub, {@node, dps, ref, request})
  end

  defp music_mode?(dps), do: {2, :enum, 3} in dps

  defp restoring(ctx, hub) do
    Hub.terminated(hub)
    sync(hub)
    advance(ctx, 1_000)
    wake(hub)
    assert_receive {:backend, {:restore, snapshot, {^hub, tag}}}, 1_000
    {snapshot, tag}
  end

  defp flush_backend do
    receive do
      {:backend, _} -> flush_backend()
    after
      0 -> :ok
    end
  end

  describe "entering and streaming" do
    test "snapshots, persists before the first frame, then streams one frame at a time", ctx do
      hub = start_hub(ctx)
      first = enter(ctx, hub)
      {dest, dps, _ref, _request} = first
      assert dest == @group
      assert music_mode?(dps)

      assert_receive {:backend,
                      {:streaming, %{streaming: ["A", "B", "C"], held: ["A", "B", "C"]}}},
                     1_000

      assert_receive {:backend, :keepalive}, 1_000
      assert %{phase: :streaming, in_flight: @group} = sync(hub)

      # One request outstanding: nothing more goes out until it settles.
      advance(ctx, 500)
      wake(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      air(ctx, hub, first)
      assert_receive {:backend, {:send, @node, node_dps, 100, _, _, _}}, 1_000
      assert music_mode?(node_dps)
      assert %{stats: %{aired: 1, sent: 2}} = sync(hub)
    end

    test "a notification arriving before the reply waits for the reply", ctx do
      hub = start_hub(ctx)
      {_dest, _dps, ref, request} = enter(ctx, hub)

      send(hub, {:radio_tx, ref, :aired})
      advance(ctx, 500)
      wake(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      send(hub, {:fake_reply, request, {:ok, 3}})
      sync(hub)
      assert_receive {:backend, {:send, @node, _, _, _, _, _}}, 1_000
    end

    test "late notifications for other references are ignored", ctx do
      hub = start_hub(ctx)
      first = enter(ctx, hub)
      send(hub, {:radio_tx, make_ref(), :aired})
      assert %{in_flight: @group} = sync(hub)
      air(ctx, hub, first)
      assert_receive {:backend, {:send, @node, _, _, _, _, _}}, 1_000
    end

    test "a reply that never comes is written off; its late reply and notification are ignored",
         ctx do
      hub = start_hub(ctx, reply_timeout_ms: 300)
      {_dest, _dps, ref, request} = enter(ctx, hub)

      advance(ctx, 300)
      wake(hub)
      assert %{stats: %{failed: 1}} = sync(hub)
      assert_receive {:backend, {:abandon, ^request}}, 1_000
      assert_receive {:backend, {:send, @node, _, _, ref2, _, _}}, 1_000

      send(hub, {:radio_tx, ref, :aired})
      send(hub, {:fake_reply, request, {:ok, 3}})
      assert %{stats: %{aired: 0, failed: 1}, in_flight: @node} = sync(hub)
      assert ref2 != ref
    end

    test "a frame that aired but whose reply never came counts as aired", ctx do
      hub = start_hub(ctx, reply_timeout_ms: 300)
      {_dest, _dps, ref, _request} = enter(ctx, hub)
      send(hub, {:radio_tx, ref, :aired})
      advance(ctx, 300)
      wake(hub)
      assert %{stats: %{aired: 1, failed: 0}} = sync(hub)
    end

    test "a notification that never comes after the reply counts as dropped", ctx do
      hub = start_hub(ctx, tx_timeout_ms: 400)
      {_dest, _dps, _ref, request} = enter(ctx, hub)
      send(hub, {:fake_reply, request, {:ok, 3}})
      sync(hub)

      advance(ctx, 400)
      wake(hub)
      assert %{stats: %{dropped: 1}} = sync(hub)
    end

    test "a reply with an error settles the frame and the next one goes", ctx do
      hub = start_hub(ctx)
      {_dest, _dps, _ref, request} = enter(ctx, hub)
      send(hub, {:fake_reply, request, {:error, :busy}})
      assert %{stats: %{failed: 1}} = sync(hub)
      advance(ctx, 200)
      wake(hub)
      assert_receive {:backend, {:send, _, _, _, _, _, _}}, 1_000
    end

    test "colours follow frames; an unchanged colour costs nothing", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)

      advance(ctx, 200)
      frame(hub, red_green())
      wake(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      frame(hub, <<0, 0, 255, 0, 255, 0>>)
      assert_receive {:backend, {:send, @group, dps, _, _, _, _}}, 1_000
      refute music_mode?(dps)
    end

    test "a refused send settles at once and is retried at the frame spacing, never in a loop",
         ctx do
      Agent.update(ctx.agent, &%{&1 | send: {:error, :bad_opts}})
      hub = start_hub(ctx)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      send(hub, {tag, {:ok, @snapshot}})
      sync(hub)

      assert_receive {:backend, {:send_refused, _}}, 1_000
      refute_received {:backend, {:send_refused, _}}
      assert %{in_flight: nil, stats: %{failed: 1}} = sync(hub)

      advance(ctx, 119)
      wake(hub)
      refute_received {:backend, {:send_refused, _}}

      advance(ctx, 1)
      wake(hub)
      assert_receive {:backend, {:send_refused, _}}, 1_000
      refute_received {:backend, {:send_refused, _}}

      Agent.update(ctx.agent, &%{&1 | send: :ok})
      advance(ctx, 120)
      wake(hub)
      assert_receive {:backend, {:send, _, dps, _, _, _, _}}, 1_000
      assert music_mode?(dps)
    end

    test "a snapshot that never comes abandons the entry; its late answer is ignored", ctx do
      hub = start_hub(ctx, snapshot_timeout_ms: 1_000)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      advance(ctx, 1_000)
      wake(hub)
      assert %{phase: :idle} = sync(hub)

      send(hub, {tag, {:ok, @snapshot}})
      assert %{phase: :idle} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "a failed or malformed snapshot answer abandons the entry", ctx do
      hub = start_hub(ctx, session_opts: [retry_ms: 1_000])

      for answer <- [{:error, :unavailable}, :what] do
        frame(hub, red_green())
        assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
        send(hub, {tag, answer})
        assert %{phase: :idle} = sync(hub)
        advance(ctx, 1_000)
      end

      refute_received {:backend, {:send, _, _, _, _, _, _}}
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "a flood of frames is coalesced at the caller: only the latest is processed", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)
      flush_backend()
      %{stats: %{frames_in: before}} = Hub.status(hub)

      # Fifty distinct colours, while the Hub is busy.
      colour = fn v -> <<v * 5, 0, 255 - v * 5, 0, v * 5, 0>> end
      :ok = :sys.suspend(hub)
      for v <- 1..50, do: Hub.frame(colour.(v), name_of(hub))
      assert notices(hub) == 1
      :ok = :sys.resume(hub)
      assert %{stats: %{coalesced: 49, frames_in: frames_in}} = sync(hub)
      assert frames_in == before + 1

      advance(ctx, 200)
      wake(hub)
      assert_receive {:backend, {:send, @group, _, _, ref, request, _}}, 1_000
      air(ctx, hub, {@group, nil, ref, request})
      assert_receive {:backend, {:send, @node, _, _, ref, request, _}}, 1_000
      air(ctx, hub, {@node, nil, ref, request})
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      # The last colour is what went out: sending it again costs nothing,
      # the first one does.
      advance(ctx, 200)
      frame(hub, colour.(50))
      wake(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}
      frame(hub, colour.(1))
      assert_receive {:backend, {:send, _, _, _, _, _, _}}, 1_000
    end

    test "frames never queue up at the Hub: one notice, whatever the flood", ctx do
      hub = start_hub(ctx)
      :ok = :sys.suspend(hub)
      name = name_of(hub)
      for _ <- 1..300, do: assert(:ok = Hub.frame(red_green(), name))
      assert notices(hub) == 1
      :ok = :sys.resume(hub)
      assert %{stats: %{frames_in: 1, coalesced: 299}} = sync(hub)

      # No Hub by that name: dropped.
      assert Hub.frame(red_green(), :no_such_hub) == :dropped
      GenServer.stop(hub)
      assert Hub.frame(red_green(), name) == :dropped
      assert Hub.status(hub) == nil
    end
  end

  describe "the timer" do
    test "a wake from an earlier arming is ignored and leaves the live timer alone", ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      %{timer: {old, _}} = :sys.get_state(hub)

      # Anything handled re-arms the timer with a fresh reference.
      frame(hub, red_green())
      %{timer: {live, tref}} = :sys.get_state(hub)
      assert live != old

      send(hub, {:wake, old})
      sync(hub)
      assert %{timer: {^live, ^tref}} = :sys.get_state(hub)
      assert is_integer(Process.read_timer(tref))
    end
  end

  describe "stream end" do
    test "silence ends the stream; the restore follows the grace and clears the snapshot", ctx do
      hub = start_hub(ctx)
      first = enter(ctx, hub)
      air(ctx, hub, first)

      advance(ctx, 2_500)
      wake(hub)
      assert %{phase: :restoring} = sync(hub)
      refute_received {:backend, {:restore, _, _}}

      advance(ctx, 1_000)
      wake(hub)
      assert_receive {:backend, {:restore, @snapshot, {^hub, tag}}}, 1_000
      assert_receive {:backend, {:streaming, %{streaming: [], held: ["A", "B", "C"]}}}, 1_000
      assert Store.snapshot(ctx.store) == {:ok, @snapshot}

      send(hub, {tag, :ok})
      assert %{phase: :idle} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
      # Nothing held any more, said at once (no timer is armed).
      assert_receive {:backend, {:streaming, %{streaming: [], held: []}}}, 1_000
      assert %{timer: nil} = :sys.get_state(hub)
    end

    test "an E1.31 termination ends the stream", ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      assert {@snapshot, _tag} = restoring(ctx, hub)
    end

    # The back end's monitor goes with the restore it stood for, however
    # that ends: answered, timed out, cancelled by a resuming frame.
    test "no restore leaves its monitor behind", ctx do
      restorer = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(restorer, :kill) end)
      Agent.update(ctx.agent, &Map.put(&1, :restorer, restorer))

      watching = fn hub ->
        {:monitors, ms} = Process.info(hub, :monitors)
        ms
      end

      hub = start_hub(ctx, restore_timeout_ms: 10_000, session_opts: [retry_ms: 2_000])
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)
      assert {:process, restorer} in watching.(hub)

      # Failed, retried, timed out, retried, then a frame resumes the stream.
      send(hub, {tag, {:error, {:failed, ["B"]}}})
      sync(hub)
      refute {:process, restorer} in watching.(hub)
      advance(ctx, 5_000)
      wake(hub)
      assert_receive {:backend, {:restore, _, _}}, 1_000
      advance(ctx, 10_000)
      wake(hub)
      refute {:process, restorer} in watching.(hub)
      advance(ctx, 5_000)
      wake(hub)
      assert_receive {:backend, {:restore, _, _}}, 1_000
      assert Enum.count(watching.(hub), &(&1 == {:process, restorer})) == 1
      frame(hub, red_green())
      assert %{phase: :streaming} = sync(hub)
      refute {:process, restorer} in watching.(hub)
    end

    test "a failed restore is retried; a timed-out or malformed one too", ctx do
      hub = start_hub(ctx, restore_timeout_ms: 10_000, session_opts: [retry_ms: 2_000])
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)

      send(hub, {tag, {:error, {:failed, ["B"]}}})
      sync(hub)
      advance(ctx, 5_000)
      wake(hub)
      assert_receive {:backend, {:restore, _, {^hub, tag2}}}, 1_000

      advance(ctx, 10_000)
      wake(hub)
      assert_receive {:backend, {:cancel_restore, {^hub, ^tag2}}}, 1_000
      advance(ctx, 5_000)
      wake(hub)
      assert_receive {:backend, {:restore, _, {^hub, tag3}}}, 1_000

      send(hub, {tag3, :what})
      sync(hub)
      advance(ctx, 5_000)
      wake(hub)
      assert_receive {:backend, {:restore, _, _}}, 1_000
      assert Store.snapshot(ctx.store) == {:ok, @snapshot}
    end

    test "a restore that failed for some bulbs keeps the snapshot until a retry lands", ctx do
      hub = start_hub(ctx, session_opts: [retry_ms: 2_000])
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)

      send(hub, {tag, {:error, {:failed, ["B"]}}})
      assert %{phase: :restoring} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, @snapshot}

      # Retried after `retry_ms`, and no sooner than `restore_interval_ms`
      # (5 000) after the last.
      advance(ctx, 5_000)
      wake(hub)
      assert_receive {:backend, {:restore, @snapshot, {^hub, tag2}}}, 1_000
      send(hub, {tag2, :ok})
      assert %{phase: :idle} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "a restore lost with the process doing it is retried without its timeout", ctx do
      restorer = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(restorer, :kill) end)
      Agent.update(ctx.agent, &Map.put(&1, :restorer, restorer))
      hub = start_hub(ctx, session_opts: [retry_ms: 2_000])
      enter(ctx, hub)
      {_, _tag} = restoring(ctx, hub)

      Process.exit(restorer, :kill)
      # The kill is asynchronous: wait for the Hub to see the DOWN.
      until(hub, &(&1.restores == %{}))
      advance(ctx, 5_000)
      wake(hub)
      assert_receive {:backend, {:restore, @snapshot, _}}, 1_000
    end

    test "a frame during the grace resumes streaming without a new snapshot", ctx do
      hub = start_hub(ctx)
      first = enter(ctx, hub)
      air(ctx, hub, first)
      Hub.terminated(hub)
      sync(hub)
      frame(hub, <<0, 0, 255, 0, 0, 255>>)
      assert %{phase: :streaming} = sync(hub)
      refute_received {:backend, {:snapshot, _, _}}
      assert_receive {:backend, {:send, _, dps, _, _, _, _}}, 1_000
      assert music_mode?(dps)
    end

    # A receiver frees the claim once terminated/1 returns: the other
    # protocol's first frame, written right after, starts a new stream
    # rather than being taken as the end of the old one.
    test "the end of a stream is handled by the time terminated/1 returns", ctx do
      hub = start_hub(ctx)
      first = enter(ctx, hub)
      air(ctx, hub, first)
      :ok = :sys.suspend(hub)
      ending = Task.async(fn -> Hub.terminated(hub) end)
      refute Task.yield(ending, 100)
      :ok = :sys.resume(hub)
      assert :ok = Task.await(ending)
      frame(hub, <<0, 0, 255, 0, 0, 255>>)
      assert %{phase: :streaming, stats: %{frames_in: 2}} = sync(hub)
    end

    test "a Hub that doesn't answer in time ends the call all the same", ctx do
      hub = start_hub(ctx)
      :ok = :sys.suspend(hub)
      assert :ok = Hub.terminated(hub, 10)
      :ok = :sys.resume(hub)
      assert %{phase: :idle} = sync(hub)
      assert :ok = Hub.terminated(:no_such_hub)
    end

    test "a frame queued before the termination is processed before it", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)
      :ok = :sys.suspend(hub)
      Hub.frame(<<0, 0, 9, 0, 0, 9>>, name_of(hub))
      Hub.terminated(hub)
      :ok = :sys.resume(hub)
      assert %{phase: :restoring, stats: %{frames_in: 2}} = sync(hub)
    end
  end

  describe "the Store" do
    test "a snapshot that can't be persisted never lets a music frame out", ctx do
      hub = start_hub(ctx, store_timeout_ms: 500, session_opts: [retry_ms: 1_000])
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000

      :ok = :sys.suspend(ctx.store)
      send(hub, {tag, {:ok, @snapshot}})
      Hub.status(hub)
      advance(ctx, 500)
      send(hub, {:wake, elem(:sys.get_state(hub).timer, 0)})
      assert %{phase: :idle} = Hub.status(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      # The timed-out write still lands, then the clear the failed entry
      # asked for: nothing is left behind.
      :ok = :sys.resume(ctx.store)
      sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
      refute_received {:backend, {:send, _, _, _, _, _, _}}
    end

    test "a Store that refuses the write fails the entry", ctx do
      hub = start_hub(ctx)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      stop_supervised!(Store)
      Process.delete(:led_store)
      send(hub, {tag, {:ok, @snapshot}})
      assert %{phase: :idle} = sync(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}
    end

    test "with the Store down at start no session starts; it recovers once it's back", ctx do
      stop_supervised!(Store)
      Process.delete(:led_store)
      name = :"led_store_#{System.unique_integer([:positive])}"
      hub = start_hub(ctx, store: name, store_retry_ms: 1_000)

      frame(hub, red_green())
      assert %{recovered?: false, phase: :idle, stats: %{ignored: 1}} = sync(hub)
      refute_received {:backend, {:snapshot, _, _}}

      # Back, with the snapshot of a stream that never restored.
      store = start_supervised!({Store, Keyword.put(ctx.store_opts, :name, name)})
      :ok = Store.put_snapshot(@snapshot, store)
      Process.put(:led_store, store)

      advance(ctx, 1_000)
      wake(hub)
      assert %{recovered?: true, phase: :restoring} = sync(hub)
      assert_receive {:backend, {:restore, @snapshot, _}}, 1_000
    end

    @tag store_opts: [dets_path: "/proc/led_stream_test/led.dets"]
    test "an unopenable Store is never read as 'no snapshot'", ctx do
      hub = start_hub(ctx, store_retry_ms: 1_000)
      frame(hub, red_green())
      advance(ctx, 1_000)
      wake(hub)
      frame(hub, red_green())
      assert %{recovered?: false, stats: %{ignored: 2}} = sync(hub)
      refute_received {:backend, {:snapshot, _, _}}
    end

    test "a clear that fails is retried until it succeeds", ctx do
      hub = start_hub(ctx, store_timeout_ms: 500, store_retry_ms: 1_000)
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)

      :ok = :sys.suspend(ctx.store)
      send(hub, {tag, :ok})
      Hub.status(hub)
      advance(ctx, 500)
      send(hub, {:wake, elem(:sys.get_state(hub).timer, 0)})
      assert %{phase: :idle} = Hub.status(hub)
      assert %{clear_retry_at: at, write_seq: seq} = :sys.get_state(hub)
      assert is_integer(at)

      :ok = :sys.resume(ctx.store)
      sync(hub)
      # Even if the first clear landed late, the retry goes out: one more
      # write.
      advance(ctx, 1_000)
      wake(hub)
      assert %{clear_retry_at: nil, store_reqs: reqs, write_seq: seq2} = :sys.get_state(hub)
      assert seq2 == seq + 1
      assert reqs == %{}
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "a clear failing again and again is logged on the 1st, 2nd, 4th… failure", ctx do
      hub = start_hub(ctx, store_timeout_ms: 500, store_retry_ms: 500)
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)
      :ok = :sys.suspend(ctx.store)

      log =
        capture_log(fn ->
          send(hub, {tag, :ok})
          Hub.status(hub)
          fail_clears(ctx, hub, 5)
        end)

      :ok = :sys.resume(ctx.store)
      assert length(Regex.scan(~r/snapshot not cleared/, log)) == 3
      assert log =~ ~r/snapshot not cleared \(.*, 4x\)/
      refute log =~ ~r/snapshot not cleared \(.*, 3x\)/
    end

    test "a newer write supersedes a clear waiting for its retry", ctx do
      hub =
        start_hub(ctx,
          store_timeout_ms: 500,
          store_retry_ms: 1_000,
          session_opts: [holdoff_ms: 1]
        )

      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)

      # The clear after the restore times out: a retry waits.
      :ok = :sys.suspend(ctx.store)
      send(hub, {tag, :ok})
      Hub.status(hub)
      advance(ctx, 500)
      send(hub, {:wake, elem(:sys.get_state(hub).timer, 0)})
      assert %{phase: :idle} = Hub.status(hub)
      assert is_integer(:sys.get_state(hub).clear_retry_at)
      :ok = :sys.resume(ctx.store)
      sync(hub)

      # A new stream persists its snapshot before the retry is due.
      advance(ctx, 10)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      send(hub, {tag, {:ok, @snapshot}})
      sync(hub)
      assert %{clear_retry_at: nil} = :sys.get_state(hub)

      # Past when the retry was due: nothing clears the new snapshot.
      advance(ctx, 1_000)
      wake(hub)
      assert Store.snapshot(ctx.store) == {:ok, @snapshot}
    end
  end

  # Lets the clock run until `n` clears in a row have failed.
  defp fail_clears(ctx, hub, n, tries \\ 100) do
    cond do
      :sys.get_state(hub).clear_failures >= n ->
        :ok

      tries == 0 ->
        flunk("clears never failed #{n} times")

      true ->
        advance(ctx, 250)

        case :sys.get_state(hub).timer do
          {ref, _tref} -> send(hub, {:wake, ref})
          nil -> :ok
        end

        Hub.status(hub)
        fail_clears(ctx, hub, n, tries - 1)
    end
  end

  describe "mesh availability" do
    test "mesh down drops frames and writes off the frame in flight; mesh up re-asserts", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)
      frame(hub, <<9, 9, 9, 9, 9, 9>>)
      assert_receive {:backend, {:send, _, _, _, ref, request, _}}, 1_000

      send(hub, {:fake_mesh, false})

      assert %{mesh_up?: false, phase: :streaming, in_flight: nil, stats: %{failed: 1}} =
               sync(hub)

      # Its late answers match nothing.
      send(hub, {:fake_reply, request, {:ok, 1}})
      send(hub, {:radio_tx, ref, :aired})
      assert %{stats: %{aired: 2}} = sync(hub)

      advance(ctx, 500)
      frame(hub, <<1, 2, 3, 4, 5, 6>>)
      wake(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      send(hub, {:fake_mesh, true})
      sync(hub)
      advance(ctx, 500)
      frame(hub, <<1, 2, 3, 4, 5, 6>>)
      wake(hub)
      assert_receive {:backend, {:send, _, dps, _, _, _, _}}, 1_000
      assert music_mode?(dps)
    end

    test "a frame doesn't start a session while the mesh is down", ctx do
      Agent.update(ctx.agent, &%{&1 | up?: false})
      hub = start_hub(ctx)
      frame(hub, red_green())
      refute_received {:backend, {:snapshot, _, _}}
      assert %{phase: :idle, mesh_up?: false} = sync(hub)
    end

    test "mesh down during the snapshot: persisted, then nothing sent until it's back", ctx do
      hub = start_hub(ctx)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      send(hub, {:fake_mesh, false})
      send(hub, {tag, {:ok, @snapshot}})
      assert %{phase: :streaming} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, @snapshot}
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      send(hub, {:fake_mesh, true})
      frame(hub, red_green())
      assert_receive {:backend, {:send, _, dps, _, _, _, _}}, 1_000
      assert music_mode?(dps)
    end

    test "mesh down during the grace holds the restore until the mesh is back", ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      Hub.terminated(hub)
      send(hub, {:fake_mesh, false})
      sync(hub)
      advance(ctx, 5_000)
      wake(hub)
      refute_received {:backend, {:restore, _, _}}

      send(hub, {:fake_mesh, true})
      sync(hub)
      assert_receive {:backend, {:restore, @snapshot, _}}, 1_000
    end

    test "mesh down with a restore out: it is kept, and a failure is retried once back", ctx do
      hub = start_hub(ctx, session_opts: [retry_ms: 2_000])
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)
      send(hub, {:fake_mesh, false})
      sync(hub)
      send(hub, {tag, {:error, :mesh_down}})
      sync(hub)
      advance(ctx, 10_000)
      wake(hub)
      refute_received {:backend, {:restore, _, _}}

      send(hub, {:fake_mesh, true})
      sync(hub)
      assert_receive {:backend, {:restore, @snapshot, _}}, 1_000
    end
  end

  describe "HA override" do
    test "releasing a group member: it is answered, the rest of the group restored here", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)

      assert release(hub, ["B"]) == %{"B" => @state_b}
      assert_receive {:backend, {:restore, %{bulbs: rest}, {^hub, tag}}}, 1_000
      assert rest == %{"C" => @state_c}

      # C stays in the durable snapshot until its restore is confirmed.
      assert {:ok, %{bulbs: %{"A" => _, "C" => _} = bulbs}} = Store.snapshot(ctx.store)
      refute Map.has_key?(bulbs, "B")
      assert %{active_dests: [@node]} = sync(hub)

      send(hub, {tag, :ok})
      sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, %{@snapshot | bulbs: %{"A" => @state_a}}}

      advance(ctx, 1_000)
      wake(hub)
      assert_receive {:backend, {:streaming, %{streaming: ["A"], held: ["A"]}}}, 1_000

      frame(hub, <<9, 9, 9, 200, 0, 0>>)
      assert_receive {:backend, {:send, @node, _, _, _, _, _}}, 1_000
      refute_received {:backend, {:send, @group, _, _, _, _, _}}
    end

    test "releasing every bulb ends the session once the rest is restored", ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      assert Map.keys(release(hub, ["A", "B"])) == ["A", "B"]
      assert_receive {:backend, {:restore, %{bulbs: %{"C" => _}}, {^hub, tag}}}, 1_000
      send(hub, {tag, :ok})
      Hub.terminated(hub)
      assert %{phase: :idle} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "releasing a group member during the restore: the re-issued restore keeps its group",
         ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)

      assert release(hub, ["B"]) == %{"B" => @state_b}
      assert_receive {:backend, {:cancel_restore, {^hub, ^tag}}}, 1_000
      assert_receive {:backend, {:restore, %{bulbs: bulbs}, {^hub, tag2}}}, 1_000
      # C, the rest of B's group, is handed back by the restore itself.
      assert bulbs == %{"A" => @state_a, "C" => @state_c}

      send(hub, {tag, :ok})
      assert %{phase: :restoring} = sync(hub)
      send(hub, {tag2, :ok})
      assert %{phase: :idle} = sync(hub)
    end

    test "a frame resuming after a release in the grace restores the group's rest", ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      Hub.terminated(hub)
      sync(hub)
      assert release(hub, ["B"]) == %{"B" => @state_b}

      frame(hub, red_green())
      assert %{phase: :streaming, active_dests: [@node]} = sync(hub)
      assert_receive {:backend, {:restore, %{bulbs: %{"C" => @state_c} = rest}, _}}, 1_000
      assert map_size(rest) == 1
    end

    # Nothing is held before recovery (no overlay was sent): the restore
    # still carries every bulb. The Commander, not the Hub, skips the
    # restore of a bulb HA commanded meanwhile (see the integration test).
    test "a release before boot recovery answers nothing and changes nothing", ctx do
      :ok = Store.put_snapshot(@snapshot, ctx.store)
      :ok = :sys.suspend(ctx.store)
      config = %{test: self(), agent: ctx.agent, store: ctx.store}

      {:ok, hub} =
        Hub.start_link(
          name: nil,
          backend: {FakeBackend, config},
          store: ctx.store,
          pubsub: ctx.pubsub,
          clock: fn -> :atomics.get(ctx.clock, 1) end
        )

      on_exit(fn -> if Process.alive?(hub), do: Process.exit(hub, :kill) end)
      tag = make_ref()
      Hub.release(["A"], {self(), tag}, hub)
      assert_receive {^tag, {:ok, %{}}}, 1_000
      refute_received {:backend, {:streaming, _}}

      :ok = :sys.resume(ctx.store)
      sync(hub)
      assert_receive {:backend, {:restore, @snapshot, _}}, 1_000
      assert Store.snapshot(ctx.store) == {:ok, @snapshot}
    end

    # The Commander asks again under the same tag until the bulbs are let
    # go: every ask is answered; a repeat finds nothing left to release.
    test "the same release asked twice is answered twice, the second time empty", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)
      tag = make_ref()

      :ok = Hub.release(["B"], {self(), tag}, hub)
      :ok = Hub.release(["B"], {self(), tag}, hub)
      sync(hub)
      assert_receive {^tag, {:ok, %{"B" => @state_b}}}, 1_000
      assert_receive {^tag, {:ok, answer}}, 1_000
      assert answer == %{}

      # One restore for the rest of the group; the snapshot is unchanged
      # by the repeat.
      assert_receive {:backend, {:restore, %{bulbs: %{"C" => @state_c}}, _}}, 1_000
      refute_received {:backend, {:restore, _, _}}
      assert {:ok, %{bulbs: bulbs}} = Store.snapshot(ctx.store)
      assert Map.keys(bulbs) == ["A", "C"]
      assert %{active_dests: [@node]} = sync(hub)
    end

    # HA's command goes out once the release is answered: by then the
    # durable snapshot no longer holds the bulb, so a restart can't
    # restore it over the command.
    test "a release is answered once the snapshot without its bulbs is durable", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)
      :ok = :sys.suspend(ctx.store)
      tag = make_ref()
      :ok = Hub.release(["B"], {self(), tag}, hub)
      Hub.status(hub)
      refute_receive {^tag, _}, 50

      :ok = :sys.resume(ctx.store)
      sync(hub)
      assert_receive {^tag, {:ok, %{"B" => @state_b}}}, 1_000
      assert {:ok, %{bulbs: bulbs}} = Store.snapshot(ctx.store)
      refute Map.has_key?(bulbs, "B")
    end

    test "a release waits for the Store no longer than its write does", ctx do
      hub = start_hub(ctx, store_timeout_ms: 500)
      settled(ctx, hub)
      :ok = :sys.suspend(ctx.store)
      tag = make_ref()
      :ok = Hub.release(["B"], {self(), tag}, hub)
      Hub.status(hub)
      refute_receive {^tag, _}, 50

      advance(ctx, 500)
      wake(hub)
      assert_receive {^tag, {:ok, %{"B" => @state_b}}}, 1_000
      :ok = :sys.resume(ctx.store)
    end

    test "nothing is released while idle; a Hub that's gone answers nothing", ctx do
      hub = start_hub(ctx)
      assert release(hub, ["A"]) == %{}
      GenServer.stop(hub)
      tag = make_ref()
      assert :ok = Hub.release(["A"], {self(), tag}, hub)
    end
  end

  describe "recovery" do
    test "a Hub killed mid-stream restores from the persisted snapshot, never re-snapshotting",
         ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      Process.unlink(hub)
      Process.exit(hub, :kill)

      hub2 = start_hub(ctx)
      assert_receive {:backend, {:restore, @snapshot, {^hub2, tag}}}, 1_000
      assert %{phase: :restoring} = sync(hub2)

      # A frame before the confirmation never resumes the old snapshot
      # (the mesh may have changed meanwhile): it is restored first.
      frame(hub2, red_green())
      assert %{phase: :restoring} = sync(hub2)
      refute_received {:backend, {:cancel_restore, _}}
      refute_received {:backend, {:send, _, _, _, _, _, _}}
      refute_received {:backend, {:snapshot, _, _}}

      send(hub2, {tag, :ok})
      assert %{phase: :idle} = sync(hub2)
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "a restarted Hub keeps the restore spacing of the one before", ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      restoring(ctx, hub)
      Process.unlink(hub)
      Process.exit(hub, :kill)

      hub2 = start_hub(ctx)
      refute_received {:backend, {:restore, _, _}}
      assert %{phase: :restoring} = sync(hub2)
      advance(ctx, 5_000)
      wake(hub2)
      assert_receive {:backend, {:restore, @snapshot, {^hub2, _}}}, 1_000
    end

    test "boot recovery waits for the mesh, then clears the snapshot once restored", ctx do
      :ok = Store.put_snapshot(@snapshot, ctx.store)
      Agent.update(ctx.agent, &%{&1 | up?: false})
      hub = start_hub(ctx)
      refute_received {:backend, {:restore, _, _}}
      assert %{phase: :restoring} = sync(hub)

      send(hub, {:fake_mesh, true})
      sync(hub)
      assert_receive {:backend, {:restore, @snapshot, {^hub, tag}}}, 1_000
      send(hub, {tag, :ok})
      assert %{phase: :idle} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "an unusable stored snapshot is logged in full and cleared", ctx do
      :ok = Store.put_snapshot({:garbage, "from another build"}, ctx.store)

      log =
        capture_log(fn ->
          hub = start_hub(ctx)
          assert %{phase: :idle, recovered?: true} = sync(hub)
        end)

      assert log =~ "[error]"
      assert log =~ ~s({:garbage, "from another build"})
      assert Store.snapshot(ctx.store) == {:ok, nil}
      assert_received {:backend, {:streaming, %{streaming: [], held: []}}}
    end

    test "a partly unusable stored snapshot restores its valid bulbs and logs the rest", ctx do
      stored = %{
        bulbs: %{"A" => @state_a, 7 => @state_b},
        dests: %{@node => ["A"], :bogus => ["B"]}
      }

      :ok = Store.put_snapshot(stored, ctx.store)

      log =
        capture_log(fn ->
          hub = start_hub(ctx)
          assert_receive {:backend, {:restore, restored, {^hub, _}}}, 1_000
          assert restored == %{bulbs: %{"A" => @state_a}, dests: %{@node => ["A"]}}
        end)

      assert log =~ "[error]"
      assert log =~ "bulbs: [7]"
      assert log =~ "dests: [:bogus]"
    end

    test "a salvaged snapshot drops a group missing members; the rest is restored",
         ctx do
      stored = %{
        bulbs: %{"A" => @state_a, "B" => @state_b, 7 => @state_c},
        dests: %{@group => ["B", 7], @node => ["A"]}
      }

      :ok = Store.put_snapshot(stored, ctx.store)

      log =
        capture_log(fn ->
          hub = start_hub(ctx)
          assert_receive {:backend, {:restore, restored, {^hub, _}}}, 1_000

          assert restored == %{
                   bulbs: %{"A" => @state_a, "B" => @state_b},
                   dests: %{@node => ["A"]}
                 }

          frame(hub, red_green())
          assert %{phase: :restoring} = sync(hub)
          refute_received {:backend, {:send, _, _, _, _, _, _}}
        end)

      assert log =~ "[error]"
      assert log =~ "bulbs: [7]"
      assert log =~ "dests: [group: 1]"
    end

    # The map changed (group 9 to the current one) before the old stream
    # was restored: that stream can't resume under the new map.
    test "a snapshot from another pixel map is restored, never resumed; then the map streams",
         ctx do
      old = %{bulbs: %{"B" => @state_b, "C" => @state_c}, dests: %{{:group, 9} => ["B", "C"]}}
      :ok = Store.put_snapshot(old, ctx.store)
      hub = start_hub(ctx, session_opts: [holdoff_ms: 100])
      assert_receive {:backend, {:restore, ^old, {^hub, tag}}}, 1_000

      frame(hub, red_green())
      assert %{phase: :restoring} = sync(hub)
      refute_received {:backend, {:cancel_restore, _}}
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      send(hub, {tag, :ok})
      assert %{phase: :idle} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}

      advance(ctx, 100)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, [@group, @node], _}}, 1_000
    end

    # Resumed, the group would stay held in music mode with no colour.
    test "a snapshot from a map that only lost a dest is restored, not resumed", ctx do
      :ok = Store.put_snapshot(@snapshot, ctx.store)
      :ok = Store.put_settings(%{pixel_map: %{mode: :map, pixels: [@node]}}, ctx.store)
      hub = start_hub(ctx)
      assert_receive {:backend, {:restore, @snapshot, {^hub, _tag}}}, 1_000
      frame(hub, <<0, 0, 9>>)
      assert %{phase: :restoring} = sync(hub)
      refute_received {:backend, {:cancel_restore, _}}
    end

    test "bad session options at start still restore the stored snapshot (on the defaults)",
         ctx do
      :ok = Store.put_snapshot(@snapshot, ctx.store)
      hub = start_hub(ctx, session_opts: [silence_ms: -1])
      assert_receive {:backend, {:restore, @snapshot, {^hub, tag}}}, 1_000
      send(hub, {tag, :ok})
      assert %{phase: :idle} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
    end

    test "no snapshot at start: an empty overlay tells the back end nothing is held", ctx do
      hub = start_hub(ctx)
      assert_receive {:backend, {:streaming, %{streaming: [], held: []}}}, 1_000
      assert %{phase: :idle} = sync(hub)
    end

    test "a snapshot at start: no empty overlay before its restore", ctx do
      :ok = Store.put_snapshot(@snapshot, ctx.store)
      hub = start_hub(ctx)
      assert_receive {:backend, {:restore, @snapshot, {^hub, _}}}, 1_000
      refute_received {:backend, {:streaming, %{held: []}}}
    end
  end

  describe "status" do
    test "reports the hold-off after a stream ended, until it is over", ctx do
      hub = start_hub(ctx)
      assert %{holdoff_ms: nil} = sync(hub)
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)
      send(hub, {tag, :ok})
      assert %{phase: :idle, holdoff_ms: ms} = sync(hub)
      assert is_integer(ms) and ms > 0
      advance(ctx, ms)
      assert %{holdoff_ms: nil} = sync(hub)
    end
  end

  describe "stale answers" do
    test "answers to an older generation are ignored, even with a reused id", ctx do
      hub = start_hub(ctx, snapshot_timeout_ms: 1_000, session_opts: [retry_ms: 1_000])
      frame(hub, red_green())

      assert_receive {:backend, {:snapshot, _, {^hub, {:led_stream_snapshot, gen, 1} = old}}},
                     1_000

      advance(ctx, 1_000)
      wake(hub)

      # A settings change rebuilds the session (a new generation): ids
      # start again at 1.
      :ok = Store.put_settings(%{silence_ms: 3_000}, ctx.store)
      sync(hub)
      advance(ctx, 1_000)
      frame(hub, red_green())

      assert_receive {:backend, {:snapshot, _, {^hub, {:led_stream_snapshot, gen2, 1} = new}}},
                     1_000

      assert gen2 == gen + 1

      send(hub, {old, {:ok, @snapshot}})
      assert %{phase: :entering} = sync(hub)
      send(hub, {{:led_stream_restore, gen, 1}, :ok})
      assert %{phase: :entering} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}

      send(hub, {new, {:ok, @snapshot}})
      assert %{phase: :streaming} = sync(hub)
    end
  end

  describe "keepalive and overlay" do
    test "keepalive every 2 s while streaming, none otherwise", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)
      assert_receive {:backend, :keepalive}, 1_000
      flush_backend()

      for _ <- 1..3 do
        advance(ctx, 1_500)
        frame(hub, red_green())
        wake(hub)
        refute_received {:backend, :keepalive}
        advance(ctx, 500)
        frame(hub, red_green())
        wake(hub)
        assert_received {:backend, :keepalive}
      end

      Hub.terminated(hub)
      sync(hub)
      flush_backend()
      advance(ctx, 2_000)
      wake(hub)
      refute_received {:backend, :keepalive}
    end

    # From the snapshot on, so mesh edits that would widen a dest are
    # refused (and HA commands released) before the first music frame.
    test "the snapshot's bulbs are held while it is persisted; an entry that fails lets them go",
         ctx do
      hub = start_hub(ctx, store_timeout_ms: 500)
      assert_receive {:backend, {:streaming, %{held: []}}}, 1_000
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      :ok = :sys.suspend(ctx.store)
      send(hub, {tag, {:ok, @snapshot}})
      Hub.status(hub)
      assert_received {:backend, {:streaming, %{streaming: [], held: ["A", "B", "C"]}}}

      advance(ctx, 1_000)
      wake(hub)
      assert %{phase: :idle} = Hub.status(hub)
      assert_received {:backend, {:streaming, %{streaming: [], held: []}}}
      :ok = :sys.resume(ctx.store)
    end

    test "a shrinking overlay waits out the interval; a held one is refreshed every 5 s", ctx do
      hub = start_hub(ctx)
      settled(ctx, hub)
      flush_backend()

      # The termination shrinks `streaming`: pushed only once the 1 s
      # interval since the last push has passed.
      %{overlay_at: at} = :sys.get_state(hub)
      Hub.terminated(hub)
      sync(hub)
      refute_received {:backend, {:streaming, _}}
      :atomics.put(ctx.clock, 1, at + 1_000)
      wake(hub)
      assert_received {:backend, {:streaming, %{streaming: [], held: ["A", "B", "C"]}}}

      # Unchanged and held: pushed again 5 s later, not before.
      advance(ctx, 4_999)
      wake(hub)
      refute_received {:backend, {:streaming, _}}
      advance(ctx, 1)
      wake(hub)
      assert_received {:backend, {:streaming, %{held: ["A", "B", "C"]}}}
    end
  end

  describe "settings" do
    test "a change waits for the session to end, then applies", ctx do
      hub = start_hub(ctx)
      first = enter(ctx, hub)
      :ok = Store.put_settings(%{pixel_map: %{mode: :mirror, pixels: []}}, ctx.store)
      assert %{active_dests: [@group, @node]} = sync(hub)

      air(ctx, hub, first)
      assert_receive {:backend, {:send, @node, _, _, _, _, _}}, 1_000
      {_, tag} = restoring(ctx, hub)
      # Still restoring the old map's bulbs: not applied yet.
      assert %{active_dests: [@group, @node]} = sync(hub)

      send(hub, {tag, :ok})
      assert %{phase: :idle, in_flight: nil} = sync(hub)
      advance(ctx, 10_000)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, [:broadcast], _}}, 1_000
    end

    # A receiver restarted for a new pixel count ends the stream, and a
    # continuous sender's next frame would land in the grace.
    test "a stream ended with a change waiting is restored, not resumed", ctx do
      hub = start_hub(ctx)
      first = enter(ctx, hub)
      air(ctx, hub, first)
      :ok = Store.put_settings(%{pixel_map: %{mode: :mirror, pixels: []}}, ctx.store)
      sync(hub)
      Hub.terminated(hub)
      sync(hub)

      frame(hub, <<0, 0, 255, 0, 0, 255>>)
      assert %{phase: :restoring, stats: %{ignored: 1}} = sync(hub)
      flush_backend()
      advance(ctx, 1_000)
      wake(hub)
      assert_receive {:backend, {:restore, _snapshot, {^hub, tag}}}, 1_000

      send(hub, {tag, :ok})
      assert %{phase: :idle} = sync(hub)
      advance(ctx, 10_000)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, [:broadcast], _}}, 1_000
    end

    test "a settings change while idle keeps the hold-off of the stream that ended", ctx do
      hub = start_hub(ctx)
      enter(ctx, hub)
      {_, tag} = restoring(ctx, hub)
      send(hub, {tag, :ok})
      assert %{phase: :idle, holdoff_ms: ms} = sync(hub)
      assert is_integer(ms) and ms > 0

      :ok = Store.put_settings(%{silence_ms: 3_000}, ctx.store)
      sync(hub)
      assert %{settings: %{silence_ms: 3_000}} = :sys.get_state(hub)
      assert %{holdoff_ms: ^ms} = sync(hub)

      frame(hub, red_green())
      refute_received {:backend, {:snapshot, _, _}}

      advance(ctx, ms)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, _}}, 1_000
    end

    test "a change notice arms the timer for the read's deadline", ctx do
      hub = start_hub(ctx, store_timeout_ms: 500)
      assert %{timer: nil} = :sys.get_state(hub)

      :ok = :sys.suspend(ctx.store)
      send(hub, {:led_stream_store, :settings_changed})
      Hub.status(hub)
      assert %{settings_req: %{}, timer: {_, _}} = :sys.get_state(hub)

      # The read wedged: given up at its deadline.
      advance(ctx, 500)
      send(hub, {:wake, elem(:sys.get_state(hub).timer, 0)})
      Hub.status(hub)
      assert %{settings_req: nil} = :sys.get_state(hub)
      :ok = :sys.resume(ctx.store)
    end

    # The Store only notifies on a write: a read given up is read again,
    # every store_retry_ms doubling, until the settings are in.
    test "a settings read that times out is retried, backing off, until applied", ctx do
      hub = start_hub(ctx, store_timeout_ms: 500, store_retry_ms: 1_000)
      :ok = :sys.suspend(hub)
      :ok = Store.put_settings(%{silence_ms: 3_000}, ctx.store)
      :ok = :sys.suspend(ctx.store)
      :ok = :sys.resume(hub)
      Hub.status(hub)
      assert %{settings_req: %{}} = :sys.get_state(hub)

      advance(ctx, 500)
      wake(hub)
      assert %{settings_req: nil, settings_retry_at: at} = :sys.get_state(hub)
      assert at == :atomics.get(ctx.clock, 1) + 1_000

      advance(ctx, 1_000)
      wake(hub)
      assert %{settings_req: %{}} = :sys.get_state(hub)
      advance(ctx, 500)
      wake(hub)
      assert %{settings_retry_at: at} = :sys.get_state(hub)
      assert at == :atomics.get(ctx.clock, 1) + 2_000

      :ok = :sys.resume(ctx.store)
      advance(ctx, 2_000)
      wake(hub)
      sync(hub)

      assert %{settings: %{silence_ms: 3_000}, settings_retry_at: nil} =
               :sys.get_state(hub)
    end

    test "a second change notice replaces the read still out", ctx do
      hub = start_hub(ctx)
      :ok = :sys.suspend(ctx.store)
      send(hub, {:led_stream_store, :settings_changed})
      Hub.status(hub)
      %{settings_req: %{req: first}} = :sys.get_state(hub)
      send(hub, {:led_stream_store, :settings_changed})
      Hub.status(hub)
      %{settings_req: %{req: second}} = :sys.get_state(hub)
      assert first != second

      :ok = :sys.resume(ctx.store)
      sync(hub)
      assert %{settings_req: nil, pending_settings: nil} = :sys.get_state(hub)
      assert {:messages, []} = Process.info(hub, :messages)
    end

    test "a settings read the Store dies on keeps the settings in force", ctx do
      hub = start_hub(ctx)
      before = :sys.get_state(hub).settings
      :ok = :sys.suspend(ctx.store)
      send(hub, {:led_stream_store, :settings_changed})
      Hub.status(hub)
      assert %{settings_req: %{}} = :sys.get_state(hub)

      Process.exit(ctx.store, :kill)
      until(hub, &(&1.settings_req == nil))
      assert %{settings: ^before, pending_settings: nil} = :sys.get_state(hub)
    end

    test "session options win over the Store's settings", ctx do
      hub = start_hub(ctx, session_opts: [silence_ms: 10_000])
      first = enter(ctx, hub)
      air(ctx, hub, first)

      # The Store's 2 500 ms would end the stream here.
      advance(ctx, 2_500)
      wake(hub)
      assert %{phase: :streaming} = sync(hub)
      advance(ctx, 7_500)
      wake(hub)
      assert %{phase: :restoring} = sync(hub)
    end

    test "the window_ms setting reaches the scheduler", ctx do
      :ok = Store.put_settings(%{window_ms: 500}, ctx.store)
      hub = start_hub(ctx)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      send(hub, {tag, {:ok, @snapshot}})
      sync(hub)
      assert_receive {:backend, {:send, _, _, 500, _, _, _}}, 1_000
    end

    test "status reports the shortest spacing of two sends", ctx do
      # The scheduler's total interval, or the window when longer: one
      # frame is in flight until it has aired for its whole window.
      assert %{send_interval_ms: 200} =
               ctx |> start_hub(scheduler_opts: [total_interval_ms: 200]) |> sync()

      :ok = Store.put_settings(%{window_ms: 500}, ctx.store)
      assert %{send_interval_ms: 500} = ctx |> start_hub() |> sync()
    end

    test "bad session or scheduler options fall back to the defaults", ctx do
      log =
        capture_log(fn ->
          hub = start_hub(ctx, session_opts: [silence_ms: -1], scheduler_opts: [window_ms: 5])
          enter(ctx, hub)
        end)

      assert log =~ "bad session options"
      assert log =~ "bad scheduler options"
    end

    test "a playout delay holds every frame for that long", ctx do
      :ok = Store.put_settings(%{delay_ms: 200}, ctx.store)
      hub = start_hub(ctx)
      frame(hub, red_green())
      assert_receive {:backend, {:snapshot, _, {^hub, tag}}}, 1_000
      send(hub, {tag, {:ok, @snapshot}})
      sync(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}

      advance(ctx, 199)
      wake(hub)
      refute_received {:backend, {:send, _, _, _, _, _, _}}
      advance(ctx, 1)
      wake(hub)
      assert_receive {:backend, {:send, _, _, _, _, _, _}}, 1_000

      # A burst longer than the buffer drops (and counts) the oldest.
      for v <- 1..30, do: frame(hub, <<v, 0, 0, 0, v, 0>>)
      assert %{playout_dropped: dropped} = Hub.status(hub)
      assert dropped > 0
    end
  end

  describe "subscriptions" do
    test "with PubSub down at start, both are retried; once made, settings and mesh catch up",
         ctx do
      pubsub = :"led_hub_late_pubsub_#{System.unique_integer([:positive])}"
      Agent.update(ctx.agent, &Map.merge(&1, %{subscribe: {:error, :no_pubsub}, up?: false}))
      hub = start_hub(ctx, pubsub: pubsub)
      assert %{unsubscribed: [_, _], resub_at: at} = :sys.get_state(hub)
      assert is_integer(at)

      # Missed while unsubscribed: a settings change and the mesh coming up.
      :ok = Store.put_settings(%{silence_ms: 4_000}, ctx.store)
      Agent.update(ctx.agent, &Map.merge(&1, %{subscribe: :ok, up?: true}))
      start_supervised!({Phoenix.PubSub, name: pubsub}, id: :late_pubsub)

      advance(ctx, 1_000)
      wake(hub)
      assert_receive {:backend, :subscribe}, 1_000
      assert %{unsubscribed: [], resub_at: nil} = :sys.get_state(hub)
      assert %{mesh_up?: true} = sync(hub)
      assert %{settings: %{silence_ms: 4_000}} = :sys.get_state(hub)

      # Subscribed for real: the next change arrives by itself.
      :ok = Store.put_settings(%{silence_ms: 5_000}, ctx.store)
      Phoenix.PubSub.broadcast(pubsub, Store.topic(), {:led_stream_store, :settings_changed})
      until(hub, &(&1.settings.silence_ms == 5_000))
    end

    # Its supervisor starts it again, subscribing afresh (or retrying).
    test "a PubSub restart takes the subscribed Hub down with it", ctx do
      pubsub = :"led_hub_restarting_pubsub_#{System.unique_integer([:positive])}"
      start_supervised!({Phoenix.PubSub, name: pubsub}, id: :restarting_pubsub)
      hub = start_hub(ctx, pubsub: pubsub)
      assert %{unsubscribed: []} = :sys.get_state(hub)
      Process.unlink(hub)
      ref = Process.monitor(hub)

      stop_supervised!(:restarting_pubsub)
      assert_receive {:DOWN, ^ref, :process, ^hub, :shutdown}, 1_000
    end
  end

  describe "more branches" do
    test "a mesh event before the check's answer decides; the late answer is ignored", ctx do
      Agent.update(ctx.agent, &Map.put(&1, :check, :hold))
      hub = start_hub(ctx)
      assert_receive {:backend, {:check, {^hub, tag}}}, 1_000
      assert %{mesh_up?: false} = sync(hub)

      # An answer to some other check matches nothing.
      send(hub, {{:led_stream_available, make_ref()}, true})
      assert %{mesh_up?: false} = sync(hub)

      send(hub, {:fake_mesh, true})
      assert %{mesh_up?: true} = sync(hub)
      send(hub, {tag, false})
      assert %{mesh_up?: true} = sync(hub)
    end

    test "a recovery read that wedges is given up at its deadline and retried", ctx do
      :ok = :sys.suspend(ctx.store)
      hub = start_hub(ctx, store_timeout_ms: 500, store_retry_ms: 1_000)

      log =
        capture_log(fn ->
          for _ <- 1..5 do
            advance(ctx, 500)
            wake(hub)
            assert %{recovered?: false, recovery_req: nil} = :sys.get_state(hub)
            advance(ctx, 1_000)
            wake(hub)
            assert %{recovery_req: %{}} = :sys.get_state(hub)
          end
        end)

      for n <- [1, 2, 4],
          do: assert(log =~ ~r/can't read the Store \({:error, :timeout}, #{n}x\)/)

      refute log =~ ~r/can't read the Store \({:error, :timeout}, 3x\)/
      refute log =~ ~r/can't read the Store \({:error, :timeout}, 5x\)/

      :ok = :sys.resume(ctx.store)
      sync(hub)
      assert %{recovered?: true, phase: :idle} = sync(hub)
    end

    test "an E1.31 termination before recovery changes nothing", ctx do
      :ok = :sys.suspend(ctx.store)
      hub = start_hub(ctx)
      Hub.terminated(hub)
      assert %{recovered?: false, phase: :idle} = Hub.status(hub)
      :ok = :sys.resume(ctx.store)
      assert %{recovered?: true, phase: :idle} = sync(hub)
      refute_received {:backend, {:restore, _, _}}
    end

    test "a stored snapshot with no bulb is cleared; an empty overlay says nothing is held",
         ctx do
      :ok = Store.put_snapshot(%{bulbs: %{}, dests: %{}}, ctx.store)
      hub = start_hub(ctx)
      assert_receive {:backend, {:streaming, %{streaming: [], held: []}}}, 1_000
      assert %{phase: :idle, recovered?: true} = sync(hub)
      assert Store.snapshot(ctx.store) == {:ok, nil}
      refute_received {:backend, {:restore, _, _}}
    end
  end
end
