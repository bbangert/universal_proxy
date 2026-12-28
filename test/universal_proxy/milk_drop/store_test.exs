defmodule UniversalProxy.MilkDrop.StoreTest do
  # async: false — DETS table names must be atoms; one constant atom is
  # reused across tests (the GenServer itself is unnamed), and the PubSub
  # topic is global.
  use ExUnit.Case, async: false

  alias UniversalProxy.MilkDrop
  import ExUnit.CaptureLog

  alias UniversalProxy.MilkDrop.Store

  @moduletag :tmp_dir
  @table :milkdrop_store_test

  setup %{tmp_dir: tmp_dir} do
    {:ok, path: Path.join(tmp_dir, "settings.dets")}
  end

  defp start_store(path) do
    start_supervised!({Store, name: nil, table: @table, dets_path: path})
  end

  defp wait_until(fun, timeout \\ 2_000) do
    cond do
      fun.() ->
        :ok

      timeout <= 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(10)
        wait_until(fun, timeout - 10)
    end
  end

  describe "settings" do
    test "defaults on a fresh file", %{path: path} do
      server = start_store(path)

      assert Store.settings(server) == %{
               include_high_frequency: false,
               rotate_s: 20,
               experimental_optimizations: false,
               profile: "performance",
               min_fps: 20,
               locked: nil
             }
    end

    test "round-trip survives a restart", %{path: path} do
      server = start_store(path)

      {:ok, _} = Store.update(server, %{include_high_frequency: true, rotate_s: 45})

      assert {:ok, %{include_high_frequency: true, rotate_s: 45, locked: "a/b.milk"}} =
               Store.update(server, %{"locked" => "a/b.milk"})

      stop_supervised!(Store)
      server = start_store(path)

      assert Store.settings(server) == %{
               include_high_frequency: true,
               rotate_s: 45,
               experimental_optimizations: false,
               profile: "performance",
               min_fps: 20,
               locked: "a/b.milk"
             }
    end

    test "an explicit nil/false is kept", %{path: path} do
      server = start_store(path)
      {:ok, _} = Store.update(server, %{include_high_frequency: true, locked: "x.milk"})

      assert {:ok, %{include_high_frequency: false, locked: nil}} =
               Store.update(server, %{include_high_frequency: false, locked: nil})
    end

    test "rotate_s is clamped to 10..120", %{path: path} do
      server = start_store(path)
      assert {:ok, %{rotate_s: 10}} = Store.update(server, %{rotate_s: 1})
      assert {:ok, %{rotate_s: 120}} = Store.update(server, %{rotate_s: 9_999})
      assert {:ok, %{rotate_s: 30}} = Store.update(server, %{rotate_s: 30})
    end

    test "wrongly-typed values keep the saved value; unknown keys are dropped", %{path: path} do
      server = start_store(path)
      {:ok, _} = Store.update(server, %{rotate_s: 30, include_high_frequency: true})

      assert {:ok, settings} =
               Store.update(server, %{
                 rotate_s: "fast",
                 include_high_frequency: "yes",
                 locked: "",
                 bogus: 1
               })

      assert settings == %{
               experimental_optimizations: false,
               profile: "performance",
               include_high_frequency: true,
               rotate_s: 30,
               min_fps: 20,
               locked: nil
             }
    end

    test "experimental rendering is opt-in and survives a restart", %{path: path} do
      server = start_store(path)
      {:ok, _} = Store.update(server, %{"experimental_optimizations" => true})
      stop_supervised!(Store)
      server = start_store(path)
      assert Store.settings(server).experimental_optimizations

      assert {:ok, %{experimental_optimizations: true}} =
               Store.update(server, %{experimental_optimizations: "false"})

      assert {:ok, %{experimental_optimizations: false}} =
               Store.update(server, %{experimental_optimizations: false})
    end

    test "quality persists and invalid profiles preserve it", %{path: path} do
      server = start_store(path)
      assert {:ok, %{profile: "quality"}} = Store.update(server, %{"profile" => "quality"})
      stop_supervised!(Store)
      server = start_store(path)
      assert Store.settings(server).profile == "quality"
      assert {:ok, %{profile: "quality"}} = Store.update(server, %{profile: "unknown"})
    end

    test "min_fps runs from 20 to the board's maximum in steps of 5", %{path: path} do
      server = start_store(path)
      assert MilkDrop.max_min_fps() == 60
      assert Store.min_fps_options() == [20, 25, 30, 35, 40, 45, 50, 55, 60]

      for {given, kept} <- [
            {25, 25},
            {60, 60},
            {5, 20},
            {500, 60},
            {22, 20},
            {23, 25},
            {37.4, 35}
          ] do
        assert {:ok, %{min_fps: ^kept}} = Store.update(server, %{min_fps: given})
      end

      assert {:ok, %{min_fps: 35}} = Store.update(server, %{"min_fps" => "fast"})
    end

    test "min_fps is capped at a smaller board maximum, also on read", %{path: path} do
      server = start_store(path)
      {:ok, %{min_fps: 45}} = Store.update(server, %{min_fps: 45})

      Application.put_env(:universal_proxy, :milkdrop_max_min_fps, 30)
      on_exit(fn -> Application.delete_env(:universal_proxy, :milkdrop_max_min_fps) end)

      assert Store.min_fps_options() == [20, 25, 30]
      assert Store.settings(server).min_fps == 30
      assert {:ok, %{min_fps: 30}} = Store.update(server, %{min_fps: 60})
    end

    test "a renderer session's lock write loses to a fenced one made after it started",
         %{path: path} do
      server = start_store(path)
      retired = System.unique_integer([:monotonic])
      fence = System.unique_integer([:monotonic])

      assert {:ok, %{locked: "b.milk"}} = Store.update(server, %{locked: "b.milk"}, fence: fence)

      # Only its `locked` is dropped.
      assert {:ok, %{locked: "b.milk", rotate_s: 30}} =
               Store.update(server, %{"locked" => "a.milk", rotate_s: 30}, session: retired)

      newer = System.unique_integer([:monotonic])

      assert {:ok, %{locked: "c.milk"}} =
               Store.update(server, %{locked: "c.milk"}, session: newer)

      # A lower fence (its write applies) doesn't lower it; untagged writes
      # always apply.
      assert {:ok, %{locked: "d.milk"}} =
               Store.update(server, %{locked: "d.milk"}, fence: retired)

      assert {:ok, %{locked: "d.milk"}} =
               Store.update(server, %{locked: "x.milk"}, session: retired)

      assert {:ok, %{locked: nil}} = Store.update(server, %{locked: nil})
    end

    test "changes are broadcast", %{path: path} do
      server = start_store(path)
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      {:ok, settings} = Store.update(server, %{rotate_s: 60})
      assert_receive {:milkdrop_settings, ^settings}

      # No change, no broadcast.
      {:ok, _} = Store.update(server, %{rotate_s: 60})
      refute_receive {:milkdrop_settings, _}, 50
    end
  end

  describe "selection" do
    defp write_selection(path, selection) do
      {:ok, table} = :dets.open_file(@table, file: to_charlist(path), type: :set)
      :ok = :dets.insert(table, {:selection, selection})
      :ok = :dets.close(table)
    end

    test "starts empty; each change bumps gen, is broadcast and survives a restart",
         %{path: path} do
      server = start_store(path)
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.selection_topic())
      assert Store.selection(server) == Store.empty_selection()

      assert {:ok, %{gen: 1, favourites: ["a.milk"]} = sel} =
               Store.favourite(server, "a.milk", true)

      assert_receive {:milkdrop_selection, ^sel}
      assert {:ok, %{gen: 2, hidden: ["b.milk"]}} = Store.hide(server, "b.milk", true)
      assert {:ok, %{gen: 3}} = Store.playlist_add(server, "user/u.milk")
      assert {:ok, %{gen: 4}} = Store.playlist_add(server, "c/d.milk")
      assert {:ok, %{gen: 5, playlist_enabled: true}} = Store.set_playlist_enabled(server, true)
      assert {:ok, %{gen: 6, favourites: []}} = Store.favourite(server, "a.milk", false)

      expected = %{
        gen: 6,
        favourites: [],
        hidden: ["b.milk"],
        playlist: ["user/u.milk", "c/d.milk"],
        playlist_enabled: true
      }

      assert Store.selection(server) == expected

      stop_supervised!(Store)
      server = start_store(path)
      assert Store.selection(server) == expected

      assert {:ok, %{gen: 7, playlist: ["c/d.milk"]}} =
               Store.playlist_remove(server, "user/u.milk")

      assert {:ok, %{gen: 8, playlist: [], playlist_enabled: true}} = Store.playlist_clear(server)
    end

    test "a change that changes nothing keeps gen and is not broadcast", %{path: path} do
      server = start_store(path)
      {:ok, %{gen: 1}} = Store.playlist_add(server, "a.milk")
      {:ok, %{gen: 2}} = Store.playlist_add(server, "b.milk")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.selection_topic())

      # Already there: it keeps its place.
      assert {:ok, %{gen: 2, playlist: ["a.milk", "b.milk"]}} =
               Store.playlist_add(server, "a.milk")

      assert {:ok, %{gen: 2}} = Store.favourite(server, "x.milk", false)
      assert {:ok, %{gen: 2}} = Store.hide(server, "x.milk", false)
      assert {:ok, %{gen: 2}} = Store.set_playlist_enabled(server, false)
      refute_receive {:milkdrop_selection, _}, 50
    end

    test "is independent of the settings, skips and pack version", %{path: path} do
      server = start_store(path)
      {:ok, sel} = Store.favourite(server, "a.milk", true)

      :ok = Store.skip(server, "v1", "a.milk", "draw")
      :ok = Store.skip(server, "v2", "b.milk", "draw")
      :ok = Store.clear_skipped(server)
      {:ok, _} = Store.update(server, %{rotate_s: 45, locked: "a.milk"})

      assert Store.selection(server) == sel
      refute Map.has_key?(Store.settings(server), :favourites)
    end

    test "ids are checked: shape, count and the file's size", %{path: path} do
      server = start_store(path)

      bad_ids =
        ["", "a\nb.milk", "tab\t.milk", "del\x7F.milk", <<0xFF, 0xFE>>, nil, 42] ++
          ["a.txt", "/abs.milk", "../up.milk", "a/./b.milk", "a//b.milk", "dir/", "user/"] ++
          [".milk", "/.milk", "a.milk/", "a.MILK"]

      for bad <- bad_ids do
        assert Store.favourite(server, bad, true) == {:error, :invalid_id}
        assert Store.playlist_add(server, bad) == {:error, :invalid_id}
      end

      assert Store.hide(server, String.duplicate("x", 508) <> ".milk", true) ==
               {:error, :invalid_id}

      assert {:ok, _} = Store.hide(server, String.duplicate("é", 251) <> ".milk", true)
      assert Store.valid_id?("user/Ünïcode – ok.milk")
      # The renderer's shortest id, and a dot-file segment it accepts.
      assert Store.valid_id?("x.milk")
      assert Store.valid_id?("dir/.milk")

      stop_supervised!(Store)
      many = for n <- 1..5000, do: "p#{n}.milk"
      write_selection(path, %{Store.empty_selection() | playlist: many})
      server = start_store(path)
      assert Store.playlist_add(server, "one-more.milk") == {:error, :too_many}
      assert length(Store.selection(server).playlist) == 5000

      # Over the file's budget (4,000 ids of 200 bytes): nothing more goes
      # in, but anything can come out.
      stop_supervised!(Store)
      long = for n <- 1..4000, do: String.pad_leading("#{n}.milk", 200, "x")
      write_selection(path, %{Store.empty_selection() | hidden: long})
      server = start_store(path)
      assert Store.favourite(server, "short.milk", true) == {:error, :too_large}
      assert {:ok, %{gen: 1, hidden: [_ | _] = hidden}} = Store.hide(server, hd(long), false)
      assert length(hidden) == 3999
    end

    test "a malformed record reads as sanitised", %{path: path} do
      write_selection(path, %{
        gen: -3,
        favourites: ["a.milk", "a.milk", 7, "b\n"],
        hidden: :nope,
        playlist_enabled: "yes"
      })

      server = start_store(path)
      assert Store.selection(server) == %{Store.empty_selection() | favourites: ["a.milk"]}
    end
  end

  describe "skip list" do
    test "records skips for the current pack version", %{path: path} do
      server = start_store(path)
      assert :ok = Store.skip(server, "2026.11.1", "a.milk", "compile")
      assert :ok = Store.skip(server, "2026.11.1", "b.milk", :budget)

      assert Store.skipped(server, "2026.11.1") == %{"a.milk" => "compile", "b.milk" => "budget"}
      assert Store.skipped(server, "2026.12.1") == %{}

      stop_supervised!(Store)
      server = start_store(path)
      assert Store.skipped(server, "2026.11.1") == %{"a.milk" => "compile", "b.milk" => "budget"}
    end

    test "a skip for another version drops the old entries", %{path: path} do
      server = start_store(path)
      :ok = Store.skip(server, "2026.11.1", "a.milk", "compile")
      :ok = Store.skip(server, "2026.12.1", "c.milk", "draw")

      assert Store.skipped(server, "2026.11.1") == %{}
      assert Store.skipped(server, "2026.12.1") == %{"c.milk" => "draw"}
    end

    test "a measured fps is kept with the skip", %{path: path} do
      server = start_store(path)
      :ok = Store.skip(server, "v1", "slow.milk", "budget", fps: 17.3)
      :ok = Store.skip(server, "v1", "even.milk", "budget", fps: 18)
      :ok = Store.skip(server, "v1", "bad.milk", "compile_error", fps: nil)

      assert Store.skipped(server, "v1") == %{
               "slow.milk" => "budget",
               "even.milk" => "budget",
               "bad.milk" => "compile_error"
             }

      assert Store.skip_entries(server, "v1") == %{
               "slow.milk" => %{reason: "budget", fps: 17.3},
               "even.milk" => %{reason: "budget", fps: 18.0},
               "bad.milk" => %{reason: "compile_error", fps: nil}
             }
    end

    test "lowering min_fps drops the budget skips that hold it", %{path: path} do
      {:ok, table} = :dets.open_file(@table, file: to_charlist(path), type: :set)
      # A skip list written before skips carried an fps.
      :ok = :dets.insert(table, {:skipped, {"v1", %{"old.milk" => "budget", "x.milk" => "draw"}}})
      :ok = :dets.close(table)

      server = start_store(path)
      {:ok, _} = Store.update(server, %{min_fps: 40})
      :ok = Store.skip(server, "v1", "a.milk", "budget", fps: 34.2)
      :ok = Store.skip(server, "v1", "b.milk", "budget", fps: 28.9)
      :ok = Store.skip(server, "v1", "c.milk", "budget", fps: 21.5)
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      # Raising drops nothing.
      {:ok, _} = Store.update(server, %{min_fps: 45})
      assert map_size(Store.skipped(server, "v1")) == 5

      # 30 lets in what holds 29 (the renderer's 1 fps slack).
      {:ok, _} = Store.update(server, %{min_fps: 30})

      assert_receive {:milkdrop_skipped, "v1",
                      %{"b.milk" => "budget", "c.milk" => "budget", "old.milk" => "budget"} =
                        entries}

      assert map_size(entries) == 4

      assert Store.skipped(server, "v1") == %{
               "b.milk" => "budget",
               "c.milk" => "budget",
               "old.milk" => "budget",
               "x.milk" => "draw"
             }

      {:ok, _} = Store.update(server, %{min_fps: 20})

      assert Store.skip_entries(server, "v1") == %{
               "old.milk" => %{reason: "budget", fps: nil},
               "x.milk" => %{reason: "draw", fps: nil}
             }

      # Survives a restart.
      stop_supervised!(Store)
      server = start_store(path)
      assert Store.skipped(server, "v1") == %{"old.milk" => "budget", "x.milk" => "draw"}
    end

    @tag capture_log: true
    test "a lower min_fps and its readmission are saved together or not at all", %{path: path} do
      failing = :atomics.new(1, [])

      # Fails any write that touches the skip list, alone or with other records.
      insert = fn table, records ->
        if :atomics.get(failing, 1) == 1 and
             Enum.any?(List.wrap(records), &match?({:skipped, _}, &1)),
           do: {:error, :enospc},
           else: :dets.insert(table, records)
      end

      server =
        start_supervised!({Store, name: nil, table: @table, dets_path: path, insert: insert})

      {:ok, _} = Store.update(server, %{min_fps: 40})
      :ok = Store.skip(server, "v1", "a.milk", "budget", fps: 34.2)

      :atomics.put(failing, 1, 1)
      assert {:error, :enospc} = Store.update(server, %{min_fps: 30})
      assert Store.settings(server).min_fps == 40
      assert Store.skipped(server, "v1") == %{"a.milk" => "budget"}

      # The same selection, retried, readmits.
      :atomics.put(failing, 1, 0)
      assert {:ok, %{min_fps: 30}} = Store.update(server, %{min_fps: 30})
      assert Store.skipped(server, "v1") == %{}
    end

    @tag capture_log: true
    test "a budget skip measured under an earlier, higher min_fps is not stored", %{path: path} do
      server = start_store(path)
      {:ok, _} = Store.update(server, %{min_fps: 30})
      :ok = Store.skip(server, "v1", "x.milk", "draw")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      # Emitted while the minimum was 40, delivered after it dropped to 30.
      assert :ok = Store.skip(server, "v1", "late.milk", "budget", fps: 34.2)
      # At the slack boundary it still holds 30.
      assert :ok = Store.skip(server, "v1", "edge.milk", "budget", fps: 29.0)
      refute_receive {:milkdrop_skipped, _, _}, 50

      # Under the slack it fails 30 and is kept.
      :ok = Store.skip(server, "v1", "slow.milk", "budget", fps: 28.9)

      assert Store.skip_entries(server, "v1") == %{
               "x.milk" => %{reason: "draw", fps: nil},
               "slow.milk" => %{reason: "budget", fps: 28.9}
             }
    end

    test "clear_skipped/1 forgets everything and broadcasts", %{path: path} do
      server = start_store(path)
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      :ok = Store.skip(server, "v1", "a.milk", "compile")
      assert_receive {:milkdrop_skipped, "v1", %{"a.milk" => "compile"}}

      assert :ok = Store.clear_skipped(server)
      assert_receive {:milkdrop_skipped, nil, %{}}
      assert_receive :milkdrop_skips_cleared
      assert Store.skipped(server, "v1") == %{}
    end

    test "unskip/3 forgets one preset and broadcasts", %{path: path} do
      server = start_store(path)
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      :ok = Store.skip(server, "v1", "a.milk", "compile")
      :ok = Store.skip(server, "v1", "b.milk", "budget", fps: 12.0)
      assert_receive {:milkdrop_skipped, "v1", %{"b.milk" => "budget"}}

      assert :ok = Store.unskip(server, "v1", "a.milk")
      assert_receive {:milkdrop_skipped, "v1", %{"b.milk" => "budget"} = left}
      assert map_size(left) == 1
      assert Store.skipped(server, "v1") == %{"b.milk" => "budget"}

      # Not skipped, or another pack version's: nothing to do.
      assert :ok = Store.unskip(server, "v1", "a.milk")
      assert :ok = Store.unskip(server, "v2", "b.milk")
      assert Store.skipped(server, "v1") == %{"b.milk" => "budget"}
    end
  end

  describe "upload skips" do
    # The library stand-in: `user/` id => sha256, read by the Store's
    # `:user_sha` lookup.
    defp library(shas) do
      {:ok, agent} = Agent.start_link(fn -> shas end)
      agent
    end

    defp set_sha(agent, id, sha), do: Agent.update(agent, &Map.put(&1, id, sha))

    defp start_with_library(path, agent, opts \\ []) do
      start_supervised!(
        {Store,
         [
           name: nil,
           table: @table,
           dets_path: path,
           pack_version: "v1",
           user_sha: &Agent.get(agent, fn shas -> shas[&1] end)
         ] ++ opts}
      )
    end

    test "are kept apart from the pack's and survive a pack version change", %{path: path} do
      agent = library(%{"user/a.milk" => "sha-a"})
      server = start_with_library(path, agent)
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      :ok = Store.skip(server, "v1", "pack.milk", "draw")
      assert :ok = Store.skip(server, "v1", "user/a.milk", "compile")

      assert_receive {:milkdrop_skipped, "v1",
                      %{"pack.milk" => "draw", "user/a.milk" => "compile"}}

      # A skip for another pack version replaces the pack's list only.
      :ok = Store.skip(server, "v2", "other.milk", "draw")
      assert Store.skipped(server, "v2") == %{"other.milk" => "draw", "user/a.milk" => "compile"}
      assert Store.skipped(server, "v3") == %{"user/a.milk" => "compile"}

      assert Store.skip_entries(server, "v3") == %{
               "user/a.milk" => %{reason: "compile", fps: nil}
             }

      stop_supervised!(Store)
      server = start_with_library(path, agent)
      assert Store.skipped(server, "v3") == %{"user/a.milk" => "compile"}
    end

    test "count only while the file is unchanged, and stale ones are pruned", %{path: path} do
      agent = library(%{"user/a.milk" => "sha-a", "user/b.milk" => "sha-b"})
      server = start_with_library(path, agent)
      :ok = Store.skip(server, "v1", "user/a.milk", "draw")

      # Replaced out from under the Store: the skip no longer applies.
      set_sha(agent, "user/a.milk", "sha-a2")
      assert Store.skipped(server, "v1") == %{}

      # The next write drops it, so the old content doesn't come back skipped.
      :ok = Store.skip(server, "v1", "user/b.milk", "draw")
      set_sha(agent, "user/a.milk", "sha-a")
      assert Store.skipped(server, "v1") == %{"user/b.milk" => "draw"}
    end

    test "a skip of content the library no longer holds is not stored", %{path: path} do
      server = start_with_library(path, library(%{"user/a.milk" => "sha-a"}))

      assert :ok = Store.skip(server, "v1", "user/a.milk", "draw", sha256: "sha-before")
      assert Store.skipped(server, "v1") == %{}

      assert :ok = Store.skip(server, "v1", "user/a.milk", "draw", sha256: "sha-a")
      assert Store.skipped(server, "v1") == %{"user/a.milk" => "draw"}
    end

    test "a device reset on an upload's old content doesn't skip its replacement",
         %{path: path} do
      agent = library(%{"user/hang.milk" => "sha-new"})

      opts = [
        name: nil,
        table: @table,
        dets_path: path,
        boot_id: "boot-1",
        pack_version: "v1",
        user_sha: &Agent.get(agent, fn shas -> shas[&1] end)
      ]

      server = start_supervised!(Supervisor.child_spec({Store, opts}, restart: :temporary))
      :ok = Store.mark_in_flight(server, 7, "v1", "user/hang.milk", sha256: "sha-old")
      assert %{sha256: "sha-old"} = Store.in_flight(server)
      ref = Process.monitor(server)
      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}

      {server, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          start_supervised!(
            Supervisor.child_spec({Store, Keyword.put(opts, :boot_id, "boot-2")},
              restart: :temporary
            )
          )
        end)

      assert Store.skipped(server, "v1") == %{}
      assert Store.in_flight(server) == nil
    end

    test "a skip for an id the library doesn't hold is not stored", %{path: path} do
      server = start_with_library(path, library(%{}))

      assert :ok = Store.skip(server, "v1", "user/gone.milk", "draw")
      assert Store.skipped(server, "v1") == %{}
    end

    test "a lower min_fps readmits upload budget skips too", %{path: path} do
      server = start_with_library(path, library(%{"user/a.milk" => "sha-a"}))
      {:ok, _} = Store.update(server, %{min_fps: 30})
      :ok = Store.skip(server, "v1", "user/a.milk", "budget", fps: 26.0)

      assert Store.skip_entries(server, "v1") == %{
               "user/a.milk" => %{reason: "budget", fps: 26.0}
             }

      {:ok, _} = Store.update(server, %{min_fps: 25})
      assert Store.skipped(server, "v1") == %{}
    end

    test "user_presets_removed/2 drops skips and the lock; clear_user_skips/2 only skips",
         %{path: path} do
      agent = library(%{"user/a.milk" => "sha-a", "user/b.milk" => "sha-b"})
      server = start_with_library(path, agent)
      :ok = Store.skip(server, "v1", "user/a.milk", "draw")
      :ok = Store.skip(server, "v1", "user/b.milk", "draw")
      :ok = Store.skip(server, "v1", "pack.milk", "draw")
      {:ok, _} = Store.update(server, %{locked: "user/b.milk"})
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      # b replaced: its old content's skip goes, the lock stays.
      set_sha(agent, "user/b.milk", "sha-b2")
      assert :ok = Store.clear_user_skips(server, ["user/b.milk"])
      assert Store.settings(server).locked == "user/b.milk"
      assert_receive {:milkdrop_skipped, "v1", %{"user/a.milk" => "draw"} = reasons}
      refute Map.has_key?(reasons, "user/b.milk")
      set_sha(agent, "user/b.milk", "sha-b")
      assert Store.skipped(server, "v1") == %{"user/a.milk" => "draw", "pack.milk" => "draw"}

      assert :ok = Store.user_presets_removed(server, ["user/b.milk"])
      assert Store.settings(server).locked == nil
      assert_receive {:milkdrop_settings, %{locked: nil}}
      assert_receive {:milkdrop_skipped, "v1", _}

      assert :ok = Store.user_presets_removed(server, ["user/a.milk"])
      assert Store.skipped(server, "v1") == %{"pack.milk" => "draw"}
      assert_receive {:milkdrop_skipped, "v1", %{"pack.milk" => "draw"}}

      # Nothing left to forget: no write.
      assert :ok = Store.user_presets_removed(server, ["user/a.milk"])
      refute_receive {:milkdrop_skipped, _, _}, 50
    end

    test "user_presets_removed/2 drops the uploads' selection entries in the same write",
         %{path: path} do
      agent = library(%{"user/a.milk" => "sha-a"})
      server = start_with_library(path, agent)
      {:ok, _} = Store.favourite(server, "user/a.milk", true)
      {:ok, _} = Store.favourite(server, "pack.milk", true)
      {:ok, _} = Store.hide(server, "user/b.milk", true)
      {:ok, _} = Store.playlist_add(server, "user/a.milk")
      {:ok, _} = Store.playlist_add(server, "pack.milk")
      {:ok, %{gen: 6}} = Store.set_playlist_enabled(server, true)
      :ok = Store.skip(server, "v1", "user/a.milk", "draw")
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.selection_topic())

      # Content replaced: only the skip goes.
      assert :ok = Store.clear_user_skips(server, ["user/a.milk"])
      assert %{gen: 6, favourites: ["user/a.milk", "pack.milk"]} = Store.selection(server)
      refute_receive {:milkdrop_selection, _}, 50

      assert :ok = Store.user_presets_removed(server, ["user/a.milk", "user/b.milk"])

      expected = %{
        gen: 7,
        favourites: ["pack.milk"],
        hidden: [],
        playlist: ["pack.milk"],
        playlist_enabled: true
      }

      assert_receive {:milkdrop_selection, ^expected}
      assert Store.selection(server) == expected

      # A refused write keeps the selection with the skips and the lock.
      {:ok, _} = Store.favourite(server, "user/c.milk", true)
      stop_supervised!(Store)

      server =
        start_with_library(path, agent,
          insert: fn
            _table, [{:user_skipped, _} | _] -> {:error, :disk_full}
            table, records -> :dets.insert(table, records)
          end
        )

      capture_log(fn ->
        assert {:error, :disk_full} = Store.user_presets_removed(server, ["user/c.milk"])
      end)

      assert "user/c.milk" in Store.selection(server).favourites
    end

    test "a late clean-up of a replaced upload keeps the replacement's own skip",
         %{path: path} do
      agent = library(%{"user/a.milk" => "sha-old"})
      server = start_with_library(path, agent)
      :ok = Store.skip(server, "v1", "user/a.milk", "draw")

      # Replaced; the replacement is skipped before the (deferred) clean-up lands.
      set_sha(agent, "user/a.milk", "sha-new")
      :ok = Store.skip(server, "v1", "user/a.milk", "compile", sha256: "sha-new")
      assert :ok = Store.clear_user_skips(server, ["user/a.milk"])
      assert Store.skipped(server, "v1") == %{"user/a.milk" => "compile"}
    end

    test "clear_skipped/1 forgets them too", %{path: path} do
      server = start_with_library(path, library(%{"user/a.milk" => "sha-a"}))
      :ok = Store.skip(server, "v1", "user/a.milk", "draw")
      :ok = Store.clear_skipped(server)
      assert Store.skipped(server, "v1") == %{}
    end

    test "unskip/3 forgets an upload's skip whatever the version", %{path: path} do
      server = start_with_library(path, library(%{"user/a.milk" => "sha-a"}))
      :ok = Store.skip(server, "v1", "user/a.milk", "draw")
      assert :ok = Store.unskip(server, "v9", "user/a.milk")
      assert Store.skipped(server, "v1") == %{}
    end

    test "an upload running at a device reset is skipped whatever the pinned pack",
         %{path: path} do
      agent = library(%{"user/hang.milk" => "sha-h"})

      opts = [
        name: nil,
        table: @table,
        dets_path: path,
        boot_id: "boot-1",
        pack_version: "v1",
        user_sha: &Agent.get(agent, fn shas -> shas[&1] end)
      ]

      server = start_supervised!(Supervisor.child_spec({Store, opts}, restart: :temporary))
      :ok = Store.mark_in_flight(server, 7, "v1", "user/hang.milk")
      ref = Process.monitor(server)
      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}

      # The next boot pins another pack: the upload is still skipped.
      opts = Keyword.merge(opts, boot_id: "boot-2", pack_version: "v2")

      {server, log} =
        ExUnit.CaptureLog.with_log(fn ->
          start_supervised!(Supervisor.child_spec({Store, opts}, restart: :temporary))
        end)

      assert log =~ "user/hang.milk was running when the device last stopped; skipping it"
      assert Store.skipped(server, "v2") == %{"user/hang.milk" => "device_reset"}
      assert Store.in_flight(server) == nil
    end

    test "a device-reset upload gone from the library is just dropped", %{path: path} do
      agent = library(%{"user/hang.milk" => "sha-h"})

      opts = [
        name: nil,
        table: @table,
        dets_path: path,
        boot_id: "boot-1",
        pack_version: "v1",
        user_sha: &Agent.get(agent, fn shas -> shas[&1] end)
      ]

      server = start_supervised!(Supervisor.child_spec({Store, opts}, restart: :temporary))
      :ok = Store.mark_in_flight(server, 7, "v1", "user/hang.milk")
      ref = Process.monitor(server)
      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}

      Agent.update(agent, fn _ -> %{} end)

      {server, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          start_supervised!(
            Supervisor.child_spec({Store, Keyword.put(opts, :boot_id, "boot-2")},
              restart: :temporary
            )
          )
        end)

      assert Store.skipped(server, "v1") == %{}
      assert Store.in_flight(server) == nil
    end
  end

  describe "in-flight record" do
    # Not restarted by the test supervisor, so a test can kill it (a power
    # cut: no terminate/2) and start the next "boot" with another boot id.
    defp start_boot(path, boot_id, opts \\ []) do
      opts =
        Keyword.merge(
          [name: nil, table: @table, dets_path: path, boot_id: boot_id, pack_version: nil],
          opts
        )

      start_supervised!(Supervisor.child_spec({Store, opts}, restart: :temporary))
    end

    defp power_cut(pid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    end

    test "a mark replaces the last one and is read back", %{path: path} do
      server = start_boot(path, "boot-1")
      assert Store.in_flight(server) == nil

      assert :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      assert :ok = Store.mark_in_flight(server, 7, "v1", "b.milk")

      assert %{pack_version: "v1", preset: "b.milk", session: 7, boot_id: "boot-1", at: at} =
               Store.in_flight(server)

      assert is_integer(at)
    end

    test "clear_in_flight/2 clears only its own session's record", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 0)

      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      assert :ok = Store.clear_in_flight(server, 8)
      assert %{preset: "a.milk"} = Store.in_flight(server)

      assert :ok = Store.clear_in_flight(server, 7)
      assert Store.in_flight(server) == nil
      assert :ok = Store.clear_in_flight(server, 7)
    end

    test "a clear waits out the grace period, and spares a newer record", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 100)

      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      :ok = Store.clear_in_flight(server, 7)
      assert %{preset: "a.milk"} = Store.in_flight(server)
      wait_until(fn -> Store.in_flight(server) == nil end)

      # Re-marked before the grace period ended: the newer record stays.
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      :ok = Store.clear_in_flight(server, 7)
      :ok = Store.mark_in_flight(server, 9, "v1", "b.milk")
      Process.sleep(200)
      assert %{preset: "b.milk", session: 9} = Store.in_flight(server)
    end

    test "a clear spares a re-mark of the same preset by the same session", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 100)

      # Within one second: the same preset, session and timestamp.
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      %{generation: first} = Store.in_flight(server)
      :ok = Store.clear_in_flight(server, 7)
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      %{generation: second} = Store.in_flight(server)
      assert first != second

      Process.sleep(200)
      assert %{preset: "a.milk", session: 7, generation: ^second} = Store.in_flight(server)

      # Its own clear still applies.
      :ok = Store.clear_in_flight(server, 7)
      wait_until(fn -> Store.in_flight(server) == nil end)
    end

    test "a record from an earlier boot skips its preset as device_reset", %{path: path} do
      server = start_boot(path, "boot-1")
      :ok = Store.skip(server, "v1", "slow.milk", "budget")
      :ok = Store.mark_in_flight(server, 7, "v1", "hang.milk")
      power_cut(server)

      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, MilkDrop.settings_topic())

      {server, log} = with_log(fn -> start_boot(path, "boot-2") end)

      assert log =~
               "MilkDrop preset hang.milk was running when the device last stopped; skipping it"

      assert Store.skipped(server, "v1") == %{
               "slow.milk" => "budget",
               "hang.milk" => "device_reset"
             }

      assert_receive {:milkdrop_skipped, "v1", %{"hang.milk" => "device_reset"}}
      assert Store.in_flight(server) == nil

      # Consumed: the next boot skips nothing new.
      power_cut(server)
      server = start_boot(path, "boot-3")

      assert Store.skipped(server, "v1") == %{
               "slow.milk" => "budget",
               "hang.milk" => "device_reset"
             }
    end

    test "a record survives a store restart within the same boot", %{path: path} do
      server = start_boot(path, "boot-1")
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      power_cut(server)

      server = start_boot(path, "boot-1")
      assert %{preset: "a.milk", session: 7} = Store.in_flight(server)
      assert Store.skipped(server, "v1") == %{}

      # Its session can still clear it.
      :ok = Store.clear_in_flight(server, 7)
      assert %{preset: "a.milk"} = Store.in_flight(server)
    end

    test "a store killed during the grace period still clears the record", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 300)
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      :ok = Store.clear_in_flight(server, 7)
      assert %{clear_at: clear_at} = Store.in_flight(server)
      assert is_integer(clear_at)
      power_cut(server)

      # Restarted before the deadline: kept until then, then cleared.
      server = start_boot(path, "boot-1", in_flight_grace_ms: 300)
      assert %{preset: "a.milk", clear_at: ^clear_at} = Store.in_flight(server)
      wait_until(fn -> Store.in_flight(server) == nil end)

      # A later power cut skips nothing.
      power_cut(server)
      server = start_boot(path, "boot-2")
      assert Store.skipped(server, "v1") == %{}
    end

    test "a pending clear past its deadline applies when the store reopens", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 50)
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      :ok = Store.clear_in_flight(server, 7)
      power_cut(server)
      Process.sleep(100)

      server = start_boot(path, "boot-1", in_flight_grace_ms: 50)
      assert Store.in_flight(server) == nil
      power_cut(server)

      server = start_boot(path, "boot-2")
      assert Store.skipped(server, "v1") == %{}
    end

    test "a pending clear waits at most one grace period after a restart", %{path: path} do
      # A clock stepped back: the persisted deadline is far ahead.
      server = start_boot(path, "boot-1", in_flight_grace_ms: 60_000)
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      :ok = Store.clear_in_flight(server, 7)
      power_cut(server)

      server = start_boot(path, "boot-1", in_flight_grace_ms: 100)
      assert %{preset: "a.milk"} = Store.in_flight(server)
      wait_until(fn -> Store.in_flight(server) == nil end)
    end

    test "a re-mark after a clear is active again across a store restart", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 100)
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      :ok = Store.clear_in_flight(server, 7)
      :ok = Store.mark_in_flight(server, 8, "v1", "b.milk")
      assert %{session: 8, clear_at: nil} = Store.in_flight(server)
      power_cut(server)

      server = start_boot(path, "boot-1", in_flight_grace_ms: 100)
      Process.sleep(200)
      assert %{preset: "b.milk", session: 8} = Store.in_flight(server)
    end

    test "a power cut during the grace period still skips the preset", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 5_000)
      :ok = Store.mark_in_flight(server, 7, "v1", "hang.milk")
      :ok = Store.clear_in_flight(server, 7)
      power_cut(server)

      {server, _log} = with_log(fn -> start_boot(path, "boot-2") end)
      assert Store.skipped(server, "v1") == %{"hang.milk" => "device_reset"}
      assert Store.in_flight(server) == nil
    end

    test "an orderly shutdown is not a device reset", %{path: path} do
      server = start_boot(path, "boot-1")
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      :ok = GenServer.stop(server, :shutdown)

      server = start_boot(path, "boot-2")
      assert Store.in_flight(server) == nil
      assert Store.skipped(server, "v1") == %{}
    end

    @tag capture_log: true
    test "a record for a pack that is no longer pinned is dropped", %{path: path} do
      server = start_boot(path, "boot-1")
      :ok = Store.skip(server, "v1", "slow.milk", "budget")
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      power_cut(server)

      server = start_boot(path, "boot-2", pack_version: "v2")
      assert Store.in_flight(server) == nil
      assert Store.skipped(server, "v1") == %{"slow.milk" => "budget"}
    end

    test "a record for the pinned pack replaces an older pack's skips", %{path: path} do
      server = start_boot(path, "boot-1")
      :ok = Store.skip(server, "v1", "slow.milk", "budget")
      :ok = Store.mark_in_flight(server, 7, "v2", "a.milk")
      power_cut(server)

      {server, _log} = with_log(fn -> start_boot(path, "boot-2", pack_version: "v2") end)
      assert Store.skipped(server, "v2") == %{"a.milk" => "device_reset"}
      assert Store.skipped(server, "v1") == %{}
    end

    # A process that marks `preset` and then idles: the record's owner.
    defp spawn_owner(server, session, preset) do
      test = self()

      owner =
        spawn(fn ->
          send(test, {:marked, Store.mark_in_flight(server, session, "v1", preset)})
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)
      assert_receive {:marked, result}, 2_000
      {owner, result}
    end

    defp start_owner(server, session, preset) do
      {owner, :ok} = spawn_owner(server, session, preset)
      owner
    end

    # The table's directory replaced by a file: DETS can't open it.
    defp block_dir(dir) do
      File.rename!(dir, dir <> ".away")
      File.write!(dir, "not a directory")

      fn ->
        File.rm!(dir)
        File.rename!(dir <> ".away", dir)
      end
    end

    defp opened?(server), do: :sys.get_state(server).table != nil

    test "a record is cleared a grace period after its owner goes down", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 300)
      owner = start_owner(server, 7, "a.milk")
      assert %{owner: ^owner, clear_at: nil} = Store.in_flight(server)

      power_cut(owner)
      wait_until(fn -> is_integer(Store.in_flight(server).clear_at) end)
      assert %{preset: "a.milk"} = Store.in_flight(server)
      wait_until(fn -> Store.in_flight(server) == nil end)
    end

    test "an owner that dies while the store is down is cleared after a restart", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 300)
      owner = start_owner(server, 7, "a.milk")
      power_cut(server)
      power_cut(owner)

      server = start_boot(path, "boot-1", in_flight_grace_ms: 300)
      assert %{preset: "a.milk", clear_at: clear_at} = Store.in_flight(server)
      assert is_integer(clear_at)
      wait_until(fn -> Store.in_flight(server) == nil end)

      power_cut(server)
      server = start_boot(path, "boot-2")
      assert Store.skipped(server, "v1") == %{}
    end

    test "a live owner is monitored again after a restart", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 100)
      owner = start_owner(server, 7, "a.milk")
      power_cut(server)

      server = start_boot(path, "boot-1", in_flight_grace_ms: 100)
      Process.sleep(250)
      assert %{preset: "a.milk", owner: ^owner, clear_at: nil} = Store.in_flight(server)

      power_cut(owner)
      wait_until(fn -> Store.in_flight(server) == nil end)
    end

    test "an owner from another VM run is not trusted after a restart", %{path: path} do
      server = start_boot(path, "boot-1", in_flight_grace_ms: 300)
      _owner = start_owner(server, 7, "a.milk")
      power_cut(server)

      server = start_boot(path, "boot-1", in_flight_grace_ms: 300, vm: "another-vm")
      assert %{preset: "a.milk", clear_at: clear_at} = Store.in_flight(server)
      assert is_integer(clear_at)
      wait_until(fn -> Store.in_flight(server) == nil end)
    end

    @tag capture_log: true
    test "a clear while the table can't open is refused, then applied when it opens", %{
      tmp_dir: tmp_dir
    } do
      dir = Path.join(tmp_dir, "db")
      path = Path.join(dir, "settings.dets")
      opts = [in_flight_grace_ms: 1_000, retry_ms: 20]

      server = start_boot(path, "boot-1", opts)
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      power_cut(server)

      unblock = block_dir(dir)
      server = start_boot(path, "boot-1", opts)
      assert {:error, reason} = Store.clear_in_flight(server, 7)
      assert reason != :not_running

      unblock.()
      wait_until(fn -> opened?(server) end)
      # This test's process (the owner) is alive: the queued clear did it.
      assert %{preset: "a.milk", clear_at: clear_at} = Store.in_flight(server)
      assert is_integer(clear_at)
      wait_until(fn -> Store.in_flight(server) == nil end)
    end

    @tag capture_log: true
    test "a mark while the table can't open is refused, then applied when it opens", %{
      tmp_dir: tmp_dir
    } do
      dir = Path.join(tmp_dir, "db")
      path = Path.join(dir, "settings.dets")
      opts = [in_flight_grace_ms: 300, retry_ms: 20]

      server = start_boot(path, "boot-1", opts)
      :ok = Store.mark_in_flight(server, 7, "v1", "a.milk")
      power_cut(server)

      unblock = block_dir(dir)
      server = start_boot(path, "boot-1", opts)
      {owner, {:error, reason}} = spawn_owner(server, 8, "b.milk")
      assert reason != :not_running

      unblock.()
      wait_until(fn -> opened?(server) end)

      assert %{preset: "b.milk", session: 8, owner: ^owner, clear_at: nil} =
               Store.in_flight(server)

      # Its owner is monitored from the refused mark on.
      power_cut(owner)
      wait_until(fn -> Store.in_flight(server) == nil end)
    end

    @tag capture_log: true
    test "an earlier boot's record is kept until its skip is on disk", %{path: path} do
      server = start_boot(path, "boot-1")
      :ok = Store.mark_in_flight(server, 7, "v1", "hang.milk")
      power_cut(server)

      failing = :atomics.new(1, [])
      :atomics.put(failing, 1, 1)

      insert = fn
        table, {:skipped, _} = record ->
          if :atomics.get(failing, 1) == 1,
            do: {:error, :enospc},
            else: :dets.insert(table, record)

        table, record ->
          :dets.insert(table, record)
      end

      {server, log} = with_log(fn -> start_boot(path, "boot-2", insert: insert) end)
      assert log =~ "could not record hang.milk as device_reset"
      assert %{preset: "hang.milk", boot_id: "boot-1"} = Store.in_flight(server)
      assert Store.skipped(server, "v1") == %{}

      # Neither a mark nor a clear may replace it, nor an orderly shutdown
      # delete it, while the skip can't be written.
      assert {:error, :enospc} = Store.mark_in_flight(server, 7, "v1", "next.milk")
      assert {:error, :enospc} = Store.clear_in_flight(server, 7)
      :ok = GenServer.stop(server, :shutdown)

      server = start_boot(path, "boot-2", insert: insert)
      assert %{preset: "hang.milk", boot_id: "boot-1"} = Store.in_flight(server)

      # The next mark retries the recovery first.
      :atomics.put(failing, 1, 0)
      assert :ok = Store.mark_in_flight(server, 7, "v1", "next.milk")
      assert Store.skipped(server, "v1") == %{"hang.milk" => "device_reset"}
      assert %{preset: "next.milk", boot_id: "boot-2"} = Store.in_flight(server)
    end

    @tag capture_log: true
    test "a malformed record is deleted", %{path: path} do
      {:ok, table} = :dets.open_file(@table, file: to_charlist(path), type: :set)
      :ok = :dets.insert(table, {:in_flight, {:bogus}})
      :ok = :dets.close(table)

      server = start_boot(path, "boot-2")
      assert Store.in_flight(server) == nil
      assert Store.skipped(server, "v1") == %{}
      power_cut(server)

      {:ok, table} = :dets.open_file(@table, file: to_charlist(path), type: :set)
      assert :dets.lookup(table, :in_flight) == []
      :ok = :dets.close(table)
    end
  end

  describe "corruption" do
    @tag capture_log: true
    test "a file DETS can't open is moved aside and defaults are served", %{path: path} do
      File.write!(path, :crypto.strong_rand_bytes(4096))

      server = start_store(path)
      assert Store.settings(server) == Store.defaults()
      assert Store.skipped(server, "v1") == %{}
      assert File.exists?(path <> ".corrupt")

      assert {:ok, %{rotate_s: 40}} = Store.update(server, %{rotate_s: 40})
    end

    @tag capture_log: true
    test "a truncated DETS file is moved aside", %{path: path} do
      {:ok, table} = :dets.open_file(@table, file: to_charlist(path), type: :set)
      for i <- 1..2000, do: :dets.insert(table, {i, String.duplicate("x", 100)})
      :ok = :dets.close(table)
      File.write!(path, binary_part(File.read!(path), 0, 3000))

      server = start_store(path)
      assert Store.settings(server) == Store.defaults()
      assert File.exists?(path <> ".corrupt")
      assert {:ok, %{rotate_s: 40}} = Store.update(server, %{rotate_s: 40})
    end

    @tag capture_log: true
    test "an unreadable file is left in place and reopened on the next write", %{path: path} do
      server = start_store(path)
      {:ok, _} = Store.update(server, %{rotate_s: 45})
      stop_supervised!(Store)

      File.chmod!(path, 0o000)
      on_exit(fn -> File.chmod(path, 0o644) end)

      # Root ignores file modes, so the file would simply open.
      if match?({:error, _}, File.read(path)) do
        server = start_store(path)
        assert Store.settings(server) == Store.defaults()
        assert {:error, {:file_error, _, :eacces}} = Store.update(server, %{rotate_s: 60})
        assert {:error, {:file_error, _, :eacces}} = Store.skip(server, "v1", "a.milk", "draw")
        refute File.exists?(path <> ".corrupt")

        File.chmod!(path, 0o644)

        # The saved record survived: an empty update reopens the table and
        # returns it unchanged.
        assert {:ok, %{rotate_s: 45}} = Store.update(server, %{})
        refute File.exists?(path <> ".corrupt")

        assert {:ok, %{rotate_s: 70, include_high_frequency: true}} =
                 Store.update(server, %{rotate_s: 70, include_high_frequency: true})
      end
    end

    @tag capture_log: true
    test "an unusable directory keeps the store up and the timer reopens it", %{tmp_dir: tmp_dir} do
      blocker = Path.join(tmp_dir, "blocker")
      File.write!(blocker, "not a directory")
      path = Path.join(blocker, "settings.dets")

      server =
        start_supervised!({Store, name: nil, table: @table, dets_path: path, retry_ms: 20})

      assert Store.settings(server) == Store.defaults()
      assert {:error, _} = Store.update(server, %{rotate_s: 30})

      File.rm!(blocker)
      wait_until(fn -> :sys.get_state(server).table != nil end)
      assert {:ok, %{rotate_s: 30}} = Store.update(server, %{rotate_s: 30})
    end

    @tag capture_log: true
    test "clear_skipped on a closed table reports the open error, then reopens", %{
      tmp_dir: tmp_dir
    } do
      blocker = Path.join(tmp_dir, "blocker")
      File.write!(blocker, "not a directory")
      path = Path.join(blocker, "settings.dets")

      server =
        start_supervised!({Store, name: nil, table: @table, dets_path: path, retry_ms: 0})

      assert :sys.get_state(server).table == nil
      assert {:error, reason} = Store.clear_skipped(server)
      assert reason != :not_running

      File.rm!(blocker)
      assert :ok = Store.clear_skipped(server)
      assert :sys.get_state(server).table != nil
    end

    @tag capture_log: true
    test "unskip on a closed table reports the open error, then reopens", %{tmp_dir: tmp_dir} do
      blocker = Path.join(tmp_dir, "blocker")
      File.write!(blocker, "not a directory")
      path = Path.join(blocker, "settings.dets")

      server =
        start_supervised!({Store, name: nil, table: @table, dets_path: path, retry_ms: 0})

      assert :sys.get_state(server).table == nil
      assert {:error, reason} = Store.unskip(server, "v1", "a.milk")
      assert reason != :not_running

      File.rm!(blocker)
      assert :ok = Store.unskip(server, "v1", "a.milk")
      assert :sys.get_state(server).table != nil
    end

    test "malformed records read as defaults", %{path: path} do
      {:ok, table} = :dets.open_file(@table, file: to_charlist(path), type: :set)
      :ok = :dets.insert(table, {:settings, %{rotate_s: :fast, include_high_frequency: 1}})
      :ok = :dets.insert(table, {:skipped, :not_a_tuple})
      :ok = :dets.close(table)

      server = start_store(path)
      assert Store.settings(server) == Store.defaults()
      assert Store.skipped(server, "v1") == %{}
    end

    test "out-of-range stored values are clamped on read", %{path: path} do
      {:ok, table} = :dets.open_file(@table, file: to_charlist(path), type: :set)
      :ok = :dets.insert(table, {:settings, %{rotate_s: 5000, min_fps: 500, locked: 42}})

      :ok =
        :dets.insert(
          table,
          {:skipped,
           {"v1",
            %{
              "a.milk" => "draw",
              "b.milk" => %{reason: "budget", fps: 12.5},
              "c.milk" => %{reason: "budget", fps: "slow"},
              :bad => 1
            }}}
        )

      :ok = :dets.close(table)

      server = start_store(path)

      assert Store.settings(server) == %{
               include_high_frequency: false,
               rotate_s: 120,
               experimental_optimizations: false,
               profile: "performance",
               min_fps: 60,
               locked: nil
             }

      assert Store.skipped(server, "v1") == %{"a.milk" => "draw", "b.milk" => "budget"}
    end
  end

  describe "not running" do
    test "reads return defaults, writes an error" do
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, _, _, _}

      assert Store.settings(dead) == Store.defaults()
      assert Store.skipped(dead, "v1") == %{}
      assert Store.update(dead, %{rotate_s: 30}) == {:error, :not_running}
      assert Store.skip(dead, "v1", "a.milk", "draw") == {:error, :not_running}
      assert Store.skip(dead, "v1", "a.milk", "budget", fps: 10.0) == {:error, :not_running}
      assert Store.skip_entries(dead, "v1") == %{}
      assert Store.clear_skipped(dead) == {:error, :not_running}
      assert Store.clear_user_skips(dead, ["user/a.milk"]) == {:error, :not_running}
      assert Store.user_presets_removed(dead, ["user/a.milk"]) == {:error, :not_running}
      assert Store.selection(dead) == Store.empty_selection()
      assert Store.favourite(dead, "a.milk", true) == {:error, :not_running}
      assert Store.hide(dead, "a.milk", true) == {:error, :not_running}
      assert Store.playlist_add(dead, "a.milk") == {:error, :not_running}
      assert Store.playlist_remove(dead, "a.milk") == {:error, :not_running}
      assert Store.playlist_clear(dead) == {:error, :not_running}
      assert Store.set_playlist_enabled(dead, true) == {:error, :not_running}
      assert Store.in_flight(dead) == nil
      assert Store.mark_in_flight(dead, 1, "v1", "a.milk") == {:error, :not_running}
      assert Store.clear_in_flight(dead, 1) == {:error, :not_running}
    end
  end
end
