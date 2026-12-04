defmodule UniversalProxy.TuyaMeshTest do
  # The no-Resolver path broadcasts on the app's PubSub topic.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias UniversalProxy.TuyaMesh
  alias UniversalProxy.TuyaMesh.Store

  @moduletag :tmp_dir
  @moduletag :capture_log

  @fixture Path.join([
             __DIR__,
             "..",
             "fixtures",
             "tuya_beacon_mesh",
             "example_inventory.json"
           ])

  @beacon_key "00112233445566778899aabbccddeeff"
  @other_key "ffeeddccbbaa99887766554433221100"
  @local_keys ["abcdefghijklmnop", "ponmlkjihgfedcba"]

  setup %{tmp_dir: tmp_dir} do
    n = System.unique_integer([:positive])

    store =
      start_supervised!(
        {Store,
         name: nil,
         enabled: true,
         table: :"tuya_facade_#{n}",
         dets_path: Path.join(tmp_dir, "f.dets")}
      )

    # No Resolver runs under this name unless a test starts one.
    opts = [store: store, resolver: :"tuya_facade_resolver_#{n}"]
    {:ok, store: store, opts: opts, n: n}
  end

  defp json(overrides \\ %{}) do
    @fixture |> File.read!() |> Jason.decode!() |> Map.merge(overrides) |> Jason.encode!()
  end

  defp refute_secrets(term) do
    text = if is_binary(term), do: term, else: inspect(term, limit: :infinity)

    for secret <- [@beacon_key, @other_key | @local_keys] do
      refute text =~ secret
      refute text =~ String.upcase(secret)
    end
  end

  describe "adopting a dump's counter" do
    test "a dump the app moved on is adopted only when asked, with a revision", ctx do
      {:ok, _} = TuyaMesh.upload(json(%{"seq" => 1_000}), ctx.opts)
      newer = json(%{"seq" => 6_000})

      assert {:ok, %{seq: %{outcome: :kept_local, reason: :beyond_bound} = seq, revision: rev}} =
               TuyaMesh.preview(newer, ctx.opts)

      assert %{local: 1_000, dump: 6_000} = seq

      assert {:error, :adopt_needs_revision} =
               TuyaMesh.upload(newer, [adopt_dump_seq: true] ++ ctx.opts)

      # Not adopting keeps the device's.
      assert {:ok, :same_mesh} = TuyaMesh.upload(newer, [expected_revision: rev] ++ ctx.opts)
      assert {:ok, %{seq: 1_000}} = Store.load(ctx.store)

      {:ok, %{revision: rev}} = TuyaMesh.preview(newer, ctx.opts)

      assert {:ok, :same_mesh} =
               TuyaMesh.upload(newer, [adopt_dump_seq: true, expected_revision: rev] ++ ctx.opts)

      assert {:ok, %{seq: 6_000}} = Store.load(ctx.store)

      {:ok, %{revision: rev}} = TuyaMesh.preview(json(%{"seq" => 5_000}), ctx.opts)

      assert {:error, {:seq_not_ahead, %{local: 6_000, dump: 5_000}}} =
               TuyaMesh.upload(
                 json(%{"seq" => 5_000}),
                 [adopt_dump_seq: true, expected_revision: rev] ++ ctx.opts
               )
    end
  end

  describe "upload without a running mesh" do
    test "stores the dump and broadcasts the new status", ctx do
      Phoenix.PubSub.subscribe(UniversalProxy.PubSub, TuyaMesh.topic())

      assert {:ok, :new_mesh} = TuyaMesh.upload(json(), ctx.opts)
      assert {:ok, %{seq: 100}} = Store.load(ctx.store)

      assert_receive {:tuya_mesh_status,
                      %{state: :idle, reason: :no_role, bulbs: [_, _]} = status}

      refute_secrets(status)
    end

    test "the same mesh again goes through and keeps the cursor", ctx do
      {:ok, _} = TuyaMesh.upload(json(%{"seq" => 500}), ctx.opts)
      assert {:ok, :same_mesh} = TuyaMesh.upload(json(), ctx.opts)
      assert {:ok, %{seq: 500}} = Store.load(ctx.store)
    end

    test "a different mesh needs confirmation, with a diff", ctx do
      {:ok, _} = TuyaMesh.upload(json(), ctx.opts)
      other = json(%{"beaconKey" => @other_key, "seq" => 3})

      assert {:error, {:confirm_new_mesh, preview}} = TuyaMesh.upload(other, ctx.opts)
      assert preview.mesh == :new_mesh
      refute_secrets(preview)
      assert {:ok, %{seq: 100, beacon_key: @beacon_key}} = Store.load(ctx.store)

      assert {:ok, :new_mesh} = TuyaMesh.upload(other, [confirm: true] ++ ctx.opts)
      assert {:ok, %{seq: 3, beacon_key: @other_key}} = Store.load(ctx.store)
    end

    test "no direct write while any mesh process is still alive", ctx do
      # The Resolver gone but its old Radio (here a stand-in) still up, as
      # in the middle of a :one_for_all restart.
      radio = :"lingering_radio_#{ctx.n}"

      start_supervised!({Agent, fn -> :radio end}, id: :lingering)
      |> Process.register(radio)

      opts = [mesh_processes: [radio]] ++ ctx.opts
      assert {:error, :unavailable} = TuyaMesh.upload(json(), opts)
      assert Store.load(ctx.store) == {:error, :no_inventory}

      {:ok, _} = TuyaMesh.upload(json(), ctx.opts)
      assert {:error, :unavailable} = TuyaMesh.clear(opts)
      assert {:ok, _} = Store.load(ctx.store)
    end

    test "preview reports without writing", ctx do
      [b2, _b3] = json() |> Jason.decode!() |> Map.fetch!("bulbs")

      assert {:ok, %{mesh: :empty, bulbs: %{added: [_, _], removed: []}}} =
               TuyaMesh.preview(json(), ctx.opts)

      {:ok, _} = TuyaMesh.upload(json(), ctx.opts)

      assert {:ok, %{mesh: :same_mesh, bulbs: %{added: [], removed: [%{label: "post spot 1"}]}}} =
               TuyaMesh.preview(json(%{"bulbs" => [b2], "groups" => []}), ctx.opts)

      assert {:ok, %{bulbs: [_, _]}} = Store.load(ctx.store)
    end
  end

  describe "expected_revision" do
    test "a confirmation goes stale when the store changes under it", ctx do
      {:ok, _} = TuyaMesh.upload(json(), ctx.opts)
      other = json(%{"beaconKey" => @other_key, "seq" => 3})
      {:ok, %{mesh: :new_mesh, revision: seen}} = TuyaMesh.preview(other, ctx.opts)

      # Another tab uploads a third mesh while this one confirms.
      third = json(%{"beaconKey" => String.duplicate("ab", 16), "seq" => 9})
      {:ok, :new_mesh} = TuyaMesh.upload(third, [confirm: true] ++ ctx.opts)

      assert {:error, {:stale_preview, fresh}} =
               TuyaMesh.upload(other, [confirm: true, expected_revision: seen] ++ ctx.opts)

      assert fresh.revision != seen
      refute_secrets(fresh)
      assert {:ok, %{seq: 9}} = Store.load(ctx.store)

      assert {:ok, :new_mesh} =
               TuyaMesh.upload(
                 other,
                 [confirm: true, expected_revision: fresh.revision] ++ ctx.opts
               )

      assert {:ok, %{seq: 3, beacon_key: @other_key}} = Store.load(ctx.store)
    end

    test "a same-mesh confirmation goes stale too", ctx do
      [b2, _b3] = json() |> Jason.decode!() |> Map.fetch!("bulbs")
      {:ok, _} = TuyaMesh.upload(json(), ctx.opts)
      fewer = json(%{"bulbs" => [b2], "groups" => []})
      {:ok, %{mesh: :same_mesh, revision: seen}} = TuyaMesh.preview(fewer, ctx.opts)

      :ok = TuyaMesh.clear(ctx.opts)

      assert {:error, {:stale_preview, %{mesh: :empty}}} =
               TuyaMesh.upload(fewer, [expected_revision: seen] ++ ctx.opts)

      assert Store.load(ctx.store) == {:error, :no_inventory}
    end
  end

  describe "bad input" do
    test "malformed JSON: a redacted error, nothing logged with keys", ctx do
      truncated = binary_part(json(), 0, 120)
      assert truncated =~ @beacon_key

      log =
        capture_log(fn ->
          assert {:error, {:invalid_inventory, {:invalid_json, _pos}}} =
                   error = TuyaMesh.upload(truncated, ctx.opts)

          refute_secrets(error)
        end)

      refute_secrets(log)
      assert Store.load(ctx.store) == {:error, :no_inventory}
    end

    test "an invalid key: the error names the bulb, never the keys", ctx do
      raw = json() |> Jason.decode!()

      bad =
        Map.update!(raw, "bulbs", fn [b | rest] ->
          [Map.put(b, "localKey", "not-a-key-" <> @other_key) | rest]
        end)

      log =
        capture_log(fn ->
          assert {:error, {:invalid_inventory, {:bad_local_key, "DC23530FB34A"}}} =
                   error = TuyaMesh.upload(Jason.encode!(bad), ctx.opts)

          refute_secrets(error)

          assert {:error, {:invalid_inventory, _}} =
                   TuyaMesh.preview(Jason.encode!(bad), ctx.opts)
        end)

      refute_secrets(log)
    end
  end

  describe "status and clear without a running mesh" do
    test "status is store-backed and key-free", ctx do
      assert %{state: :idle, reason: :no_role, bulbs: [], radio: nil} = TuyaMesh.status(ctx.opts)
      {:ok, _} = TuyaMesh.upload(json(), ctx.opts)

      assert %{bulbs: [%{mac: "DC23530FB34A", node_id: 2, reachable: false, last_seen: nil}, _]} =
               status = TuyaMesh.status(ctx.opts)

      refute_secrets(status)
    end

    test "clear removes the inventory", ctx do
      {:ok, _} = TuyaMesh.upload(json(), ctx.opts)
      assert :ok = TuyaMesh.clear(ctx.opts)
      assert %{bulbs: []} = TuyaMesh.status(ctx.opts)
    end

    test "clear of an unrecoverable record needs force", ctx do
      :ok = :dets.insert(:sys.get_state(ctx.store).table, {:inventory, %{"bulbs" => []}})
      assert {:error, :seq_unrecoverable} = TuyaMesh.clear(ctx.opts)

      capture_log(fn -> assert :ok = TuyaMesh.clear([force: true] ++ ctx.opts) end)
      assert Store.load(ctx.store) == {:error, :no_inventory}
    end

    test "settings pass through to the store", ctx do
      assert %{min_mireds: 154} = TuyaMesh.settings(ctx.opts)
      assert :ok = TuyaMesh.put_settings(%{min_mireds: 200}, ctx.opts)
      assert %{min_mireds: 200} = TuyaMesh.settings(ctx.opts)
    end

    test "everything degrades when the store is down too", ctx do
      down = [store: :"no_store_#{ctx.n}", resolver: :"no_resolver_#{ctx.n}"]
      assert {:error, :unavailable} = TuyaMesh.upload(json(), down)
      assert {:error, :unavailable} = TuyaMesh.preview(json(), down)
      assert {:error, :unavailable} = TuyaMesh.clear(down)
      assert %{state: :idle, bulbs: []} = TuyaMesh.status(down)
      assert TuyaMesh.settings(down) == Store.default_settings()
    end
  end

  # Stands in for the Commander: whether an LED stream holds bulbs.
  defmodule Holding do
    use GenServer
    def start_link(holding?), do: GenServer.start_link(__MODULE__, holding?)
    @impl true
    def init(holding?), do: {:ok, holding?}
    @impl true
    def handle_call(:led_holding?, _from, holding?), do: {:reply, holding?, holding?}
  end

  describe "edits while an LED stream holds bulbs" do
    test "those that could widen what a streamed dest reaches are refused", ctx do
      opts = Keyword.put(ctx.opts, :lights, :"tuya_facade_lights_#{ctx.n}")
      holding = start_supervised!({Holding, true}, id: :holding)
      held = Keyword.put(opts, :commander, holding)

      assert {:error, :led_stream_active} = TuyaMesh.add_member(1, "path light 2", held)
      assert {:error, :led_stream_active} = TuyaMesh.rename_group(1, "garden", held)
      assert {:error, :led_stream_active} = TuyaMesh.upload(json(), held)
      # A streamed group deleted and created again under its name.
      assert {:error, :led_stream_active} = TuyaMesh.create_group("porch", ["path light 2"], held)
      assert {:error, :no_inventory} = Store.load(ctx.store)

      # Narrowing ones go through (to Lights, not running here).
      assert {:error, :not_running} = TuyaMesh.remove_member(1, "path light 2", held)
      assert {:error, :not_running} = TuyaMesh.delete_group(1, held)

      # Nothing held, or no Commander: as usual.
      free = Keyword.put(opts, :commander, start_supervised!({Holding, false}, id: :free))
      assert {:error, :not_running} = TuyaMesh.add_member(1, "path light 2", free)
      assert {:error, :not_running} = TuyaMesh.create_group("porch", ["path light 2"], free)
      gone = Keyword.put(opts, :commander, :"tuya_facade_commander_#{ctx.n}")
      assert {:error, :not_running} = TuyaMesh.rename_group(1, "garden", gone)
      assert {:ok, :new_mesh} = TuyaMesh.upload(json(), gone)
    end
  end

  describe "group operations without a running mesh" do
    test "every one is {:error, :not_running}, never an exit", ctx do
      opts = Keyword.put(ctx.opts, :lights, :"tuya_facade_lights_#{ctx.n}")

      assert {:error, :not_running} = TuyaMesh.create_group("porch", ["path light 2"], opts)
      assert {:error, :not_running} = TuyaMesh.add_member(1, "path light 2", opts)
      assert {:error, :not_running} = TuyaMesh.remove_member(1, "path light 2", opts)
      assert {:error, :not_running} = TuyaMesh.delete_group(1, [dismiss: true] ++ opts)
      assert {:error, :not_running} = TuyaMesh.rename_group(1, "garden", opts)
      assert {:error, :not_running} = TuyaMesh.group_sync(opts)
    end
  end

  describe "with a running mesh subtree" do
    setup ctx do
      adapters = [
        %{path: "/org/bluez/hci1", address: "AA:BB:CC:DD:EE:01", name: nil, powered: true},
        %{path: "/org/bluez/hci0", address: "AA:BB:CC:DD:EE:02", name: nil, powered: true}
      ]

      dynsup = :"tuya_facade_dynsup_#{ctx.n}"

      start_supervised!(
        {UniversalProxy.TuyaMesh.Supervisor,
         name: :"tuya_facade_sup_#{ctx.n}",
         dynsup: dynsup,
         resolver: ctx.opts[:resolver],
         tuya_adapter: "AA:BB:CC:DD:EE:01",
         store: ctx.store,
         adapters_fun: fn -> adapters end,
         mesh_spec_fun: fn index, _mac ->
           %{id: :mesh, start: {Agent, :start_link, [fn -> index end]}, restart: :temporary}
         end,
         radio: :"no_radio_#{ctx.n}",
         lights: :"no_lights_#{ctx.n}"}
      )

      {:ok, dynsup: dynsup}
    end

    test "upload starts the mesh; a re-upload restarts it; clear stops it", ctx do
      assert %{state: :idle, reason: :no_inventory} = TuyaMesh.status(ctx.opts)

      assert {:ok, :new_mesh} = TuyaMesh.upload(json(), ctx.opts)
      assert [{_, first, _, _}] = DynamicSupervisor.which_children(ctx.dynsup)
      assert %{state: :running, adapter_index: 1} = TuyaMesh.status(ctx.opts)

      assert {:ok, :same_mesh} = TuyaMesh.upload(json(), ctx.opts)
      assert [{_, second, _, _}] = DynamicSupervisor.which_children(ctx.dynsup)
      assert second != first

      # An unconfirmed new mesh leaves the running mesh alone.
      assert {:error, {:confirm_new_mesh, _}} =
               TuyaMesh.upload(json(%{"beaconKey" => @other_key}), ctx.opts)

      assert [{_, ^second, _, _}] = DynamicSupervisor.which_children(ctx.dynsup)

      # A stale confirmation is refused before the mesh is stopped.
      assert {:error, {:stale_preview, _}} =
               TuyaMesh.upload(json(), [expected_revision: -1] ++ ctx.opts)

      assert [{_, ^second, _, _}] = DynamicSupervisor.which_children(ctx.dynsup)

      assert :ok = TuyaMesh.clear(ctx.opts)
      assert DynamicSupervisor.which_children(ctx.dynsup) == []
      assert %{state: :idle, reason: :no_inventory} = TuyaMesh.status(ctx.opts)
    end
  end
end
