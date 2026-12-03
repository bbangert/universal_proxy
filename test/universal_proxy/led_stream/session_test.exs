defmodule UniversalProxy.LedStream.SessionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.Session

  @g {:group, 1}
  @n4 {:node, "m4"}
  @red {255, 0, 0}
  @blue {0, 0, 255}

  @snap %{
    bulbs: %{"m1" => :s1, "m2" => :s2, "m3" => :s3, "m4" => :s4},
    dests: %{@g => ["m1", "m2", "m3"], @n4 => ["m4"]}
  }

  defp new(opts \\ []) do
    {:ok, s} = Session.new([@g, @n4], Keyword.put_new(opts, :mesh_up?, true))
    s
  end

  defp run(s, events, now \\ 0) do
    Enum.reduce(events, {s, []}, fn event, {s, acc} ->
      {s, effects} = Session.handle(s, event, now)
      {s, acc ++ effects}
    end)
  end

  # Entry uses id 1 (snapshot) and 2 (persist); the first restore is 3.
  defp streaming(snap \\ @snap, opts \\ []) do
    {s, _} =
      run(new(opts), [{:frame, [{@g, @red}]}, {:snapshot_taken, 1, snap}, {:persisted, 2}])

    assert Session.phase(s) == :streaming
    s
  end

  # Ended at 0; restore issued at 1 000 (grace) with id 3.
  defp restoring(opts \\ []) do
    {s, [:stop_sending]} = Session.handle(streaming(@snap, opts), :terminated, 0)
    {s, [{:restore, 3, @snap}]} = Session.handle(s, :tick, 1_000)
    s
  end

  describe "new/2" do
    test "validates its timers" do
      assert {:error, {:bad_option, :silence_ms}} = Session.new([], silence_ms: 0)
      assert {:error, {:bad_option, :retry_ms}} = Session.new([], retry_ms: :soon)
      assert {:error, {:bad_option, :restore_grace_ms}} = Session.new([], restore_grace_ms: -1)
      assert {:ok, %{restore_grace_ms: 0}} = Session.new([], restore_grace_ms: 0)
      assert {:ok, %{restore_interval_ms: 5_000, mesh_up?: false}} = Session.new([])
    end
  end

  describe "entry" do
    test "a frame snapshots, then persists, then streams" do
      s = new()
      assert {s, [{:snapshot, 1, [@g, @n4]}]} = Session.handle(s, {:frame, [{@g, @red}]}, 0)
      assert Session.phase(s) == :entering
      refute Session.sending?(s)

      assert {s, []} = Session.handle(s, {:frame, [{@n4, @blue}, {@g, @blue}]}, 10)
      assert {s, [{:persist, 2, @snap}]} = Session.handle(s, {:snapshot_taken, 1, @snap}, 20)
      assert Session.snapshot(s) == @snap

      assert {s, [{:start_sending, [@g, @n4]}, {:put, put}]} =
               Session.handle(s, {:persisted, 2}, 30)

      assert Enum.sort(put) == Enum.sort([{@g, @blue}, {@n4, @blue}])
      assert Session.phase(s) == :streaming
      assert Session.sending?(s)
    end

    test "no entry while the mesh is down, or for a frame with no mapped pixel" do
      s = new(mesh_up?: false)
      assert {^s, []} = Session.handle(s, {:frame, [{@g, @red}]}, 0)
      assert {_, []} = Session.handle(new(), {:frame, []}, 0)
    end

    test "answers with a stale id are ignored" do
      {s, _} = run(new(), [{:frame, [{@g, @red}]}])
      assert {^s, []} = Session.handle(s, {:snapshot_taken, 9, @snap}, 0)
      assert {^s, []} = Session.handle(s, {:snapshot_failed, 9, :x}, 0)
      {s, _} = Session.handle(s, {:snapshot_taken, 1, @snap}, 0)
      assert {^s, []} = Session.handle(s, {:persisted, 1}, 0)
      assert {^s, []} = Session.handle(s, {:persist_failed, 1, :x}, 0)
    end

    test "a failed or bad snapshot goes idle and retries after retry_ms" do
      for failure <- [{:snapshot_failed, 1, :x}, {:snapshot_taken, 1, %{bulbs: 1}}] do
        {s, effects} = run(new(), [{:frame, [{@g, @red}]}, failure], 100)
        assert effects == [{:snapshot, 1, [@g, @n4]}]
        assert Session.phase(s) == :idle
        assert Session.snapshot(s) == nil
        assert {_, []} = Session.handle(s, {:frame, [{@g, @red}]}, 5_099)
        assert {_, [{:snapshot, 2, _}]} = Session.handle(s, {:frame, [{@g, @red}]}, 5_100)
      end
    end

    test "a failed persist clears the durable copy and retries after retry_ms" do
      {s, effects} =
        run(new(), [
          {:frame, [{@g, @red}]},
          {:snapshot_taken, 1, @snap},
          {:persist_failed, 2, :disk}
        ])

      assert effects == [{:snapshot, 1, [@g, @n4]}, {:persist, 2, @snap}, :clear_snapshot]
      assert Session.phase(s) == :idle
      assert Session.snapshot(s) == nil
      assert {_, []} = Session.handle(s, {:frame, [{@g, @red}]}, 4_999)
      assert {_, [{:snapshot, 3, _}]} = Session.handle(s, {:frame, [{@g, @red}]}, 5_000)
    end

    test "a stream that ends during entry abandons it and holds off re-entry" do
      {s, _} = run(new(), [{:frame, [{@g, @red}]}])
      assert {s1, []} = Session.handle(s, :terminated, 10)
      assert Session.phase(s1) == :idle
      # No re-snapshot per frame...
      assert {_, []} = Session.handle(s1, {:frame, [{@g, @red}]}, 20)
      # ...and a late answer to the abandoned entry is ignored.
      assert {^s1, []} = Session.handle(s1, {:snapshot_taken, 1, @snap}, 30)
      {s2, [{:snapshot, 2, _}]} = Session.handle(s1, {:frame, [{@g, @red}]}, 5_010)
      assert {^s2, []} = Session.handle(s2, {:snapshot_taken, 1, @snap}, 5_020)
    end

    test "silence during entry: a no-op before silence_ms, abandon at it" do
      {s, _} = run(new(), [{:frame, [{@g, @red}]}])
      assert Session.next_tick_at(s) == 2_500
      assert {^s, []} = Session.handle(s, :tick, 2_499)
      assert {s1, []} = Session.handle(s, :tick, 2_500)
      assert Session.phase(s1) == :idle

      {s, _} = run(new(), [{:frame, [{@g, @red}]}, {:snapshot_taken, 1, @snap}])
      assert {s2, [:clear_snapshot]} = Session.handle(s, :tick, 2_500)
      assert Session.phase(s2) == :idle
      assert {_, []} = Session.handle(s2, {:persisted, 2}, 2_600)
    end

    test "frames received while the mesh is down during entry are dropped, not replayed" do
      # Copilot's case: red, mesh down, blue, mesh up, snapshot + persist.
      {s, _} =
        run(new(), [{:frame, [{@g, @red}]}, :mesh_down, {:frame, [{@g, @blue}]}, :mesh_up])

      {s, _} = run(s, [{:snapshot_taken, 1, @snap}])
      assert {_, effects} = Session.handle(s, {:persisted, 2}, 0)
      refute Enum.any?(effects, &match?({:put, _}, &1))
    end

    test "only frames from after the mesh came back are sent; mesh-down frames keep entry alive" do
      {s, _} = run(new(), [{:frame, [{@g, @red}]}, :mesh_down])
      {s, []} = Session.handle(s, {:frame, [{@g, @blue}]}, 2_000)
      assert {s, []} = Session.handle(s, :tick, 3_000)
      assert Session.phase(s) == :entering
      {s, _} = Session.handle(s, :mesh_up, 3_100)
      {s, []} = Session.handle(s, {:frame, [{@n4, @blue}]}, 3_200)
      {s, _} = run(s, [{:snapshot_taken, 1, @snap}], 3_300)

      assert {_, [{:start_sending, _}, {:put, [{@n4, @blue}]}]} =
               Session.handle(s, {:persisted, 2}, 3_400)
    end

    test "entry with the mesh gone down meanwhile streams without sending" do
      {s, effects} =
        run(new(), [
          {:frame, [{@g, @red}]},
          :mesh_down,
          {:snapshot_taken, 1, @snap},
          {:persisted, 2}
        ])

      assert effects == [{:snapshot, 1, [@g, @n4]}, {:persist, 2, @snap}]
      assert Session.phase(s) == :streaming
      refute Session.sending?(s)
      assert {_, [{:start_sending, [@g, @n4]}]} = Session.handle(s, :mesh_up, 0)
    end
  end

  describe "streaming" do
    test "frames go out for active dests only" do
      s = streaming()

      assert {_, [{:put, [{@g, @red}]}]} =
               Session.handle(s, {:frame, [{@g, @red}, {{:group, 9}, @red}]}, 0)

      assert {_, []} = Session.handle(s, {:frame, [{{:group, 9}, @red}]}, 0)
    end

    test "mesh down drops frames; mesh up starts sending afresh" do
      s = streaming()
      assert {s, [:stop_sending]} = Session.handle(s, :mesh_down, 0)
      refute Session.sending?(s)
      assert {s, []} = Session.handle(s, {:frame, [{@g, @red}]}, 100)
      assert {s, [{:start_sending, [@g, @n4]}]} = Session.handle(s, :mesh_up, 200)
      assert {_, [{:put, _}]} = Session.handle(s, {:frame, [{@g, @red}]}, 300)
    end

    test "silence ends the stream; the restore follows after the grace period" do
      s = streaming(@snap, silence_ms: 1_000)
      {s, _} = Session.handle(s, {:frame, [{@g, @red}]}, 500)
      assert Session.next_tick_at(s) == 1_500
      assert {^s, []} = Session.handle(s, :tick, 1_499)
      assert {s, [:stop_sending]} = Session.handle(s, :tick, 1_500)
      assert Session.phase(s) == :restoring
      assert Session.next_tick_at(s) == 2_500
      assert {^s, []} = Session.handle(s, :tick, 2_499)
      assert {s, [{:restore, 3, @snap}]} = Session.handle(s, :tick, 2_500)
      assert Session.next_tick_at(s) == nil
    end

    test "terminated ends it; a frame within the grace resumes with no radio traffic" do
      assert {s, [:stop_sending]} = Session.handle(streaming(), :terminated, 0)
      assert Session.phase(s) == :restoring

      assert {s, [{:start_sending, [@g, @n4]}, {:put, [{@g, @red}]}]} =
               Session.handle(s, {:frame, [{@g, @red}]}, 500)

      assert Session.phase(s) == :streaming
      assert Session.snapshot(s) == @snap
    end

    test "a terminated/data toggler gets at most one restore per restore_interval_ms" do
      s = streaming()

      # Each cycle ticks at the end of the 1 000 ms grace, so without the
      # restore_interval_ms cap every cycle would issue a restore.
      {_s, restores} =
        Enum.reduce(0..59, {s, 0}, fn i, {s, n} ->
          t = i * 1_100
          {s, e1} = Session.handle(s, :terminated, t)
          {s, e2} = Session.handle(s, :tick, t + 1_000)
          {s, e3} = Session.handle(s, {:frame, [{@g, @red}]}, t + 1_050)
          count = Enum.count(e1 ++ e2 ++ e3, &match?({:restore, _, _}, &1))
          {s, n + count}
        end)

      assert restores >= 1
      assert restores <= div(66_000, 5_000) + 1
    end

    test "a stream ending with the mesh down restores once it is back" do
      {s, _} = Session.handle(streaming(), :mesh_down, 0)
      assert {s, [:stop_sending]} = Session.handle(s, :terminated, 0)
      assert Session.next_tick_at(s) == nil
      assert {s, []} = Session.handle(s, :tick, 10_000)
      assert {_, [{:restore, 3, @snap}]} = Session.handle(s, :mesh_up, 10_001)
    end

    test "a stream ending early on mesh-up waits out the grace" do
      {s, _} = Session.handle(streaming(), :mesh_down, 0)
      {s, _} = Session.handle(s, :terminated, 0)
      assert {s, []} = Session.handle(s, :mesh_up, 500)
      assert Session.next_tick_at(s) == 1_000
      assert {_, [{:restore, 3, _}]} = Session.handle(s, :tick, 1_000)
    end
  end

  describe "restoring" do
    test "cleared only once the restore is confirmed" do
      s = restoring()
      assert {^s, []} = Session.handle(s, {:restore_confirmed, 99}, 0)
      assert {s, [:clear_snapshot]} = Session.handle(s, {:restore_confirmed, 3}, 0)
      assert Session.phase(s) == :idle
      assert Session.snapshot(s) == nil
    end

    test "a failed restore retries after retry_ms; a stale failure is ignored" do
      s = restoring()
      assert {^s, []} = Session.handle(s, {:restore_failed, 99, :x}, 1_000)
      assert {s, []} = Session.handle(s, {:restore_failed, 3, :not_ready}, 2_000)
      assert Session.next_tick_at(s) == 7_000
      assert {^s, []} = Session.handle(s, :tick, 6_999)
      # The retry is a new request with a new id; a late answer to 3 is stale.
      assert {s, [{:restore, 4, @snap}]} = Session.handle(s, :tick, 7_000)
      assert {^s, []} = Session.handle(s, {:restore_confirmed, 3}, 7_001)
    end

    test "a failed restore's retry still waits restore_interval_ms after the last issue" do
      s = restoring(retry_ms: 100)
      {s, []} = Session.handle(s, {:restore_failed, 3, :x}, 1_000)
      assert Session.next_tick_at(s) == 6_000
      assert {^s, []} = Session.handle(s, :tick, 5_999)
      assert {_, [{:restore, 4, @snap}]} = Session.handle(s, :tick, 6_000)
    end

    test "works on a negative monotonic clock: the first restore waits only the grace" do
      t0 = -10_000

      {s, _} =
        run(new(), [{:frame, [{@g, @red}]}, {:snapshot_taken, 1, @snap}, {:persisted, 2}], t0)

      {s, [:stop_sending]} = Session.handle(s, :terminated, t0)
      assert Session.next_tick_at(s) == t0 + 1_000
      assert {s, [{:restore, 3, @snap}]} = Session.handle(s, :tick, t0 + 1_000)
      # ...and the next one is spaced from it, not from 0.
      {s, _} = Session.handle(s, {:frame, [{@g, @red}]}, t0 + 1_100)
      {s, [:stop_sending]} = Session.handle(s, :terminated, t0 + 1_200)
      assert Session.next_tick_at(s) == t0 + 6_000
    end

    test "no tick is requested while a retry is blocked by the mesh being down" do
      s = restoring()
      {s, []} = Session.handle(s, {:restore_failed, 3, :x}, 1_000)
      {s, []} = Session.handle(s, :mesh_down, 1_001)
      assert Session.next_tick_at(s) == nil
      assert {s, []} = Session.handle(s, :mesh_up, 2_000)
      assert Session.next_tick_at(s) == 6_000
    end

    test "mesh changes with the restore issued emit nothing" do
      s = restoring()
      assert {s, []} = Session.handle(s, :mesh_down, 1_100)
      assert {_, []} = Session.handle(s, :mesh_up, 1_200)
    end

    test "a frame resumes streaming on the same snapshot; never re-snapshots" do
      s = restoring()

      assert {s, [{:cancel_restore, 3}, {:start_sending, [@g, @n4]}, {:put, [{@g, @red}]}]} =
               Session.handle(s, {:frame, [{@g, @red}]}, 1_100)

      assert Session.phase(s) == :streaming
      assert Session.snapshot(s) == @snap

      assert {s, [:stop_sending]} = Session.handle(s, :terminated, 1_200)
      # The next restore waits restore_interval_ms after the last one.
      assert Session.next_tick_at(s) == 6_000
      {s, [{:restore, 4, @snap}]} = Session.handle(s, :tick, 6_000)
      assert {^s, []} = Session.handle(s, {:restore_confirmed, 3}, 6_100)
      assert {_, [:clear_snapshot]} = Session.handle(s, {:restore_confirmed, 4}, 6_100)
    end
  end

  describe "release/3" do
    test "a group member releases the whole group; other members are handed back" do
      s = streaming()
      assert {states, s, effects} = Session.release(s, ["m1"], 0)
      assert states == %{"m1" => :s1, "m2" => :s2, "m3" => :s3}
      snap = %{@snap | bulbs: %{"m4" => :s4}}
      assert effects == [{:exclude, [@g]}, {:persist, 3, snap}]
      assert Session.active_dests(s) == [@n4]
      assert {_, []} = Session.handle(s, {:frame, [{@g, @red}]}, 1)

      assert {_, [{:put, [{@n4, @red}]}]} =
               Session.handle(s, {:frame, [{@g, @red}, {@n4, @red}]}, 1)

      assert {%{}, ^s, []} = Session.release(s, ["m2"], 2)
    end

    test "a failed re-persist is retried after retry_ms" do
      {_, s, _} = Session.release(streaming(), ["m1"], 0)
      assert {^s, []} = Session.handle(s, {:persist_failed, 99, :x}, 10)
      {s, []} = Session.handle(s, {:persist_failed, 3, :x}, 10)
      assert Session.next_tick_at(s) == 2_500
      {s, [{:put, _}]} = Session.handle(s, {:frame, [{@n4, @red}]}, 2_000)
      assert Session.next_tick_at(s) == 4_500
      {s, [{:put, _}]} = Session.handle(s, {:frame, [{@n4, @red}]}, 4_000)
      assert Session.next_tick_at(s) == 5_010
      assert {s, [{:persist, 4, %{bulbs: %{"m4" => :s4}}}]} = Session.handle(s, :tick, 5_010)
      assert {s, []} = Session.handle(s, {:persisted, 4}, 5_020)
      assert Session.next_tick_at(s) == 6_500
    end

    test "bulbs still covered by another active dest stay in the stream" do
      snap = %{
        bulbs: %{"m1" => :s1, "m2" => :s2, "m3" => :s3},
        dests: %{@g => ["m1", "m2", "m3"], {:node, "m2"} => ["m2"]}
      }

      s = streaming(snap)
      assert {states, s, [{:exclude, [@g]}, {:persist, 3, _}]} = Session.release(s, ["m1"], 0)
      assert states == %{"m1" => :s1, "m3" => :s3}
      assert Session.active_dests(s) == [{:node, "m2"}]
    end

    test "a bulb not in the stream releases nothing; mesh down still excludes" do
      s = streaming()
      assert {%{}, ^s, []} = Session.release(s, ["zz"], 0)
      {s, _} = Session.handle(s, :mesh_down, 0)
      assert {_, _, [{:exclude, [@n4]}, {:persist, _, _}]} = Session.release(s, ["m4"], 0)
    end

    test "a stream that ends on the tick a persist retry falls due doesn't re-persist" do
      {_, s, _} = Session.release(streaming(), ["m1", "m4"], 0)
      {s, []} = Session.handle(s, {:persist_failed, 3, :x}, 0)
      # Silence (2 500) and the persist retry (5 000) are both due by now.
      assert {s, [:stop_sending, :clear_snapshot]} = Session.handle(s, :tick, 5_000)
      assert Session.snapshot(s) == nil
    end

    test "with everything released the session holds until the stream ends" do
      {_, s, _} = Session.release(streaming(), ["m1", "m4"], 0)
      assert Session.active_dests(s) == []
      assert {s, []} = Session.handle(s, {:frame, [{@g, @red}]}, 1_000)
      assert Session.phase(s) == :streaming
      assert {s1, [:stop_sending, :clear_snapshot]} = Session.handle(s, :tick, 3_500)
      assert Session.phase(s1) == :idle
      assert {s2, [:stop_sending, :clear_snapshot]} = Session.handle(s, :terminated, 1_100)
      assert Session.phase(s2) == :idle
    end

    test "during an issued restore: cancel, persist, re-issue without the released group" do
      s = restoring()
      assert {states, s, effects} = Session.release(s, ["m1"], 1_100)
      # m1's group goes with it, as when streaming: m2/m3 are handed back too.
      assert states == %{"m1" => :s1, "m2" => :s2, "m3" => :s3}
      snap = %{@snap | bulbs: %{"m4" => :s4}}
      assert effects == [{:cancel_restore, 3}, {:persist, 4, snap}, {:restore, 5, snap}]
      assert {%{}, ^s, []} = Session.release(s, ["m1"], 1_100)
      assert {_, [:clear_snapshot]} = Session.handle(s, {:restore_confirmed, 5}, 1_200)
    end

    test "during a pending restore: persist only" do
      {s, _} = Session.handle(streaming(), :terminated, 0)
      assert {states, s, [{:persist, 3, snap}]} = Session.release(s, ["m1"], 10)
      assert states == %{"m1" => :s1, "m2" => :s2, "m3" => :s3}
      assert snap.bulbs == %{"m4" => :s4}
      # The pending restore takes its id when issued, after the persist's.
      assert {_, [{:restore, 4, ^snap}]} = Session.handle(s, :tick, 1_000)
    end

    test "a frame resuming the grace after a release leaves no group member stranded" do
      {s, _} = Session.handle(streaming(), :terminated, 0)
      {states, s, _} = Session.release(s, ["m1"], 10)
      assert Map.keys(states) == ["m1", "m2", "m3"]

      assert {s, [{:start_sending, [@n4]}, {:put, [{@n4, @red}]}]} =
               Session.handle(s, {:frame, [{@g, @red}, {@n4, @red}]}, 500)

      assert Session.snapshot(s).bulbs == %{"m4" => :s4}
    end

    test "releasing every bulb during restore ends the session" do
      s = restoring()

      assert {states, s, [{:cancel_restore, 3}, :clear_snapshot]} =
               Session.release(s, ["m1", "m2", "m3", "m4"], 1_100)

      assert map_size(states) == 4
      assert Session.phase(s) == :idle
    end

    test "during entry the reply is empty and the release applies once streaming" do
      {s, _} = run(new(), [{:frame, [{@g, @red}]}])
      assert {%{}, s, []} = Session.release(s, ["m2"], 0)
      {s, effects} = run(s, [{:snapshot_taken, 1, @snap}, {:persisted, 2}])
      assert [{:persist, 2, %{bulbs: %{"m4" => :s4}}}, {:start_sending, [@n4]}] = effects
      assert Session.active_dests(s) == [@n4]
    end

    test "during entry after the snapshot, the persisted copy is updated" do
      {s, _} = run(new(), [{:frame, [{@g, @red}]}, {:snapshot_taken, 1, @snap}])
      assert {%{}, s, [{:persist, 3, %{bulbs: %{"m4" => :s4}}}]} = Session.release(s, ["m1"], 0)
      assert {^s, []} = Session.handle(s, {:persisted, 2}, 0)
      assert {_, [{:start_sending, [@n4]}]} = Session.handle(s, {:persisted, 3}, 0)
    end

    test "releasing everything during entry streams nothing, then ends" do
      {s, _} = run(new(), [{:frame, [{@g, @red}]}])
      {%{}, s, []} = Session.release(s, ["m1", "m4"], 0)
      {s, [{:persist, 2, %{bulbs: bulbs}}]} = Session.handle(s, {:snapshot_taken, 1, @snap}, 0)
      assert bulbs == %{}
      assert {s, [{:start_sending, []}]} = Session.handle(s, {:persisted, 2}, 0)
      assert {_, [:stop_sending, :clear_snapshot]} = Session.handle(s, :terminated, 10)
    end

    test "idle: nothing" do
      s = new()
      assert {%{}, ^s, []} = Session.release(s, ["m1"], 0)
    end
  end

  describe "recover/4" do
    test "restores once the mesh is up, never snapshots" do
      assert {:ok, s, []} = Session.recover(@snap, [@g, @n4], 0)
      assert Session.phase(s) == :restoring
      assert Session.next_tick_at(s) == nil
      assert {s, [{:restore, 1, @snap}]} = Session.handle(s, :mesh_up, 10)
      assert {_, [:clear_snapshot]} = Session.handle(s, {:restore_confirmed, 1}, 20)
    end

    test "restores at once with the mesh up; frames resume streaming on the snapshot" do
      assert {:ok, s, [{:restore, 1, @snap}]} = Session.recover(@snap, [@g], 0, mesh_up?: true)

      assert {s, [{:cancel_restore, 1}, {:start_sending, [@g, @n4]}, {:put, [{@g, @red}]}]} =
               Session.handle(s, {:frame, [{@g, @red}]}, 0)

      assert Session.snapshot(s) == @snap
    end

    test "dests missing from the snapshot are not streamed" do
      snap = %{@snap | bulbs: Map.delete(@snap.bulbs, "m2")}
      {:ok, s, _} = Session.recover(snap, [@g, @n4], 0, mesh_up?: true)

      assert {_, [{:cancel_restore, 1}, {:start_sending, [@n4]}]} =
               Session.handle(s, {:frame, [{@g, @red}]}, 0)
    end

    test "rejects a malformed snapshot; an empty one is just cleared" do
      assert {:error, :bad_snapshot} = Session.recover(%{bulbs: []}, [@g], 0)
      assert {:error, :bad_snapshot} = Session.recover(:junk, [@g], 0)
      assert {:error, {:bad_option, :retry_ms}} = Session.recover(@snap, [@g], 0, retry_ms: 0)
      empty = %{bulbs: %{}, dests: %{@g => ["m1"]}}
      assert {:ok, s, [:clear_snapshot]} = Session.recover(empty, [@g], 0, mesh_up?: true)
      assert Session.phase(s) == :idle
    end
  end

  test "active_dests/1: configured order, then extra snapshot dests sorted" do
    snap = %{
      bulbs: %{"m1" => 1, "m4" => 4, "m5" => 5},
      dests: %{@n4 => ["m4"], @g => ["m1"], {:node, "m5"} => ["m5"], {:group, 0} => ["m1"]}
    }

    {:ok, s, _} = Session.recover(snap, [@n4, @g], 0)
    assert Session.active_dests(s) == [@n4, @g, {:group, 0}, {:node, "m5"}]
  end

  test "valid_snapshot?/1" do
    assert Session.valid_snapshot?(@snap)
    assert Session.valid_snapshot?(%{bulbs: %{}, dests: %{}})
    refute Session.valid_snapshot?(%{bulbs: %{}, dests: %{@g => "m1"}})
    refute Session.valid_snapshot?(nil)
  end

  describe "phase x event no-ops" do
    test "events that don't apply to a phase change nothing" do
      {entering, _} = run(new(), [{:frame, [{@g, @red}]}])

      cases = [
        {new(),
         [
           :tick,
           :terminated,
           {:persisted, 1},
           {:restore_confirmed, 1},
           {:restore_failed, 1, :x},
           {:persist_failed, 1, :x},
           {:snapshot_taken, 1, @snap},
           {:snapshot_failed, 1, :x},
           :mesh_up
         ]},
        {streaming(),
         [
           {:snapshot_taken, 1, @snap},
           {:persisted, 2},
           {:restore_failed, 1, :x},
           {:restore_confirmed, 1},
           :tick,
           :mesh_up
         ]},
        {restoring(),
         [{:persisted, 2}, {:snapshot_taken, 1, @snap}, :terminated, :tick, :mesh_up]},
        {entering, [{:restore_confirmed, 1}, {:restore_failed, 1, :x}, :mesh_up]}
      ]

      for {s, events} <- cases, event <- events do
        assert {^s, []} = Session.handle(s, event, 100),
               "#{inspect(event)} in #{Session.phase(s)}"
      end
    end
  end

  # -- property ------------------------------------------------------------

  @snaps [
    @snap,
    %{bulbs: %{"m1" => 1, "m2" => 2}, dests: %{@g => ["m1", "m2"], {:node, "m2"} => ["m2"]}},
    %{bulbs: %{"m1" => 1}, dests: %{@g => ["m1", "m2"], @n4 => ["m1"]}},
    %{bulbs: :bad}
  ]

  property "invariants hold for any event sequence" do
    answer = fn kind -> tuple({constant(kind), one_of([constant(:current), integer(1..12)])}) end

    events =
      one_of([
        tuple(
          {constant(:frame),
           list_of(tuple({member_of([@g, @n4, {:node, "m2"}, {:group, 9}]), constant(@red)}),
             max_length: 3
           )}
        ),
        member_of([:terminated, :tick, :tick, :mesh_up, :mesh_down]),
        tuple({answer.(:snapshot_taken), member_of(@snaps)}),
        answer.(:snapshot_failed),
        answer.(:persisted),
        answer.(:persist_failed),
        answer.(:restore_confirmed),
        answer.(:restore_failed),
        tuple({constant(:release), list_of(member_of(["m1", "m2", "m3", "m4"]), max_length: 2)})
      ])

    check all(
            up? <- boolean(),
            steps <- list_of(tuple({integer(0..2_000), events}), max_length: 50)
          ) do
      run_model(up?, steps)
    end
  end

  test "invariants: regression sequence from CI (release while streaming, then entry)" do
    snap2 = %{
      bulbs: %{"m1" => 1, "m2" => 2},
      dests: %{@g => ["m1", "m2"], {:node, "m2"} => ["m2"]}
    }

    snap3 = %{bulbs: %{"m1" => 1}, dests: %{@g => ["m1", "m2"], @n4 => ["m1"]}}

    run_model(true, [
      {1303, {:frame, [{{:node, "m2"}, @red}, {@g, @red}]}},
      {1052, {{:snapshot_taken, :current}, snap2}},
      {90, {:persisted, :current}},
      {1562, :tick},
      {1005, {:release, ["m2"]}},
      {1731, :tick},
      {1749, {:restore_failed, 10}},
      {353, {:restore_failed, 7}},
      {1556, {:snapshot_failed, :current}},
      {97, {:restore_failed, 4}},
      {376, {:persist_failed, :current}},
      {165, {{:snapshot_taken, :current}, snap3}},
      {1877, {{:snapshot_taken, 5}, snap2}},
      {1523, {:restore_confirmed, :current}},
      {235, {:persist_failed, 11}}
    ])
  end

  defp run_model(up?, steps) do
    {:ok, s} = Session.new([@g, @n4], mesh_up?: up?)
    model = %{s: s, now: 0, ids: %{}, last_id: 0, restore: nil, last_restore_at: nil, up?: up?}

    Enum.reduce(steps, model, fn {gap, event}, m ->
      m = %{m | now: m.now + gap}
      prop_step(m, resolve(event, m))
    end)
  end

  defp resolve({{kind, :current}, snap}, m), do: {kind, id_for(kind, m), snap}
  defp resolve({{kind, n}, snap}, _m), do: {kind, n, snap}

  defp resolve({kind, :current}, m) when kind in [:persisted, :restore_confirmed],
    do: {kind, id_for(kind, m)}

  defp resolve({kind, n}, _m) when kind in [:persisted, :restore_confirmed] and is_integer(n),
    do: {kind, n}

  defp resolve({kind, :current}, m) when is_atom(kind), do: {kind, id_for(kind, m), :x}
  defp resolve({kind, n}, _m) when is_atom(kind) and is_integer(n), do: {kind, n, :x}
  defp resolve(other, _m), do: other

  defp id_for(kind, m) when kind in [:snapshot_taken, :snapshot_failed], do: m.ids[:snapshot] || 1
  defp id_for(kind, m) when kind in [:persisted, :persist_failed], do: m.ids[:persist] || 1
  defp id_for(_kind, m), do: m.ids[:restore] || 1

  defp prop_step(m, {:release, macs}) do
    before = Session.active_dests(m.s)
    {states, s2, effects} = Session.release(m.s, macs, m.now)

    for {:exclude, ds} <- effects, do: assert(Enum.all?(ds, &(&1 in before)))
    check_bulbs(m.s, s2, {:release, states})
    check_effects(m, s2, effects, true)
  end

  defp prop_step(m, event) do
    {s2, effects} = Session.handle(m.s, event, m.now)
    m = %{m | up?: mesh_flag(event, m.up?)}
    check_bulbs(m.s, s2, event)
    check_effects(m, s2, effects, false)
  end

  # Once streaming has begun, every snapshot bulb is at all times covered
  # by an active dest (streaming), by the restore (restoring), or was
  # handed back by release/3; none falls out of all three.
  defp check_bulbs(s1, s2, event) do
    if Session.phase(s2) == :streaming do
      snap = Session.snapshot(s2)

      covered =
        for d <- Session.active_dests(s2),
            mac <- Map.get(snap.dests, d, []),
            into: MapSet.new(),
            do: mac

      for mac <- Map.keys(snap.bulbs),
          do: assert(MapSet.member?(covered, mac), "#{mac} neither streamed nor restored")
    end

    if Session.phase(s1) in [:streaming, :restoring] do
      before = Map.keys(Session.snapshot(s1).bulbs)

      after_ =
        case Session.snapshot(s2) do
          nil -> []
          snap -> Map.keys(snap.bulbs)
        end

      gone = before -- after_

      case event do
        {:release, states} ->
          assert gone -- Map.keys(states) == [], "#{inspect(gone)} dropped, not handed back"

        {:restore_confirmed, _} ->
          :ok

        _ ->
          assert gone == [], "#{inspect(gone)} dropped on #{inspect(event)}"
      end
    end
  end

  defp mesh_flag(:mesh_up, _), do: true
  defp mesh_flag(:mesh_down, _), do: false
  defp mesh_flag(_, up?), do: up?

  defp check_effects(m, s2, effects, release?) do
    m =
      Enum.reduce(effects, m, fn effect, m ->
        case effect do
          {:snapshot, id, _} ->
            assert Session.phase(m.s) == :idle and Session.snapshot(m.s) == nil
            new_id(m, :snapshot, id)

          {:persist, id, snap} ->
            assert snap == Session.snapshot(s2)
            new_id(m, :persist, id)

          {:restore, id, snap} ->
            assert m.up?
            assert snap == Session.snapshot(s2)
            assert Session.phase(s2) == :restoring
            assert m.restore == nil, "a restore was already outstanding"

            unless release? or m.last_restore_at == nil,
              do: assert(m.now - m.last_restore_at >= 5_000)

            %{new_id(m, :restore, id) | restore: id, last_restore_at: m.now}

          {:cancel_restore, id} ->
            assert id == m.restore
            %{m | restore: nil}

          {:put, mapped} ->
            assert Session.sending?(s2)
            assert Enum.all?(mapped, fn {d, _} -> d in Session.active_dests(s2) end)
            m

          {:start_sending, dests} ->
            assert Session.sending?(s2)
            assert dests == Session.active_dests(s2)
            m

          :clear_snapshot ->
            assert Session.snapshot(s2) == nil
            %{m | restore: nil}

          _ ->
            m
        end
      end)

    m =
      case Session.phase(s2) do
        :restoring -> m
        _ -> %{m | restore: nil}
      end

    m = answered(m, s2)

    if Session.phase(s2) in [:streaming, :restoring], do: assert(Session.snapshot(s2) != nil)

    # A requested tick always makes progress.
    case Session.next_tick_at(s2) do
      nil ->
        :ok

      t ->
        at = max(t, m.now)
        {s3, effects3} = Session.handle(s2, :tick, at)
        assert s3 != s2 or effects3 != [] or (Session.next_tick_at(s3) || at + 1) > at
    end

    %{m | s: s2}
  end

  # A restore answered (confirmed/failed) is no longer outstanding.
  defp answered(%{restore: id} = m, s2) when is_integer(id) do
    case s2 do
      %{restore: %{id: ^id, issued?: true}} -> m
      _ -> %{m | restore: nil}
    end
  end

  defp answered(m, _s2), do: m

  defp new_id(m, kind, id) do
    assert id > m.last_id, "ids must strictly increase"
    %{m | ids: Map.put(m.ids, kind, id), last_id: id}
  end
end
