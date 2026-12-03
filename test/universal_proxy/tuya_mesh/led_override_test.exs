defmodule UniversalProxy.TuyaMesh.LedOverrideTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Espex.Proto.LightCommandRequest, as: Req
  alias UniversalProxy.TuyaBeaconMesh.{Control, Dp}
  alias UniversalProxy.TuyaMesh.{Commands, LedOverride}

  @settings %{min_mireds: 154, max_mireds: 370, invert: false}
  @a "A"
  @b "B"
  @c "C"
  @white %{1 => true, 2 => 0, 3 => 500, 4 => 200}
  @colour %{1 => true, 2 => 1, 11 => <<120::16, 100, 100>>}
  # Time starts below zero: nothing may take 0 for "none".
  @t0 -10_000

  defp new, do: LedOverride.new(release_timeout_ms: 100, retry_ms: 50, max_retry_ms: 400)

  defp ev(t, event, now \\ @t0), do: LedOverride.handle(t, event, now)

  defp overlay(t, held, streaming \\ [], views \\ %{}, owner \\ :hub),
    do: ev(t, {:overlay, %{held: held, streaming: streaming, owner: owner}, views})

  defp cmd(t, macs, req, now \\ @t0, views \\ %{}),
    do: ev(t, {:command, macs, req, @settings, views}, now)

  defp bri(v), do: %Req{has_state: true, state: true, has_brightness: true, brightness: v}
  defp off, do: %Req{has_state: true, state: false}
  defp cb(v), do: %Req{has_color_brightness: true, color_brightness: v}

  defp sends(fx), do: for({:send, mac, a, seq, dps} <- fx, do: {mac, a, seq, dps})
  defp send_to(fx, mac), do: Enum.find(sends(fx), &(elem(&1, 0) == mac))

  defp release_id(fx),
    do:
      Enum.find_value(fx, fn
        {:release, id, _} -> id
        _ -> nil
      end)

  defp ok(t, {mac, attempt, _seq, _dps}, now \\ @t0), do: ev(t, {:job, mac, attempt, :ok}, now)

  defp fail(t, {mac, attempt, _seq, _dps}, now \\ @t0),
    do: ev(t, {:job, mac, attempt, :failed}, now)

  describe "basics" do
    test "a command for a bulb nobody streamed passes through" do
      {t, fx} = cmd(new(), [@a], bri(0.5))
      assert fx == [:pass]
      assert LedOverride.idle?(t)
    end

    test "a held bulb's command asks the owner, then goes out in full over its answer" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      assert LedOverride.owner_holds?(t, @a)
      {t, fx} = cmd(t, [@a], bri(1.0))
      assert [{:release, id, [@a]}] = fx
      refute LedOverride.owner_holds?(t, @a)
      assert LedOverride.obligation?(t, @a)

      {t, fx} = ev(t, {:released, id, %{@a => @white}})
      assert {@a, _, _, %{1 => true, 2 => 0, 3 => 1000, 4 => 200}} = s = send_to(fx, @a)

      # The owner reports it let go; the frames land: nothing more owed.
      {t, _} = overlay(t, [])
      {t, []} = ok(t, s)
      assert LedOverride.idle?(t)
      assert LedOverride.quiet?(t, @a, @t0 + 50)
      refute LedOverride.quiet?(t, @a, @t0 + 100)
    end

    test "the owner's restore answers once landed; a later report lets the bulb go" do
      {t, _} = overlay(new(), [@a, @b], [@a, @b])
      {t, _} = overlay(t, [@a, @b], [])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white, @b => nil}})
      [sa, sb] = sends(fx)
      assert {@b, _, _, %{}} = sb
      {t, []} = ok(t, sa)
      {t, fx} = ok(t, sb)
      assert fx == [{:answer, :r, :ok}]
      {t, []} = overlay(t, [])
      assert LedOverride.idle?(t)
    end

    test "a failed restore frame is reported to the owner, who still holds the bulb" do
      {t, _} = overlay(new(), [@a], [])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      {t, fx} = fail(t, send_to(fx, @a))
      assert fx == [{:answer, :r, {:error, {:failed, [@a]}}}]
      assert LedOverride.owner_holds?(t, @a)
    end

    test "an empty restore answers at once; a cancelled one never does" do
      {_t, fx} = ev(new(), {:restore, :r, %{}})
      assert fx == [{:answer, :r, :ok}]

      {t, fx} = ev(new(), {:restore, :r, %{@a => @white}})
      {_mac, attempt, _, _} = send_to(fx, @a)
      {t, fx} = ev(t, {:cancel_restore, :r})
      assert fx == [{:cancel, @a, attempt}]
      assert LedOverride.idle?(t)
    end

    test "the owner's death: held bulbs get their pre-stream state here" do
      {t, _} = overlay(new(), [@a, @b], [@a], %{@a => @white})
      {t, fx} = ev(t, {:owner_down, :hub})
      assert {@a, _, _, @white} = send_to(fx, @a)
      assert {@b, _, _, %{}} = send_to(fx, @b)
      refute LedOverride.streaming?(t, @a)
      assert LedOverride.obligation?(t, @a)

      # Another owner's death is not this one's.
      {_t2, []} = ev(new() |> overlay([@a]) |> elem(0), {:owner_down, :other})
    end

    test "a bulb leaving the mesh owes nothing; its restore counts as done" do
      {t, fx} = ev(new(), {:restore, :r, %{@a => @white}})
      {_mac, attempt, _, _} = send_to(fx, @a)
      {t, fx} = ev(t, {:left_mesh, @a})
      assert fx == [{:cancel, @a, attempt}, {:answer, :r, :ok}]
      assert LedOverride.idle?(t)
    end

    test "a snapshot returns what is owed and lifts the stale-restore barrier" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], bri(1.0))
      {t, fx} = ev(t, {:released, release_id(fx), %{}})
      {t, owed} = LedOverride.snapshot(t, [@a, @b])
      assert %{@a => %{3 => 1000}, @b => nil} = owed
      # The new stream took A after that command: its restore isn't stale.
      {t, _} = ok(t, send_to(fx, @a))
      {_t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      assert send_to(fx, @a)
    end
  end

  # Copilot's review of the edge-triggered bookkeeping this replaced.
  describe "regressions" do
    test "1. order is by receipt: a group command behind one release never overrides a newer one" do
      {t, _} = overlay(new(), [@a, @b], [@a, @b], %{@a => @white, @b => @white})
      {t, fx} = cmd(t, [@a], bri(0.2))
      ra = release_id(fx)
      {t, fx} = cmd(t, [@a, @b], bri(0.9))
      rb = release_id(fx)
      assert [{:release, ^rb, [@b]}] = fx
      {t, []} = cmd(t, [@b], off())

      # B's release answers first, then A's.
      {t, fx} = ev(t, {:released, rb, %{@b => @white}})
      assert {@b, _, b_seq, %{1 => false}} = send_to(fx, @b)
      {_t, fx} = ev(t, {:released, ra, %{@a => @white}})
      assert [{@a, _, a_seq, %{1 => true, 3 => 900}}] = sends(fx)
      assert a_seq < b_seq
    end

    test "2. a late release answer never replaces a pending override with the older view" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], bri(1.0))
      id = release_id(fx)
      {t, fx} = ev(t, :tick, @t0 + 100)
      assert {@a, _, seq, %{3 => 1000} = dps} = first = send_to(fx, @a)
      {t, []} = fail(t, first, @t0 + 110)

      {t, fx} = ev(t, {:released, id, %{@a => @white}}, @t0 + 120)
      assert [{@a, _, ^seq, ^dps} = again] = sends(fx)
      assert LedOverride.obligation?(t, @a)
      {t, _} = ok(t, again, @t0 + 130)
      assert LedOverride.idle?(t)
    end

    test "3. a restore is stale after any HA command since the stream took the bulb" do
      take = fn t -> t |> LedOverride.snapshot([@a]) |> elem(0) end

      # Superseded before it completed: replaying it later is still stale.
      {t, _} = new() |> take.() |> overlay([@a], [@a], %{@a => @white})
      {t, fx} = ev(t, {:restore, :r1, %{@a => @white}})
      assert send_to(fx, @a)
      {t, fx} = cmd(t, [@a], off())
      assert {:answer, :r1, :ok} in fx
      {t, fx} = ev(t, {:released, release_id(fx), %{}})
      {t, _} = overlay(t, [])
      {t, _} = ok(t, send_to(fx, @a))
      assert LedOverride.idle?(t)
      assert {_t, [{:answer, :r2, :ok}]} = ev(t, {:restore, :r2, %{@a => @white}})

      # No restore at all before the command.
      {t, _} = new() |> take.() |> overlay([@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], off())
      {t, fx} = ev(t, {:released, release_id(fx), %{@a => @white}})
      {t, _} = ok(t, send_to(fx, @a))
      {t, _} = overlay(t, [])
      assert {_t, [{:answer, :r, :ok}]} = ev(t, {:restore, :r, %{@a => @white}})
    end

    test "4. a timed-out release whose send failed stays owed while the owner still reports it" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, _} = cmd(t, [@a], off())
      {t, fx} = ev(t, :tick, @t0 + 100)
      {t, _} = fail(t, send_to(fx, @a), @t0 + 100)
      {t, _} = overlay(t, [@a], [@a])
      assert LedOverride.obligation?(t, @a)
      {_t, fx} = ev(t, :tick, @t0 + 150)
      assert {@a, _, _, %{1 => false}} = send_to(fx, @a)
    end

    test "5. sent before the owner stopped: re-sent when it stops, even before its late answer" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], off())
      id = release_id(fx)
      {t, fx} = ev(t, :tick, @t0 + 100)
      landed = send_to(fx, @a)
      # Accepted while music frames may still have landed after it.
      {t, []} = ok(t, landed, @t0 + 110)
      assert LedOverride.obligation?(t, @a)

      {t, fx} = overlay(t, [])
      assert [{@a, _, seq, dps} = again] = sends(fx)
      assert {_, _, ^seq, ^dps} = landed
      {t, _} = ok(t, again)
      assert LedOverride.idle?(t)
      assert {_t, []} = ev(t, {:released, id, %{@a => @white}})
    end

    test "6. a retried colour-brightness override keeps its components" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @colour})
      {t, fx} = cmd(t, [@a], cb(0.5))
      {t, fx} = ev(t, {:released, release_id(fx), %{@a => @colour}})

      assert {@a, _, seq,
              %{11 => <<120::16, 100, 50>>, color_brightness: 0.5, brightness: 1.0} = dps} =
               first = send_to(fx, @a)

      {t, []} = fail(t, first, @t0 + 10)
      {t, fx} = ev(t, :tick, @t0 + 60)
      assert [{@a, _, ^seq, ^dps}] = sends(fx)

      # The same command again doesn't dim it further.
      {_t, fx} = cmd(t, [@a], cb(0.5), @t0 + 70)
      assert {@a, _, _, %{11 => <<120::16, 100, 50>>}} = send_to(fx, @a)
    end

    test "7. a group whose release timed out, or whose owner died, owes every member" do
      {t, _} = overlay(new(), [@a, @b], [@a, @b], %{@a => @white, @b => @colour})
      {t, _} = cmd(t, [@a, @b, @c], off(), @t0, %{@c => @white})
      {t, fx} = ev(t, :tick, @t0 + 100)
      assert Enum.map(sends(fx), &elem(&1, 0)) == [@a, @b]
      t = Enum.reduce(sends(fx), t, &(fail(&2, &1, @t0 + 100) |> elem(0)))
      assert Enum.all?([@a, @b, @c], &LedOverride.obligation?(t, &1))

      {t, _} = overlay(new(), [@a, @b], [@a, @b])
      {t, _} = ev(t, {:owner_down, :hub})
      {t, fx} = cmd(t, [@a, @b], off())
      assert Enum.map(sends(fx), &elem(&1, 0)) == [@a, @b]
      t = Enum.reduce(sends(fx), t, &(fail(&2, &1) |> elem(0)))
      assert LedOverride.obligation?(t, @a) and LedOverride.obligation?(t, @b)
    end

    test "8. a member whose frames didn't all go out (cut, failed, expired) stays owed" do
      # Every override is a bulb job: a member's outcome is its own.
      {t, _} = overlay(new(), [@a, @b], [@a, @b])
      {t, fx} = cmd(t, [@a, @b], off())
      {t, fx} = ev(t, {:released, release_id(fx), %{}})
      {t, _} = overlay(t, [])
      {t, _} = ok(t, send_to(fx, @a))
      {t, _} = fail(t, send_to(fx, @b), @t0 + 5)
      refute LedOverride.obligation?(t, @a)
      assert LedOverride.obligation?(t, @b)
      assert LedOverride.next_deadline(t) == @t0 + 55
    end
  end

  # ── Model-based property ─────────────────────────────────────────────
  #
  # A simulated Hub (its messages to the Commander in one FIFO, delivered
  # whenever the sequence says), a radio (each bulb's latest job lands or
  # fails when the sequence says; music frames overwrite a bulb while the
  # Hub streams it) and Home Assistant commands, against these
  # invariants after every step:
  #
  #   I1 a bulb the stream touched since its last landed non-music state is
  #      held by the owner or has an obligation;
  #   I2 a restore never lands after an HA command received since its
  #      stream took the bulb; the final state is the latest command's;
  #   I3 a bulb's sends never go back to an older state, and a retry of a
  #      state sends the same DPs;
  #   I4 with every send succeeding and only time passing, everything
  #      completes and the state empties;
  #   I5 every frame of every send encodes within 16 bytes.

  @macs [@a, @b, @c]
  @group [@a, @b]
  @default %{1 => true, 2 => 0, 3 => 300, 4 => 500}

  def run_model(events, impl \\ LedOverride) do
    world = %{
      impl: impl,
      t: impl.new(release_timeout_ms: 100, retry_ms: 50, max_retry_ms: 400),
      now: @t0,
      hub: %{
        id: 1,
        alive: true,
        held: MapSet.new(),
        streams: MapSet.new(),
        starting: MapSet.new(),
        snap: %{},
        takes: %{},
        persisted: {%{}, %{}},
        asks: [],
        restoring: false,
        gen: 0
      },
      queue: [],
      jobs: %{},
      view: Map.new(@macs, &{&1, @default}),
      display: Map.new(@macs, &{&1, {:state, @default}}),
      touched: Map.new(@macs, &{&1, false}),
      cmds: Map.new(@macs, &{&1, []}),
      take: %{},
      restore_of: %{},
      sent: %{}
    }

    world = Enum.reduce(events, world, &(&2 |> step(&1) |> check_responsibility(&1)))
    world = settle(world, 400)
    check_final(world)
  end

  defp step(w, {:cmd, target, op}) do
    macs = if target == :group, do: @group, else: [target]
    seq = w.t.seq + 1
    views = Map.take(w.view, macs)
    {w, fx} = feed(w, {:command, macs, request(op), @settings, views})
    w = %{w | cmds: Enum.reduce(macs, w.cmds, &Map.update!(&2, &1, fn l -> l ++ [{seq, op}] end))}

    # Nobody's: an ordinary command, applied straight away.
    if :pass in fx do
      Enum.reduce(macs, w, fn mac, w ->
        dps = apply_op(w.view[mac], op)
        %{w | view: Map.put(w.view, mac, dps), display: Map.put(w.display, mac, {:state, dps})}
      end)
    else
      w
    end
  end

  # A session starts (or takes more bulbs) only while it isn't restoring.
  # Its snapshot call (`led_snapshot/3`) comes after every message the
  # Hub sent before it (one node: they are in the mailbox already).
  defp step(%{hub: %{alive: true, restoring: false}} = w, {:hub_start, macs}) do
    w =
      Enum.reduce(w.queue, %{w | queue: []}, &(deliver(&2, &1) |> check_responsibility(:deliver)))

    hub = w.hub
    macs = Enum.reject(Enum.uniq(macs), &MapSet.member?(hub.held, &1))

    if macs == [] do
      w
    else
      {t, owed} = w.impl.snapshot(w.t, macs)
      snap = Map.new(macs, &{&1, owed[&1] || w.view[&1]})
      takes = Map.new(macs, &{&1, t.seq})

      hub = %{
        hub
        | held: MapSet.union(hub.held, MapSet.new(macs)),
          starting: MapSet.union(hub.starting, MapSet.new(macs)),
          snap: Map.merge(hub.snap, snap),
          takes: Map.merge(hub.takes, takes)
      }

      hub = %{hub | persisted: {hub.snap, hub.takes}}
      w = %{w | t: t, hub: hub, take: Map.merge(w.take, takes)}
      # The overlay goes before the first music frame.
      enqueue(w, overlay_msg(w, macs))
    end
  end

  defp step(%{hub: %{alive: true}} = w, :hub_report), do: enqueue(w, overlay_msg(w, []))

  defp step(%{hub: %{alive: true, restoring: false} = hub} = w, :hub_end) do
    if MapSet.size(hub.held) == 0 do
      w
    else
      hub = %{
        hub
        | streams: MapSet.new(),
          starting: MapSet.new(),
          restoring: true,
          gen: hub.gen + 1
      }

      w = %{w | hub: hub}
      w = restore_msg(w, {hub.id, hub.gen}, Map.take(hub.snap, MapSet.to_list(hub.held)))
      enqueue(w, overlay_msg(w, []))
    end
  end

  # The Hub stops streaming the bulbs, forgets them (the persisted
  # snapshot may still hold them: a lost write) and answers.
  defp step(%{hub: %{alive: true, asks: [{id, macs} | rest]} = hub} = w, :hub_answer) do
    gone = MapSet.new(macs)

    hub = %{
      hub
      | asks: rest,
        held: MapSet.difference(hub.held, gone),
        streams: MapSet.difference(hub.streams, gone),
        starting: MapSet.difference(hub.starting, gone),
        snap: Map.drop(hub.snap, macs)
    }

    w = enqueue(%{w | hub: hub}, {:released, id, Map.take(w.hub.snap, macs)})
    enqueue(w, overlay_msg(w, []))
  end

  defp step(%{hub: %{alive: true} = hub} = w, :hub_die) do
    hub = %{
      hub
      | alive: false,
        streams: MapSet.new(),
        starting: MapSet.new(),
        asks: [],
        restoring: false
    }

    enqueue(%{w | hub: hub}, {:down, hub.id})
  end

  # A restarted Hub recovers its persisted snapshot and restores it.
  defp step(%{hub: %{alive: false} = hub} = w, :hub_restart) do
    {snap, takes} = hub.persisted

    hub = %{
      hub
      | alive: true,
        id: hub.id + 1,
        held: MapSet.new(Map.keys(snap)),
        snap: snap,
        takes: takes,
        restoring: snap != %{},
        gen: hub.gen + 1
    }

    w = enqueue(%{w | hub: hub}, overlay_msg(%{w | hub: hub}, []))
    if snap == %{}, do: w, else: restore_msg(w, {hub.id, hub.gen}, snap)
  end

  defp step(%{queue: [msg | rest]} = w, :deliver), do: deliver(%{w | queue: rest}, msg)

  defp step(w, {:job, mac, ok?}) do
    case Map.pop(w.jobs, mac) do
      {nil, _jobs} ->
        w

      {job, jobs} ->
        w = %{w | jobs: jobs}

        if ok? do
          w = land(w, mac, job)
          w |> feed({:job, mac, job.attempt, :ok}) |> elem(0)
        else
          w |> feed({:job, mac, job.attempt, :failed}) |> elem(0)
        end
    end
  end

  defp step(w, {:advance, ms}), do: %{w | now: w.now + ms} |> feed(:tick) |> elem(0)

  defp step(w, _inapplicable), do: w

  defp overlay_msg(w, starting) do
    hub = w.hub

    {:overlay,
     %{
       held: MapSet.to_list(hub.held),
       streaming: MapSet.to_list(hub.streams) ++ starting,
       owner: hub.id
     }, starting}
  end

  defp restore_msg(w, reply_to, states) do
    takes = Map.new(states, fn {mac, _} -> {mac, w.hub.takes[mac]} end)
    enqueue(w, {:restore, reply_to, states, takes})
  end

  defp enqueue(w, msg), do: %{w | queue: w.queue ++ [msg]}

  defp deliver(w, {:overlay, report, starting}) do
    {w, _fx} = feed(w, {:overlay, report, Map.take(w.view, report.held ++ report.streaming)})
    # Music frames follow the overlay, while the Hub still holds the bulb.
    live = if w.hub.alive and w.hub.id == report.owner, do: starting, else: []
    live = MapSet.intersection(MapSet.new(live), w.hub.starting)

    %{
      w
      | hub: %{
          w.hub
          | streams: MapSet.union(w.hub.streams, live),
            starting: MapSet.difference(w.hub.starting, live)
        }
    }
  end

  # Its sends carry the next seq.
  defp deliver(w, {:restore, reply_to, states, takes}) do
    w = %{w | restore_of: Map.put(w.restore_of, w.t.seq + 1, takes)}
    w |> feed({:restore, reply_to, states}) |> elem(0)
  end

  defp deliver(w, {:released, id, states}), do: w |> feed({:released, id, states}) |> elem(0)
  defp deliver(w, {:down, id}), do: w |> feed({:owner_down, id}) |> elem(0)

  # A job's frames landed: music frames overwrite them while the Hub
  # still streams the bulb.
  defp land(w, mac, job) do
    case w.restore_of[job.seq] do
      %{^mac => take} -> assert_restore_fresh(w, mac, take)
      _other -> :ok
    end

    if MapSet.member?(w.hub.streams, mac) do
      %{w | display: Map.put(w.display, mac, :music), touched: Map.put(w.touched, mac, true)}
    else
      %{
        w
        | display: Map.put(w.display, mac, {:state, job.dps}),
          view: Map.put(w.view, mac, Commands.snapshot_dps(job.dps) || %{}),
          touched: Map.put(w.touched, mac, false)
      }
    end
  end

  # I2: a restore lands only when no command was received since its
  # stream took the bulb.
  defp assert_restore_fresh(w, mac, take) do
    late = for {seq, op} <- w.cmds[mac], seq > take, do: {seq, op}

    assert late == [],
           "I2: a stale restore of #{mac} (taken at #{take}) landed after #{inspect(late)}"
  end

  defp feed(w, event) do
    {t, fx} = w.impl.handle(w.t, event, w.now)
    w = %{w | t: t}
    w = Enum.reduce(fx, w, &effect(&2, &1))
    # Music frames keep landing on what the Hub streams.
    w =
      Enum.reduce(w.hub.streams, w, fn mac, w ->
        %{w | display: Map.put(w.display, mac, :music), touched: Map.put(w.touched, mac, true)}
      end)

    {w, fx}
  end

  defp effect(w, {:send, mac, attempt, seq, dps}) do
    # I5
    for batch <- Commands.restore_batches(dps), do: assert(encoded_size(batch) <= 16)

    # I3
    case w.sent[mac] do
      {prev, prev_dps} ->
        assert seq >= prev, "I3: #{mac} sent an older state (#{seq} after #{prev})"
        if seq == prev, do: assert(dps == prev_dps, "I3: #{mac} retried #{seq} with other DPs")

      nil ->
        :ok
    end

    w = %{w | sent: Map.put(w.sent, mac, {seq, dps})}
    %{w | jobs: Map.put(w.jobs, mac, %{attempt: attempt, seq: seq, dps: dps})}
  end

  defp effect(w, {:cancel, mac, attempt}) do
    case w.jobs[mac] do
      %{attempt: ^attempt} -> %{w | jobs: Map.delete(w.jobs, mac)}
      _other -> w
    end
  end

  defp effect(%{hub: %{alive: true} = hub} = w, {:release, id, macs}),
    do: %{w | hub: %{hub | asks: hub.asks ++ [{id, macs}]}}

  defp effect(w, {:release, _id, _macs}), do: w

  # The Hub clears its snapshot once its restore is confirmed.
  defp effect(%{hub: %{alive: true, id: id, gen: gen} = hub} = w, {:answer, {id, gen}, result}) do
    if result == :ok do
      hub = %{
        hub
        | held: MapSet.new(),
          snap: %{},
          takes: %{},
          persisted: {%{}, %{}},
          restoring: false
      }

      enqueue(%{w | hub: hub}, overlay_msg(%{w | hub: hub}, []))
    else
      %{w | hub: %{hub | restoring: false}}
    end
  end

  defp effect(w, _other), do: w

  # I1
  defp check_responsibility(w, event) do
    for {mac, true} <- w.touched do
      assert w.impl.owner_holds?(w.t, mac) or w.impl.obligation?(w.t, mac),
             "I1: nobody is responsible for #{mac} (music) after #{inspect(event)}: #{inspect(w.t.bulbs[mac])}"
    end

    w
  end

  # I4: every send succeeds, the Hub answers and ends, time passes.
  defp settle(w, 0), do: flunk("I4: never settled: #{inspect(w.t, limit: :infinity)}")

  defp settle(w, n) do
    if w.impl.idle?(w.t) and w.queue == [] and w.jobs == %{} and
         (not w.hub.alive or (MapSet.size(w.hub.held) == 0 and w.hub.asks == [])) do
      w
    else
      w =
        Enum.reduce(
          w.queue,
          %{w | queue: []},
          &(deliver(&2, &1) |> check_responsibility(:deliver))
        )

      w = Enum.reduce(w.hub.asks, w, fn _ask, w -> step(w, :hub_answer) end)
      w = if w.hub.alive and w.queue == [], do: step(w, :hub_end), else: w
      w = Enum.reduce(Map.keys(w.jobs), w, &step(&2, {:job, &1, true}))
      w = step(w, {:advance, 500})
      settle(check_responsibility(w, :settle), n - 1)
    end
  end

  # I2: the latest command since the stream last took a bulb is what it
  # shows (and a bulb with none shows some non-music state).
  defp check_final(w) do
    for mac <- @macs do
      assert {:state, dps} = w.display[mac], "I4: #{mac} left in music mode"

      case for({seq, op} <- w.cmds[mac], seq > Map.get(w.take, mac, @t0 - 1), do: op) do
        [] -> :ok
        ops -> assert_shows(mac, dps, List.last(ops))
      end
    end

    w
  end

  defp assert_shows(mac, dps, :off),
    do: assert(dps[1] == false, "I2: #{mac} #{inspect(dps)} isn't off")

  defp assert_shows(mac, dps, {:bri, n}) do
    assert dps[1] == true and dps[:brightness] == n / 100,
           "I2: #{mac} #{inspect(dps)} isn't at brightness #{n}"
  end

  defp assert_shows(mac, dps, {:cb, n}) do
    assert dps[:color_brightness] == n / 100,
           "I2: #{mac} #{inspect(dps)} isn't at colour brightness #{n}"
  end

  defp request(:off), do: off()
  defp request({:bri, n}), do: bri(n / 100)
  defp request({:cb, n}), do: cb(n / 100)

  defp apply_op(current, op) do
    req = request(op)

    set =
      case Commands.entries(req, @settings, current) do
        [] -> %{}
        entries -> Commands.expected(entries)
      end

    current |> Map.merge(set) |> Map.merge(Commands.components(req, current))
  end

  defp encoded_size(batch) do
    {:ok, dps} = Control.friendly_dps(batch)
    {:ok, bin} = Dp.encode(dps)
    byte_size(bin)
  end

  defp event_gen do
    mac = member_of(@macs)

    op =
      one_of([
        constant(:off),
        map(integer(1..100), &{:bri, &1}),
        map(integer(1..100), &{:cb, &1})
      ])

    frequency([
      {5, tuple({constant(:cmd), one_of([mac, constant(:group)]), op})},
      {3, tuple({constant(:hub_start), list_of(mac, min_length: 1, max_length: 3)})},
      {2, constant(:hub_report)},
      {2, constant(:hub_end)},
      {4, constant(:hub_answer)},
      {1, constant(:hub_die)},
      {1, constant(:hub_restart)},
      {9, constant(:deliver)},
      {7, tuple({constant(:job), mac, frequency([{3, constant(true)}, {2, constant(false)}])})},
      {4, tuple({constant(:advance), integer(5..300)})}
    ])
  end

  @runs String.to_integer(System.get_env("LED_OVERRIDE_RUNS", "300"))

  property "every touched bulb has someone responsible, in receipt order, and it all settles" do
    check all(events <- list_of(event_gen(), max_length: 80), max_runs: @runs) do
      run_model(events)
    end
  end
end
