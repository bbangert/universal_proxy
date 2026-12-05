defmodule UniversalProxy.LedStream.HubCommanderTest do
  # The Hub and its Tuya back end against the real Commander (and its
  # `LedOverride`): only Lights and the Resolver are stand-ins.
  use ExUnit.Case, async: true

  @moduletag :capture_log
  @moduletag :tmp_dir

  alias Espex.Proto.LightCommandRequest, as: Req
  alias UniversalProxy.LedStream.{Backend, Hub, Store}
  alias UniversalProxy.TuyaMesh.{Commander, Commands, LedOverride}

  @a "DC23530FB34A"
  @b "DC23533FCD62"
  @c "DC2353000001"
  @group {:group, 1}
  @settings %{min_mireds: 154, max_mireds: 370, invert: false}
  @ids %{{:bulb, @a} => 5, {:bulb, @b} => 7, {:bulb, @c} => 8, {:group, 1} => 6}
  @state_a %{1 => true, 2 => 0, 3 => 500, 4 => 200}
  @state_b %{1 => true, 2 => 1, 11 => <<120::16, 100, 80>>}
  @state_c %{1 => false, 2 => 0}
  @saved %{@a => @state_a, @b => @state_b, @c => @state_c}

  # The Commander's Lights: every bulb frame goes to the test, refused
  # for capacity while the Agent says so (the refused ones are kept
  # there), rejected outright for a bulb in its `fail` list. `all/1`
  # lists the `known` bulbs (unreadable while that is nil), and the
  # `hears` bulbs report what a shared frame set.
  defmodule FakeLights do
    def set(mac, batch, opts), do: frame(opts, mac, {:set, mac, batch})
    def group_set(gid, batch, opts), do: frame(opts, nil, {:group_set, gid, batch})
    def broadcast_set(batch, opts), do: frame(opts, nil, {:broadcast_set, batch})

    def all(opts) do
      case Agent.get(Keyword.fetch!(opts, :server), & &1.known) do
        nil -> {:error, :not_here}
        known -> {:ok, for({mac, bulb} <- known, do: Map.put(bulb, :mac, mac))}
      end
    end

    def status(_mac, _opts), do: {:ok, %{dps: %{}}}
    def groups(_opts), do: {:error, :not_here}

    defp frame(opts, mac, frame) do
      server = Keyword.fetch!(opts, :server)
      %{test: test, refuse?: refuse?, fail: fail} = Agent.get(server, & &1)

      cond do
        refuse? ->
          Agent.update(server, &%{&1 | refused: [frame | &1.refused]})
          {:error, :queue_full}

        mac in fail ->
          {:error, :rejected}

        true ->
          send(test, {:lights, frame})
          if mac == nil, do: Agent.update(server, &heard(&1, elem(frame, tuple_size(frame) - 1)))
          Agent.update(server, &air(&1, Keyword.get(opts, :notify)))
          :ok
      end
    end

    # A frame sent with `notify:` airs at once, or, while `hold_air?`,
    # stays on air (`on_air`, oldest first) until the test lets it go.
    defp air(s, nil), do: s
    defp air(%{hold_air?: true} = s, notify), do: %{s | on_air: s.on_air ++ [notify]}

    defp air(s, {pid, ref}) do
      send(pid, {:radio_tx, ref, :aired})
      s
    end

    defp heard(%{known: known} = s, batch) when is_map(known) do
      s = %{s | clock: s.clock + 1}
      sent = Commands.expected(batch)

      known =
        Enum.reduce(s.hears, known, fn mac, known ->
          Map.update!(known, mac, fn bulb ->
            stamps = Map.new(sent, fn {dp, _v} -> {dp, s.clock} end)

            %{
              bulb
              | dps: Map.merge(bulb.dps, sent),
                dp_reported_at: Map.merge(bulb.dp_reported_at, stamps)
            }
          end)
        end)

      %{s | known: known}
    end

    defp heard(s, _batch), do: s
  end

  # The Resolver (`:status`) and Lights' stream server (`{:stream, …}`):
  # every frame is answered and aired at once, and reported to the test.
  defmodule FakeMesh do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call(:status, _from, s) do
      status = %{
        state: :running,
        lights_running: true,
        radio: %{ready: true},
        bulbs: for(mac <- s.macs, do: %{mac: mac, label: nil}),
        groups: [%{local_id: 1, name: "all", members: s.macs}]
      }

      {:reply, status, s}
    end

    def handle_call(:groups, _from, s),
      do: {:reply, {:ok, %{groups: [%{local_id: 1, holders: s.macs}]}}, s}

    def handle_call({:macs, macs}, _from, s), do: {:reply, :ok, %{s | macs: macs}}

    def handle_call({:stream, dest, _dps, _window_ms, {pid, ref}}, _from, s) do
      send(s.test, {:mesh, :stream, dest})
      send(pid, {:radio_tx, ref, :aired})
      {:reply, {:ok, 1}, s}
    end
  end

  # `@tag saved: states` replaces the bulbs' kept pre-stream states;
  # `@tag known: macs` has Lights list them, `@tag hears: macs` has them
  # report shared frames.
  setup %{tmp_dir: tmp_dir} = ctx do
    test = self()
    saved = Map.get(ctx, :saved, @saved)
    pubsub = :"led_hc_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub})
    tasks = start_supervised!({Task.Supervisor, []})
    mesh = start_supervised!({FakeMesh, test: test, macs: [@a, @b, @c]})
    # Presence: its casts are ignored.
    quiet = start_supervised!({Task, fn -> Process.sleep(:infinity) end}, id: :quiet)

    lights =
      start_supervised!(
        {Agent,
         fn ->
           known = Map.get(ctx, :known)
           known = known && Map.new(known, &{&1, %{dps: %{}, dp_reported_at: %{}}})
           hears = Map.get(ctx, :hears, [])

           %{
             test: test,
             refuse?: false,
             refused: [],
             fail: [],
             known: known,
             hears: hears,
             clock: 0,
             hold_air?: false,
             on_air: []
           }
         end},
        id: :lights
      )

    # The bulbs in the stored inventory, as the Commander reads them.
    inventory = start_supervised!({Agent, fn -> {:ok, [@a, @b, @c]} end}, id: :inventory)

    store =
      start_supervised!(
        {Store,
         name: nil,
         table: :"led_hc_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "led.dets"),
         pubsub: pubsub}
      )

    # A quiet stream stays up for the length of any test.
    :ok =
      Store.put_settings(
        %{pixel_map: %{mode: :map, pixels: [@group]}, silence_ms: 60_000},
        store
      )

    commander_opts =
      [
        name: nil,
        lights: FakeLights,
        lights_opts: [server: lights],
        members: fn
          1 -> {:ok, [@a, @b, @c]}
          _ -> :error
        end,
        device_ids: fn -> @ids end,
        inventory: fn -> Agent.get(inventory, & &1) end,
        saved_states: fn -> saved end,
        save_state: fn _mac, _dps -> :ok end,
        states_table: false,
        push: fn _response -> :ok end,
        radio_status: fn -> {:ok, %{queued: 0}} end,
        radio_poll_ms: 10,
        push_debounce_ms: 60_000,
        settings: fn -> @settings end,
        subscribe: false,
        window_ms: 20,
        retry_ms: 1,
        max_retry_ms: 5,
        followup_gap_ms: 0,
        max_followups: 0,
        presence: quiet,
        # The Hub answers a release by message: a long wait costs nothing.
        release_timeout_ms: 2_000,
        owed_retry_ms: 20
      ]

    commander =
      start_supervised!(%{id: :commander, start: {Commander, :start_link, [commander_opts]}})

    backend =
      {Backend.TuyaMesh,
       resolver: mesh,
       commander: commander,
       lights: mesh,
       presence: quiet,
       pubsub: pubsub,
       task_supervisor: tasks}

    %{
      store: store,
      pubsub: pubsub,
      mesh: mesh,
      commander: commander,
      lights: lights,
      inventory: inventory,
      backend: backend
    }
  end

  # Supervised, so it stops before the Store and PubSub; temporary, as
  # some tests kill it. Frames reach it by its name.
  defp start_hub(ctx, session_opts \\ []) do
    name = :"led_hc_hub_#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      backend: ctx.backend,
      store: ctx.store,
      pubsub: ctx.pubsub,
      session_opts:
        Keyword.merge(
          [
            restore_grace_ms: 0,
            restore_interval_ms: 0,
            retry_ms: 50,
            holdoff_ms: 50,
            max_holdoff_ms: 1_000
          ],
          session_opts
        ),
      overlay_interval_ms: 20
    ]

    start_supervised!(%{id: name, start: {Hub, :start_link, [opts]}, restart: :temporary})
  end

  defp name_of(hub), do: elem(Process.info(hub, :registered_name), 1)

  # Frames until the group streams and the Commander holds every bulb.
  defp streaming(ctx, hub) do
    wait_until(fn ->
      Hub.frame(<<255, 0, 0>>, name_of(hub))
      match?(%{phase: :streaming}, Hub.status(hub))
    end)

    assert_receive {:mesh, :stream, @group}, 2_000
    wait_until(fn -> Enum.all?([@a, @b, @c], &LedOverride.owner_holds?(led(ctx), &1)) end)
  end

  defp led(ctx), do: :sys.get_state(ctx.commander).led

  defp command(ctx, target, request) do
    Commander.command(
      %{
        target: target,
        key: 77,
        device_id: Map.fetch!(@ids, target),
        settings: @settings,
        request: request
      },
      ctx.commander
    )
  end

  defp off, do: %Req{has_state: true, state: false}
  defp on, do: %Req{has_state: true, state: true}

  # Every bulb frame so far: {mac, batch}, in order.
  defp sets(acc \\ []) do
    receive do
      {:lights, {:set, mac, batch}} -> sets([{mac, batch} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # What a bulb shows after `sets` (each frame's values over the last).
  defp shown(sets, mac) do
    for({^mac, batch} <- sets, do: batch) |> Enum.reduce(%{}, &Map.merge(&2, Map.new(&1)))
  end

  defp restored(dps), do: dps |> Commands.restore_batches() |> List.flatten() |> Map.new()

  # Nothing held, owed or awaited, and no job left.
  defp settled(ctx) do
    wait_until(fn ->
      state = :sys.get_state(ctx.commander)
      state.jobs == %{} and state.shared == %{} and LedOverride.idle?(state.led)
    end)
  end

  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition never met")

      true ->
        Process.sleep(10)
        wait_until(fun, deadline)
    end
  end

  # The first traced message the Hub received that matches, in order.
  defp hub_heard(hub, match?) do
    receive do
      {:trace, ^hub, :receive, message} ->
        if match?.(message), do: message, else: hub_heard(hub, match?)
    after
      2_000 -> flunk("the Hub never heard it")
    end
  end

  # A's frames so far, flattened, taken out of the mailbox (others stay).
  defp a_frames(acc \\ []) do
    receive do
      {:lights, {:set, @a, batch}} -> a_frames(acc ++ batch)
    after
      0 -> acc
    end
  end

  defp flush_mesh do
    receive do
      {:mesh, _, _} -> flush_mesh()
    after
      0 -> :ok
    end
  end

  test "an HA command on one bulb of a streamed group: it is released, the rest restored here",
       ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    sets()

    command(ctx, {:bulb, @a}, off())

    # The Hub stops streaming the group; B and C get their pre-stream
    # states from the Hub's own restore; A gets HA's command over its own.
    wait_until(fn -> match?(%{active_dests: []}, Hub.status(hub)) end)
    wait_until(fn -> not LedOverride.owner_holds?(led(ctx), @b) end)
    settled(ctx)
    sent = sets()

    assert shown(sent, @b) == restored(@state_b)
    assert shown(sent, @c) == restored(@state_c)
    assert %{on: false} = shown(sent, @a)

    # Anything the Hub asked of Lights before is in: then a frame streams
    # nothing (the Hub has taken it before it answers the status call, and
    # the mesh has handled whatever it was asked before it answers ours).
    :sys.get_state(ctx.mesh)
    flush_mesh()
    Hub.frame(<<0, 255, 0>>, name_of(hub))
    assert %{active_dests: []} = Hub.status(hub)
    :sys.get_state(ctx.mesh)
    refute_received {:mesh, :stream, _}
  end

  test "a Hub killed mid-stream: the Commander restores its bulbs; a later HA command stands",
       ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    sets()

    Process.exit(hub, :kill)
    settled(ctx)
    sent = sets()
    for {mac, dps} <- @saved, do: assert(shown(sent, mac) == restored(dps))

    command(ctx, {:bulb, @a}, off())
    settled(ctx)
    assert %{on: false} = shown(sets(), @a)

    # The next Hub restores the snapshot it finds; A's restore is stale
    # (HA commanded it since the stream took it) and never sent.
    hub2 = start_hub(ctx)
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    assert %{phase: :idle} = Hub.status(hub2)
    settled(ctx)
    sent = sets()

    refute Enum.any?(for {@a, batch} <- sent, do: Keyword.get(batch, :on) == true)
    # B and C, never commanded, get their (unchanged) state again.
    assert shown(sent, @b) == restored(@state_b)
    assert shown(sent, @c) == restored(@state_c)
  end

  # Every frame so far, in order.
  defp frames(acc \\ []) do
    receive do
      {:lights, frame} -> frames([frame | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @all_off %{@a => @state_c, @b => @state_c, @c => @state_c}
  @off_frame [mode: :white, on: false]

  @tag saved: @all_off, known: [@a, @b, @c], hears: [@a, @b, @c]
  test "a stream of bulbs in one state ends: one broadcast, confirmed, nothing per bulb", ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    frames()

    Hub.terminated(hub)
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    settled(ctx)

    assert frames() == [{:broadcast_set, @off_frame}]
  end

  @tag saved: Map.put(@all_off, @c, %{1 => false, 2 => 1, 11 => <<120::16, 100, 80>>}),
       known: [@a, @b, @c],
       hears: [@a, @b, @c]
  test "a stream of bulbs all off, one in another mode, ends: one broadcast, then that bulb",
       ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    frames()

    Hub.terminated(hub)
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    settled(ctx)

    assert frames() == [{:broadcast_set, @off_frame}, {:set, @c, [mode: :colour, on: false]}]
  end

  @tag saved: %{@a => @state_a, @b => @state_a, @c => @state_b},
       known: [@a, @b, @c],
       hears: [@a, @b, @c]
  test "a stream of bulbs nearly in one state ends: the majority's broadcast, then the other's own",
       ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    frames()

    Hub.terminated(hub)
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    settled(ctx)

    majority = for b <- Commands.restore_batches(@state_a), do: {:broadcast_set, b}
    [colour] = Commands.restore_batches(@state_b)
    assert frames() == majority ++ [{:set, @c, colour}]
  end

  @tag saved: @all_off, known: [@a, @b, @c]
  test "a stream of bulbs in one state ends: one broadcast first, then each bulb (unconfirmed)",
       ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    frames()

    Hub.terminated(hub)
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    settled(ctx)

    # Lights reports nothing here, so no bulb confirms the shared frame.
    assert [{:broadcast_set, @off_frame} | rest] = frames()
    assert Enum.sort(rest) == Enum.sort(for mac <- [@a, @b, @c], do: {:set, mac, @off_frame})
  end

  @tag saved: @all_off, known: [@a, @b, @c]
  test "a Hub killed mid-stream over bulbs in one state: one broadcast first", ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    frames()

    Process.exit(hub, :kill)
    wait_until(fn -> :sys.get_state(ctx.commander).led_owner == nil end)
    settled(ctx)

    assert [{:broadcast_set, @off_frame} | rest] = frames()
    assert Enum.sort(rest) == Enum.sort(for mac <- [@a, @b, @c], do: {:set, mac, @off_frame})
  end

  test "a restore an HA command supersedes is answered :ok and never sent", ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    sets()

    Agent.update(ctx.lights, &%{&1 | refuse?: true})
    Hub.terminated(hub)
    wait_until(fn -> LedOverride.restore_askers(led(ctx)) != [] end)
    # The Commander is trying the restore: Lights refused it.
    wait_until(fn -> Agent.get(ctx.lights, & &1.refused) != [] end)

    # What the Hub is told, in order.
    1 = :erlang.trace(hub, true, [:receive])
    command(ctx, @group, on())

    # The Hub's restore is answered :ok (HA's command took every bulb
    # over) before a single frame went out, and before the Hub is asked
    # to let the bulbs go.
    assert {{:led_stream_restore, _gen, _id}, :ok} =
             hub_heard(hub, fn
               {{:led_stream_restore, _, _}, _answer} -> true
               {:"$gen_cast", {:release, _, _}} -> true
               _other -> false
             end)

    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    assert %{phase: :idle} = Hub.status(hub)

    Agent.update(ctx.lights, &%{&1 | refuse?: false})
    settled(ctx)
    sent = sets()

    # What went out once Lights took frames: HA's command, never a
    # restore (C's turns it off).
    for mac <- [@a, @b, @c] do
      assert %{on: true} = shown(sent, mac)
      refute Enum.any?(for {^mac, batch} <- sent, do: Keyword.get(batch, :on) == false)
    end
  end

  test "an HA brightness on a held bulb: released, out of music mode at that brightness", ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    sets()

    command(ctx, {:bulb, @a}, %Req{has_brightness: true, brightness: 1.0})
    wait_until(fn -> match?(%{active_dests: []}, Hub.status(hub)) end)
    settled(ctx)

    # The full pre-stream state (a mode, so out of music mode) with the
    # requested brightness over it.
    assert shown(sets(), @a) == Map.put(restored(@state_a), :brightness, 1_000)
  end

  defp effect(name), do: %Req{has_state: true, state: true, has_effect: true, effect: name}

  defp streamed?(ctx), do: Enum.any?([@a, @b, @c], &LedOverride.streaming?(led(ctx), &1))

  test "HA's None on a streamed bulb: the stream lets go, every bulb back as it was", ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    assert streamed?(ctx)
    sets()

    # C was off before the stream: HA's turn-on with the effect is dropped.
    command(ctx, {:bulb, @c}, effect("None"))
    wait_until(fn -> match?(%{active_dests: []}, Hub.status(hub)) end)
    settled(ctx)
    wait_until(fn -> not streamed?(ctx) end)

    sent = sets()
    for {mac, dps} <- @saved, do: assert(shown(sent, mac) == restored(dps))
  end

  test "HA's None on a group with one streamed member: only that bulb is let go", ctx do
    :ok = Store.put_settings(%{pixel_map: %{mode: :map, pixels: [{:node, @c}]}}, ctx.store)
    hub = start_hub(ctx)

    wait_until(fn ->
      Hub.frame(<<255, 0, 0>>, name_of(hub))
      match?(%{phase: :streaming}, Hub.status(hub))
    end)

    assert_receive {:mesh, :stream, {:node, @c}}, 2_000
    wait_until(fn -> LedOverride.owner_holds?(led(ctx), @c) end)
    refute LedOverride.involved?(led(ctx), [@a, @b])
    sets()

    command(ctx, @group, effect("None"))
    wait_until(fn -> match?(%{active_dests: []}, Hub.status(hub)) end)
    settled(ctx)
    wait_until(fn -> not streamed?(ctx) end)

    # C back as it was; A and B, never streamed, get no frame at all.
    sent = sets()
    assert Enum.uniq(for {mac, _batch} <- sent, do: mac) == [@c]
    assert shown(sent, @c) == restored(@state_c)
    refute_received {:lights, {:group_set, _, _}}
  end

  test "HA's Streaming changes nothing: the stream keeps every bulb", ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    sets()

    command(ctx, @group, effect("Streaming"))
    command(ctx, {:bulb, @a}, effect("Streaming"))
    commander = :sys.get_state(ctx.commander)

    assert Enum.all?([@a, @b, @c], &LedOverride.owner_holds?(commander.led, &1))
    assert commander.jobs == %{}
    assert %{phase: :streaming, active_dests: [@group]} = Hub.status(hub)
    assert sets() == []
  end

  test "a restore failing while the inventory can't be read is retried until it lands", ctx do
    hub = start_hub(ctx)
    streaming(ctx, hub)
    sets()

    Agent.update(ctx.inventory, fn _ -> {:error, :not_running} end)
    1 = :erlang.trace(hub, true, [:receive])
    Hub.terminated(hub)

    assert {{:led_stream_restore, _gen, _id}, {:error, {:failed, failed}}} =
             hub_heard(hub, &match?({{:led_stream_restore, _, _}, _}, &1))

    assert Enum.sort(failed) == Enum.sort([@a, @b, @c])
    assert sets() == []
    assert {:ok, %{bulbs: _}} = Store.snapshot(ctx.store)

    Agent.update(ctx.inventory, fn _ -> {:ok, [@a, @b, @c]} end)
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    assert %{phase: :idle} = Hub.status(hub)
    settled(ctx)
    sent = sets()
    for {mac, dps} <- @saved, do: assert(shown(sent, mac) == restored(dps))
  end

  # A mesh with no bulb yet: no stream to nothing; the snapshot is taken
  # again once the bulbs are there, and they are streamed.
  test "no bulb to snapshot: held off, streamed once the bulbs appear", ctx do
    :ok = GenServer.call(ctx.mesh, {:macs, []})
    hub = start_hub(ctx)
    wait_until(fn -> match?(%{recovered?: true}, Hub.status(hub)) end)
    1 = :erlang.trace(hub, true, [:receive])
    Hub.frame(<<255, 0, 0>>, name_of(hub))
    assert {_tag, {:error, :no_bulbs}} = hub_heard(hub, &match?({_, {:error, :no_bulbs}}, &1))
    assert %{phase: :idle} = Hub.status(hub)
    assert Store.snapshot(ctx.store) == {:ok, nil}

    :ok = GenServer.call(ctx.mesh, {:macs, [@a, @b, @c]})
    streaming(ctx, hub)
    assert {:ok, %{bulbs: bulbs}} = Store.snapshot(ctx.store)
    assert Enum.sort(Map.keys(bulbs)) == Enum.sort([@a, @b, @c])
  end

  # A restore answered {:failed, macs} is sent again whole: safe, as a
  # bulb HA commanded meanwhile has a stale restore the Commander skips,
  # and one restored already gets the same state again.
  test "a partly failed restore is retried; a bulb HA commanded meanwhile keeps the command",
       ctx do
    hub = start_hub(ctx, retry_ms: 500)
    streaming(ctx, hub)
    sets()

    Agent.update(ctx.lights, &%{&1 | fail: [@b]})
    1 = :erlang.trace(hub, true, [:receive])
    Hub.terminated(hub)

    assert {{:led_stream_restore, _gen, _id}, {:error, {:failed, [@b]}}} =
             hub_heard(hub, &match?({{:led_stream_restore, _, _}, _}, &1))

    assert {:ok, %{bulbs: _}} = Store.snapshot(ctx.store)
    command(ctx, {:bulb, @a}, off())
    wait_until(fn -> {:on, false} in a_frames() end)

    Agent.update(ctx.lights, &%{&1 | fail: []})
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    settled(ctx)
    sent = sets()

    assert shown(sent, @a) == %{}
    assert shown(sent, @b) == restored(@state_b)
  end

  # A cold boot: the stream that left the snapshot is older than this
  # Commander, and HA commands A before the Hub can read the Store.
  test "a command before boot recovery reads the Store stands over its restore", ctx do
    :ok = Store.put_snapshot(%{bulbs: @saved, dests: %{@group => [@a, @b, @c]}}, ctx.store)
    :ok = :sys.suspend(ctx.store)
    hub = start_hub(ctx)

    command(ctx, {:bulb, @a}, off())
    settled(ctx)
    assert %{on: false} = shown(sets(), @a)

    :ok = :sys.resume(ctx.store)
    wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
    assert %{phase: :idle} = Hub.status(hub)
    settled(ctx)
    sent = sets()

    # HA's off stands: taken back from the recovering Hub, never turned on.
    refute Enum.any?(for {@a, batch} <- sent, do: Keyword.get(batch, :on) == true)
    assert shown(sent, @b) == restored(@state_b)
    assert shown(sent, @c) == restored(@state_c)
  end

  # Clearing the mesh takes every bulb out of the inventory and the mesh
  # down: whatever phase the stream was in, once its sender stops the
  # guard on mesh edits lets go, so a new mesh can be uploaded.
  for phase <- [:streaming, :restoring, :entering] do
    test "a mesh cleared while #{phase}: once the sender stops, an upload is accepted", ctx do
      hub = start_hub(ctx)
      enter_phase(ctx, hub, unquote(phase))
      assert Commander.led_holding?(ctx.commander)

      clear_mesh(ctx)
      if unquote(phase) == :entering, do: :ok = :sys.resume(ctx.store)
      # While it still streams, the guard stands.
      if unquote(phase) == :streaming, do: assert(Commander.led_holding?(ctx.commander))
      Hub.terminated(hub)

      wait_until(fn -> not Commander.led_holding?(ctx.commander) end)
      assert {:ok, :new_mesh} = upload(ctx)
    end
  end

  defp enter_phase(ctx, hub, :streaming), do: streaming(ctx, hub)

  defp enter_phase(ctx, hub, :restoring) do
    streaming(ctx, hub)
    Hub.terminated(hub)
    wait_until(fn -> match?(%{phase: :restoring}, Hub.status(hub)) end)
  end

  # The snapshot taken, its write held up.
  defp enter_phase(ctx, hub, :entering) do
    wait_until(fn -> match?(%{recovered?: true, mesh_up?: true}, Hub.status(hub)) end)
    :ok = :sys.suspend(ctx.store)

    wait_until(fn ->
      Hub.frame(<<255, 0, 0>>, name_of(hub))
      match?(%{held: [_ | _]}, :sys.get_state(hub).overlay)
    end)

    wait_until(fn -> Commander.led_holding?(ctx.commander) end)
  end

  # As `TuyaMesh.clear/1` leaves it: no bulbs stored, the mesh stopped.
  defp clear_mesh(ctx) do
    Agent.update(ctx.inventory, fn _ -> {:ok, []} end)
    send(ctx.commander, {:tuya_mesh_store, :inventory_changed})

    Phoenix.PubSub.broadcast(
      ctx.pubsub,
      UniversalProxy.TuyaMesh.topic(),
      {:tuya_mesh_status, %{state: :idle, lights_running: false, radio: %{ready: false}}}
    )
  end

  # An upload with no mesh running, past the LED stream guard.
  defp upload(ctx) do
    store =
      start_supervised!(
        {UniversalProxy.TuyaMesh.Store,
         name: nil,
         enabled: true,
         table: :"led_hc_mesh_#{System.unique_integer([:positive])}",
         dets_path: Path.join(ctx.tmp_dir, "mesh.dets")}
      )

    fixture = Path.join([__DIR__, "..", "..", "fixtures", "tuya_beacon_mesh"])

    UniversalProxy.TuyaMesh.upload(File.read!(Path.join(fixture, "example_inventory.json")),
      store: store,
      resolver: :"led_hc_no_resolver_#{System.unique_integer([:positive])}",
      mesh_processes: [],
      commander: ctx.commander
    )
  end

  describe "a restore's frames still on air" do
    defp hold_air(ctx), do: Agent.update(ctx.lights, &%{&1 | hold_air?: true})
    defp on_air(ctx), do: Agent.get(ctx.lights, & &1.on_air)

    defp air_all(ctx) do
      for {pid, ref} <- Agent.get_and_update(ctx.lights, &{&1.on_air, %{&1 | on_air: []}}),
          do: send(pid, {:radio_tx, ref, :aired})
    end

    # The Commander has decided a restore: more than `before` frames
    # accepted, none left to send, no restore left unanswered there.
    defp restore_decided(ctx, before \\ 0) do
      wait_until(fn ->
        s = :sys.get_state(ctx.commander)

        s.jobs == %{} and s.shared == %{} and LedOverride.restore_askers(s.led) == [] and
          length(on_air(ctx)) > before
      end)

      length(on_air(ctx))
    end

    test "the Hub restores until they aired, then clears its snapshot", ctx do
      hub = start_hub(ctx)
      streaming(ctx, hub)
      hold_air(ctx)

      Hub.terminated(hub)
      restore_decided(ctx)
      assert %{phase: :restoring} = Hub.status(hub)
      assert {:ok, %{bulbs: _}} = Store.snapshot(ctx.store)

      air_all(ctx)
      wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
      assert %{phase: :idle} = Hub.status(hub)
      sent = sets()
      for {mac, dps} <- @saved, do: assert(shown(sent, mac) == restored(dps))
    end

    test "a Hub killed meanwhile: the next restores, and streams only once all aired", ctx do
      hub = start_hub(ctx)
      streaming(ctx, hub)
      hold_air(ctx)
      Hub.terminated(hub)
      before = restore_decided(ctx)

      Process.exit(hub, :kill)
      wait_until(fn -> :sys.get_state(ctx.commander).led_owner == nil end)
      hub2 = start_hub(ctx)
      restore_decided(ctx, before)
      flush_mesh()

      # The new stream is held: no frame streams while the restore airs.
      for _ <- 1..3, do: Hub.frame(<<0, 255, 0>>, name_of(hub2))
      assert %{phase: :restoring} = Hub.status(hub2)
      :sys.get_state(ctx.commander)
      :sys.get_state(ctx.mesh)
      refute_received {:mesh, :stream, _}

      air_all(ctx)
      wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
      streaming(ctx, hub2)
    end

    test "an HA command meanwhile goes out at once; the rest isn't restored again", ctx do
      hub = start_hub(ctx)
      streaming(ctx, hub)
      hold_air(ctx)
      Hub.terminated(hub)
      restore_decided(ctx)
      sets()

      command(ctx, {:bulb, @a}, off())
      wait_until(fn -> {:on, false} in a_frames() end)
      wait_until(fn -> :sys.get_state(ctx.commander).jobs == %{} end)
      # The Hub has re-issued its restore, and the Commander handled it.
      Hub.status(hub)
      :sys.get_state(ctx.commander)
      assert sets() == []

      air_all(ctx)
      wait_until(fn -> Store.snapshot(ctx.store) == {:ok, nil} end)
      assert %{phase: :idle} = Hub.status(hub)
      :sys.get_state(ctx.commander)
      assert sets() == []
    end
  end
end
