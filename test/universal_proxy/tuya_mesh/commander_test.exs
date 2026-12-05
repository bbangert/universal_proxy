defmodule UniversalProxy.TuyaMesh.CommanderTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Espex.Proto.LightCommandRequest, as: Req
  alias Espex.Proto.LightStateResponse
  alias UniversalProxy.TuyaMesh.{Commander, Commands, LedOverride}

  @settings %{min_mireds: 154, max_mireds: 370, invert: false}
  @a "DC23530FB34A"
  @b "DC23533FCD62"
  @c "DC2353000001"
  @d "DC2353000002"
  @e "DC2353000003"
  @ids %{
    {:bulb, @a} => 5,
    {:bulb, @b} => 7,
    {:bulb, @c} => 8,
    {:bulb, @d} => 12,
    {:bulb, @e} => 14,
    {:group, 5} => 13,
    {:group, 1} => 6,
    {:group, 2} => 9,
    {:group, 3} => 11
  }

  # A Lights stand-in: records calls to the test, replies from a script,
  # and makes the `hears` bulbs report what a group frame set.
  defmodule FakeLights do
    alias UniversalProxy.TuyaMesh.Commands

    def set(mac, batch, opts), do: call(opts, {:set, mac, batch, Keyword.delete(opts, :server)})

    def group_set(gid, batch, opts),
      do: call(opts, {:group_set, gid, batch, Keyword.delete(opts, :server)})

    def broadcast_set(batch, opts),
      do: call(opts, {:broadcast_set, :all, batch, Keyword.delete(opts, :server)})

    def all(opts), do: call(opts, :all)
    def status(mac, opts), do: call(opts, {:status, mac})
    def groups(opts), do: call(opts, :groups)

    defp call(opts, request) do
      {notify, request} = take_notify(request)

      Agent.get_and_update(Keyword.fetch!(opts, :server), fn s ->
        {reply, s} =
          case refusing(s, request) do
            nil -> handle(request, s)
            refused -> {refused, s}
          end

        {reply, air(s, reply, notify, request)}
      end)
    end

    # A frame sent with `notify:` (recorded without it): aired at once,
    # or, with `hold_air: true`, kept on air (`on_air`, oldest first)
    # until the test lets it go.
    defp take_notify({kind, who, batch, opts}) when kind in [:set, :group_set, :broadcast_set],
      do: {Keyword.get(opts, :notify), {kind, who, batch, Keyword.delete(opts, :notify)}}

    defp take_notify(request), do: {nil, request}

    defp air(s, :ok, {pid, ref}, request) do
      if Map.get(s, :hold_air) do
        send(s.test, {:on_air, ref})
        %{s | on_air: s.on_air ++ [{pid, ref, request}]}
      else
        send(pid, {:radio_tx, ref, :aired})
        s
      end
    end

    defp air(s, _reply, _notify, _request), do: s

    defp handle({:set, mac, batch, opts} = req, s) do
      s = s.on_set.(mac, s)
      send(s.test, {:lights, req})
      send(s.test, {:set_at, mac, System.monotonic_time(:millisecond)})
      {reply, rest} = pop(Map.get(s.set, mac, []))
      s = %{s | set: Map.put(s.set, mac, rest)}
      s = if reply == :ok and opts[:ack], do: report(s, mac, batch), else: s
      {reply, s}
    end

    # A group or broadcast frame: replies from its own script, and
    # `on_frame` runs first (e.g. to change the mesh after planning).
    defp handle({kind, _who, batch, _opts} = req, s) when kind in [:group_set, :broadcast_set] do
      send(s.test, {:lights, req})
      send(s.test, {:frame_at, kind, System.monotonic_time(:millisecond)})
      s = s.on_frame.(req, s)
      {reply, rest} = pop(Map.fetch!(s, kind))
      s = Map.put(s, kind, rest)
      hears = if is_function(s.hears, 1), do: s.hears.(batch), else: s.hears
      s = if reply == :ok, do: Enum.reduce(hears, s, &report(&2, &1, batch)), else: s
      {reply, s}
    end

    # Group views as `Lights.groups/1` gives them (`:groups` in the script);
    # `on_groups` runs on every read (the count includes this one).
    defp handle(:groups, s) do
      s = %{s | groups_reads: s.groups_reads + 1}
      s = s.on_groups.(s)
      {{:ok, %{groups: s.groups, slots: %{}}}, s}
    end

    # `on_all` runs on every read (the count includes this one), e.g. to
    # replace the mesh while a read is in flight; `all` scripts replies
    # (`:ok` reads the bulbs).
    defp handle(:all, s) do
      s = %{s | all_reads: s.all_reads + 1}
      s = s.on_all.(s)
      {reply, rest} = pop(s.all)
      s = %{s | all: rest}

      case reply do
        :ok -> {{:ok, for({mac, b} <- s.bulbs, do: Map.put(b, :mac, mac))}, s}
        error -> {error, s}
      end
    end

    defp handle({:status, mac}, s) do
      send(s.test, {:lights, {:status, mac}})
      {{:ok, %{dps: get_in(s.bulbs, [mac, :dps]) || %{}}}, s}
    end

    # Every send is refused for capacity (and not recorded) until
    # `refuse_until` (monotonic ms).
    defp refusing(%{refuse_until: until} = s, {kind, _, _, _})
         when is_integer(until) and kind in [:set, :group_set, :broadcast_set] do
      if System.monotonic_time(:millisecond) < until do
        send(s.test, {:lights, :refused})
        {:error, :queue_full}
      end
    end

    defp refusing(_s, _request), do: nil

    defp pop([]), do: {:ok, []}
    defp pop([reply | rest]), do: {reply, rest}

    defp report(s, mac, batch) do
      s = %{s | clock: s.clock + 1}
      sent = Commands.expected(batch)
      bulb = Map.get(s.bulbs, mac, %{dps: %{}, last_report_ms: nil})

      stamps =
        Map.merge(
          Map.get(bulb, :dp_reported_at, %{}),
          Map.new(sent, fn {dp, _} -> {dp, s.clock} end)
        )

      bulb =
        Map.merge(bulb, %{
          dps: Map.merge(bulb.dps, sent),
          last_report_ms: s.clock,
          dp_reported_at: stamps
        })

      %{s | bulbs: Map.put(s.bulbs, mac, bulb)}
    end
  end

  defp start(opts \\ []) do
    test = self()
    {script, opts} = Keyword.pop(opts, :script, %{})

    agent =
      start_supervised!(
        Supervisor.child_spec(
          {Agent,
           fn ->
             Map.merge(
               %{
                 test: test,
                 set: %{},
                 group_set: [],
                 broadcast_set: [],
                 groups: [],
                 hears: [],
                 bulbs: %{},
                 clock: 0,
                 ids: @ids,
                 all_reads: 0,
                 all: [],
                 on_all: & &1,
                 groups_reads: 0,
                 on_groups: & &1,
                 on_frame: fn _req, s -> s end,
                 on_set: fn _mac, s -> s end,
                 on_air: []
               },
               script
             )
           end},
          id: make_ref()
        )
      )

    defaults = [
      name: nil,
      lights: FakeLights,
      lights_opts: [server: agent],
      members: fn
        1 -> {:ok, [@a, @b, @c]}
        3 -> {:ok, [@b, @c]}
        5 -> {:ok, [@d]}
        _ -> :error
      end,
      push: &send(test, {:push, &1}),
      device_ids: fn -> Agent.get(agent, & &1.ids) end,
      inventory: fn -> Agent.get(agent, &inventory/1) end,
      radio_status: fn -> Agent.get(agent, &radio_status/1) end,
      radio_poll_ms: 10,
      # Status-driven pushes only where a test asks for them.
      push_debounce_ms: 60_000,
      settings: fn -> @settings end,
      subscribe: false,
      window_ms: 20,
      retry_ms: 1,
      max_retry_ms: 5,
      followup_gap_ms: 0,
      presence: test,
      max_followups: 10
    ]

    {:ok, pid} = Commander.start_link(Keyword.merge(defaults, opts))
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {pid, agent}
  end

  defp inventory(%{inventory: inventory}), do: inventory
  defp inventory(s), do: {:ok, for({{:bulb, mac}, _id} <- s.ids, do: mac)}

  defp cmd(target, request, key \\ 77, device_id \\ nil) do
    %{
      target: target,
      key: key,
      device_id: device_id || Map.fetch!(@ids, target),
      settings: @settings,
      request: request
    }
  end

  defp cb(value), do: %Req{has_color_brightness: true, color_brightness: value}

  defp new_mesh(agent, changes),
    do: Agent.update(agent, fn s -> %{s | ids: Map.merge(s.ids, changes)} end)

  defp on, do: %Req{has_state: true, state: true}

  defp temp(mireds),
    do: %Req{
      has_brightness: true,
      brightness: 1.0,
      has_color_temperature: true,
      color_temperature: mireds
    }

  defp warm_full_on do
    %Req{
      has_state: true,
      state: true,
      has_brightness: true,
      brightness: 1.0,
      has_color_mode: true,
      color_mode: :COLOR_MODE_COLOR_TEMPERATURE,
      has_color_temperature: true,
      color_temperature: 370.0
    }
  end

  # Waits until no command has work left (timers included). The state is
  # read once more after: the Radio's reports of the last frames, sent
  # while they were handled, are then in.
  defp idle(pid, deadline \\ System.monotonic_time(:millisecond) + 10_000) do
    state = :sys.get_state(pid)

    cond do
      state.jobs == %{} and state.shared == %{} -> :sys.get_state(pid)
      System.monotonic_time(:millisecond) > deadline -> flunk("commands still running")
      true -> wait_and_idle(pid, deadline)
    end
  end

  defp wait_and_idle(pid, deadline) do
    Process.sleep(5)
    idle(pid, deadline)
  end

  defp now, do: System.monotonic_time(:millisecond)

  @groups [%{local_id: 1, members: [@a, @b, @c]}, %{local_id: 3, members: [@b, @c]}]

  # A Resolver status: `bulbs` as {mac, dps, dps_at}.
  defp status(bulbs, groups \\ @groups) do
    %{
      bulbs:
        for {mac, dps, at} <- bulbs do
          %{mac: mac, dps: dps, dp_at: Map.new(dps, fn {dp, _v} -> {dp, at} end), dps_at: at}
        end,
      groups: groups
    }
  end

  defp report(pid, bulbs) do
    send(pid, {:tuya_mesh_status, status(bulbs)})
    flushed(pid)
  end

  # Pushes what is waiting now: fires the armed debounce timer (its own
  # message comes later with a stale token and is ignored).
  defp flushed(pid, deadline \\ System.monotonic_time(:millisecond) + 10_000) do
    state = :sys.get_state(pid)

    cond do
      state.flush == nil and MapSet.size(state.dirty) == 0 ->
        state

      System.monotonic_time(:millisecond) > deadline ->
        flunk("pushes still pending")

      match?({_token, _tref}, state.flush) ->
        {token, _tref} = state.flush
        send(pid, {:flush, token})
        flushed(pid, deadline)

      true ->
        flunk("lights dirty with no flush armed")
    end
  end

  # Every push so far, by device id, in order.
  defp pushes(acc \\ []) do
    receive do
      {:push, %LightStateResponse{} = r} -> pushes([r | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp key_of({:bulb, mac}),
    do:
      UniversalProxy.TuyaMesh.Entities.key_for(
        UniversalProxy.TuyaMesh.Entities.object_id({:bulb, mac, :light})
      )

  defp key_of({:group, gid}),
    do:
      UniversalProxy.TuyaMesh.Entities.key_for(
        UniversalProxy.TuyaMesh.Entities.object_id({:group, gid, :light})
      )

  defp of(pushed, device_id), do: Enum.filter(pushed, &(&1.device_id == device_id))

  defp last_push(pushed, device_id),
    do: pushed |> Enum.filter(&(&1.device_id == device_id)) |> List.last()

  # The Radio's queue as the test sets it (`:radio_queued`, default empty;
  # `:down` for a Radio that doesn't answer).
  defp radio_status(s) do
    case Map.get(s, :radio_queued, 0) do
      :down -> {:error, :not_running}
      queued -> {:ok, %{queued: queued}}
    end
  end

  defp flush_activity(n \\ 0) do
    receive do
      {:"$gen_cast", {:command_activity, _hold}} -> flush_activity(n + 1)
    after
      0 -> n
    end
  end

  defp refusals(n \\ 0) do
    receive do
      {:lights, :refused} -> refusals(n + 1)
    after
      0 -> n
    end
  end

  defp last_group_set(last \\ nil) do
    receive do
      {:lights, {:group_set, _gid, batch, _opts}} -> last_group_set(batch)
      {:lights, :refused} -> last_group_set(last)
    after
      0 -> last
    end
  end

  # Every set's MAC and call time, in order.
  defp set_times(acc \\ []) do
    receive do
      {:set_at, mac, at} -> set_times([{mac, at} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp sets(acc \\ []) do
    receive do
      {:lights, {:set, mac, batch, _opts}} -> sets([{mac, batch} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "bulb" do
    test "batches go out in order, acked, then the optimistic state is pushed" do
      {pid, _agent} = start()
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)

      assert_receive {:lights, {:status, @a}}, 2_000
      assert_receive {:lights, {:set, @a, [on: true, mode: :white, temp: 0], [ack: true]}}, 2_000
      assert_receive {:lights, {:set, @a, [brightness: 1000], [ack: true]}}, 2_000

      assert_receive {:push, %LightStateResponse{} = r}, 2_000
      assert %{device_id: 5, state: true, brightness: 1.0} = r
      assert r.color_mode == :COLOR_MODE_COLOR_TEMPERATURE
      assert r.color_temperature == 370.0
      assert idle(pid).jobs == %{}
    end

    test "busy and queue_full are retried, then it goes on" do
      script = %{set: %{@a => [{:error, :busy}, {:error, :queue_full}, :ok]}}
      {pid, _agent} = start(script: script)

      Commander.command(cmd({:bulb, @a}, on()), pid)
      idle(pid)

      assert sets() == List.duplicate({@a, [on: true]}, 3)
      assert_received {:push, %LightStateResponse{state: true}}
    end

    test "a command that can't be sent within the bound is dropped, pushing nothing" do
      {pid, agent} = start(stale_ms: 100)
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 60_000))

      Commander.command(cmd({:bulb, @a}, on()), pid)
      idle(pid)

      assert :sys.get_state(pid).jobs == %{}
      assert sets() == []
      refute_received {:push, _}
    end

    test "capacity refusals well past the old retry cap still end in the command running" do
      {pid, agent} = start(max_retry_ms: 20)
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 400))

      Commander.command(cmd({:bulb, @a}, on()), pid)
      idle(pid)

      assert [{@a, [on: true]}] = sets()
      assert refusals() > 5
      assert_received {:push, %LightStateResponse{state: true}}
    end

    test "two rapid commands to different lights both complete" do
      script = %{set: %{@b => [{:error, :queue_full}, {:error, :queue_full}, :ok]}}
      {pid, _agent} = start(script: script)

      Commander.command(cmd({:bulb, @a}, on()), pid)
      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      assert {@a, [on: true]} in sets()
      assert_received {:push, %LightStateResponse{device_id: 5, state: true}}
      assert_received {:push, %LightStateResponse{device_id: 7, state: false}}
    end

    test "each command tells Presence to hold off pings" do
      {pid, _agent} = start()
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:"$gen_cast", {:command_activity, 5_000}}, 2_000
      idle(pid)
    end

    test "any other error stops the command" do
      script = %{set: %{@a => [{:error, :not_ready}]}}
      {pid, _agent} = start(script: script)

      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)

      assert [{@a, [on: true, mode: :white, temp: 0]}] = sets()
      refute_received {:push, _}
    end

    test "a light whose on/off is unknown gets no optimistic push" do
      {pid, _agent} = start()
      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 0.5}), pid)
      idle(pid)

      assert [{@a, [brightness: 500]}] = sets()
      refute_received {:push, _}
    end

    test "the view carries over: a later brightness keeps the colour" do
      {pid, _agent} = start()

      red = %Req{has_state: true, state: true, has_rgb: true, red: 1.0, green: 0.0, blue: 0.0}
      Commander.command(cmd({:bulb, @a}, red), pid)
      idle(pid)
      assert [{@a, [on: true, mode: :colour, colour: {0, 100, 100}]}] = sets()
      assert_received {:push, %{color_mode: :COLOR_MODE_RGB}}

      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 0.2}), pid)
      idle(pid)
      assert [{@a, [colour: {0, 100, 20}]}] = sets()
      assert_received {:push, %{color_mode: :COLOR_MODE_RGB, brightness: 0.2, red: 1.0}}
    end

    test "a newer command supersedes the older one's remaining batches and retries" do
      script = %{set: %{@a => [{:error, :busy}]}}
      {pid, _agent} = start(script: script, retry_ms: 200)

      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      assert_receive {:lights, {:set, @a, [on: true, mode: :white, temp: 0], _}}, 2_000

      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      assert sets() == [{@a, [on: false]}]

      assert_received {:push, %LightStateResponse{state: false}}
      refute_received {:push, %LightStateResponse{state: true}}
    end

    test "colour brightness is kept apart from brightness, so repeats are stable" do
      {pid, _agent} = start()

      red = %Req{has_state: true, state: true, has_rgb: true, red: 1.0, green: 0.0, blue: 0.0}
      Commander.command(cmd({:bulb, @a}, red), pid)
      idle(pid)
      assert [{@a, [on: true, mode: :colour, colour: {0, 100, 100}]}] = sets()

      for {request, v} <- [
            {cb(0.5), 50},
            {cb(0.5), 50},
            {%Req{has_brightness: true, brightness: 0.4}, 20},
            {cb(1.0), 40},
            {cb(1.0), 40}
          ] do
        Commander.command(cmd({:bulb, @a}, request), pid)
        idle(pid)
        assert [{@a, [colour: {0, 100, ^v}]}] = sets()
      end

      assert %{brightness: 0.4, color_brightness: 1.0} =
               :sys.get_state(pid).views[{:bulb, @a}].dps
    end

    test "a brightness frame that failed leaves the kept brightness as it was" do
      script = %{set: %{@a => [:ok, :ok, {:error, :not_ready}]}}
      {pid, _agent} = start(script: script)

      red = %Req{has_state: true, state: true, has_rgb: true, red: 1.0, green: 0.0, blue: 0.0}
      Commander.command(cmd({:bulb, @a}, red), pid)
      idle(pid)
      assert [_red] = sets()

      white = %{warm_full_on() | brightness: 0.3}
      Commander.command(cmd({:bulb, @a}, white), pid)
      idle(pid)
      assert [{@a, [on: true, mode: :white, temp: 0]}, {@a, [brightness: 300]}] = sets()
      assert :sys.get_state(pid).views[{:bulb, @a}].dps.brightness == 1.0

      green = %Req{has_rgb: true, red: 0.0, green: 1.0, blue: 0.0}
      Commander.command(cmd({:bulb, @a}, green), pid)
      idle(pid)
      assert [{@a, [mode: :colour, colour: {120, 100, 100}]}] = sets()
    end

    test "nothing mappable sends nothing" do
      {pid, _agent} = start()
      Commander.command(cmd({:bulb, @a}, %Req{has_effect: true, effect: "x"}), pid)
      idle(pid)
      assert sets() == []
    end
  end

  describe "light state" do
    @on_white %{1 => true, 2 => 0, 3 => 1000, 4 => 0}
    @off %{1 => false, 2 => 0, 3 => 1000, 4 => 0}

    test "a group command, then member reports: members pushed, groups re-derived" do
      {pid, _agent} = start(push_debounce_ms: 10)
      report(pid, [])

      Commander.command(cmd({:group, 1}, on()), pid)
      idle(pid)
      flushed(pid)
      # The group's own optimistic state at once (no member known yet).
      assert %{state: true} = last_push(pushes(), 6)

      at = now()
      report(pid, for(mac <- [@a, @b, @c], do: {mac, @on_white, at}))
      pushed = pushes()

      for id <- [5, 7, 8] do
        assert %{state: true, brightness: 1.0, color_temperature: 370.0} = last_push(pushed, id)
      end

      # Group 3 (B, C) is derived too; group 1 already showed on.
      assert %{state: true} = last_push(pushed, 11)
      assert key_of({:group, 3}) == last_push(pushed, 11).key
      assert key_of({:bulb, @a}) == last_push(pushed, 5).key
    end

    test "overlapping groups stay consistent: 'all' off clears a stale 'on'" do
      {pid, _agent} = start(push_debounce_ms: 10)
      at = now()
      report(pid, for(mac <- [@a, @b, @c], do: {mac, @off, at}))
      _ = pushes()

      # Group 3 is turned on (optimistic, members follow), then group 1 off.
      Commander.command(cmd({:group, 3}, on()), pid)
      idle(pid)
      flushed(pid)
      assert %{state: true} = last_push(pushes(), 11)

      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      idle(pid)
      flushed(pid)
      pushed = pushes()
      assert %{state: false} = last_push(pushed, 6)
      assert %{state: false} = last_push(pushed, 11)

      # The bulbs then report off: nothing changes, nothing more is pushed.
      later = now() + 1
      report(pid, for(mac <- [@a, @b, @c], do: {mac, @off, later}))
      assert pushes() == []
    end

    test "a real report supersedes only what was set before it" do
      {pid, _agent} = start(push_debounce_ms: 10)
      at = now()
      report(pid, [{@a, @on_white, at}])
      assert [%{device_id: 5, brightness: 1.0}] = of(pushes(), 5)

      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 0.5}), pid)
      idle(pid)
      assert %{brightness: 0.5} = last_push(pushes(), 5)

      # A report older than the send: its brightness doesn't win.
      report(pid, [{@a, Map.put(@on_white, 1, true), at + 1}])
      assert of(pushes(), 5) == []

      # A newer one does.
      report(pid, [{@a, @on_white, now() + 1}])
      assert [%{device_id: 5, brightness: 1.0}] = of(pushes(), 5)
    end

    test "a reported colour resets components its v doesn't match" do
      {pid, _agent} = start(push_debounce_ms: 10)
      report(pid, [{@a, %{1 => true, 2 => 1, 11 => <<120::16, 100, 40>>}, now()}])

      assert [%{device_id: 5, brightness: 0.4, color_brightness: 1.0}] = of(pushes(), 5)

      assert %{brightness: 0.4, color_brightness: 1.0, peak: 1.0} =
               :sys.get_state(pid).views[{:bulb, @a}].dps
    end

    test "no push for unknown on/off, a stale sub-device, or an unchanged state" do
      {pid, _agent} = start(push_debounce_ms: 10)
      at = now()

      report(pid, [{@a, %{3 => 500}, at}, {"FFFFFFFFFFFF", @on_white, at}])
      assert pushes() == []

      report(pid, [{@a, @on_white, at + 1}])
      assert [_] = of(pushes(), 5)
      report(pid, [{@a, @on_white, at + 5}])
      assert pushes() == []
    end

    test "a burst of reports is one push per light" do
      {pid, _agent} = start(push_debounce_ms: 100)
      at = now()

      for {dps, i} <- Enum.with_index([@off, @on_white, %{@on_white | 3 => 300}]) do
        send(pid, {:tuya_mesh_status, status([{@a, dps, at + i}])})
      end

      flushed(pid)

      assert [%{device_id: 5, state: true, brightness: 0.3}] = of(pushes(), 5)
    end

    test "a ping after a local send never brings an old report back" do
      {pid, _agent} = start(push_debounce_ms: 10)
      at = now()
      report(pid, [{@a, @on_white, at}])

      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 0.5}), pid)
      idle(pid)
      flushed(pid)
      _ = pushes()

      # The ping reply moved no DP's report time: the same stamps again.
      send(pid, {:tuya_mesh_status, status([{@a, @on_white, at}])})
      flushed(pid)
      assert pushes() == []
      assert :sys.get_state(pid).views[{:bulb, @a}].dps[3] == 500
    end

    test "a group whose members change is derived again without a report" do
      {pid, _agent} = start(push_debounce_ms: 10)
      at = now()
      groups = [%{local_id: 3, members: [@b]}]

      send(pid, {:tuya_mesh_status, status([{@b, @on_white, at}, {@c, @off, at}], groups)})
      flushed(pid)
      assert %{state: true} = last_push(pushes(), 11)

      # Group 3 moves from the on bulb to the off one; nothing reports.
      send(pid, {:tuya_mesh_status, status([], [%{local_id: 3, members: [@c]}])})
      flushed(pid)
      assert %{state: false} = last_push(pushes(), 11)

      # A new group over known bulbs gets its state at once.
      send(
        pid,
        {:tuya_mesh_status,
         status([], [%{local_id: 3, members: [@c]}, %{local_id: 1, members: [@b]}])}
      )

      flushed(pid)
      assert [%{device_id: 6, state: true}] = pushes()
    end

    test "a settings change re-encodes every light, kept initial states too" do
      settings = start_supervised!({Agent, fn -> @settings end}, id: :settings)
      read_settings = fn -> Agent.get(settings, & &1) end

      {pid, _agent} =
        start(push_debounce_ms: 10, states_table: :unnamed, settings: read_settings)

      report(pid, [{@a, @on_white, now()}])
      assert %{color_temperature: 370.0} = last_push(pushes(), 5)

      Agent.update(settings, fn _ -> %{@settings | invert: true} end)
      send(pid, {:tuya_mesh_store, :settings_changed})
      flushed(pid)

      assert %{color_temperature: 154.0} = last_push(pushes(), 5)
      states = Commander.light_states(:sys.get_state(pid).states)
      assert [%{color_temperature: 154.0}] = of(states, 5)
    end

    test "a group under a new sub-device gets its state again without a report" do
      {pid, agent} = start(push_debounce_ms: 10)
      report(pid, for(mac <- [@a, @b, @c], do: {mac, @on_white, now()}))
      assert %{state: true} = last_push(pushes(), 6)

      # A new mesh keeps group 1's local id and members, not its sub-device.
      new_mesh(agent, %{{:group, 1} => 42})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      flushed(pid)

      assert [%{device_id: 42, state: true}] = of(pushes(), 42)
    end

    test "an all-off group keeps its mode and colour for the next on" do
      {pid, _agent} = start(push_debounce_ms: 10, script: %{hears: [@a, @b, @c]})
      colour = %{1 => true, 2 => 1, 11 => <<120::16, 100, 100>>}
      report(pid, for(mac <- [@a, @b, @c], do: {mac, colour, now()}))
      assert %{color_mode: :COLOR_MODE_RGB} = last_push(pushes(), 6)

      off = %{colour | 1 => false}
      report(pid, for(mac <- [@a, @b, @c], do: {mac, off, now() + 1}))
      assert %{state: false, color_mode: :COLOR_MODE_RGB} = last_push(pushes(), 6)

      # On at half brightness, no mode: still the colour's v, not DP3.
      on_half = %Req{has_state: true, state: true, has_brightness: true, brightness: 0.5}
      Commander.command(cmd({:group, 1}, on_half), pid)
      assert_receive {:lights, {:group_set, 1, [on: true, colour: {120, 100, 50}], _}}, 2_000
      idle(pid)
    end

    test "a view dropped by an identity blip is rebuilt from the retained report" do
      {pid, agent} = start(push_debounce_ms: 10, states_table: :unnamed)
      at = now()
      report(pid, [{@a, @on_white, at}])
      assert [_] = of(Commander.light_states(:sys.get_state(pid).states), 5)

      # The Store briefly answers without any sub-device.
      Agent.update(agent, &%{&1 | ids: %{}})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      flushed(pid)
      refute Map.has_key?(:sys.get_state(pid).views, {:bulb, @a})

      # Back; the Resolver's next status carries the same retained stamps.
      Agent.update(agent, &%{&1 | ids: @ids})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      report(pid, [{@a, @on_white, at}])

      assert [%LightStateResponse{state: true}] =
               of(Commander.light_states(:sys.get_state(pid).states), 5)
    end

    test "a member's report older than a group send never wins, even before it is known" do
      {pid, _agent} = start(push_debounce_ms: 10)
      report(pid, [])
      before = now()

      Commander.command(cmd({:group, 1}, on()), pid)
      idle(pid)
      flushed(pid)
      assert %{state: true} = last_push(pushes(), 6)

      # A's off report, sent before the group's on, arrives late.
      report(pid, [{@a, @off, before - 1}])
      assert of(pushes(), 5) == []
      assert of(pushes(), 6) == []

      # A report after the send is taken.
      report(pid, [{@a, @off, now() + 1}])
      pushed = pushes()
      assert %{state: false} = last_push(pushed, 5)
      assert %{state: false} = last_push(pushed, 6)
    end

    test "a member's report older than a diverted direct send never wins, even before it is known" do
      script = %{group_set: [{:error, :busy}]}
      {pid, _agent} = start(push_debounce_ms: 10, script: script, retry_ms: 100)
      report(pid, [])
      before = now()

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000
      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}, 99, 7), pid)
      idle(pid)
      flushed(pid)
      assert {@a, [on: true]} in sets()
      _ = pushes()

      # A's off report, sent before the diverted on, arrives late.
      report(pid, [{@a, @off, before - 1}])
      assert of(pushes(), 5) == []
      refute Map.has_key?(:sys.get_state(pid).views[{:bulb, @a}].dps, 1)

      report(pid, [{@a, @off, now() + 1}])
      assert %{state: false} = last_push(pushes(), 5)
    end

    test "a view rebuilt by a group send after an identity blip takes the retained report" do
      {pid, agent} = start(push_debounce_ms: 10)
      at = now()
      report(pid, [{@a, @on_white, at}])

      Agent.update(agent, &%{&1 | ids: %{}})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      flushed(pid)
      refute Map.has_key?(:sys.get_state(pid).views, {:bulb, @a})

      # Back, and a group send stamps A before the Resolver's next status.
      Agent.update(agent, &%{&1 | ids: @ids})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      Commander.command(cmd({:group, 1}, on()), pid)
      idle(pid)
      assert :sys.get_state(pid).views[{:bulb, @a}].dps == %{}

      # The same retained stamps: every DP the send didn't touch is taken.
      report(pid, [{@a, @on_white, at}])
      assert %{2 => 0, 3 => 1000, 4 => 0} = :sys.get_state(pid).views[{:bulb, @a}].dps
    end

    test "what was pushed is kept for new connections" do
      {pid, _agent} = start(push_debounce_ms: 10, states_table: :unnamed)
      report(pid, [{@a, @on_white, now()}])

      states = Commander.light_states(:sys.get_state(pid).states)
      assert [%LightStateResponse{state: true}] = of(states, 5)
      # A's groups were derived from it.
      assert [%LightStateResponse{state: true}] = of(states, 6)
    end
  end

  describe "saved light states" do
    @on_white %{1 => true, 2 => 0, 3 => 1000, 4 => 0}
    @off %{1 => false, 2 => 0, 3 => 1000, 4 => 0}

    test "seed the initial states at start, groups derived from them" do
      saved = %{@a => @on_white, @b => @off, "FFFFFFFFFFFF" => @on_white}

      {pid, _agent} =
        start(push_debounce_ms: 10, states_table: :unnamed, saved_states: fn -> saved end)

      # The groups come with the first status (no bulb reported yet).
      report(pid, [])
      states = Commander.light_states(:sys.get_state(pid).states)

      assert [%{state: true, brightness: 1.0}] = of(states, 5)
      assert [%{state: false}] = of(states, 7)
      # Group 1 (A, B, C): A on; group 3 (B, C): B off, C unknown.
      assert [%{state: true}] = of(states, 6)
      assert [%{state: false}] = of(states, 11)
      # No sub-device, no state.
      assert length(states) == 4
    end

    test "a seed loses to any report Lights holds, however old its stamps" do
      {pid, _agent} =
        start(push_debounce_ms: 10, saved_states: fn -> %{@a => %{@on_white | 3 => 500}} end)

      flushed(pid)
      assert [%{state: true, brightness: 0.5}] = of(pushes(), 5)

      # Only DP1 reported, stamped long before the seed was read: taken,
      # the seeded brightness kept.
      report(pid, [{@a, %{1 => false}, -1_000_000}])
      assert [%{state: false, brightness: 0.5}] = of(pushes(), 5)
    end

    test "a seed loses to a command, which starts from it" do
      {pid, _agent} = start(push_debounce_ms: 10, saved_states: fn -> %{@a => @off} end)
      flushed(pid)
      assert [%{state: false}] = of(pushes(), 5)

      Commander.command(cmd({:bulb, @a}, on()), pid)
      # Known from the seed: only DP1 goes, and Lights isn't asked.
      assert_receive {:lights, {:set, @a, [on: true], _}}, 2_000
      refute_received {:lights, {:status, @a}}
      idle(pid)
      assert %{state: true, brightness: 1.0} = last_push(pushes(), 5)
    end

    test "every pushed bulb state is saved, its state DPs only; groups aren't" do
      test = self()

      {pid, _agent} =
        start(push_debounce_ms: 10, save_state: &send(test, {:saved, &1, &2}))

      report(pid, [{@a, Map.put(@on_white, 21, 3), now()}])
      assert last_push(pushes(), 6)

      assert_received {:saved, @a, %{1 => true, 2 => 0, 3 => 1000, 4 => 0} = saved}
      refute Map.has_key?(saved, 21)
      refute_received {:saved, _, _}

      # An unchanged state isn't pushed, so not saved again.
      report(pid, [{@a, @on_white, now() + 1}])
      refute_received {:saved, _, _}
    end

    test "a state DP change the response doesn't show is saved too" do
      test = self()

      {pid, _agent} =
        start(push_debounce_ms: 10, save_state: &send(test, {:saved, &1, &2}))

      white = Map.put(@on_white, 11, <<120::16, 100, 100>>)
      report(pid, [{@a, white, now()}])
      assert [_] = of(pushes(), 5)
      assert_received {:saved, @a, %{11 => <<120::16, 100, 100>>}}

      # A new colour while white: the same response, a new state.
      report(pid, [{@a, %{11 => <<240::16, 100, 100>>}, now() + 1}])
      assert of(pushes(), 5) == []
      assert_received {:saved, @a, %{2 => 0, 11 => <<240::16, 100, 100>>}}
    end

    test "a subscription that comes late seeds what the Store kept meanwhile" do
      pubsub = :"commander_seed_pubsub_#{System.unique_integer([:positive])}"
      saved = start_supervised!({Agent, fn -> %{} end}, id: :saved)

      {pid, _agent} =
        start(
          push_debounce_ms: 10,
          subscribe: true,
          pubsub: pubsub,
          resubscribe_ms: 20,
          status: fn -> status([]) end,
          saved_states: fn -> Agent.get(saved, & &1) end
        )

      # Started, nothing seeded; the Store comes up (its :ready unheard)
      # while PubSub is down.
      _ = :sys.get_state(pid)
      Agent.update(saved, fn _ -> %{@b => @off} end)
      refute_receive {:push, _}, 50
      start_supervised!({Phoenix.PubSub, name: pubsub}, id: :seed_pubsub)

      assert_receive {:push, %LightStateResponse{device_id: 7, state: false}}, 2_000
      assert Registry.keys(pubsub, pid) != []
    end

    test "a restarted Store gets every known bulb again, changed or not" do
      test = self()

      {pid, _agent} =
        start(push_debounce_ms: 10, save_state: &send(test, {:saved, &1, &2}))

      report(pid, [{@a, @on_white, now()}, {@b, %{3 => 500}, now()}])
      assert_received {:saved, @a, %{1 => true}}
      refute_received {:saved, _, _}

      # It may have lost a held change in a crash: A goes again, and B,
      # whose on/off is unknown, doesn't. Nothing is pushed to HA.
      _ = pushes()
      send(pid, {:tuya_mesh_store, :ready})
      flushed(pid)
      assert_received {:saved, @a, %{1 => true, 3 => 1000}}
      refute_received {:saved, _, _}
      assert pushes() == []
    end

    test "after an inventory change, the next unchanged state is saved again" do
      test = self()

      {pid, _agent} =
        start(push_debounce_ms: 10, save_state: &send(test, {:saved, &1, &2}))

      report(pid, [{@a, @on_white, now()}])
      assert_received {:saved, @a, _}

      # The Store may have dropped it: nothing is restored eagerly...
      send(pid, {:tuya_mesh_store, :inventory_changed})
      flushed(pid)
      refute_received {:saved, _, _}

      # ...but the next report, the same state, is saved.
      report(pid, [{@a, @on_white, now() + 1}])
      assert_received {:saved, @a, %{1 => true}}
    end

    test "a Store that starts late seeds the bulbs still unknown" do
      saved = start_supervised!({Agent, fn -> %{} end}, id: :saved)

      {pid, _agent} =
        start(push_debounce_ms: 10, saved_states: fn -> Agent.get(saved, & &1) end)

      at = now()
      report(pid, [{@a, @on_white, at}])
      assert [%{state: true}] = of(pushes(), 5)

      Agent.update(saved, fn _ -> %{@a => @off, @b => @off} end)
      send(pid, {:tuya_mesh_store, :ready})
      flushed(pid)

      # A has a view already; B is seeded.
      pushed = pushes()
      assert of(pushed, 5) == []
      assert [%{state: false}] = of(pushed, 7)
    end
  end

  describe "subscriptions" do
    test "a PubSub down at start is retried, then a fresh status is read" do
      pubsub = :"commander_late_pubsub_#{System.unique_integer([:positive])}"
      test = self()

      {pid, _agent} =
        start(
          subscribe: true,
          pubsub: pubsub,
          resubscribe_ms: 20,
          status: fn ->
            send(test, :status_read)
            status([])
          end
        )

      refute_received :status_read
      start_supervised!({Phoenix.PubSub, name: pubsub}, id: :late_pubsub)

      assert_receive :status_read, 2_000
      _ = :sys.get_state(pid)

      topics = Registry.keys(pubsub, pid) |> Enum.sort()

      assert topics ==
               Enum.sort([UniversalProxy.TuyaMesh.Store.topic(), UniversalProxy.TuyaMesh.topic()])

      # Retries stop once subscribed: never held twice.
      Process.sleep(60)
      assert Registry.keys(pubsub, pid) |> Enum.sort() == topics
    end
  end

  describe "group" do
    test "members that didn't confirm get direct follow-ups; confirmers don't" do
      {pid, _agent} = start(script: %{hears: [@a]})

      Commander.command(cmd({:group, 1}, warm_full_on(), 88), pid)

      assert_receive {:lights, {:group_set, 1, [on: true, mode: :white, temp: 0], [ack: true]}},
                     2_000

      assert_receive {:lights, {:group_set, 1, [brightness: 1000], [ack: true]}}, 2_000
      assert_receive {:push, %LightStateResponse{device_id: 6, state: true}}, 2_000

      idle(pid)
      followups = sets()

      for mac <- [@b, @c] do
        assert {mac, [on: true, mode: :white, temp: 0]} in followups
        assert {mac, [brightness: 1000]} in followups
      end

      refute Enum.any?(followups, &match?({@a, _}, &1))
      assert length(followups) == 4
    end

    test "a member that reported only part gets only what it is missing" do
      # B heard the first frame only (its report for the second is missing).
      {pid, agent} = start(script: %{hears: [@a, @b]})

      Commander.command(cmd({:group, 1}, warm_full_on()), pid)
      assert_receive {:lights, {:group_set, 1, [brightness: 1000], _}}, 2_000

      Agent.update(agent, fn s ->
        put_in(s, [:bulbs, @b, :dps], Map.delete(s.bulbs[@b].dps, 3))
      end)

      idle(pid)
      followups = sets()
      assert {@b, [brightness: 1000]} in followups
      refute {@b, [on: true, mode: :white, temp: 0]} in followups
      refute Enum.any?(followups, &match?({@a, _}, &1))
    end

    test "follow-ups are capped per command" do
      {pid, _agent} = start(max_followups: 1)
      Commander.command(cmd({:group, 1}, on()), pid)
      idle(pid)
      assert [{_mac, [on: true]}] = sets()
    end

    test "busy follow-ups wait for capacity, then every bulb gets its own" do
      script = %{set: %{@a => List.duplicate({:error, :busy}, 8)}}
      {pid, _agent} = start(script: script)

      Commander.command(cmd({:group, 1}, on()), pid)
      idle(pid)

      followups = sets()
      assert Enum.count(followups, &match?({@a, _}, &1)) == 9
      assert {@b, [on: true]} in followups
      assert {@c, [on: true]} in followups
    end

    test "follow-ups don't starve a new command for another light" do
      {pid, _agent} = start(followup_gap_ms: 1_000)

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:set, first, [on: true], _}}, 1_000

      Commander.command(cmd({:bulb, @d}, on()), pid)
      idle(pid)

      [next | rest] = sets()
      assert next == {@d, [on: true]}
      assert length(rest) == 2
      refute {first, [on: true]} in rest
    end

    test "follow-ups of two groups share one pacing, and a user command goes first" do
      gap = 300
      {pid, _agent} = start(followup_gap_ms: gap)

      # Nobody hears either broadcast: group 1 (A, B, C) and group 5 (D)
      # both run a follow-up pass at once.
      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:group, 5}, on()), pid)
      assert_receive {:lights, {:set, _first, [on: true], _}}, 2_000

      Commander.command(cmd({:bulb, @e}, on()), pid)
      idle(pid)

      sent = set_times()
      followups = Enum.reject(sent, &match?({@e, _}, &1))
      assert length(followups) == 4

      for [{_m1, t1}, {_m2, t2}] <- Enum.chunk_every(followups, 2, 1, :discard),
          do: assert(t2 - t1 >= gap)

      # The user command went before the second follow-up.
      assert [{_first, _}, {@e, _} | _] = sent
    end

    test "a confirmation pass during a capacity hold only plans" do
      script = %{set: %{@e => [{:error, :queue_full}, :ok]}}
      {pid, _agent} = start(script: script, retry_ms: 300, max_retry_ms: 300)

      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:bulb, @e}, on()), pid)
      idle(pid)

      # The refused user frame, then (after the hold) that frame again,
      # and only then the follow-ups the check planned during the hold.
      assert [{@e, _}, {@e, _} | followups] = sets()
      assert length(followups) == 3
    end

    test "a newer command arriving during a failed send is admitted before the next old frame" do
      # A's follow-up fails; while that call runs, B is turned off.
      off = cmd({:bulb, @b}, %Req{has_state: true, state: false})

      on_set = fn
        @a, %{commander: commander} = s ->
          Commander.command(off, commander)
          s

        _mac, s ->
          s
      end

      {pid, agent} = start(script: %{set: %{@a => [{:error, :not_ready}]}, on_set: on_set})
      Agent.update(agent, &Map.put(&1, :commander, pid))

      Commander.command(cmd({:group, 1}, on()), pid)
      idle(pid)

      followups = sets()
      assert {@b, [on: false]} in followups
      refute {@b, [on: true]} in followups
      assert {@c, [on: true]} in followups
    end

    test "an expiring command whose light was replaced is abandoned, not pushed" do
      script = %{group_set: [:ok, {:error, :busy}]}

      {pid, agent} =
        start(script: script, retry_ms: 10_000, max_retry_ms: 10_000, stale_ms: 200)

      # The first frame is accepted, the second held past the bound.
      Commander.command(cmd({:group, 1}, warm_full_on()), pid)
      assert_receive {:lights, {:group_set, 1, [brightness: 1000], _}}, 2_000
      assert Map.has_key?(:sys.get_state(pid).views, {:group, 1})

      # The mesh is replaced and no Store broadcast reaches us.
      new_mesh(agent, %{{:group, 1} => 42})
      idle(pid)

      refute_received {:push, _}
      refute Map.has_key?(:sys.get_state(pid).views, {:group, 1})
    end

    test "follow-ups wait for the Radio's queue to drain; user commands don't" do
      {pid, agent} = start()
      Agent.update(agent, &Map.put(&1, :radio_queued, 2))

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000

      # Past the window, the follow-ups are planned but held.
      Process.sleep(150)
      assert sets() == []

      # A Radio that doesn't answer holds them too.
      Agent.update(agent, &Map.put(&1, :radio_queued, :down))
      Process.sleep(50)
      assert sets() == []

      # A new user command goes regardless.
      Commander.command(cmd({:bulb, @e}, on()), pid)
      assert_receive {:lights, {:set, @e, [on: true], _}}, 2_000
      assert sets() == []

      # Drained: the follow-ups resume.
      Agent.update(agent, &Map.put(&1, :radio_queued, 0))
      idle(pid)
      assert length(sets()) == 3
    end

    test "a burst of group on/off/on ends in the last state" do
      {pid, agent} = start(script: %{hears: [@a, @b, @c]}, max_retry_ms: 20)
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 300))

      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      Commander.command(cmd({:group, 1}, on()), pid)
      idle(pid)

      assert last_group_set() == [on: true]
      assert :sys.get_state(pid).views[{:group, 1}].dps[1] == true
      assert sets() == []
    end

    test "a newer bulb command keeps the group's follow-up off that bulb" do
      {pid, _agent} = start(window_ms: 100)

      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}, 99, 7), pid)
      idle(pid)

      followups = sets()
      assert {@b, [on: false]} in followups
      refute {@b, [on: true]} in followups
      assert {@a, [on: true]} in followups
      assert {@c, [on: true]} in followups
    end

    test "a newer group command supersedes the older one's follow-ups" do
      {pid, _agent} = start(window_ms: 50)

      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      followups = sets()
      assert length(followups) == 3
      assert Enum.all?(followups, &match?({_mac, [on: false]}, &1))
    end

    test "a group command replaces its members' pending bulb commands" do
      script = %{set: %{@a => [{:error, :busy}]}, hears: [@a, @b, @c]}
      {pid, _agent} = start(script: script, retry_ms: 200)

      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:lights, {:set, @a, [on: true], _}}, 2_000

      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      assert sets() == []
    end

    test "a busy group retry never turns back on a member a newer command turned off" do
      {pid, _agent} = start(script: %{group_set: [{:error, :busy}]}, retry_ms: 100)

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000

      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}, 99, 7), pid)
      idle(pid)

      # The retry went direct to the other members, not as a broadcast.
      refute_received {:lights, {:group_set, 1, _, _}}
      followups = sets()
      assert {@b, [on: false]} in followups
      refute {@b, [on: true]} in followups
      assert {@a, [on: true]} in followups
      assert {@c, [on: true]} in followups
    end

    test "overlapping groups: the latest command wins per bulb" do
      {pid, _agent} = start(script: %{group_set: [{:error, :busy}]}, retry_ms: 100)

      # Group 1 is A, B, C; group 3 is B, C.
      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000

      Commander.command(cmd({:group, 3}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      assert_received {:lights, {:group_set, 3, [on: false], _}}
      refute_received {:lights, {:group_set, 1, _, _}}

      followups = sets()
      assert {@a, [on: true]} in followups
      for mac <- [@b, @c], do: refute({mac, [on: true]} in followups)
      for mac <- [@b, @c], do: assert({mac, [on: false]} in followups)
    end

    test "a group superseded on every member sends nothing more" do
      {pid, _agent} = start(script: %{group_set: [{:error, :busy}]}, retry_ms: 100)

      Commander.command(cmd({:group, 3}, on()), pid)
      assert_receive {:lights, {:group_set, 3, [on: true], _}}, 2_000

      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      refute_received {:lights, {:group_set, 3, _, _}}
      refute Enum.any?(sets(), &match?({_mac, [on: true]}, &1))
    end

    test "a follow-up that fails drops that bulb's later frames" do
      script = %{set: %{@a => [{:error, :not_ready}]}}
      {pid, _agent} = start(script: script)

      Commander.command(cmd({:group, 1}, warm_full_on()), pid)
      idle(pid)

      followups = sets()

      assert [{@a, [on: true, mode: :white, temp: 0]}] =
               Enum.filter(followups, &match?({@a, _}, &1))

      for mac <- [@b, @c], do: assert({mac, [brightness: 1000]} in followups)
    end

    test "follow-ups that can't go out within their bound are dropped" do
      script = %{set: %{@a => List.duplicate({:error, :busy}, 1_000)}}
      {pid, _agent} = start(script: script, stale_ms: 100)

      Commander.command(cmd({:group, 1}, warm_full_on()), pid)
      idle(pid)

      followups = sets()
      assert Enum.all?(followups, &match?({@a, [on: true, mode: :white, temp: 0]}, &1))
      assert length(followups) > 1
    end

    test "a cached DP that already matched isn't confirmed by a partial report" do
      # A's stale cache already shows brightness 1000; it hears only the
      # first frame, so its report carries on, mode and temp.
      hears = fn
        [{:on, _} | _] -> [@a]
        _other -> []
      end

      script = %{hears: hears, bulbs: %{@a => %{dps: %{3 => 1000}, last_report_ms: 0}}}
      {pid, _agent} = start(script: script)

      Commander.command(cmd({:group, 1}, warm_full_on()), pid)
      idle(pid)

      followups = sets()
      assert {@a, [brightness: 1000]} in followups
      refute {@a, [on: true, mode: :white, temp: 0]} in followups
    end

    test "every diverted send failing pushes nothing and keeps the cache" do
      script = %{
        group_set: [{:error, :busy}],
        set: %{@a => [{:error, :not_ready}], @c => [{:error, :not_ready}]}
      }

      {pid, _agent} = start(script: script, retry_ms: 100)

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000
      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      assert {@a, [on: true]} in sets()
      assert_received {:push, %LightStateResponse{device_id: 7, state: false}}
      refute_received {:push, _}
      assert Map.keys(:sys.get_state(pid).views) == [{:bulb, @b}]
    end

    test "a diversion plans every member's first frame before any second one" do
      {pid, _agent} =
        start(script: %{group_set: [{:error, :busy}]}, retry_ms: 100, max_followups: 3)

      Commander.command(cmd({:group, 1}, warm_full_on()), pid)
      assert_receive {:lights, {:group_set, 1, _, _}}, 2_000
      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      # The group's command is the older one: its diverted frames go first.
      assert sets() == [
               {@a, [on: true, mode: :white, temp: 0]},
               {@c, [on: true, mode: :white, temp: 0]},
               {@a, [brightness: 1000]},
               {@b, [on: false]}
             ]
    end

    test "the direct-frame budget is shared by the diversion and the confirmation pass" do
      script = %{group_set: [:ok, {:error, :busy}]}
      {pid, _agent} = start(script: script, retry_ms: 100, max_followups: 3)

      # The first frame goes out as a broadcast nobody hears; the second
      # is diverted once B has a newer command.
      Commander.command(cmd({:group, 1}, warm_full_on()), pid)
      assert_receive {:lights, {:group_set, 1, [brightness: 1000], _}}, 2_000
      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}), pid)
      idle(pid)

      direct = Enum.reject(sets(), &match?({@b, _}, &1))

      assert direct == [
               {@a, [brightness: 1000]},
               {@c, [brightness: 1000]},
               {@a, [on: true, mode: :white, temp: 0]}
             ]
    end

    test "a pending group retry across a new-mesh upload sends nothing" do
      {pid, agent} = start(script: %{group_set: [{:error, :busy}]}, retry_ms: 50)

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000

      # The new mesh reuses local id 1 for another group: a new sub-device.
      new_mesh(agent, %{{:group, 1} => 42})
      idle(pid)

      refute_received {:lights, {:group_set, _, _, _}}
      assert sets() == []
      refute_received {:push, _}
    end

    test "a stale group command never touches its members' pending work" do
      script = %{set: %{@b => [{:error, :busy}]}}
      {pid, agent} = start(script: script, retry_ms: 60_000)

      Commander.command(cmd({:bulb, @b}, on()), pid)
      assert_receive {:lights, {:set, @b, [on: true], _}}, 2_000
      before = :sys.get_state(pid)

      # The Store moved group 1 to a new sub-device; the provider hasn't
      # caught up and still sends the old one.
      new_mesh(agent, %{{:group, 1} => 42})
      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)

      after_cmd = :sys.get_state(pid)
      assert after_cmd.jobs == before.jobs
      assert after_cmd.touched == before.touched
      assert after_cmd.views == before.views
      refute_received {:lights, {:group_set, _, _, _}}
    end

    test "a mesh change during the confirmation read sends no direct frame" do
      # Read 1 is the snapshot at the command, read 2 the confirmation pass.
      on_all = fn
        %{all_reads: 2} = s -> %{s | ids: Map.put(s.ids, {:group, 1}, 42)}
        s -> s
      end

      {pid, _agent} = start(script: %{on_all: on_all})

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000
      idle(pid)

      assert sets() == []
      refute Map.has_key?(:sys.get_state(pid).views, {:group, 1})
    end

    test "a kept view of another sub-device is never used" do
      {pid, agent} = start(script: %{hears: [@a, @b, @c]})

      red = %Req{has_state: true, state: true, has_rgb: true, red: 1.0, green: 0.0, blue: 0.0}
      Commander.command(cmd({:group, 1}, red), pid)
      idle(pid)
      assert_receive {:lights, {:group_set, 1, [on: true, mode: :colour, colour: _], _}}, 2_000

      # The mesh was replaced with no Store broadcast reaching us.
      new_mesh(agent, %{{:group, 1} => 42})
      half = %Req{has_brightness: true, brightness: 0.5}
      Commander.command(cmd({:group, 1}, half, 77, 42), pid)
      idle(pid)

      assert_received {:lights, {:group_set, 1, [brightness: 500], _}}
      assert %{device_id: 42, dps: dps} = :sys.get_state(pid).views[{:group, 1}]
      refute Map.has_key?(dps, 11)
      refute_received {:push, %LightStateResponse{device_id: 42}}
    end

    test "a Store change drops stale commands and the kept DPs of changed lights" do
      {pid, agent} = start(script: %{group_set: [:ok, {:error, :busy}]}, retry_ms: 60_000)

      Commander.command(cmd({:bulb, @a}, on()), pid)
      Commander.command(cmd({:group, 3}, on()), pid)
      idle(pid)
      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000

      assert %{{:bulb, @a} => _, {:group, 3} => _} = :sys.get_state(pid).views
      assert Map.has_key?(:sys.get_state(pid).jobs, {:group, 1})

      new_mesh(agent, %{{:group, 1} => 42, {:group, 3} => 43})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      state = :sys.get_state(pid)

      assert state.jobs == %{}
      assert Map.has_key?(state.views, {:bulb, @a})
      refute Map.has_key?(state.views, {:group, 3})
    end

    test "it follows the Store's broadcasts" do
      pubsub = :"commander_pubsub_#{System.unique_integer([:positive])}"
      start_supervised!({Phoenix.PubSub, name: pubsub})

      {pid, agent} =
        start(
          script: %{group_set: [{:error, :busy}]},
          retry_ms: 60_000,
          pubsub: pubsub,
          subscribe: true
        )

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000

      new_mesh(agent, %{{:group, 1} => 42})

      Phoenix.PubSub.broadcast(
        pubsub,
        UniversalProxy.TuyaMesh.Store.topic(),
        {:tuya_mesh_store, :inventory_changed}
      )

      assert :sys.get_state(pid).jobs == %{}
    end

    test "unknown members means no follow-ups" do
      {pid, _agent} = start()
      Commander.command(cmd({:group, 2}, on()), pid)
      assert_receive {:lights, {:group_set, 2, [on: true], _}}, 2_000
      idle(pid)
      assert sets() == []
      assert :sys.get_state(pid).jobs == %{}
    end
  end

  describe "membership changes" do
    # A joins group 3.
    @joined [%{local_id: 1, members: [@a, @b, @c]}, %{local_id: 3, members: [@b, @c, @a]}]

    test "a bulb that joins after a broadcast aired gets nothing from it" do
      {pid, _agent} = start(script: %{hears: [@b, @c]}, window_ms: 200)
      send(pid, {:tuya_mesh_status, status([])})

      Commander.command(cmd({:group, 3}, on()), pid)
      assert_receive {:lights, {:group_set, 3, [on: true], _}}, 2_000

      send(pid, {:tuya_mesh_status, status([], @joined)})
      idle(pid)

      assert sets() == []
    end

    test "a joiner takes a broadcast that airs after it joined, with no direct frame" do
      {pid, agent} = start(script: %{hears: [@b, @c]})
      send(pid, {:tuya_mesh_status, status([])})

      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 200))
      Commander.command(cmd({:group, 3}, on()), pid)
      assert_receive {:lights, :refused}, 2_000

      send(pid, {:tuya_mesh_status, status([], @joined)})
      idle(pid)

      assert_received {:lights, {:group_set, 3, [on: true], _}}
      assert sets() == []
      assert %{sent_at: %{1 => _}} = :sys.get_state(pid).views[{:bulb, @a}]
    end

    test "a joiner with a newer command of its own keeps a pending broadcast off the air" do
      {pid, agent} = start()
      send(pid, {:tuya_mesh_status, status([])})

      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 200))
      Commander.command(cmd({:group, 3}, on()), pid)
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}, 99), pid)
      assert_receive {:lights, :refused}, 2_000

      send(pid, {:tuya_mesh_status, status([], @joined)})
      idle(pid)

      # Group 3 goes to its other members directly; A only gets its own.
      refute_received {:lights, {:group_set, _, _, _}}
      followups = sets()
      assert {@a, [on: false]} in followups
      refute {@a, [on: true]} in followups
      assert {@b, [on: true]} in followups
      assert {@c, [on: true]} in followups
    end

    test "a broadcast a joiner took is never overridden by an older group's follow-up" do
      hears = fn
        [on: true] -> []
        _off -> [@a, @b, @c]
      end

      {pid, agent} = start(script: %{hears: hears}, window_ms: 300)
      send(pid, {:tuya_mesh_status, status([])})

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000

      # Group 3's newer "off" waits for capacity while A joins it.
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 100))
      Commander.command(cmd({:group, 3}, %Req{has_state: true, state: false}), pid)
      assert_receive {:lights, :refused}, 2_000
      send(pid, {:tuya_mesh_status, status([], @joined)})
      idle(pid)

      assert_received {:lights, {:group_set, 3, [on: false], _}}
      assert sets() == []
    end

    test "admission takes the membership the statuses reported, in order" do
      {pid, _agent} = start()
      send(pid, {:tuya_mesh_status, status([])})
      send(pid, {:tuya_mesh_status, status([], [%{local_id: 1, members: [@a, @b]}])})

      # `:members` would say A, B and C: the statuses, already applied, win.
      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000
      assert %{members: [@a, @b]} = :sys.get_state(pid).jobs[{:group, 1}]

      send(pid, {:tuya_mesh_status, status([])})
      idle(pid)

      assert sets() == [{@a, [on: true]}, {@b, [on: true]}]
    end

    test "a command admitted before any status keeps its members through queued changes" do
      {pid, _agent} = start(window_ms: 100)

      # Admitted through `:members`, which already read the latest
      # membership; older statuses (C removed, then back) come after.
      Commander.command(cmd({:group, 1}, on()), pid)
      send(pid, {:tuya_mesh_status, status([])})
      send(pid, {:tuya_mesh_status, status([], [%{local_id: 1, members: [@a, @b]}])})
      send(pid, {:tuya_mesh_status, status([])})
      idle(pid)

      assert sets() == [{@a, [on: true]}, {@b, [on: true]}, {@c, [on: true]}]
    end

    test "a bulb that leaves mid-diversion still gets what it took pushed" do
      script = %{set: %{@b => [{:error, :busy}]}}
      {pid, _agent} = start(script: script, retry_ms: 300, push_debounce_ms: 10)
      at = now()
      report(pid, for(mac <- [@a, @b, @c], do: {mac, @off, at}))
      _ = pushes()

      # C's newer command diverts group 1 to A and B; B waits for capacity.
      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:bulb, @c}, %Req{has_state: true, state: false}, 99), pid)
      assert_receive {:lights, {:set, @a, [on: true], _}}, 2_000

      send(pid, {:tuya_mesh_status, status([], [%{local_id: 1, members: [@b, @c]}])})
      flushed(pid)
      assert %{state: true} = last_push(pushes(), 5)
      idle(pid)
    end

    test "a group deleted mid-diversion still gets its members' taken sends pushed" do
      script = %{set: %{@b => [{:error, :busy}]}}
      {pid, _agent} = start(script: script, retry_ms: 300, push_debounce_ms: 10)
      at = now()
      report(pid, for(mac <- [@a, @b, @c], do: {mac, @off, at}))
      _ = pushes()

      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:bulb, @c}, %Req{has_state: true, state: false}, 99), pid)
      assert_receive {:lights, {:set, @a, [on: true], _}}, 2_000

      send(pid, {:tuya_mesh_status, status([], [%{local_id: 3, members: [@b, @c]}])})
      flushed(pid)
      assert %{state: true} = last_push(pushes(), 5)
      refute Map.has_key?(:sys.get_state(pid).jobs, {:group, 1})
      idle(pid)
    end

    test "a group the Store drops mid-diversion still gets its members' taken sends pushed" do
      script = %{set: %{@b => [{:error, :busy}]}}
      {pid, agent} = start(script: script, retry_ms: 300, push_debounce_ms: 10)
      at = now()
      report(pid, for(mac <- [@a, @b, @c], do: {mac, @off, at}))
      _ = pushes()

      Commander.command(cmd({:group, 1}, on()), pid)
      Commander.command(cmd({:bulb, @c}, %Req{has_state: true, state: false}, 99), pid)
      assert_receive {:lights, {:set, @a, [on: true], _}}, 2_000

      # The Store's change arrives before the Resolver's status.
      Agent.update(agent, fn s -> %{s | ids: Map.delete(s.ids, {:group, 1})} end)
      send(pid, {:tuya_mesh_store, :inventory_changed})
      flushed(pid)
      assert %{state: true} = last_push(pushes(), 5)
      refute Map.has_key?(:sys.get_state(pid).jobs, {:group, 1})

      send(pid, {:tuya_mesh_status, status([], [%{local_id: 3, members: [@b, @c]}])})
      idle(pid)
    end

    test "statuses during pending work never postpone the Presence keepalive" do
      {pid, _agent} = start(window_ms: 2_000, keepalive_ms: 100, activity_hold_ms: 250)
      send(pid, {:tuya_mesh_status, status([])})

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000
      flush_activity()

      # A status every 20 ms for 600 ms, while the group waits to confirm.
      for _ <- 1..30 do
        send(pid, {:tuya_mesh_status, status([])})
        Process.sleep(20)
      end

      assert flush_activity() >= 4
    end

    test "a bulb that leaves gets none of the command's remaining follow-ups" do
      {pid, _agent} = start(followup_gap_ms: 200)
      send(pid, {:tuya_mesh_status, status([])})

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:set, @a, [on: true], _}}, 2_000

      send(pid, {:tuya_mesh_status, status([], [%{local_id: 1, members: [@a, @b]}])})
      assert %{members: [@a, @b], pending: pending} = :sys.get_state(pid).jobs[{:group, 1}]
      refute Enum.any?(pending, &match?({@c, _}, &1))
      idle(pid)

      assert sets() == [{@b, [on: true]}]
    end

    test "a deleted group's pending command is dropped with its state" do
      {pid, _agent} = start(window_ms: 200, push_debounce_ms: 10)
      send(pid, {:tuya_mesh_status, status([])})

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:lights, {:group_set, 1, [on: true], _}}, 2_000
      assert_receive {:push, %LightStateResponse{device_id: 6, state: true}}, 2_000
      assert Map.has_key?(:sys.get_state(pid).pushed, {:group, 1})

      send(pid, {:tuya_mesh_status, status([], [%{local_id: 3, members: [@b, @c]}])})
      state = :sys.get_state(pid)
      assert state.jobs == %{}
      refute Map.has_key?(state.views, {:group, 1})
      refute Map.has_key?(state.pushed, {:group, 1})

      Process.sleep(300)
      assert sets() == []
    end

    test "the group is derived from its new members, and a pending send skips the old ones" do
      {pid, agent} = start(script: %{hears: [@b, @c]}, push_debounce_ms: 10)
      at = now()
      report(pid, [{@a, @on_white, at}, {@b, @off, at}, {@c, @off, at}])
      assert %{state: true} = last_push(pushes(), 6)

      # Group 1's "off" waits for capacity while A leaves the group.
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 300))
      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      assert_receive {:lights, :refused}, 2_000

      send(pid, {:tuya_mesh_status, status([], [%{local_id: 1, members: [@b, @c]}])})
      flushed(pid)
      assert %{members: [@b, @c]} = :sys.get_state(pid).jobs[{:group, 1}]
      assert [%{state: false}] = of(pushes(), 6)

      idle(pid)
      assert_received {:lights, {:group_set, 1, [on: false], _}}
      assert %{1 => true} = :sys.get_state(pid).views[{:bulb, @a}].dps
      refute Enum.any?(pushes(), &(&1.device_id == 5))
    end
  end

  describe "LED stream" do
    @state_a %{1 => true, 2 => 0, 3 => 500, 4 => 200}
    @state_b %{1 => true, 2 => 1, 11 => <<120::16, 100, 80>>}
    @state_c %{1 => false, 2 => 0}

    # A Hub that answers each release at once with the commanded bulbs'
    # states (or never, with `answer?: false`).
    defp releasing(states, answer? \\ true) do
      test = self()

      fn macs, {pid, tag} ->
        send(test, {:release, macs, {pid, tag}})
        if answer?, do: send(pid, {tag, {:ok, Map.take(states, macs)}})
        :ok
      end
    end

    defp hold(pid, held, streaming \\ []) do
      Commander.streaming(%{streaming: streaming, held: held}, pid)
      :sys.get_state(pid)
    end

    test "led_snapshot reads the kept view, else the saved state, else nil (never Lights)" do
      {pid, agent} = start()
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      Agent.update(agent, &put_in(&1.bulbs[@c], %{dps: %{1 => false, 2 => 1, 99 => 1}}))
      :sys.replace_state(pid, &put_in(&1.saved[@b], %{1 => false, 2 => 1, 99 => 1}))
      flush_lights_status()

      assert {:ok, %{@a => a, @b => %{1 => false, 2 => 1}, @c => nil}} =
               Commander.led_snapshot([@a, @b, @c], pid)

      assert %{1 => true, 2 => 0, 3 => 1000, 4 => 0} = a
      refute_received {:lights, {:status, _}}

      GenServer.stop(pid)
      assert {:error, :unavailable} = Commander.led_snapshot([@a], pid)
    end

    test "restore sends each bulb its state and answers once all went out" do
      {pid, _agent} = start()
      states = %{@a => @state_a, @c => @state_c, "NOT-IN-MESH" => @state_b}
      Commander.restore(states, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)

      assert Enum.sort(sets()) ==
               Enum.sort([
                 {@a, [brightness: 500]},
                 {@a, [on: true, mode: :white, temp: 200]},
                 {@c, [mode: :white, on: false]}
               ])
    end

    test "restore entries that aren't a MAC and a DP map are skipped" do
      {pid, _agent} = start()
      Commander.restore(%{@a => @state_a, @c => :junk, 7 => @state_b}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert Enum.map(sets(), &elem(&1, 0)) |> Enum.uniq() == [@a]
    end

    test "a bulb whose restore frame fails is reported" do
      {pid, _agent} = start(script: %{set: %{@a => [{:error, :boom}]}})
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      assert_receive {:restored, {:error, {:failed, [@a]}}}, 2_000
    end

    test "an empty restore answers at once" do
      {pid, _agent} = start()
      Commander.restore(%{}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
    end

    test "a cancelled restore sends nothing more and never answers" do
      {pid, _agent} = start(script: %{refuse_until: now() + 60_000})
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      Commander.cancel_restore({self(), :restored}, pid)
      assert LedOverride.restore_askers(idle(pid).led) == []
      refute_received {:restored, _}
    end

    test "the restores of a process that died are cancelled and its monitor dropped" do
      {pid, _agent} = start(script: %{refuse_until: now() + 60_000})
      owner = spawn(fn -> Process.sleep(:infinity) end)
      Commander.restore(%{@a => @state_a}, {owner, :restored}, pid)
      assert %{restore_monitors: %{^owner => _}} = :sys.get_state(pid)

      Process.exit(owner, :kill)
      assert %{led: led, restore_monitors: monitors} = idle(pid)
      assert LedOverride.restore_askers(led) == []
      assert monitors == %{}
    end

    test "an HA command supersedes a pending restore, which counts as done" do
      {pid, _agent} = start(script: %{refuse_until: now() + 200})
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:restored, :ok}, 2_000
    end

    test "a command for a held bulb releases it and goes out in full over its snapshot" do
      {pid, _agent} = start(release: releasing(%{@a => @state_a}))
      hold(pid, [@a], [@a])

      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 1.0}), pid)
      assert_receive {:release, [@a], _}, 2_000
      idle(pid)

      assert sets() == [
               {@a, [on: true, mode: :white, temp: 200]},
               {@a, [brightness: 1000]}
             ]

      refute LedOverride.owner_holds?(:sys.get_state(pid).led, @a)
    end

    test "a group member's command releases only that bulb; the group's rest is the Hub's" do
      states = %{@a => @state_a, @b => @state_b, @c => @state_c}
      {pid, _agent} = start(release: releasing(states))
      hold(pid, [@a, @b, @c], [@a, @b, @c])

      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:release, [@a], _}, 2_000
      idle(pid)

      assert sets() == [{@a, [mode: :white, on: false]}]
      led = :sys.get_state(pid).led
      assert Enum.filter([@a, @b, @c], &LedOverride.owner_holds?(led, &1)) == [@b, @c]
    end

    test "a group command with a held member releases it; every member gets its full state" do
      {pid, _agent} = start(release: releasing(%{@a => @state_a}))
      hold(pid, [@a])

      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:release, [@a], _}, 2_000
      idle(pid)

      # Member by member (the group's own frame would reach a bulb still
      # in music mode as a delta): A over its snapshot, B and C over what
      # is known of them.
      assert Enum.sort(sets()) ==
               Enum.sort([
                 {@a, [on: true, mode: :white, temp: 200]},
                 {@a, [brightness: 500]},
                 {@b, [on: true, mode: :white]},
                 {@c, [on: true, mode: :white]}
               ])

      refute_received {:lights, {:group_set, _, _, _}}
      assert LedOverride.idle?(:sys.get_state(pid).led)
    end

    test "a command for a bulb the stream doesn't hold never calls it" do
      {pid, _agent} = start(release: releasing(%{}))
      hold(pid, [@b])
      Commander.command(cmd({:bulb, @a}, on()), pid)
      idle(pid)
      refute_received {:release, _, _}
      assert sets() == [{@a, [on: true]}]
    end

    test "the Commander never waits on the Hub: other bulbs' commands go on meanwhile" do
      {pid, _agent} = start(release: releasing(%{}, false), release_timeout_ms: 60_000)
      hold(pid, [@a], [@a])

      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:release, [@a], _}, 2_000
      Commander.command(cmd({:bulb, @c}, on(), 78), pid)
      idle(pid)
      assert sets() == [{@c, [on: true]}]
    end

    test "commands for a bulb being released wait behind it, then go out in order" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, _agent} = start(release: release, release_timeout_ms: 60_000)
      hold(pid, [@a], [@a])

      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:release, [@a], {^pid, tag}}, 2_000
      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 1.0}, 78), pid)
      idle(pid)
      assert sets() == []
      refute_received {:release, _, _}

      send(pid, {tag, {:ok, %{@a => @state_a}}})
      idle(pid)
      assert List.last(sets()) == {@a, [brightness: 1000]}
    end

    test "no answer in time: the command goes out anyway; a late answer re-sends it in full" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, _agent} = start(release: release, release_timeout_ms: 50)
      hold(pid, [@a], [@a])

      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      assert_receive {:release, [@a], {^pid, tag}}, 2_000
      Process.sleep(80)
      idle(pid)
      first = sets()
      assert first != []
      led = :sys.get_state(pid).led
      refute LedOverride.owner_holds?(led, @a)
      assert LedOverride.obligation?(led, @a)

      # Music frames may have landed after it: the bulb gets what HA was
      # last told again, in full, out of music mode.
      send(pid, {tag, {:ok, %{@a => @state_a}}})
      idle(pid)
      again = sets()
      assert {@a, [on: true, mode: :white, temp: _]} = hd(again)
      assert LedOverride.idle?(idle(pid).led)
    end

    test "an unanswered bulb is asked again, backing off, until the Hub stops holding it" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, _agent} = start(release: release, release_timeout_ms: 50)
      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:release, [@a], _}, 2_000
      asked = now()

      # Asked again after the wait and one more timeout, then twice as
      # long after each.
      assert_receive {:release, [@a], _}, 2_000
      again = now()
      assert again - asked >= 90
      assert_receive {:release, [@a], _}, 2_000
      third = now()
      assert third - again >= 90
      assert_receive {:release, [@a], _}, 2_000
      assert now() - third >= 190
      refute LedOverride.owner_holds?(hold(pid, [@a]).led, @a)

      # Once the stream no longer holds it, its state goes out again and
      # nothing more is needed.
      sets()
      hold(pid, [])
      assert LedOverride.idle?(idle(pid).led)
      assert [{@a, [on: true, mode: :white]}] = sets()
    end

    test "a restore skips a bulb an HA command is taking back" do
      {pid, _agent} =
        start(release: releasing(%{}, false), release_timeout_ms: 60_000)

      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:release, [@a], _}, 2_000

      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert Enum.map(sets(), &elem(&1, 0)) |> Enum.uniq() == [@c]
    end

    defp flush_lights_status do
      receive do
        {:lights, {:status, _}} -> flush_lights_status()
      after
        0 -> :ok
      end
    end

    test "statuses of held bulbs (music mode) don't touch their views" do
      {pid, _agent} = start()
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      hold(pid, [@a], [@a])
      music = %{1 => true, 2 => 3}
      send(pid, {:tuya_mesh_status, status([{@a, music, now() + 1_000}])})
      :sys.get_state(pid)

      assert {:ok, %{@a => %{2 => 0, 3 => 1000}}} = Commander.led_snapshot([@a], pid)
    end

    test "led_snapshot of a group member the mesh doesn't know is nil" do
      {pid, _agent} = start()
      assert {:ok, %{"NOT-IN-MESH" => nil}} = Commander.led_snapshot(["NOT-IN-MESH"], pid)
    end

    test "with no :release option, the reporting Hub's own release is used" do
      {pid, _agent} = start()
      test = self()
      release = fn macs, reply_to -> send(test, {:hub_release, macs, reply_to}) end
      Commander.streaming(%{streaming: [@a], held: [@a], release: release}, pid)
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:hub_release, [@a], {^pid, _tag}}, 2_000
    end

    test "with no way to release, a held bulb's command waits out the timeout, then goes" do
      {pid, _agent} = start(release_timeout_ms: 50)
      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:lights, {:set, @a, _, _}}, 2_000
    end

    test "a restarted Commander holds nothing until the Hub reports again" do
      {pid, _agent} = start(release: releasing(%{@a => @state_a}))
      hold(pid, [@a], [@a])
      GenServer.stop(pid)

      {pid2, _agent} = start(release: releasing(%{@a => @state_a}))
      assert LedOverride.idle?(:sys.get_state(pid2).led)

      # The Hub re-pushes its overlay every few seconds; once it has,
      # commands for the bulb release it again.
      hold(pid2, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, on()), pid2)
      assert_receive {:release, [@a], _}, 2_000
    end

    defp hub_process, do: spawn(fn -> Process.sleep(:infinity) end)

    # The Hub's death reaches the Commander as a DOWN, in no order with
    # this process's messages: wait until it has.
    defp kill_hub(pid, hub) do
      Process.exit(hub, :kill)
      wait_until(fn -> :sys.get_state(pid).led_owner == nil end)
    end

    defp wait_until(fun, tries \\ 200) do
      cond do
        fun.() -> :ok
        tries == 0 -> flunk("condition never held")
        true -> Process.sleep(5) && wait_until(fun, tries - 1)
      end
    end

    defp hold_for(pid, hub, held, streaming) do
      Commander.streaming(%{streaming: streaming, held: held, owner: hub}, pid)
      :sys.get_state(pid)
    end

    test "the Hub going away: its bulbs get their pre-stream state; commands go out at once" do
      {pid, _agent} =
        start(release: releasing(%{}, false), release_timeout_ms: 60_000, push_debounce_ms: 1)

      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      sets()
      # The stream takes A after that command, as the Hub's snapshot does.
      {:ok, _} = Commander.led_snapshot([@a], pid)
      hub = hub_process()
      hold_for(pid, hub, [@a], [@a])
      kill_hub(pid, hub)

      # Nobody else will bring it out of music mode.
      state = idle(pid)
      refute LedOverride.owner_holds?(state.led, @a)
      refute LedOverride.streaming?(state.led, @a)
      assert sets() == [{@a, [on: true, mode: :white, temp: 0]}, {@a, [brightness: 1000]}]

      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      idle(pid)
      refute_received {:release, _, _}
      # Restored, it owes nothing: an ordinary command.
      assert sets() == [{@a, [on: false]}]
    end

    test "after the Hub went away, its bulbs commanded meanwhile are released from the next" do
      {pid, _agent} = start(release: releasing(%{@a => @state_a}), release_timeout_ms: 50)
      hub = hub_process()
      hold_for(pid, hub, [@a], [@a])
      kill_hub(pid, hub)
      idle(pid)
      Commander.command(cmd({:bulb, @a}, on()), pid)
      idle(pid)

      # A restarting Hub recovers a snapshot that still holds A: its
      # restore skips A, and A is released from it.
      hub2 = hub_process()
      hold_for(pid, hub2, [@a], [])
      assert_receive {:release, [@a], _}, 2_000
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
    end

    test "a pending release whose Hub goes away is not waited out" do
      {pid, _agent} = start(release: releasing(%{}, false), release_timeout_ms: 60_000)
      hub = hub_process()
      hold_for(pid, hub, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:release, [@a], _}, 2_000
      kill_hub(pid, hub)
      idle(pid)
      assert sets() != []
    end

    test "a restore of a bulb restored and then commanded since is stale: skipped" do
      {pid, _agent} = start()
      hold(pid, [@a], [@a])
      hold(pid, [@a], [])
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      hold(pid, [], [])
      Commander.command(cmd({:bulb, @a}, on()), pid)
      idle(pid)
      sets()

      # A restarted Hub that never got its clear restores the same snapshot.
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert sets() == []

      # A new stream of the bulb (its snapshot taken) starts over.
      assert {:ok, _} = Commander.led_snapshot([@a], pid)
      hold(pid, [@a], [@a])
      hold(pid, [@a], [])
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert sets() != []
    end

    test "a failed command to a released bulb is retried in full until it goes out" do
      {pid, _agent} =
        start(
          release: releasing(%{@a => @state_a}),
          owed_retry_ms: 20,
          script: %{set: %{@a => [{:error, :boom}, {:error, :boom}]}}
        )

      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:release, [@a], _}, 2_000

      # Two failures, then the full state goes out.
      assert_receive {:lights, {:set, @a, [mode: :white, on: false], _}}, 2_000
      assert_receive {:lights, {:set, @a, [mode: :white, on: false], _}}, 2_000
      assert_receive {:lights, {:set, @a, [mode: :white, on: false], _}}, 2_000
      Process.sleep(50)
      assert LedOverride.idle?(idle(pid).led)
      refute_received {:lights, {:set, @a, _, _}}
    end

    test "a let-go group member whose send failed is still owed and retried" do
      {pid, _agent} =
        start(
          release: releasing(%{@a => @state_a, @b => @state_b, @c => @state_a}),
          owed_retry_ms: 20,
          script: %{set: %{@a => [{:error, :not_ready}]}}
        )

      hold(pid, [@a, @b, @c], [@a, @b, @c])
      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:release, [@a, @b, @c], _}, 2_000

      # A's first frame fails: it is sent its state again, then owes nothing.
      assert_receive {:lights, {:set, @a, [on: true, mode: :white, temp: 200], _}}, 2_000
      assert_receive {:lights, {:set, @a, [on: true, mode: :white, temp: 200], _}}, 2_000
      Process.sleep(50)
      assert LedOverride.idle?(idle(pid).led)
    end

    test "statuses of a bulb being released, or just released, don't touch its view" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, _agent} = start(release: release, release_timeout_ms: 60_000)
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      hold(pid, [@a], [@a])

      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 0.5}), pid)
      assert_receive {:release, [@a], {^pid, tag}}, 2_000
      music = %{1 => true, 2 => 3, 3 => 10}
      send(pid, {:tuya_mesh_status, status([{@a, music, now() + 1_000}])})
      assert {:ok, %{@a => %{2 => 0, 3 => 1000}}} = Commander.led_snapshot([@a], pid)

      send(pid, {tag, {:ok, %{@a => @state_a}}})
      idle(pid)
      send(pid, {:tuya_mesh_status, status([{@a, music, now() + 2_000}])})
      assert {:ok, %{@a => %{2 => 0}}} = Commander.led_snapshot([@a], pid)
    end

    test "a timed-out release lets a queued group command release the group's other held bulbs" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, _agent} = start(release: release, release_timeout_ms: 50)
      hold(pid, [@a, @b], [@a, @b])

      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:release, [@a], _}, 2_000
      Commander.command(cmd({:group, 1}, on(), 78), pid)
      assert_receive {:release, macs, _}, 2_000
      assert @b in macs
    end

    # Copilot's second review.
    test "a brightness-only command for a held bulb of unknown state still sets it" do
      {pid, _agent} = start(release: releasing(%{}))
      hold(pid, [@d], [@d])

      Commander.command(cmd({:bulb, @d}, %Req{has_brightness: true, brightness: 0.5}), pid)
      assert_receive {:release, [@d], _}, 2_000
      idle(pid)

      # Its on/off unknown: the mode, and what HA asked for.
      assert sets() == [{@d, [mode: :white, brightness: 500]}]
    end

    test "a queued group command is dropped when its group is deleted; its bulb is restored" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, _agent} = start(release: release, release_timeout_ms: 60_000)
      hold(pid, [@a], [@a])

      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      assert_receive {:release, [@a], {^pid, tag}}, 2_000
      idle(pid)
      sets()

      send(pid, {:tuya_mesh_status, status([], [%{local_id: 3, members: [@b, @c]}])})
      send(pid, {tag, {:ok, %{@a => @state_a}}})
      idle(pid)

      # Its pre-stream state, not the deleted group's off.
      assert sets() == [{@a, [on: true, mode: :white, temp: 200]}, {@a, [brightness: 500]}]
      assert LedOverride.idle?(idle(pid).led)
    end

    test "a queued group command is dropped for a bulb that left the group, or a renumbered group" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, agent} = start(release: release, release_timeout_ms: 60_000)
      send(pid, {:tuya_mesh_status, status([])})
      hold(pid, [@a, @b], [@a, @b])

      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}), pid)
      assert_receive {:release, macs, {^pid, tag}}, 2_000
      assert Enum.sort(macs) == Enum.sort([@a, @b])
      idle(pid)
      sets()

      # A leaves group 1; B stays in it.
      groups = [%{local_id: 1, members: [@b, @c]}, %{local_id: 3, members: [@b, @c]}]
      send(pid, {:tuya_mesh_status, status([], groups)})
      send(pid, {tag, {:ok, %{@a => @state_a, @b => @state_a}}})
      idle(pid)

      assert Enum.sort(sets()) ==
               Enum.sort([
                 {@a, [on: true, mode: :white, temp: 200]},
                 {@a, [brightness: 500]},
                 {@b, [mode: :white, on: false]}
               ])

      # A new mesh gives group 1 another sub-device id: its queued command
      # is no longer the group's.
      hold(pid, [@a], [@a])
      Commander.command(cmd({:group, 1}, %Req{has_state: true, state: false}, 78), pid)
      assert_receive {:release, [@a], {^pid, tag}}, 2_000
      idle(pid)
      sets()
      new_mesh(agent, %{{:group, 1} => 42})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      send(pid, {tag, {:ok, %{@a => @state_a}}})
      hold(pid, [])
      idle(pid)
      assert sets() == [{@a, [on: true, mode: :white, temp: 200]}, {@a, [brightness: 500]}]
    end

    test "a bulb that left the inventory (its sub-device id kept) is owed nothing" do
      {pid, agent} =
        start(
          release: releasing(%{@a => @state_a}),
          owed_retry_ms: 20,
          script: %{set: %{@a => List.duplicate({:error, :boom}, 1_000)}}
        )

      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:lights, {:set, @a, _, _}}, 2_000

      Agent.update(agent, &Map.put(&1, :inventory, {:ok, [@b, @c, @d]}))
      assert Map.has_key?(Agent.get(agent, & &1.ids), {:bulb, @a})
      send(pid, {:tuya_mesh_store, :inventory_changed})
      assert LedOverride.idle?(idle(pid).led)
      sets()
      Process.sleep(60)
      refute_received {:lights, {:set, @a, _, _}}

      # Nothing to restore to it either: done, not failed.
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      assert sets() == [{@c, [mode: :white, on: false]}]
    end

    test "a Store that can't be read drops nothing owed; it goes out once it can" do
      {pid, agent} =
        start(
          release: releasing(%{@a => @state_a}),
          owed_retry_ms: 200,
          script: %{set: %{@a => [{:error, :boom}]}}
        )

      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:lights, {:set, @a, [mode: :white, on: false], _}}, 2_000

      # Down: no ids, no inventory.
      Agent.update(agent, &Map.merge(&1, %{ids: %{}, inventory: {:error, :unavailable}}))
      send(pid, {:tuya_mesh_store, :inventory_changed})
      Process.sleep(300)
      assert LedOverride.obligation?(:sys.get_state(pid).led, @a)
      refute_received {:lights, {:set, @a, _, _}}

      Agent.update(agent, &(&1 |> Map.put(:ids, @ids) |> Map.delete(:inventory)))
      assert_receive {:lights, {:set, @a, [mode: :white, on: false], _}}, 2_000
      Process.sleep(50)
      assert LedOverride.idle?(idle(pid).led)
    end

    test "a bulb's job is dropped even when what replaces it can't go out" do
      {pid, agent} = start(release: releasing(%{@a => @state_a}))
      hold(pid, [@a])

      # The off waits out a capacity refusal...
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 300))
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:lights, :refused}, 2_000

      # ...when the Hub holds the bulb again and its state goes out anew,
      # to a bulb that just left the inventory.
      Agent.update(agent, &Map.put(&1, :inventory, {:ok, [@b, @c, @d]}))
      hold(pid, [@a])
      assert LedOverride.idle?(:sys.get_state(pid).led)
      assert :sys.get_state(pid).jobs == %{}

      Process.sleep(400)
      refute_received {:lights, {:set, @a, _, _}}
    end

    # Copilot's third review.
    test "a music report suppressed while streamed never enters a view when replayed" do
      {pid, _agent} = start(release: releasing(%{@a => @state_a}), release_timeout_ms: 50)
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      hold(pid, [@a, @d], [@a, @d])

      # Music reports while streamed (stamped after anything sent here).
      music = %{1 => true, 2 => 3, 3 => 10}
      report = status([{@a, music, now() + 60_000}, {@d, music, now() + 60_000}])
      send(pid, {:tuya_mesh_status, report})

      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:release, [@a], _}, 2_000
      hold(pid, [])
      idle(pid)
      Process.sleep(120)
      assert LedOverride.idle?(:sys.get_state(pid).led)

      # An unrelated status repeats the retained reports, times and all.
      send(pid, {:tuya_mesh_status, report})
      views = :sys.get_state(pid).views
      assert %{1 => false, 2 => 0, 3 => 1000} = views[{:bulb, @a}].dps
      refute match?(%{dps: %{2 => 3}}, views[{:bulb, @d}])

      # A later report is taken as usual.
      send(pid, {:tuya_mesh_status, status([{@a, %{3 => 400}, now() + 70_000}])})
      assert %{3 => 400} = :sys.get_state(pid).views[{:bulb, @a}].dps
    end

    test "while the inventory can't be read, nothing owed goes out, whatever ids are kept" do
      {pid, agent} = start(release: releasing(%{@a => @state_a}))
      Agent.update(agent, &Map.put(&1, :inventory, {:error, :invalid_inventory}))
      hold(pid, [@a], [@a])

      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:release, [@a], _}, 2_000
      Process.sleep(100)
      refute_received {:lights, {:set, @a, _, _}}
      assert LedOverride.obligation?(:sys.get_state(pid).led, @a)

      Agent.update(agent, &Map.delete(&1, :inventory))
      assert_receive {:lights, {:set, @a, [mode: :white, on: false], _}}, 3_000
    end

    test "led_holding? follows the Hub's reports; false with no Commander" do
      {pid, _agent} = start()
      refute Commander.led_holding?(pid)
      hold(pid, [@a], [@a])
      assert Commander.led_holding?(pid)
      hold(pid, [])
      refute Commander.led_holding?(pid)
      refute Commander.led_holding?(:no_such_commander)
    end

    test "a bulb held again drops its queued automatic restore" do
      {pid, agent} = start(release: releasing(%{}))
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      sets()
      {:ok, _} = Commander.led_snapshot([@a], pid)
      hold(pid, [@a], [@a])

      # Let go with nothing owed: restored here, its frame held back...
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 300))
      hold(pid, [])
      assert_receive {:lights, :refused}, 2_000

      # ...when the Hub holds it again: that restore must not reach it.
      state = hold(pid, [@a], [@a])
      assert LedOverride.owner_holds?(state.led, @a)
      assert state.jobs == %{}
      Process.sleep(400)
      refute_received {:lights, {:set, @a, _, _}}
    end

    test "an unanswered release is asked again under the same id" do
      test = self()
      release = fn macs, reply_to -> send(test, {:release, macs, reply_to}) end
      {pid, _agent} = start(release: release, release_timeout_ms: 10)
      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, on()), pid)

      tags =
        for _ <- 1..4 do
          assert_receive {:release, [@a], {^pid, tag}}, 2_000
          tag
        end

      assert [_one] = Enum.uniq(tags)
      assert map_size(:sys.get_state(pid).led.releases) == 1
    end

    test "streaming bulbs and their groups are pushed with the Streaming effect" do
      {pid, _agent} = start(push_debounce_ms: 1)
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      flushed(pid)
      pushes()

      hold(pid, [@a], [@a])
      flushed(pid)
      assert %LightStateResponse{effect: "Streaming"} = last_push(pushes(), 5)

      hold(pid, [], [])
      flushed(pid)
      assert %LightStateResponse{effect: "None"} = last_push(pushes(), 5)
    end

    defp effect(name, extra \\ %{}),
      do: Map.merge(%Req{has_state: true, state: true, has_effect: true, effect: name}, extra)

    test "a light not streamed reports None, even while its bulb reports music mode" do
      {pid, _agent} = start(push_debounce_ms: 1)

      # Music mode (DP2 3) as a bulb reports it, with no stream holding it.
      report(pid, [{@a, %{1 => true, 2 => 3}, now()}])
      assert %LightStateResponse{effect: "None"} = last_push(pushes(), 5)

      # Held (in a snapshot) but not streamed: screened reports, still None.
      hold(pid, [@a])
      report(pid, [{@a, %{1 => true, 2 => 3, 3 => 10}, now() + 1}])
      state = :sys.get_state(pid)
      assert Enum.all?(pushes(), &(&1.effect == "None"))
      assert %LightStateResponse{effect: "None"} = state.pushed[{:bulb, @a}]
      refute LedOverride.streaming?(state.led, @a)
    end

    test "None on a streamed bulb lets it go: its pre-stream state, Streaming dropped at once" do
      {pid, _agent} = start(release: releasing(%{}), push_debounce_ms: 1)
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      idle(pid)
      flushed(pid)
      sets()
      {:ok, _} = Commander.led_snapshot([@a], pid)
      hold(pid, [@a], [@a])
      flushed(pid)
      assert %LightStateResponse{effect: "Streaming"} = last_push(pushes(), 5)

      Commander.command(cmd({:bulb, @a}, effect("None")), pid)
      assert_receive {:release, [@a], _reply_to}, 2_000
      idle(pid)
      state = flushed(pid)

      # Released before the Hub's next report: no longer Streaming.
      refute LedOverride.streaming?(state.led, @a)
      assert %LightStateResponse{effect: "None", state: false} = last_push(pushes(), 5)
      # Its pre-stream state in full, still off: HA's turn-on is dropped.
      sent = sets()
      assert sent != []
      assert Enum.all?(sent, fn {mac, batch} -> mac == @a and batch[:on] != true end)
    end

    test "None on a group frees only its streamed members; the others get nothing" do
      {pid, _agent} = start(release: releasing(%{}))
      # A has a view a frame could carry; B was off before the stream.
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      Commander.command(cmd({:bulb, @b}, %Req{has_state: true, state: false}), pid)
      idle(pid)
      sets()
      {:ok, _} = Commander.led_snapshot([@b], pid)
      hold(pid, [@b], [@b])

      Commander.command(cmd({:group, 1}, effect("None")), pid)
      assert_receive {:release, [@b], _reply_to}, 2_000
      state = idle(pid)

      sent = sets()
      assert sent != []
      assert Enum.all?(sent, fn {mac, batch} -> mac == @b and batch[:on] != true end)
      refute Map.has_key?(state.led.taken, @c)
      refute_received {:lights, {:group_set, _, _, _}}
    end

    test "a repeated None while the let-go bulb is restored changes nothing" do
      {pid, agent} = start(release: releasing(%{}))
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      idle(pid)
      sets()
      {:ok, _} = Commander.led_snapshot([@a], pid)
      hold(pid, [@a], [@a])

      # Lights refuses for capacity: the restore stays in flight.
      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 60_000))
      Commander.command(cmd({:bulb, @a}, effect("None")), pid)
      assert_receive {:release, [@a], _reply_to}, 2_000
      assert_receive {:lights, :refused}, 2_000
      before = :sys.get_state(pid)
      assert %{led: {@a, attempt}} = before.jobs[{:bulb, @a}]

      Commander.command(cmd({:bulb, @a}, effect("None")), pid)
      after_none = :sys.get_state(pid)
      refute_received {:release, _, _}
      assert after_none.led.bulbs == before.led.bulbs
      assert %{led: {@a, ^attempt}} = after_none.jobs[{:bulb, @a}]

      Agent.update(agent, &Map.put(&1, :refuse_until, nil))
      idle(pid)
      sent = sets()
      assert sent != []
      assert Enum.all?(sent, fn {mac, batch} -> mac == @a and batch[:on] != true end)
    end

    test "the Hub's reports after a None release: shown as they are; HA's None still wins" do
      test = self()
      answered = :counters.new(1, [])

      # Answers the first release only.
      release = fn macs, {pid, tag} ->
        send(test, {:release, macs, {pid, tag}})

        if :counters.get(answered, 1) == 0 do
          :counters.add(answered, 1, 1)
          send(pid, {tag, {:ok, %{}}})
        end

        :ok
      end

      {pid, _agent} = start(release: release, push_debounce_ms: 1, release_timeout_ms: 60_000)
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      {:ok, _} = Commander.led_snapshot([@a], pid)
      hold(pid, [@a], [@a])
      Commander.command(cmd({:bulb, @a}, effect("None")), pid)
      assert_receive {:release, [@a], _reply_to}, 2_000
      idle(pid)
      flushed(pid)
      assert %LightStateResponse{effect: "None"} = last_push(pushes(), 5)

      # Its next report, without the bulb: nothing taken back, still None.
      hold(pid, [], [])
      state = flushed(pid)
      refute_received {:release, _, _}
      assert state.jobs == %{}
      assert pushes() == []

      # A report streaming it again: shown, and the Hub asked to let it go.
      hold(pid, [@a], [@a])
      flushed(pid)
      assert %LightStateResponse{effect: "Streaming"} = last_push(pushes(), 5)
      assert_receive {:release, [@a], _reply_to}, 2_000
    end

    test "an effect choice that changes nothing pushes the light's state again" do
      {pid, _agent} = start(push_debounce_ms: 1)
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      flushed(pid)
      pushes()
      sets()

      for name <- ["Streaming", "None"] do
        Commander.command(cmd({:bulb, @a}, effect(name)), pid)
        flushed(pid)
        assert [%LightStateResponse{effect: "None", state: true}] = of(pushes(), 5)
      end

      assert sets() == []
    end

    test "Streaming starts nothing: no release, no frame, nothing taken" do
      {pid, _agent} = start(release: releasing(%{@a => @state_a}))
      hold(pid, [@a], [@a])
      before = :sys.get_state(pid)

      for target <- [{:bulb, @a}, {:bulb, @b}, {:group, 1}] do
        Commander.command(cmd(target, effect("Streaming")), pid)
      end

      after_commands = :sys.get_state(pid)
      refute_received {:release, _, _}
      assert after_commands.jobs == %{}
      assert after_commands.led == before.led
      assert LedOverride.streaming?(after_commands.led, @a)
      assert sets() == []
    end

    test "None on a light no stream touched changes nothing (never taken by a command)" do
      {pid, _agent} = start()
      Commander.command(cmd({:bulb, @a}, effect("None")), pid)
      state = :sys.get_state(pid)
      assert state.jobs == %{}
      assert LedOverride.idle?(state.led)
      assert state.led.taken == %{}
      assert sets() == []
    end

    test "an effect with a real change is that change" do
      {pid, _agent} = start(release: releasing(%{@a => @state_a}))

      Commander.command(
        cmd({:bulb, @b}, effect("Streaming", %{has_state: true, state: false})),
        pid
      )

      assert_receive {:lights, {:set, @b, [on: false], _opts}}, 2_000

      hold(pid, [@a], [@a])
      request = effect("None", %{has_brightness: true, brightness: 1.0})
      Commander.command(cmd({:bulb, @a}, request), pid)
      assert_receive {:release, [@a], _reply_to}, 2_000
      idle(pid)
      assert {@a, [brightness: 1000]} in sets()
    end
  end

  describe "LED stream shared frames" do
    @all [@a, @b, @c, @d, @e]
    @f "DC2353000004"
    @g "DC2353000005"
    @off_frame [mode: :white, on: false]
    @a_frames [[on: true, mode: :white, temp: 200], [brightness: 500]]

    defp gview(gid, members, holders \\ nil),
      do: %{local_id: gid, members: members, holders: holders || members, deleted: false}

    # Bulbs Lights lists (no report yet).
    defp known(macs), do: Map.new(macs, &{&1, %{dps: %{}, last_report_ms: nil}})

    # A MAC as another spelling of it (lower case, colons).
    defp spelled(mac),
      do: mac |> String.downcase() |> String.graphemes() |> Enum.chunk_every(2) |> Enum.join(":")

    # Every frame so far, in order: {:set, mac | :group_set, gid |
    # :broadcast_set, :all, batch}.
    defp frames(acc \\ []) do
      receive do
        {:lights, {kind, who, batch, _opts}} when kind in [:set, :group_set, :broadcast_set] ->
          frames([{kind, who, batch} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    defp first_frame_at do
      assert_received {:frame_at, _kind, at}
      at
    end

    defp all_off, do: Map.new(@all, &{&1, @state_c})
    defp per_bulb(macs, batch), do: Enum.sort(for mac <- macs, do: {:set, mac, batch})

    # An `on_frame` hook running `fun` once, at the first shared frame.
    defp once(fun) do
      fn req, s ->
        if Map.get(s, :hooked), do: s, else: Map.put(fun.(req, s), :hooked, true)
      end
    end

    test "every bulb restored to one state: one broadcast frame, nothing per bulb" do
      {pid, _agent} = start(script: %{hears: @all, bulbs: known(@all)})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      state = idle(pid)
      assert frames() == [{:broadcast_set, :all, @off_frame}]
      assert LedOverride.idle?(state.led)
    end

    test "a bulb Lights knows beyond the inventory: no broadcast" do
      {pid, _agent} = start(script: %{hears: @all ++ [@f], bulbs: known(@all ++ [@f])})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert Enum.sort(frames()) == per_bulb(@all, @off_frame)
    end

    test "Lights unreadable, or missing a bulb: no broadcast" do
      for script <- [%{all: [{:error, :timeout}]}, %{bulbs: known(@all -- [@e])}] do
        {pid, _agent} = start(script: Map.put(script, :hears, @all))
        Commander.restore(all_off(), {self(), :restored}, pid)

        assert_receive {:restored, :ok}, 2_000
        idle(pid)
        assert Enum.sort(frames()) == per_bulb(@all, @off_frame)
      end
    end

    test "empty and single-bulb restores take no shared frame" do
      {pid, _agent} =
        start(script: %{inventory: {:ok, [@a]}, bulbs: known([@a]), groups: [gview(5, [@a])]})

      Commander.restore(%{}, {self(), :empty}, pid)
      assert_receive {:empty, :ok}, 2_000
      Commander.restore(%{@a => @state_c}, {self(), :one}, pid)
      assert_receive {:one, :ok}, 2_000
      idle(pid)
      assert frames() == [{:set, @a, @off_frame}]
    end

    test "bulbs in different states are partitioned: one group frame per state, in order" do
      groups = [gview(1, [@a, @b, @c]), gview(2, [@d, @e])]
      hears = fn batch -> if batch[:on] == false, do: [@a, @b, @c], else: [@d, @e] end
      # F, not restored, is in the inventory: no broadcast.
      ids = Map.put(@ids, {:bulb, @f}, 15)

      {pid, _agent} =
        start(script: %{ids: ids, groups: groups, hears: hears, bulbs: known(@all ++ [@f])})

      states = Map.merge(all_off(), %{@d => @state_a, @e => @state_a})
      Commander.restore(states, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)

      # Not one state for every bulb: no broadcast.
      assert frames() == [
               {:group_set, 1, @off_frame} | for(b <- @a_frames, do: {:group_set, 2, b})
             ]
    end

    test "three partitions; a bulb alone in its state gets its own frame, never a group's" do
      # G, not restored, is in the inventory: no broadcast.
      ids = Map.merge(@ids, %{{:bulb, @f} => 15, {:bulb, @g} => 17, {:group, 4} => 16})
      groups = [gview(1, [@a, @b]), gview(2, [@c, @d]), gview(4, [@e, @f]), gview(5, [@d])]

      hears = fn batch ->
        cond do
          batch[:on] == false -> [@a, @b]
          batch[:mode] == :colour -> [@e, @f]
          true -> [@c, @d]
        end
      end

      {pid, _agent} =
        start(script: %{ids: ids, groups: groups, hears: hears, bulbs: known(@all ++ [@f])})

      states = %{
        @a => @state_c,
        @b => @state_c,
        @c => @state_a,
        @d => @state_a,
        @e => @state_b,
        @f => @state_b
      }

      Commander.restore(states, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      sent = frames()

      refute Enum.any?(sent, &match?({:set, _, _}, &1))
      assert Enum.sort(Enum.uniq(for {:group_set, gid, _} <- sent, do: gid)) == [1, 2, 4]

      # A alone in its state: no group frame, though group 5 reaches only it.
      states = Map.merge(states, %{@a => @state_a, @d => @state_c})
      Commander.restore(Map.take(states, [@a, @b, @c, @d]), {self(), :again}, pid)
      assert_receive {:again, :ok}, 2_000
      idle(pid)
      sent = frames()
      refute Enum.any?(sent, &match?({:group_set, 5, _}, &1))
      assert for({:set, @a, b} <- sent, do: b) == @a_frames
    end

    test "overlapping groups: the largest whole one goes, no smaller one besides" do
      groups = [gview(3, [@b, @c]), gview(1, [@a, @b, @c])]
      {pid, _agent} = start(script: %{groups: groups, hears: [@a, @b, @c], bulbs: known(@all)})
      Commander.restore(Map.take(all_off(), [@a, @b, @c]), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert frames() == [{:group_set, 1, @off_frame}]
    end

    test "no group reaching exactly the restored bulbs: one frame per bulb" do
      # Group 1's members include A; group 3 may still reach D (a leave
      # not confirmed).
      groups = [gview(1, [@a, @b, @c]), gview(3, [@b, @c], [@b, @c, @d])]
      {pid, _agent} = start(script: %{groups: groups, hears: [@b, @c]})
      Commander.restore(%{@b => @state_c, @c => @state_c}, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert Enum.sort(frames()) == per_bulb([@b, @c], @off_frame)
    end

    test "MACs spelled otherwise by Lights and the groups still match and confirm" do
      abc = Enum.map([@a, @b, @c], &spelled/1)
      {pid, _agent} = start(script: %{groups: [gview(1, abc)], hears: abc, bulbs: known(abc)})
      Commander.restore(Map.take(all_off(), [@a, @b, @c]), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert frames() == [{:group_set, 1, @off_frame}]

      every = Enum.map(@all, &spelled/1)
      {pid, _agent} = start(script: %{hears: every, bulbs: known(every)})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert frames() == [{:broadcast_set, :all, @off_frame}]
    end

    test "a bulb that missed the shared frame gets its own, a window after it" do
      {pid, _agent} = start(script: %{hears: @all -- [@e], bulbs: known(@all)})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert frames() == [{:broadcast_set, :all, @off_frame}, {:set, @e, @off_frame}]
      shared_at = first_frame_at()
      assert [{@e, at}] = set_times()
      assert at - shared_at >= 20
    end

    test "a shared frame no bulb reports: every bulb its own, after the window" do
      {pid, _agent} = start(script: %{hears: [], bulbs: known(@all)})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      state = idle(pid)
      assert [{:broadcast_set, :all, @off_frame} | rest] = frames()
      assert Enum.sort(rest) == per_bulb(@all, @off_frame)
      shared_at = first_frame_at()
      assert Enum.all?(set_times(), fn {_mac, at} -> at - shared_at >= 20 end)
      assert LedOverride.idle?(state.led)
    end

    test "the check waits for the frames the Radio holds ahead of the shared frame" do
      queue = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :queue))
      take = fn -> Agent.get_and_update(queue, &{{:ok, %{queued: &1}}, 0}) end
      # Two frames ahead of the broadcast when Lights accepts it.
      ahead = fn _req, s ->
        Agent.update(queue, fn _ -> 2 end)
        s
      end

      {pid, _agent} =
        start(
          radio_status: take,
          followup_gap_ms: 60,
          script: %{hears: @all -- [@e], bulbs: known(@all), on_frame: ahead}
        )

      Commander.restore(all_off(), {self(), :restored}, pid)
      assert_receive {:frame_at, :broadcast_set, shared_at}, 2_000

      wait_until(fn -> match?([%{phase: :check}], Map.values(:sys.get_state(pid).shared)) end)
      [job] = Map.values(:sys.get_state(pid).shared)
      assert job.deadline == job.ready_at + 45_000
      assert job.ready_at - shared_at >= 20 + 2 * 60

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert [{@e, at}] = set_times()
      assert at - shared_at >= 20 + 2 * 60
    end

    test "a DP report from before the shared frame confirms nothing" do
      # Every bulb already reported the restore values, before the frame.
      stale = %{dps: @state_c, last_report_ms: 1, dp_reported_at: %{1 => 1, 2 => 1}}
      bulbs = Map.new(@all, &{&1, stale})
      {pid, _agent} = start(script: %{hears: [], bulbs: bulbs, clock: 5})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert [{:broadcast_set, :all, @off_frame} | rest] = frames()
      assert Enum.sort(rest) == per_bulb(@all, @off_frame)
    end

    test "report times unreadable before a shared frame: nothing it reaches is confirmed" do
      # The read just before the group frame fails; the check's read
      # shows every bulb reported the frame.
      groups = [gview(1, [@a, @b, @c])]

      {pid, agent} =
        start(script: %{groups: groups, hears: [@a, @b, @c], all: [{:error, :timeout}]})

      Commander.restore(Map.take(all_off(), [@a, @b, @c]), {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)

      assert [{:group_set, 1, @off_frame} | rest] = frames()
      assert Enum.sort(rest) == per_bulb([@a, @b, @c], @off_frame)
      assert Agent.get(agent, & &1.all_reads) >= 2
    end

    test "a shared frame refused outright: every bulb gets its own" do
      script = %{hears: @all, bulbs: known(@all), broadcast_set: [{:error, :boom}]}
      {pid, _agent} = start(script: script)
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert [{:broadcast_set, :all, @off_frame} | rest] = frames()
      assert Enum.sort(rest) == per_bulb(@all, @off_frame)
    end

    test "a shared frame refused past the staleness bound: its bulbs go on, freshly bounded" do
      refuse = fn _req, s -> %{s | broadcast_set: [{:error, :queue_full}]} end

      {pid, _agent} =
        start(stale_ms: 150, script: %{hears: @all, bulbs: known(@all), on_frame: refuse})

      # The shared frame's staleness bound runs from when it was planned
      # (as a bulb job's from when it was queued), not from its first try.
      asked_at = now()
      Commander.restore(all_off(), {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      state = idle(pid)

      sets = set_times()
      assert Enum.sort(for {mac, _at} <- sets, do: mac) == Enum.sort(@all)
      assert Enum.all?(sets, fn {_mac, at} -> at - asked_at >= 150 end)
      assert LedOverride.idle?(state.led)
    end

    # The first shared frame is refused for capacity; `change` runs then,
    # before it is tried again. The restore's answer and the frames sent,
    # in order.
    defp changed_before_send(script, change, states) do
      refused =
        once(fn req, s -> s |> change.() |> Map.put(elem(req, 0), [{:error, :queue_full}]) end)

      {pid, _agent} = start(script: Map.put(script, :on_frame, refused))
      Commander.restore(states, {self(), :restored}, pid)

      assert_receive {:restored, answer}, 2_000
      idle(pid)
      {answer, frames()}
    end

    test "the inventory or Lights changing before a broadcast goes: no broadcast" do
      script = %{hears: @all, bulbs: known(@all)}

      for {change, answer, owed} <- [
            {&put_in(&1.ids[{:bulb, @f}], 15), :ok, @all},
            {&put_in(&1.bulbs[@f], %{dps: %{}, last_report_ms: nil}), :ok, @all},
            # E left the inventory: owed nothing, and not restored.
            {&%{&1 | ids: Map.delete(&1.ids, {:bulb, @e})}, {:error, {:failed, [@e]}},
             @all -- [@e]}
          ] do
        assert {^answer, [{:broadcast_set, :all, @off_frame} | rest]} =
                 changed_before_send(script, change, all_off())

        assert Enum.sort(rest) == per_bulb(owed, @off_frame)
      end
    end

    test "a group's reach changing before its frame goes: no group frame" do
      abc = [@a, @b, @c]
      script = %{groups: [gview(1, abc)], hears: abc}

      for groups <- [
            [gview(1, abc ++ [@d])],
            [gview(1, [@a, @b])],
            [gview(1, abc, abc ++ [@d])],
            [%{gview(1, abc) | deleted: true}],
            []
          ] do
        assert {:ok, [{:group_set, 1, @off_frame} | rest]} =
                 changed_before_send(script, &%{&1 | groups: groups}, Map.take(all_off(), abc))

        assert Enum.sort(rest) == per_bulb(abc, @off_frame)
      end
    end

    test "a group's reach changing between its frames: the rest go per bulb, the first confirmed" do
      grown = once(fn _req, s -> %{s | groups: [gview(2, [@d, @e], [@a, @d, @e])]} end)

      script = %{
        groups: [gview(2, [@d, @e])],
        hears: [@d, @e],
        bulbs: known(@all),
        on_frame: grown
      }

      {pid, _agent} = start(script: script)
      Commander.restore(%{@d => @state_a, @e => @state_a}, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      [first, second] = @a_frames
      assert [{:group_set, 2, ^first} | rest] = frames()
      assert Enum.sort(rest) == per_bulb([@d, @e], second)
    end

    test "only the first of two shared frames reported: each bulb sends just the second" do
      hears = fn batch -> if batch[:brightness], do: [], else: [@d, @e] end

      {pid, _agent} =
        start(script: %{groups: [gview(2, [@d, @e])], hears: hears, bulbs: known(@all)})

      Commander.restore(%{@d => @state_a, @e => @state_a}, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      [first, second] = @a_frames
      assert [{:group_set, 2, ^first}, {:group_set, 2, ^second} | rest] = frames()
      assert Enum.sort(rest) == per_bulb([@d, @e], second)
    end

    test "an HA command after the shared frame, before the follow-ups, wins" do
      ha =
        once(fn _req, s ->
          Commander.command(cmd({:bulb, @e}, on()), s.pid)
          s
        end)

      {pid, agent} = start(script: %{hears: @all -- [@e], bulbs: known(@all), on_frame: ha})
      Agent.update(agent, &Map.put(&1, :pid, pid))

      Commander.restore(all_off(), {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      state = idle(pid)

      assert [{:broadcast_set, :all, @off_frame}, {:set, @e, batch}] = frames()
      assert batch[:on] == true
      assert LedOverride.idle?(state.led)
    end

    test "an HA command before the shared frame goes out: no shared frame over it" do
      ha =
        once(fn req, s ->
          Commander.command(cmd({:bulb, @e}, on()), s.pid)
          Map.put(s, elem(req, 0), [{:error, :queue_full}])
        end)

      {pid, agent} = start(script: %{hears: @all, bulbs: known(@all), on_frame: ha})
      Agent.update(agent, &Map.put(&1, :pid, pid))
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert [{:broadcast_set, :all, @off_frame} | sent] = frames()
      refute Enum.any?(sent, &match?({:broadcast_set, _, _}, &1))

      assert Enum.sort(for {:set, m, _} = f <- sent, m != @e, do: f) ==
               per_bulb(@all -- [@e], @off_frame)

      assert [batch] = for({:set, @e, batch} <- sent, do: batch)
      assert batch[:on] == true
    end

    test "an HA command to stream-held bulbs in one state goes per bulb, never shared" do
      abc = [@a, @b, @c]
      states = Map.take(all_off(), abc)

      {pid, _agent} =
        start(
          release: releasing(states),
          script: %{groups: [gview(1, abc)], hears: abc, bulbs: known(@all)}
        )

      hold(pid, abc, abc)
      Commander.command(cmd({:group, 1}, on()), pid)
      assert_receive {:release, _macs, _reply_to}, 2_000
      state = idle(pid)

      # As for any command to held bulbs: each its own frames.
      sent = frames()
      assert Enum.all?(sent, &match?({:set, _, _}, &1))
      assert Enum.sort(Enum.uniq(for {:set, mac, _} <- sent, do: mac)) == Enum.sort(abc)
      assert LedOverride.idle?(state.led)
    end

    test "a newer restore replacing bulbs waiting on a shared frame: its state wins" do
      second =
        once(fn _req, s ->
          Commander.restore(Map.new(@all, &{&1, @state_a}), {s.test, :second}, s.pid)
          s
        end)

      {pid, agent} = start(script: %{hears: @all, bulbs: known(@all), on_frame: second})
      Agent.update(agent, &Map.put(&1, :pid, pid))
      Commander.restore(all_off(), {self(), :first}, pid)

      assert_receive {:first, :ok}, 2_000
      assert_receive {:second, :ok}, 2_000
      state = idle(pid)

      assert frames() == [
               {:broadcast_set, :all, @off_frame}
               | for(b <- @a_frames, do: {:broadcast_set, :all, b})
             ]

      assert LedOverride.idle?(state.led)
      bulbs = Agent.get(agent, & &1.bulbs)
      assert Enum.all?(@all, &match?(%{1 => true, 3 => 500, 4 => 200}, bulbs[&1].dps))
    end

    test "the Hub going away: its bulbs in one state get one broadcast" do
      {pid, _agent} = start(script: %{hears: @all, bulbs: known(@all)}, saved_states: &all_off/0)
      hub = hub_process()
      hold_for(pid, hub, @all, @all)
      kill_hub(pid, hub)

      state = idle(pid)
      assert frames() == [{:broadcast_set, :all, @off_frame}]
      assert LedOverride.idle?(state.led)
    end

    test "the Hub dying while its restore waits on the shared frame" do
      die =
        once(fn _req, s ->
          Process.exit(s.hub, :kill)
          s
        end)

      {pid, agent} =
        start(
          script: %{hears: @all, bulbs: known(@all), on_frame: die},
          saved_states: &all_off/0
        )

      hub = hub_process()
      Agent.update(agent, &Map.put(&1, :hub, hub))
      hold_for(pid, hub, @all, @all)
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      wait_until(fn -> :sys.get_state(pid).led_owner == nil end)
      state = idle(pid)

      assert [{:broadcast_set, :all, @off_frame} | rest] = frames()
      assert Enum.all?(rest, &(&1 == {:broadcast_set, :all, @off_frame}))
      assert LedOverride.idle?(state.led)
    end

    test "off bulbs in any mode share one off frame; one off in another mode then sends its own" do
      colour_off = %{1 => false, 2 => 1, 11 => <<120::16, 100, 80>>}
      [own] = Commands.restore_batches(colour_off)
      assert own == [mode: :colour, on: false]

      {pid, _agent} = start(script: %{hears: @all, bulbs: known(@all)})
      Commander.restore(Map.put(all_off(), @e, colour_off), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      state = idle(pid)
      # Every bulb dark from the one frame; E's mode is still its own.
      assert frames() == [{:broadcast_set, :all, @off_frame}, {:set, @e, own}]
      assert LedOverride.idle?(state.led)
    end

    test "not every bulb: the off frame most owe goes to a group; a bulb to light is never covered" do
      colour_off = %{1 => false, 2 => 1, 11 => <<120::16, 100, 80>>}
      [colour] = Commands.restore_batches(colour_off)
      groups = [gview(1, [@a, @b, @c, @d]), gview(2, [@a, @b, @c, @d, @e])]
      ids = Map.put(@ids, {:bulb, @f}, 15)
      script = %{ids: ids, groups: groups, hears: [@a, @b, @c, @d], bulbs: known(@all ++ [@f])}
      {pid, _agent} = start(script: script)

      states = %{@a => colour_off, @b => colour_off, @c => colour_off, @d => @state_c}
      Commander.restore(Map.put(states, @e, @state_a), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert [{:group_set, 1, ^colour} | rest] = frames()

      assert Enum.sort(rest) ==
               Enum.sort([{:set, @d, @off_frame} | for(b <- @a_frames, do: {:set, @e, b})])
    end

    test "a shared frame reaches the Radio before the same restore's uncovered bulbs" do
      ids = Map.put(@ids, {:bulb, @f}, 15)
      groups = [gview(1, [@a, @b])]
      script = %{ids: ids, groups: groups, hears: [@a, @b], bulbs: known(@all ++ [@f])}
      {pid, _agent} = start(script: script)

      Commander.restore(all_off(), {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      idle(pid)

      assert [{:group_set, 1, @off_frame} | rest] = frames()
      assert Enum.sort(rest) == per_bulb([@c, @d, @e], @off_frame)
    end

    test "an HA command received before a restore still goes before its shared frame" do
      ids = Map.put(@ids, {:bulb, @f}, 15)
      groups = [gview(1, [@a, @b])]
      script = %{ids: ids, groups: groups, hears: [@a, @b], bulbs: known(@all ++ [@f])}
      {pid, _agent} = start(script: script)

      # Both are in before the Commander picks a frame.
      :sys.suspend(pid)
      Commander.command(cmd({:bulb, @f}, on(), 77, 15), pid)
      Commander.restore(Map.take(all_off(), [@a, @b, @c]), {self(), :restored}, pid)
      :sys.resume(pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert [{:set, @f, ha}, {:group_set, 1, @off_frame}, {:set, @c, @off_frame}] = frames()
      assert ha[:on] == true
    end

    test "a bulb partly confirmed by a shared frame whose own last frame fails is still pushed" do
      hears = fn batch -> if batch[:brightness], do: [], else: [@d, @e] end
      script = %{groups: [gview(2, [@d, @e])], hears: hears, bulbs: known(@all)}
      {pid, _agent} = start(script: Map.put(script, :set, %{@d => [{:error, :boom}]}))
      Commander.restore(%{@d => @state_a, @e => @state_a}, {self(), :restored}, pid)

      assert_receive {:restored, _answer}, 2_000
      idle(pid)
      [first, second] = @a_frames

      assert [{:group_set, 2, ^first}, {:group_set, 2, ^second} | rest] = frames()
      assert Enum.sort(rest) == per_bulb([@d, @e], second)
      # D's first frame landed (its report showed it): HA hears so.
      assert %LightStateResponse{state: true} = last_push(pushes(), 12)
    end

    test "every bulb, nearly in one state: the majority's broadcast, then the others' own, off first" do
      # As measured: most bulbs warm white, one colour; here one also off.
      {pid, _agent} = start(window_ms: 400, script: %{hears: @all, bulbs: known(@all)})
      states = Map.merge(Map.new(@all, &{&1, @state_a}), %{@d => @state_b, @e => @state_c})
      [colour] = Commands.restore_batches(@state_b)
      Commander.restore(states, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      state = idle(pid)

      # D's job is older than E's, yet E (to be dark) goes first.
      assert frames() ==
               for(b <- @a_frames, do: {:broadcast_set, :all, b}) ++
                 [{:set, @e, @off_frame}, {:set, @d, colour}]

      # The others go once the broadcast went, not after the check.
      assert_received {:frame_at, :broadcast_set, _first}
      assert_received {:frame_at, :broadcast_set, last}
      assert [{@e, e_at}, {@d, _d_at}] = set_times()
      assert e_at - last < 400
      assert LedOverride.idle?(state.led)
      assert state.repairs == %{}
    end

    test "a majority broadcast's values on the others are put back from their own states" do
      hsv = <<120::16, 100, 80>>
      colour = %{1 => true, 2 => 1, 11 => hsv, 3 => 700, 4 => 900}
      dark = %{1 => false, 2 => 0, 3 => 800, 4 => 100}
      {pid, _agent} = start(script: %{hears: @all, bulbs: known(@all)})
      states = Map.merge(Map.new(@all, &{&1, @state_a}), %{@d => colour, @e => dark})
      [colour_frame] = Commands.restore_batches(colour)
      Commander.restore(states, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      state = idle(pid)

      # Values first, each bulb's own frames (E's off frame) last.
      assert frames() ==
               for(b <- @a_frames, do: {:broadcast_set, :all, b}) ++
                 [
                   {:set, @e, [temp: 100, brightness: 800]},
                   {:set, @e, @off_frame},
                   {:set, @d, [temp: 900, brightness: 700]},
                   {:set, @d, colour_frame}
                 ]

      assert LedOverride.idle?(state.led)
      assert state.repairs == %{}
    end

    test "an HA off before a bulb's repair goes: the repair still goes, then the off" do
      [_first, last] = @a_frames
      off = %Req{has_state: true, state: false}

      ha = fn {_kind, _who, batch, _opts}, s ->
        if batch == last, do: Commander.command(cmd({:bulb, @e}, off), s.pid)
        s
      end

      {pid, agent} = start(script: %{hears: @all, bulbs: known(@all), on_frame: ha})
      Agent.update(agent, &Map.put(&1, :pid, pid))
      dark = %{1 => true, 2 => 1, 11 => <<120::16, 100, 80>>, 3 => 800, 4 => 100}
      Commander.restore(Map.put(Map.new(@all, &{&1, @state_a}), @e, dark), {self(), :r}, pid)

      assert_receive {:r, _answer}, 2_000
      state = idle(pid)
      assert [repair | rest] = for({:set, @e, b} <- frames(), do: b)
      assert repair == [temp: 100, brightness: 800]
      assert List.last(rest)[:on] == false
      refute Enum.any?(rest, &Keyword.has_key?(&1, :brightness))
      assert state.repairs == %{}
    end

    test "an HA off between a broadcast's frames: the frame that went is put back" do
      [first, _last] = @a_frames
      off = %Req{has_state: true, state: false}

      ha = fn {_kind, _who, batch, _opts}, s ->
        if batch == first, do: Commander.command(cmd({:bulb, @e}, off), s.pid)
        s
      end

      {pid, agent} = start(script: %{hears: @all, bulbs: known(@all), on_frame: ha})
      Agent.update(agent, &Map.put(&1, :pid, pid))
      dark = %{1 => false, 2 => 0, 3 => 800, 4 => 100}
      Commander.restore(Map.put(Map.new(@all, &{&1, @state_a}), @e, dark), {self(), :r}, pid)

      assert_receive {:r, _answer}, 2_000
      idle(pid)
      # Only the temperature went to E; it gets its own back, then the off.
      assert [[temp: 100], off_frame] = for({:set, @e, b} <- frames(), do: b)
      assert off_frame[:on] == false
    end

    # A mixed restore (E to be off, its own values 800/100) cancelled once
    # the broadcast went, before E's own frames: E is owed its values.
    # `seeded?`: E's kept state shows the broadcast's, as its report would.
    # Options: `:majority` and `:own` (E's) states, `:seed` (E's kept
    # state when seeded), `:script` (merged into the Lights script); the
    # rest go to `start/1`.
    defp cancelled_mixed(seeded?, opts \\ []) do
      {majority, opts} = Keyword.pop(opts, :majority, @state_a)
      {own, opts} = Keyword.pop(opts, :own, %{1 => false, 2 => 0, 3 => 800, 4 => 100})
      {seed, opts} = Keyword.pop(opts, :seed, %{1 => true, 2 => 0, 3 => 500, 4 => 200})
      {script, opts} = Keyword.pop(opts, :script, %{})
      {owing, opts} = Keyword.pop(opts, :owing, [@e])
      last = majority |> Commands.restore_batches() |> List.last()

      cancel = fn {_kind, _who, batch, _opts}, s ->
        if batch == last, do: Commander.cancel_restore({s.test, :r}, s.pid)
        s
      end

      seed = if seeded?, do: %{@e => seed}, else: %{}
      base = %{hears: @all, bulbs: known(@all), on_frame: cancel}

      {pid, agent} =
        start([script: Map.merge(base, script), saved_states: fn -> seed end] ++ opts)

      Agent.update(agent, &Map.put(&1, :pid, pid))
      states = Map.merge(Map.new(@all, &{&1, majority}), Map.new(owing, &{&1, own}))
      Commander.restore(states, {self(), :r}, pid)
      idle(pid)
      assert for({:set, @e, b} <- frames(), do: b) == []
      assert %{@e => {14, [_ | _]}} = :sys.get_state(pid).repairs
      pid
    end

    test "a repair owed past a cancelled restore goes with the bulb's next command" do
      off = %Req{has_state: true, state: false}
      pid = cancelled_mixed(true)

      # A stream's snapshot sees its own values, not the broadcast's.
      assert {:ok, %{@e => %{3 => 800, 4 => 100}}} = Commander.led_snapshot([@e], pid)

      Commander.command(cmd({:bulb, @e}, off), pid)
      state = idle(pid)
      assert [[temp: 100, brightness: 800], off_frame] = for({:set, @e, b} <- frames(), do: b)
      assert off_frame[:on] == false
      assert state.repairs == %{}
    end

    test "nothing else known of a bulb owed values: its snapshot is them" do
      pid = cancelled_mixed(false)
      assert {:ok, %{@e => %{3 => 800, 4 => 100} = dps}} = Commander.led_snapshot([@e], pid)
      assert map_size(dps) == 2
    end

    test "a stream taking a bulb owed values, then dying: its own values come back" do
      pid = cancelled_mixed(true)
      hub = hub_process()
      hold_for(pid, hub, [@e], [@e])
      kill_hub(pid, hub)

      state = idle(pid)
      sent = for({:set, @e, b} <- frames(), do: b)
      assert List.flatten(sent) == [on: true, mode: :white, temp: 100, brightness: 800]
      assert state.repairs == %{}
    end

    test "a group command to a bulb owed values: no group frame; it gets them first, then it" do
      members = fn
        2 -> {:ok, [@d, @e]}
        _ -> :error
      end

      pid = cancelled_mixed(true, members: members)
      Commander.command(cmd({:group, 2}, on()), pid)
      state = idle(pid)

      sent = frames()
      refute Enum.any?(sent, &match?({:group_set, _, _}, &1))
      assert [[temp: 100, brightness: 800], e_on] = for({:set, @e, b} <- sent, do: b)
      assert e_on[:on] == true
      assert [d_on] = for({:set, @d, b} <- sent, do: b)
      assert d_on[:on] == true
      assert state.repairs == %{}
    end

    test "a group frame setting a value a member owes: owed until it airs, then settled" do
      members = fn
        2 -> {:ok, [@d, @e]}
        _ -> :error
      end

      pid = cancelled_mixed(true, members: members)
      agent = :sys.get_state(pid).lights_opts[:server]
      Agent.update(agent, &Map.put(&1, :hold_air, true))
      Commander.command(cmd({:group, 2}, warm_full_on()), pid)
      idle(pid)

      assert [{:group_set, 2, _} | _] = frames()
      assert %{@e => {14, _owed}} = :sys.get_state(pid).repairs

      # The group frame's temperature, once it aired, is owed no more.
      assert {:group_set, 2, group, _} = air_next(agent)
      assert group[:temp]
      wait_until(fn -> match?(%{@e => {14, [brightness: _]}}, :sys.get_state(pid).repairs) end)

      for _ <- on_air(agent), do: air_next(agent)
      wait_until(fn -> :sys.get_state(pid).repairs == %{} end)
    end

    test "a group frame replaced by one no longer reaching a member: its debt stays owed" do
      group = start_supervised!({Agent, fn -> [@d, @e] end}, id: :group_2)

      members = fn
        2 -> {:ok, Agent.get(group, & &1)}
        _ -> :error
      end

      # D and E are owed their own values; no follow-ups: only the group
      # frames carry them.
      pid = cancelled_mixed(true, members: members, max_followups: 0, owing: [@d, @e])
      agent = :sys.get_state(pid).lights_opts[:server]
      Agent.update(agent, &Map.put(&1, :hold_air, true))
      Commander.command(cmd({:group, 2}, temp(370.0)), pid)
      idle(pid)
      assert [{:group_set, 2, _}] = frames()
      assert %{@d => {_, _}, @e => {14, owed}} = :sys.get_state(pid).repairs

      # E leaves the group; the group's next command replaces the frame
      # on air (the Radio coalesces them), and only the new one airs,
      # reaching D alone.
      Agent.update(group, fn _ -> [@d] end)
      Commander.command(cmd({:group, 2}, temp(250.0)), pid)
      idle(pid)
      assert [{:group_set, 2, _}] = frames()
      air_next(agent, :dropped)
      for _ <- on_air(agent), do: air_next(agent)
      state = idle(pid)

      assert state.airing == %{}
      assert %{@e => {14, ^owed}} = state.repairs
    end

    test "a group command whose member's repair fails: nothing lights that member" do
      members = fn
        2 -> {:ok, [@d, @e]}
        _ -> :error
      end

      pid = cancelled_mixed(true, members: members, script: %{set: %{@e => [{:error, :boom}]}})
      Commander.command(cmd({:group, 2}, on()), pid)
      state = idle(pid)

      sent = frames()
      refute Enum.any?(sent, &match?({:group_set, _, _}, &1))
      assert for({:set, @e, b} <- sent, do: b) == [[temp: 100, brightness: 800]]
      assert [d_on] = for({:set, @d, b} <- sent, do: b)
      assert d_on[:on] == true
      assert %{@e => {14, [temp: 100, brightness: 800]}} = state.repairs
    end

    test "a bulb owed values joining a group whose command waits: no group frame reaches it" do
      pid = cancelled_mixed(true)
      send(pid, {:tuya_mesh_status, status([], [%{local_id: 2, members: [@d]}])})
      agent = :sys.get_state(pid).lights_opts[:server]

      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 200))
      Commander.command(cmd({:group, 2}, on()), pid)
      assert_receive {:lights, :refused}, 2_000
      send(pid, {:tuya_mesh_status, status([], [%{local_id: 2, members: [@d, @e]}])})
      state = idle(pid)

      sent = frames()
      refute Enum.any?(sent, &match?({:group_set, _, _}, &1))
      assert [[temp: 100, brightness: 800], e_on] = for({:set, @e, b} <- sent, do: b)
      assert e_on[:on] == true
      assert state.repairs == %{}
    end

    test "a joiner whose older command puts its values back first: the group frame then goes" do
      pid = cancelled_mixed(true)
      send(pid, {:tuya_mesh_status, status([], [%{local_id: 2, members: [@d]}])})
      agent = :sys.get_state(pid).lights_opts[:server]

      Agent.update(agent, &Map.put(&1, :refuse_until, now() + 200))
      Commander.command(cmd({:bulb, @e}, %Req{has_brightness: true, brightness: 0.5}), pid)
      Commander.command(cmd({:group, 2}, on()), pid)
      assert_receive {:lights, :refused}, 2_000
      send(pid, {:tuya_mesh_status, status([], [%{local_id: 2, members: [@d, @e]}])})
      state = idle(pid)

      # Checked as the group frame goes, not at admission: E owes nothing
      # by then.
      assert [{:set, @e, [temp: 100]}, {:set, @e, own}, {:group_set, 2, [on: true]} | _] =
               frames()

      assert own[:brightness] == 500
      assert state.repairs == %{}
    end

    test "a brightness-only command for a bulb owed its colour keeps its own hue" do
      own = %{1 => true, 2 => 1, 11 => <<240::16, 90, 50>>}
      seed = %{1 => true, 2 => 1, 11 => <<120::16, 100, 80>>}
      pid = cancelled_mixed(true, majority: @state_b, own: own, seed: seed)
      assert %{@e => {14, [colour: {240, 90, 50}]}} = :sys.get_state(pid).repairs

      Commander.command(cmd({:bulb, @e}, %Req{has_brightness: true, brightness: 0.5}), pid)
      state = idle(pid)

      sent = List.flatten(for {:set, @e, b} <- frames(), do: b)
      assert {240, 90, _v} = sent[:colour]
      assert state.repairs == %{}
    end

    test "a command for a stream's bulb and one owed values: the latter's base is its own" do
      members = fn
        2 -> {:ok, [@d, @e]}
        _ -> :error
      end

      pid = cancelled_mixed(true, members: members, release: releasing(%{@d => @state_a}))
      hub = hub_process()
      hold_for(pid, hub, [@d], [@d])
      Commander.command(cmd({:group, 2}, on()), pid)
      state = idle(pid)

      sent = for({:set, @e, b} <- frames(), do: b)
      assert List.flatten(sent) == [on: true, mode: :white, temp: 100, brightness: 800]
      assert state.repairs == %{}
    end

    test "a minority bulb whose own frames would set the broadcast's values, then an HA off" do
      [_first, last] = @a_frames
      off = %Req{has_state: true, state: false}

      ha = fn {_kind, _who, batch, _opts}, s ->
        if batch == last, do: Commander.command(cmd({:bulb, @e}, off), s.pid)
        s
      end

      {pid, agent} = start(script: %{hears: @all, bulbs: known(@all), on_frame: ha})
      Agent.update(agent, &Map.put(&1, :pid, pid))
      warm = %{1 => true, 2 => 0, 3 => 800, 4 => 100}
      Commander.restore(Map.put(Map.new(@all, &{&1, @state_a}), @e, warm), {self(), :r}, pid)

      assert_receive {:r, _answer}, 2_000
      state = idle(pid)
      assert [[temp: 100, brightness: 800], off_frame] = for({:set, @e, b} <- frames(), do: b)
      assert off_frame[:on] == false
      assert state.repairs == %{}
    end

    test "a repair frame that fails is owed to the bulb's next restore" do
      {pid, _agent} =
        start(script: %{hears: @all, bulbs: known(@all), set: %{@e => [{:error, :boom}]}})

      dark = %{1 => false, 2 => 0, 3 => 800, 4 => 100}
      Commander.restore(Map.put(Map.new(@all, &{&1, @state_a}), @e, dark), {self(), :r}, pid)
      assert_receive {:r, {:error, {:failed, [@e]}}}, 2_000
      idle(pid)
      assert [[temp: 100, brightness: 800]] = for({:set, @e, b} <- frames(), do: b)

      Commander.restore(%{@e => dark}, {self(), :again}, pid)
      assert_receive {:again, :ok}, 2_000
      idle(pid)
      assert [[temp: 100, brightness: 800], @off_frame] = for({:set, @e, b} <- frames(), do: b)
    end

    test "a command setting a value owed: until its frame airs, owed at the command's value" do
      pid = cancelled_mixed(true)
      agent = :sys.get_state(pid).lights_opts[:server]
      Agent.update(agent, &Map.put(&1, :hold_air, true))

      Commander.command(cmd({:bulb, @e}, %Req{has_brightness: true, brightness: 0.5}), pid)
      idle(pid)
      assert [[temp: 100], dim] = for({:set, @e, b} <- frames(), do: b)
      assert %{@e => {14, owed}} = :sys.get_state(pid).repairs
      assert owed == [temp: 100, brightness: dim[:brightness]]
      assert {:ok, %{@e => %{3 => bri}}} = Commander.led_snapshot([@e], pid)
      assert bri == dim[:brightness]

      for _ <- on_air(agent), do: air_next(agent)
      wait_until(fn -> :sys.get_state(pid).repairs == %{} end)
    end

    test "an older repair frame airing never settles a newer command's value for it" do
      pid = cancelled_mixed(true)
      agent = :sys.get_state(pid).lights_opts[:server]
      Agent.update(agent, &Map.put(&1, :hold_air, true))

      # The repair (800) goes with an on; then a dim to 500, after it.
      Commander.command(cmd({:bulb, @e}, on()), pid)
      idle(pid)
      Commander.command(cmd({:bulb, @e}, %Req{has_brightness: true, brightness: 0.5}), pid)
      idle(pid)

      assert [[temp: 100, brightness: 800], _on, [temp: 100], dim] =
               for({:set, @e, b} <- frames(), do: b)

      # The repair airs (the on carries nothing: not followed); the dim
      # never does: its value is still owed.
      assert {:set, @e, [temp: 100, brightness: 800], _} = air_next(agent)
      assert {:set, @e, [temp: 100], _} = air_next(agent)
      assert {:set, @e, ^dim, _} = air_next(agent, {:error, {:advertise, :failed}})
      wait_until(fn -> :sys.get_state(pid).airing == %{} end)
      assert %{@e => {14, [brightness: bri]}} = :sys.get_state(pid).repairs
      assert bri == dim[:brightness]
    end

    test "a value owed anew by a later broadcast stays owed when an older frame setting it airs" do
      dark = %{1 => false, 2 => 0, 3 => 800, 4 => 100}
      states = Map.put(Map.new(@all, &{&1, @state_a}), @e, dark)
      {pid, agent} = start(script: %{hold_air: true, hears: @all, bulbs: known(@all)})
      Commander.restore(states, {self(), :r1}, pid)
      accepted(pid, agent, 4)
      Commander.restore(states, {self(), :r2}, pid)
      accepted(pid, agent, 8)

      # The first restore's repair airs before the second's broadcast.
      air_mac(agent, @e)
      assert %{@e => {14, [temp: 100, brightness: 800]}} = :sys.get_state(pid).repairs

      for _ <- on_air(agent), do: air_next(agent)
      wait_until(fn -> :sys.get_state(pid).repairs == %{} end)
    end

    test "a bulb owed values whose report confirms a shared frame setting them owes nothing" do
      pid = cancelled_mixed(true)
      Commander.restore(Map.new(@all, &{&1, @state_a}), {self(), :again}, pid)
      assert_receive {:again, :ok}, 2_000
      assert idle(pid).repairs == %{}
      assert for({:set, @e, b} <- frames(), do: b) == []
    end

    test "a shared frame lost on air fails nothing: its bulbs' reports decide" do
      {pid, agent} = start(script: %{hold_air: true, hears: @all, bulbs: known(@all)})
      Commander.restore(Map.new(@all, &{&1, @state_a}), {self(), :r}, pid)
      accepted(pid, agent, 2)
      for _ <- 1..2, do: air_next(agent, :dropped)
      assert_receive {:r, :ok}, 2_000
      assert frames() == for(b <- @a_frames, do: {:broadcast_set, :all, b})
    end

    test "a bulb renumbered while a group frame's reach is read: no group frame over it" do
      abc = [@a, @b, @c]

      renumber = fn s ->
        if s.groups_reads == 2, do: put_in(s.ids[{:bulb, @c}], 99), else: s
      end

      script = %{groups: [gview(1, abc)], hears: abc, bulbs: known(@all), on_groups: renumber}
      {pid, _agent} = start(script: script)
      Commander.restore(Map.take(all_off(), abc), {self(), :restored}, pid)

      assert_receive {:restored, _answer}, 2_000
      idle(pid)
      assert Enum.sort(frames()) == per_bulb([@a, @b], @off_frame)
    end

    test "every bulb but under two owing the same frames: no broadcast" do
      states = %{@a => @state_a, @b => @state_b, @c => @state_c, @d => nil, @e => %{1 => true}}
      {pid, _agent} = start(script: %{hears: @all, bulbs: known(@all)})
      Commander.restore(states, {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      refute Enum.any?(frames(), &match?({:broadcast_set, _, _}, &1))
    end

    test "a group renumbered after its shared frame went: what was heard is still confirmed" do
      renumber =
        once(fn _req, s ->
          send(s.pid, {:tuya_mesh_store, :inventory_changed})
          put_in(s.ids[{:group, 1}], 99)
        end)

      abc = [@a, @b, @c]
      script = %{groups: [gview(1, abc)], hears: abc, bulbs: known(@all), on_frame: renumber}
      {pid, agent} = start(window_ms: 200, script: script)
      Agent.update(agent, &Map.put(&1, :pid, pid))
      Commander.restore(Map.take(all_off(), abc), {self(), :restored}, pid)

      assert_receive {:restored, :ok}, 2_000
      idle(pid)
      assert frames() == [{:group_set, 1, @off_frame}]
    end

    test "a bulb renumbered before a shared frame goes: no shared frame over it" do
      renumber =
        once(fn req, s ->
          s |> put_in([:ids, {:bulb, @e}], 99) |> Map.put(elem(req, 0), [{:error, :queue_full}])
        end)

      {pid, _agent} = start(script: %{hears: @all, bulbs: known(@all), on_frame: renumber})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, _answer}, 2_000
      idle(pid)
      assert [{:broadcast_set, :all, @off_frame} | rest] = frames()
      assert Enum.sort(rest) == per_bulb(@all -- [@e], @off_frame)
    end

    test "a bulb renumbered while its shared frame's check reads Lights: not confirmed" do
      # Reads: the plan's, the one before the frame, the check's.
      renumber = fn
        %{all_reads: 3} = s -> put_in(s.ids[{:bulb, @e}], 99)
        s -> s
      end

      {pid, _agent} = start(script: %{hears: @all, bulbs: known(@all), on_all: renumber})
      Commander.restore(all_off(), {self(), :restored}, pid)

      assert_receive {:restored, answer}, 2_000
      idle(pid)
      assert answer == {:error, {:failed, [@e]}}
      assert frames() == [{:broadcast_set, :all, @off_frame}]
    end

    test "None on a group with held and unheld members: shared only among the held" do
      # Group 3 holds only the held bulbs; group 1 also holds C.
      groups = [gview(1, [@a, @b, @c]), gview(3, [@a, @b])]
      states = %{@a => @state_c, @b => @state_c}

      {pid, _agent} =
        start(
          release: releasing(states),
          script: %{groups: groups, hears: [@a, @b], bulbs: known(@all)}
        )

      hold(pid, [@a, @b], [@a, @b])

      Commander.command(cmd({:group, 1}, effect("None")), pid)
      assert_receive {:release, [@a, @b], _reply_to}, 2_000
      state = idle(pid)

      assert frames() == [{:group_set, 3, @off_frame}]
      assert LedOverride.idle?(state.led)
    end

    test "None on a group whose held members no group covers exactly: per bulb, never C" do
      states = %{@a => @state_c, @b => @state_c}

      {pid, _agent} =
        start(release: releasing(states), script: %{groups: [gview(1, [@a, @b, @c])]})

      hold(pid, [@a, @b], [@a, @b])
      Commander.command(cmd({:group, 1}, effect("None")), pid)
      assert_receive {:release, [@a, @b], _reply_to}, 2_000
      idle(pid)

      assert Enum.sort(frames()) == per_bulb([@a, @b], @off_frame)
    end
  end

  describe "LED restore answer" do
    # Lets the oldest frame held on air go with `outcome`; returns it.
    defp air_next(agent, outcome \\ :aired) do
      {pid, ref, request} =
        Agent.get_and_update(agent, fn %{on_air: [first | rest]} = s ->
          {first, %{s | on_air: rest}}
        end)

      send(pid, {:radio_tx, ref, outcome})
      request
    end

    defp on_air(agent), do: Agent.get(agent, & &1.on_air)

    # Lets the oldest frame held on air for `mac` go with `outcome`.
    defp air_mac(agent, mac, outcome \\ :aired) do
      {pid, ref} =
        Agent.get_and_update(agent, fn %{on_air: on_air} = s ->
          {pid, ref, _req} = held = Enum.find(on_air, &match?({_, _, {:set, ^mac, _, _}}, &1))
          {{pid, ref}, %{s | on_air: List.delete(on_air, held)}}
        end)

      send(pid, {:radio_tx, ref, outcome})
    end

    # Every frame accepted and every job done (the restore decided).
    defp accepted(pid, agent, count, deadline \\ now() + 5_000) do
      idle(pid)

      cond do
        length(on_air(agent)) == count ->
          :sys.get_state(pid)

        now() > deadline ->
          flunk("#{length(on_air(agent))} frame(s) on air, not #{count}")

        true ->
          Process.sleep(5)
          accepted(pid, agent, count, deadline)
      end
    end

    test "is withheld until the last of its frames aired" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)

      accepted(pid, agent, 3)
      refute_received {:restored, _}

      air_next(agent)
      air_next(agent)
      :sys.get_state(pid)
      refute_received {:restored, _}

      air_next(agent)
      assert_receive {:restored, :ok}, 2_000
      assert %{airing: airing, answers: answers} = :sys.get_state(pid)
      assert airing == %{} and answers == %{}
    end

    test "a frame dropped from the queue or refused on air fails its bulb, after the drain" do
      {pid, agent} = start(script: %{hold_air: true})
      hold(pid, [@a, @c])
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      accepted(pid, agent, 3)

      air_mac(agent, @c, :dropped)
      air_mac(agent, @a, {:error, {:advertise, :failed}})
      # The Commander handles each report as it comes (sent before this).
      :sys.get_state(pid)
      refute_received {:restored, _}

      air_mac(agent, @a)
      failed = Enum.sort([@a, @c])
      assert_receive {:restored, {:error, {:failed, ^failed}}}, 2_000

      # Not restored: asked again, both are sent again.
      frames()
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :again}, pid)
      accepted(pid, agent, 3)
      assert Enum.sort(for {:set, mac, _batch} <- frames(), do: mac) == Enum.sort([@a, @a, @c])
    end

    test "a frame of its bulb lost while the restore is still being sent fails it too" do
      {pid, agent} = start(script: %{refuse_until: now() + 60_000})
      Commander.restore(%{@c => @state_c}, {self(), :restored}, pid)
      assert_receive {:lights, :refused}, 2_000

      # An earlier frame of C's job, still followed, never airs.
      ref = make_ref()
      %{led: %{bulbs: %{@c => %{attempt: attempt}}}} = :sys.get_state(pid)

      entry = %{
        macs: [@c],
        leds: [{@c, attempt}],
        settles: %{},
        key: {{:bulb, @c}, [:on]},
        until: now() + 60_000,
        seq: 0
      }

      :sys.replace_state(pid, &put_in(&1.airing[ref], entry))
      send(pid, {:radio_tx, ref, :dropped})

      Agent.update(agent, &%{&1 | refuse_until: nil})
      assert_receive {:restored, {:error, {:failed, [@c]}}}, 2_000
    end

    test "a frame replaced by a later one for the same bulb isn't a failure" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@c => @state_c}, {self(), :older}, pid)
      accepted(pid, agent, 1)
      Commander.restore(%{@c => @state_c}, {self(), :newer}, pid)
      accepted(pid, agent, 2)

      air_next(agent, :dropped)
      air_next(agent)
      assert_receive {:older, :ok}, 2_000
      assert_receive {:newer, :ok}, 2_000
    end

    test "a Radio losing readiness mid-drain: the frame on air aired, the queued ones failed" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      accepted(pid, agent, 3)

      {:set, on_air, _batch, _opts} = air_next(agent)
      queued = for _ <- 1..2, do: elem(air_next(agent, :dropped), 1)
      failed = Enum.sort(Enum.uniq(queued))
      assert failed != []
      assert_receive {:restored, {:error, {:failed, ^failed}}}, 2_000
      assert on_air in [@a, @c]
    end

    test "overlapping restores of other bulbs: a lost frame fails only its own restore" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@a => @state_a}, {self(), :a}, pid)
      accepted(pid, agent, 2)
      Commander.restore(%{@c => @state_c}, {self(), :c}, pid)
      accepted(pid, agent, 3)

      air_mac(agent, @a, :dropped)
      air_mac(agent, @c)
      :sys.get_state(pid)
      refute_received {:a, _}
      refute_received {:c, _}

      air_mac(agent, @a)
      assert_receive {:a, {:error, {:failed, [@a]}}}, 2_000
      assert_receive {:c, :ok}, 2_000
    end

    test "a report for a frame not followed changes nothing" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@c => @state_c}, {self(), :restored}, pid)
      before = accepted(pid, agent, 1)

      send(pid, {:radio_tx, make_ref(), :dropped})
      send(pid, {:radio_tx, make_ref(), :aired})

      assert Map.take(:sys.get_state(pid), [:airing, :answers, :led]) ==
               Map.take(before, [:airing, :answers, :led])

      refute_received {:restored, _}
      air_next(agent)
      assert_receive {:restored, :ok}, 2_000
    end

    test "a frame given up on is lost: its answers go, its bulb's state is sent again" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@c => @state_c}, {self(), :c}, pid)
      accepted(pid, agent, 1)
      Commander.restore(%{@a => @state_a}, {self(), :a}, pid)
      accepted(pid, agent, 3)
      frames()

      # C's frame outlives its bound, noticed once anything is reported.
      :sys.replace_state(pid, fn s ->
        {ref, _} = Enum.find(s.airing, fn {_ref, e} -> e.macs == [@c] end)
        put_in(s.airing[ref].until, now() - 1)
      end)

      air_mac(agent, @a)
      assert_receive {:c, {:error, {:failed, [@c]}}}, 2_000
      # The Radio still holds the one given up on (its report is ignored).
      accepted(pid, agent, 3)
      assert frames() == [{:set, @c, @off_frame}]

      for _ <- 1..3, do: air_next(agent)
      assert_receive {:a, :ok}, 2_000
      wait_until(fn -> LedOverride.macs(:sys.get_state(pid).led) == [] end)
    end

    test "a frame reported before the send returns is followed all the same" do
      {pid, _agent} = start()
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      assert_receive {:restored, :ok}, 2_000
      assert %{airing: airing, answers: answers} = :sys.get_state(pid)
      assert airing == %{} and answers == %{}
    end

    test "a held answer of a process that died is dropped, its monitor too" do
      {pid, agent} = start(script: %{hold_air: true})
      owner = spawn(fn -> Process.sleep(:infinity) end)
      Commander.restore(%{@c => @state_c}, {owner, :restored}, pid)
      assert %{answers: held, restore_monitors: %{^owner => _}} = accepted(pid, agent, 1)
      assert map_size(held) == 1

      Process.exit(owner, :kill)

      wait_until(fn ->
        match?(%{answers: a, restore_monitors: m} when a == %{} and m == %{}, :sys.get_state(pid))
      end)
    end

    test "a failed bulb is still reported, once the others' frames aired" do
      {pid, agent} =
        start(script: %{hold_air: true, set: %{@a => List.duplicate({:error, :boom}, 10)}})

      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      accepted(pid, agent, 1)
      refute_received {:restored, _}

      air_next(agent)
      assert_receive {:restored, {:error, {:failed, [@a]}}}, 2_000
    end

    test "frames never reported off air hold the answer :air_timeout_ms at most, then fail" do
      {pid, agent} = start(script: %{hold_air: true}, air_timeout_ms: 150)
      before = now()
      Commander.restore(%{@c => @state_c}, {self(), :restored}, pid)
      accepted(pid, agent, 1)
      refute_received {:restored, _}

      # Given up on, with nothing else happening: lost.
      assert_receive {:restored, {:error, {:failed, [@c]}}}, 2_000
      assert now() - before >= 150

      # Reported late: no second answer, nothing breaks.
      air_next(agent)
      :sys.get_state(pid)
      refute_received {:restored, _}

      # C's state went again; once a frame of it airs, all is settled.
      Agent.update(agent, &%{&1 | hold_air: false})

      wait_until(fn ->
        match?(%{airing: a, answers: h} when a == %{} and h == %{}, :sys.get_state(pid)) and
          LedOverride.macs(:sys.get_state(pid).led) == []
      end)
    end

    test "a cancelled restore is never answered, even once its frames aired" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@c => @state_c}, {self(), :restored}, pid)
      accepted(pid, agent, 1)

      Commander.cancel_restore({self(), :restored}, pid)
      air_next(agent)
      assert %{answers: answers} = :sys.get_state(pid)
      assert answers == %{}
      refute_received {:restored, _}
    end

    test "an HA command meanwhile goes out at once; the answer still waits for the restore" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :restored}, pid)
      accepted(pid, agent, 3)
      sets()

      # A's restore hasn't aired: the command carries A's full state.
      Commander.command(cmd({:bulb, @a}, %Req{has_state: true, state: false}), pid)
      assert_receive {:lights, {:set, @a, off, [ack: true]}}, 2_000
      assert off[:on] == false and off[:mode] == :white
      idle(pid)
      refute_received {:restored, _}

      for _ <- 1..3, do: air_next(agent)
      assert_receive {:restored, :ok}, 2_000

      # Once every frame aired, a command is an ordinary one again.
      air_next(agent)
      wait_until(fn -> LedOverride.macs(:sys.get_state(pid).led) == [] end)
      Commander.command(cmd({:bulb, @a}, on()), pid)
      assert_receive {:lights, {:set, @a, [on: true], [ack: true]}}, 2_000
    end

    test "a newer restore of the bulb: each answered once the frames before it aired" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@c => @state_c}, {self(), :older}, pid)
      accepted(pid, agent, 1)

      Commander.restore(%{@c => @state_b}, {self(), :newer}, pid)
      accepted(pid, agent, 2)
      refute_received {:older, _}

      air_next(agent)
      assert_receive {:older, :ok}, 2_000
      refute_received {:newer, _}

      air_next(agent)
      assert_receive {:newer, :ok}, 2_000
    end

    test "the same restore asked again while its frames air sends nothing more" do
      states = %{@a => @state_a, @c => @state_c}
      {pid, agent} = start(script: %{hold_air: true})
      hold(pid, [@a, @c])
      Commander.restore(states, {self(), :older}, pid)
      accepted(pid, agent, 3)
      frames()

      # As the Hub re-issues it, without a bulb an HA command took.
      Commander.cancel_restore({self(), :older}, pid)
      Commander.restore(Map.take(states, [@c]), {self(), :again}, pid)
      accepted(pid, agent, 3)
      assert frames() == []
      refute_received {:again, _}

      for _ <- 1..3, do: air_next(agent)
      assert_receive {:again, :ok}, 2_000
      refute_received {:older, _}
    end

    test "a skipped restore whose frame on air is then lost fails, and is sent when asked again" do
      states = %{@a => @state_a, @c => @state_c}
      {pid, agent} = start(script: %{hold_air: true})
      hold(pid, [@a, @c])
      Commander.restore(states, {self(), :older}, pid)
      accepted(pid, agent, 3)
      Commander.cancel_restore({self(), :older}, pid)
      Commander.restore(Map.take(states, [@c]), {self(), :again}, pid)
      accepted(pid, agent, 3)
      frames()

      air_mac(agent, @c, :dropped)
      air_mac(agent, @a, :dropped)
      air_mac(agent, @a)
      assert_receive {:again, {:error, {:failed, [@c]}}}, 2_000

      Commander.restore(Map.take(states, [@c]), {self(), :retry}, pid)
      accepted(pid, agent, 1)
      assert frames() == [{:set, @c, @off_frame}]
    end

    test "a newer restore of a restored bulb losing a frame mid-job: not skipped when asked again" do
      script = %{hold_air: true, set: %{@c => [:ok, :ok, {:error, :queue_full}]}}
      {pid, agent} = start(script: script, retry_ms: 300)
      hold(pid, [@c])
      Commander.restore(%{@c => @state_c}, {self(), :first}, pid)
      accepted(pid, agent, 1)
      air_next(agent)
      assert_receive {:first, :ok}, 2_000

      # Restored and clean; a restore to another state loses its first frame.
      Commander.restore(%{@c => @state_a}, {self(), :older}, pid)
      wait_until(fn -> length(on_air(agent)) == 1 end)
      air_next(agent, :dropped)
      accepted(pid, agent, 1)

      Commander.cancel_restore({self(), :older}, pid)
      frames()
      Commander.restore(%{@c => @state_a}, {self(), :again}, pid)
      accepted(pid, agent, 3)
      assert for({:set, @c, b} <- frames(), do: b) == Commands.restore_batches(@state_a)
    end

    test "the Hub dying, then its successor's restore before any frame went: frames once" do
      states = Map.new(@all, &{&1, @state_a})
      script = %{hears: @all, bulbs: known(@all)}
      {pid, _agent} = start(script: script, saved_states: fn -> states end)
      hub = hub_process()
      hold_for(pid, hub, @all, @all)
      ref = Process.monitor(hub)

      # Both reach the Commander before it sends anything.
      :sys.suspend(pid)
      Process.exit(hub, :kill)
      assert_receive {:DOWN, ^ref, :process, ^hub, :killed}
      Commander.restore(states, {self(), :again}, pid)
      :sys.resume(pid)

      assert_receive {:again, :ok}, 2_000
      idle(pid)
      assert frames() == for(b <- @a_frames, do: {:broadcast_set, :all, b})
    end

    test "a frame lost before its job finished: the bulb is not restored, even past a cancel" do
      # A's second frame waits (capacity), so its first is lost mid-job.
      script = %{hold_air: true, set: %{@a => [:ok, {:error, :queue_full}]}}
      {pid, agent} = start(script: script, retry_ms: 300)
      hold(pid, [@a, @c])
      Commander.restore(%{@a => @state_a, @c => @state_c}, {self(), :older}, pid)
      wait_until(fn -> Enum.any?(on_air(agent), &match?({_, _, {:set, @a, _, _}}, &1)) end)
      air_mac(agent, @a, :dropped)
      accepted(pid, agent, 2)

      # As the Hub re-issues it after an HA command took C: A is sent again.
      Commander.cancel_restore({self(), :older}, pid)
      frames()
      Commander.restore(%{@a => @state_a}, {self(), :again}, pid)
      accepted(pid, agent, 4)
      assert for({:set, @a, b} <- frames(), do: b) == Commands.restore_batches(@state_a)

      for _ <- 1..4, do: air_next(agent)
      assert_receive {:again, :ok}, 2_000
    end

    test "an answer waiting only on a replaced frame waits for its replacement" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@c => @state_c}, {self(), :older}, pid)
      accepted(pid, agent, 1)
      Commander.restore(%{@c => @state_c}, {self(), :newer}, pid)
      accepted(pid, agent, 2)
      Commander.restore(%{@a => @state_a}, {self(), :a}, pid)
      accepted(pid, agent, 4)

      # Replaced, then another frame airs: still waiting for the replacement.
      air_next(agent, :dropped)
      air_mac(agent, @a)
      :sys.get_state(pid)
      refute_received {:older, _}

      # The replacement never airs: both fail.
      air_next(agent, {:error, {:advertise, :failed}})
      assert_receive {:older, {:error, {:failed, [@c]}}}, 2_000
      assert_receive {:newer, {:error, {:failed, [@c]}}}, 2_000
    end

    test "a repair refused on air after acceptance is still owed, and goes again" do
      dark = %{1 => false, 2 => 0, 3 => 800, 4 => 100}
      {pid, agent} = start(script: %{hold_air: true, hears: @all, bulbs: known(@all)})
      Commander.restore(Map.put(Map.new(@all, &{&1, @state_a}), @e, dark), {self(), :r}, pid)
      accepted(pid, agent, 4)
      assert %{@e => {14, _owed}} = :sys.get_state(pid).repairs
      frames()

      # E's repair frame is refused on air; everything else airs.
      air_mac(agent, @e, {:error, {:advertise, :failed}})
      Agent.update(agent, &%{&1 | hold_air: false})
      for _ <- 1..3, do: air_next(agent)
      assert_receive {:r, {:error, {:failed, [@e]}}}, 2_000
      idle(pid)

      # Whoever sends E's state next (E itself, or the asker again) puts
      # the broadcast's values back first.
      Commander.restore(%{@e => dark}, {self(), :again}, pid)
      assert_receive {:again, :ok}, 2_000
      idle(pid)
      assert [[temp: 100, brightness: 800] | _] = for({:set, @e, b} <- frames(), do: b)
      assert :sys.get_state(pid).repairs == %{}
    end

    test "a let-go bulb's frames lost after acceptance: its state is sent again" do
      {pid, agent} = start()
      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      idle(pid)
      hold(pid, [@a], [@a])

      # The Hub stops streaming A: its state goes back, never to air.
      Agent.update(agent, &Map.put(&1, :hold_air, true))
      frames()
      hold(pid, [])
      sent = Commands.restore_batches(%{1 => true, 2 => 0, 3 => 1000, 4 => 0})
      accepted(pid, agent, length(sent))
      assert for({:set, @a, b} <- frames(), do: b) == sent
      for _ <- sent, do: air_next(agent, :dropped)

      accepted(pid, agent, length(sent))
      assert for({:set, @a, b} <- frames(), do: b) == sent
      for _ <- sent, do: air_next(agent)
      wait_until(fn -> LedOverride.macs(:sys.get_state(pid).led) == [] end)
    end

    test "older frames given up on as a newer command starts sending: it still lands" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      accepted(pid, agent, 2)
      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 0.5}), pid)
      accepted(pid, agent, 4)
      sets()

      # Every frame so far outlives its bound, unnoticed until the next
      # command's frames go: the loss sends that command anew, with what
      # the lost one asked for.
      :sys.replace_state(pid, fn s ->
        Enum.reduce(s.airing, s, fn {ref, _e}, s -> put_in(s.airing[ref].until, now() - 1) end)
      end)

      Commander.command(cmd({:bulb, @a}, warm_full_on()), pid)
      assert_receive {:restored, {:error, {:failed, [@a]}}}, 2_000
      state = accepted(pid, agent, 6)

      assert sets() == [
               {@a, [on: true, mode: :white, temp: 0]},
               {@a, [brightness: 1000]}
             ]

      # Its job finished for the attempt LedOverride is on: nothing left
      # owed without a job or a retry.
      assert %{desired: nil, retry_at: nil} = state.led.bulbs[@a]
      assert state.jobs == %{}

      for _ <- 1..6, do: air_next(agent)
      wait_until(fn -> LedOverride.macs(:sys.get_state(pid).led) == [] end)
    end

    # Restored to `@state_c`, its frame still on air; a restore to
    # `@state_a` then never fully goes (`script` decides how). Asked
    # again, it is sent whole: nothing of it is known to have aired.
    defp unsent_restore(script, retry_ms, stop) do
      {pid, agent} = start(script: %{hold_air: true, set: %{@c => script}}, retry_ms: retry_ms)
      hold(pid, [@c])
      Commander.restore(%{@c => @state_c}, {self(), :first}, pid)
      accepted(pid, agent, 1)

      Commander.restore(%{@c => @state_a}, {self(), :unsent}, pid)
      stop.(pid, agent)
      Commander.cancel_restore({self(), :unsent}, pid)
      idle(pid)
      before = length(on_air(agent))
      frames()

      Commander.restore(%{@c => @state_a}, {self(), :again}, pid)
      sent = Commands.restore_batches(@state_a)
      accepted(pid, agent, before + length(sent))
      assert for({:set, @c, b} <- frames(), do: b) == sent

      for _ <- 1..(before + length(sent)), do: air_next(agent)
      assert_receive {:first, :ok}, 2_000
      assert_receive {:again, :ok}, 2_000
      refute_received {:unsent, _}
    end

    test "a restore refused at its first frame leaves its bulb owed: asked again, it is sent" do
      unsent_restore([:ok, {:error, :refused}], 1, fn pid, _agent -> idle(pid) end)
    end

    test "a restore refused after a frame was accepted leaves its bulb owed: asked again, sent" do
      unsent_restore([:ok, :ok, {:error, :refused}], 1, fn pid, agent ->
        accepted(pid, agent, 2)
      end)
    end

    test "a restore cancelled before its frames went leaves its bulb owed: asked again, sent" do
      unsent_restore([:ok, {:error, :queue_full}], 300, fn _pid, _agent ->
        assert_receive {:lights, {:set, @c, _batch, _opts}}, 2_000
        assert_receive {:lights, {:set, @c, _batch, _opts}}, 2_000
      end)
    end

    test "an answer handed to replacing frames still goes by its own give-up time, failed" do
      {pid, agent} = start(script: %{hold_air: true})
      Commander.restore(%{@a => @state_a}, {self(), :restored}, pid)
      accepted(pid, agent, 2)

      # The answer's give-up time has almost come (its frames' too) ...
      soon = now() + 300

      :sys.replace_state(pid, fn s ->
        airing = Map.new(s.airing, fn {ref, e} -> {ref, %{e | until: soon}} end)
        answers = Map.new(s.answers, fn {t, held} -> {t, Map.replace(held, :until, soon)} end)
        %{s | airing: airing, answers: answers}
      end)

      # ... when an HA command's frames, followed afresh, replace them.
      Commander.command(cmd({:bulb, @a}, %Req{has_brightness: true, brightness: 0.5}), pid)
      accepted(pid, agent, 4)
      air_next(agent, :dropped)
      air_next(agent, :dropped)

      # Nothing proved A's state aired by then: A fails.
      assert_receive {:restored, {:error, {:failed, [@a]}}}, 2_000
      assert :sys.get_state(pid).answers == %{}

      # The frames themselves are still followed.
      assert map_size(:sys.get_state(pid).airing) == 2
      for _ <- 1..2, do: air_next(agent)
      wait_until(fn -> LedOverride.macs(:sys.get_state(pid).led) == [] end)
    end

    test "asked again once aired, or for another state, it is sent again" do
      {pid, agent} = start(script: %{hold_air: true})
      hold(pid, [@c])
      Commander.restore(%{@c => @state_c}, {self(), :older}, pid)
      accepted(pid, agent, 1)
      air_next(agent)
      assert_receive {:older, :ok}, 2_000
      frames()

      Commander.restore(%{@c => @state_c}, {self(), :aired}, pid)
      accepted(pid, agent, 1)
      assert frames() == [{:set, @c, @off_frame}]

      Commander.restore(%{@c => @state_b}, {self(), :other}, pid)
      [colour] = Commands.restore_batches(@state_b)
      accepted(pid, agent, 2)
      assert frames() == [{:set, @c, colour}]
    end
  end
end
