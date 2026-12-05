defmodule UniversalProxy.LedStream.Backend.TuyaMeshTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.LedStream.Backend.TuyaMesh

  @status %{
    state: :running,
    lights_running: true,
    radio: %{ready: true, last_error: nil, queued: 0},
    bulbs: [
      %{mac: "DC23530FB34A", label: "path light 1"},
      %{mac: "DC23533FCD62", label: "post spot 1"},
      %{mac: "DC2353000001", label: nil}
    ],
    groups: [
      %{local_id: 1, name: "path and post", members: ["DC23530FB34A", "DC23533FCD62"]},
      %{local_id: 2, name: "empty", members: []}
    ]
  }

  test "up only while the mesh runs, Lights runs and the radio is ready" do
    assert TuyaMesh.up?(@status)
    refute TuyaMesh.up?(%{@status | state: :idle})
    refute TuyaMesh.up?(%{@status | lights_running: false})
    refute TuyaMesh.up?(%{@status | radio: nil})
    refute TuyaMesh.up?(%{@status | radio: %{ready: false}})
    assert TuyaMesh.availability({:tuya_mesh_status, @status}, []) == {:available, true}
    assert TuyaMesh.availability(:other, []) == :ignore
  end

  test "dests resolve to the bulbs they reach; unknown ones are left out" do
    dests = [
      :broadcast,
      {:group, 1},
      {:group, "path and post"},
      {:group, 2},
      {:group, 9},
      {:node, "dc:23:53:3f:cd:62"},
      {:node, "path light 1"},
      {:node, "nobody"}
    ]

    assert TuyaMesh.resolve_dests(dests, @status) == %{
             :broadcast => ["DC23530FB34A", "DC23533FCD62", "DC2353000001"],
             {:group, 1} => ["DC23530FB34A", "DC23533FCD62"],
             {:group, "path and post"} => ["DC23530FB34A", "DC23533FCD62"],
             {:node, "dc:23:53:3f:cd:62"} => ["DC23533FCD62"],
             {:node, "path light 1"} => ["DC23530FB34A"]
           }
  end

  # As Lights resolves them (`Inventory.normalize_mac/1`, then the label).
  test "a node dest's MAC is matched in any accepted form; anything else by label" do
    dests = [
      {:node, "DC-23-53-0F-B3-4A"},
      {:node, "dc23533fcd62"},
      {:node, "DC:23:53:00:00:01"},
      {:node, "DC-23-53"},
      {:node, 42}
    ]

    assert TuyaMesh.resolve_dests(dests, @status) == %{
             {:node, "DC-23-53-0F-B3-4A"} => ["DC23530FB34A"],
             {:node, "dc23533fcd62"} => ["DC23533FCD62"],
             {:node, "DC:23:53:00:00:01"} => ["DC2353000001"]
           }

    # A bulb labelled like another's MAC is found by its MAC first.
    labelled = %{@status | bulbs: [%{mac: "DC2353000002", label: "DC23530FB34A"} | @status.bulbs]}

    assert %{{:node, "DC23530FB34A"} => ["DC23530FB34A"]} =
             TuyaMesh.resolve_dests([{:node, "DC23530FB34A"}], labelled)
  end

  test "all dests: broadcast, groups, bulbs" do
    assert TuyaMesh.all_dests(@status) == [
             :broadcast,
             {:group, 1},
             {:group, 2},
             {:node, "DC23530FB34A"},
             {:node, "DC23533FCD62"},
             {:node, "DC2353000001"}
           ]
  end

  # Stands in for the Resolver or the Commander: answers calls with
  # `reply.(request)` and forwards casts to the test.
  defmodule FakeProc do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call(request, _from, s), do: {:reply, s.reply.(request), s}

    @impl true
    def handle_cast(request, s) do
      send(s.test, {:cast, request})
      {:noreply, s}
    end
  end

  defp fakes(resolver_reply, commander_reply) do
    test = self()
    sup = start_supervised!({Task.Supervisor, []}, id: :tasks)
    resolver = start_supervised!({FakeProc, test: test, reply: resolver_reply}, id: :resolver)
    commander = start_supervised!({FakeProc, test: test, reply: commander_reply}, id: :commander)
    # Lights' groups: no bulb holds a group it isn't a member of.
    views = for g <- @status.groups, do: Map.put(g, :holders, g.members)

    lights =
      start_supervised!({FakeProc, test: test, reply: fn :groups -> {:ok, %{groups: views}} end},
        id: :lights
      )

    [
      resolver: resolver,
      commander: commander,
      lights: lights,
      task_supervisor: sup,
      presence: :no_presence
    ]
  end

  @a "DC23530FB34A"
  @b "DC23533FCD62"
  @c "DC2353000001"

  test "availability is checked in a task and answered by message" do
    config = fakes(fn :status -> @status end, fn _ -> %{} end)
    tag = make_ref()
    assert :ok = TuyaMesh.check_available({self(), tag}, config)
    assert_receive {^tag, true}, 1_000

    down = fakes2(fn :status -> %{@status | state: :idle} end)
    assert :ok = TuyaMesh.check_available({self(), tag}, down)
    assert_receive {^tag, false}, 1_000
  end

  defp fakes2(resolver_reply) do
    test = self()
    resolver = start_supervised!({FakeProc, test: test, reply: resolver_reply}, id: :resolver2)
    [resolver: resolver, task_supervisor: start_supervised!({Task.Supervisor, []}, id: :tasks2)]
  end

  test "a snapshot takes the Commander's kept state, else what Lights heard, never music mode" do
    status = %{
      @status
      | bulbs: [
          %{mac: @a, label: "path light 1", dps: %{1 => true, 2 => 3}},
          %{mac: @b, label: "post spot 1", dps: %{1 => true, 2 => 0, 3 => 10}},
          %{mac: @c, label: nil}
        ]
    }

    config =
      fakes(fn :status -> status end, fn {:led_snapshot, macs} ->
        Map.new(macs, &{&1, if(&1 == @b, do: %{1 => true, 2 => 0, 3 => 999})})
      end)

    tag = make_ref()
    assert :ok = TuyaMesh.snapshot([{:group, 1}, {:node, "nobody"}], {self(), tag}, config)
    assert_receive {^tag, {:ok, snapshot}}, 1_000

    # A was heard in music mode with nothing kept: only its power is
    # taken, never the music mode.
    assert snapshot == %{
             bulbs: %{@a => %{1 => true}, @b => %{1 => true, 2 => 0, 3 => 999}},
             dests: %{{:group, 1} => [@a, @b]}
           }

    # No Commander: no snapshot at all.
    config2 = Keyword.put(config, :commander, :no_commander)
    assert :ok = TuyaMesh.snapshot([{:node, @a}], {self(), tag}, config2)
    assert_receive {^tag, {:error, :unavailable}}, 1_000
  end

  test "a kept state without a power takes the power Lights heard" do
    status = %{
      @status
      | bulbs: [
          %{mac: @a, label: "path light 1", dps: %{1 => true, 2 => 3, 3 => 10}},
          %{mac: @b, label: "post spot 1", dps: %{1 => false, 2 => 0, 3 => 10}}
        ]
    }

    config =
      fakes(fn :status -> status end, fn {:led_snapshot, macs} ->
        Map.new(macs, &{&1, %{3 => 800, 4 => 100}})
      end)

    tag = make_ref()
    assert :ok = TuyaMesh.snapshot([{:group, 1}], {self(), tag}, config)
    assert_receive {^tag, {:ok, snapshot}}, 1_000

    # The kept values win; never a music mode.
    assert snapshot.bulbs == %{
             @a => %{1 => true, 3 => 800, 4 => 100},
             @b => %{1 => false, 2 => 0, 3 => 800, 4 => 100}
           }
  end

  # A bulb removed from a group whose leave isn't confirmed may still
  # take its frames: it is snapshotted with the group (Lights' holders).
  test "a group dest's snapshot takes every bulb that may hold the group" do
    test = self()

    config =
      fakes(fn :status -> @status end, fn {:led_snapshot, macs} -> Map.new(macs, &{&1, nil}) end)

    groups = fn :groups ->
      send(test, :groups_read)

      {:ok,
       %{
         groups: [
           %{local_id: 1, name: "path and post", members: [@a, @b], holders: [@a, @b, @c]},
           %{local_id: 2, name: "empty", members: [], holders: [@c]}
         ],
         slots: %{}
       }}
    end

    lights = start_supervised!({FakeProc, test: test, reply: groups}, id: :groups_lights)
    config = Keyword.put(config, :lights, lights)

    tag = make_ref()
    dests = [{:group, "path and post"}, {:group, 2}]
    assert :ok = TuyaMesh.snapshot(dests, {self(), tag}, config)
    assert_receive {^tag, {:ok, %{bulbs: bulbs, dests: by_dest}}}, 1_000
    assert by_dest == %{{:group, "path and post"} => [@a, @b, @c], {:group, 2} => [@c]}
    assert bulbs |> Map.keys() |> Enum.sort() == Enum.sort([@a, @b, @c])
    assert_received :groups_read

    # No group dest: Lights isn't asked. A group dest with no Lights: no
    # snapshot (the session tries again).
    no_lights = Keyword.put(config, :lights, :no_lights)
    assert :ok = TuyaMesh.snapshot([{:node, @a}, :broadcast], {self(), tag}, no_lights)
    assert_receive {^tag, {:ok, %{dests: %{:broadcast => [_, _, _]}}}}, 1_000
    assert :ok = TuyaMesh.snapshot([{:group, 1}], {self(), tag}, no_lights)
    assert_receive {^tag, {:error, :not_running}}, 1_000
    refute_received :groups_read
  end

  @tag :capture_log
  test "a snapshot whose task crashes still answers" do
    config = fakes(fn :status -> @status end, fn {:led_snapshot, _} -> :not_a_map end)
    tag = make_ref()
    assert :ok = TuyaMesh.snapshot([{:group, 1}], {self(), tag}, config)
    assert_receive {^tag, {:error, {:crashed, _}}}, 1_000
  end

  test "a restore goes to the Commander, which is monitored" do
    config = fakes(fn :status -> @status end, fn _ -> %{} end)
    snapshot = %{bulbs: %{@a => %{1 => true}}, dests: %{}}
    assert {:ok, monitor} = TuyaMesh.restore(snapshot, {self(), :r}, config)
    assert is_reference(monitor)
    assert_receive {:cast, {:led_restore, %{@a => %{1 => true}}, {_, :r}}}, 1_000

    commander = config[:commander]
    stop_supervised!(:commander)
    assert_receive {:DOWN, ^monitor, :process, ^commander, _}, 1_000
  end

  # Lights' side of `Lights.stream_request/4`: a `:gen_server` call
  # `{:stream, dest, dps, window_ms, notify}` answered `{:ok, sn}` (or
  # `reply`), then, for a frame accepted, `{:radio_tx, ref, :aired}` sent
  # to `notify` from this process, as the Radio does. Every request is
  # reported to the test.
  defmodule FakeLights do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

    @impl true
    def init(s), do: {:ok, Map.put_new(s, :hold?, false)}

    @impl true
    def handle_call({:stream, _dest, _dps, _window_ms, notify} = request, from, s) do
      send(s.test, {:lights, request})

      cond do
        s.hold? ->
          {:noreply, s}

        s.reply == :crash ->
          {:stop, :boom, s}

        true ->
          GenServer.reply(from, s.reply)

          with {:ok, _sn} <- s.reply,
               {pid, ref} <- notify,
               do: send(pid, {:radio_tx, ref, :aired})

          {:noreply, s}
      end
    end
  end

  defp lights(reply, opts \\ []) do
    {:ok, pid} =
      start_supervised(
        {FakeLights, [test: self(), reply: reply] ++ opts},
        id: make_ref()
      )

    [lights: pid]
  end

  # The Hub's side: the reply is picked out by `send_response/3`.
  defp await_reply(request, config) do
    receive do
      message ->
        case TuyaMesh.send_response(message, request, config) do
          {:reply, result} -> result
          :no_reply -> await_reply(request, config)
        end
    after
      1_000 -> flunk("no reply")
    end
  end

  describe "send through Lights" do
    test "the request reaches Lights; its reply is matched, then the frame's notice comes" do
      config = lights({:ok, 41})
      ref = make_ref()
      dps = [{2, :enum, 3}]
      assert {:ok, request} = TuyaMesh.send({:group, 1}, dps, 100, {self(), ref}, config)

      # Another request's reply is no answer to this one.
      assert {:ok, other} = TuyaMesh.send(:broadcast, dps, 100, {self(), make_ref()}, config)
      assert_receive {:lights, {:stream, {:group, 1}, ^dps, 100, {_, ^ref}}}, 1_000
      assert await_reply(request, config) == {:ok, 41}
      assert_receive {:radio_tx, ^ref, :aired}, 1_000
      assert await_reply(other, config) == {:ok, 41}
      assert TuyaMesh.send_response({:radio_tx, ref, :aired}, request, config) == :no_reply
    end

    test "Lights refusing: the error is the reply; no notice" do
      config = lights({:error, :queue_full})
      ref = make_ref()
      assert {:ok, request} = TuyaMesh.send({:node, @a}, [], 100, {self(), ref}, config)
      assert await_reply(request, config) == {:error, :queue_full}
      refute_receive {:radio_tx, ^ref, _}, 50
    end

    @tag :capture_log
    test "Lights not running, or dying before it replies: mesh down" do
      config = [lights: :no_lights]
      assert {:ok, request} = TuyaMesh.send(:broadcast, [], 100, {self(), make_ref()}, config)
      assert await_reply(request, config) == {:error, :mesh_down}

      config = lights(:crash)
      assert {:ok, request} = TuyaMesh.send(:broadcast, [], 100, {self(), make_ref()}, config)
      assert await_reply(request, config) == {:error, :mesh_down}
    end

    test "an abandoned request leaves nothing behind for the Hub" do
      config = lights({:ok, 1}, hold?: true)
      ref = make_ref()
      assert {:ok, request} = TuyaMesh.send(:broadcast, [], 100, {self(), ref}, config)
      assert_receive {:lights, _}, 1_000
      assert :ok = TuyaMesh.abandon(request, config)

      # Lights dying now would have answered the request (`:mesh_down`).
      Process.exit(config[:lights], :kill)
      refute_receive _any, 100
      assert :ok = TuyaMesh.abandon(:not_a_request, config)
    end
  end

  test "the overlay names the Hub (the caller) as its owner, and releases through it" do
    config = fakes(fn :status -> @status end, fn _ -> %{} end)
    assert :ok = TuyaMesh.streaming(%{streaming: [@a], held: [@a, @b]}, config)
    me = self()
    assert_receive {:cast, {:led_streaming, {[@a], [@a, @b], ^me, release}}}, 1_000

    # The release reaches this process the way it reaches the Hub.
    release.([@a], {me, :tag})
    assert_receive {:"$gen_cast", {:release, [@a], {^me, :tag}}}, 1_000
  end

  # The Commander dying in the call: the snapshot is answered, not
  # left to the Hub's timeout.
  @tag :capture_log
  test "a Commander dying mid-snapshot still answers" do
    config = fakes(fn :status -> @status end, fn {:led_snapshot, _} -> exit(:nope) end)
    tag = make_ref()
    assert :ok = TuyaMesh.snapshot([{:node, @a}], {self(), tag}, config)
    assert_receive {^tag, {:error, :unavailable}}, 1_000
  end

  test "with no mesh running: unavailable, no dests, snapshots fail, casts are no-ops" do
    config = [
      resolver: :no_resolver,
      commander: :no_commander,
      presence: :no_presence,
      task_supervisor: start_supervised!({Task.Supervisor, []})
    ]

    tag = make_ref()
    assert :ok = TuyaMesh.check_available({self(), tag}, config)
    assert_receive {^tag, false}, 1_000
    assert TuyaMesh.dests(config) == []

    assert :ok = TuyaMesh.snapshot([:broadcast], {self(), :snap}, config)
    assert_receive {:snap, {:error, :unavailable}}, 1_000

    assert {:ok, nil} = TuyaMesh.restore(%{bulbs: %{}, dests: %{}}, {self(), :r}, config)
    assert_receive {:r, {:error, :unavailable}}, 1_000
    assert :ok = TuyaMesh.cancel_restore({self(), :r}, config)
    assert :ok = TuyaMesh.keepalive(config)
    assert :ok = TuyaMesh.streaming(%{streaming: [], held: []}, config)

    assert {:ok, request} =
             TuyaMesh.send(:broadcast, [{1, :bool, true}], 100, {self(), make_ref()},
               lights: :no_lights
             )

    assert_receive message, 1_000
    assert TuyaMesh.send_response(message, request, []) == {:reply, {:error, :mesh_down}}
  end

  test "a snapshot of dests that reach no bulb fails, without asking the Commander" do
    test = self()

    config =
      fakes(fn :status -> @status end, fn request ->
        send(test, {:commander, request})
        %{}
      end)

    tag = make_ref()
    assert :ok = TuyaMesh.snapshot([{:group, 2}, {:node, "nobody"}], {self(), tag}, config)
    assert_receive {^tag, {:error, :no_bulbs}}, 1_000
    refute_received {:commander, _}
  end

  test "status broadcasts reach a subscriber; no PubSub is an error to retry" do
    pubsub = :"led_backend_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub})
    assert :ok = TuyaMesh.subscribe(pubsub: pubsub)

    Phoenix.PubSub.broadcast(
      pubsub,
      UniversalProxy.TuyaMesh.topic(),
      {:tuya_mesh_status, @status}
    )

    assert_receive {:tuya_mesh_status, @status}, 1_000

    assert {:error, :no_pubsub} = TuyaMesh.subscribe(pubsub: :no_such_pubsub)
  end

  test "dests are every dest the Resolver's status offers" do
    config = fakes(fn :status -> @status end, fn _ -> %{} end)
    assert TuyaMesh.dests(config) == TuyaMesh.all_dests(@status)
  end

  @tag :capture_log
  test "a task that can't start answers the fallback at once" do
    config = fakes(fn :status -> @status end, fn _ -> %{} end)

    # No task supervisor.
    gone = Keyword.put(config, :task_supervisor, :no_such)
    assert :ok = TuyaMesh.check_available({self(), :up}, gone)
    assert_receive {:up, false}, 1_000
    assert :ok = TuyaMesh.snapshot([{:group, 1}], {self(), :snap}, gone)
    assert_receive {:snap, {:error, :unavailable}}, 1_000

    # One that refuses another child.
    full = start_supervised!({Task.Supervisor, max_children: 0}, id: :full)
    full = Keyword.put(config, :task_supervisor, full)
    assert :ok = TuyaMesh.check_available({self(), :up}, full)
    assert_receive {:up, false}, 1_000
  end

  @tag :capture_log
  test "an availability check whose task crashes answers false" do
    # Not a server: the call raises in the task (only exits are caught).
    config = [
      resolver: {:not_a_server},
      task_supervisor: start_supervised!({Task.Supervisor, []})
    ]

    assert :ok = TuyaMesh.check_available({self(), :up}, config)
    assert_receive {:up, false}, 1_000
  end

  test "cancel_restore and keepalive reach a running Commander and Presence" do
    config = fakes(fn :status -> @status end, fn _ -> %{} end)
    presence = start_supervised!({FakeProc, test: self(), reply: & &1}, id: :presence)
    config = Keyword.put(config, :presence, presence)

    assert :ok = TuyaMesh.cancel_restore({self(), :r}, config)
    me = self()
    assert_receive {:cast, {:led_cancel_restore, {^me, :r}}}, 1_000
    assert :ok = TuyaMesh.keepalive(config)
    assert_receive {:cast, {:command_activity, 5_000}}, 1_000
  end
end
