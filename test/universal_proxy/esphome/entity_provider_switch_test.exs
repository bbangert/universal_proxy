defmodule UniversalProxy.ESPHome.EntityProviderSwitchTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log
  @moduletag :tmp_dir

  import ExUnit.CaptureLog

  alias Espex.Proto
  alias UniversalProxy.ESPHome.EntityProvider, as: EP
  alias UniversalProxy.LedStream.Store, as: LedStreamStore
  alias UniversalProxy.TuyaMesh.Store, as: MeshStore

  @object_id "led_stream_receiver"

  defp key, do: EP.key_for(@object_id)

  defp find(entities), do: Enum.find(entities, &(&1.key == key()))

  defp sources(overrides) do
    Map.merge(
      %{
        metrics: fn -> %{} end,
        wifi: fn -> nil end,
        network_type: fn -> :ethernet end,
        firmware: fn -> %{version: "1.2.3", target: "rpi3"} end,
        ip: fn -> "192.168.1.50" end,
        clients_count: fn -> 1 end,
        audio: fn -> [] end,
        storage: fn -> %{drives: [], mount: nil, share: :off, capacity: nil} end,
        bt_stats: fn -> %{} end,
        adapters: fn -> [] end,
        fw_update: fn -> {:error, :unavailable} end,
        fw_version: fn -> "1.2.3" end,
        fw_repo: fn -> nil end,
        fw_check: fn -> :ok end,
        fw_install: fn -> :ok end,
        fw_alive: fn -> true end,
        # No mesh: only the static entities.
        mesh_role: fn -> {:ok, nil} end,
        mesh_inventory: fn -> {:ok, %{bulbs: [], groups: [], device_ids: %{}}} end,
        mesh_settings: fn -> MeshStore.default_settings() end,
        mesh_status: fn -> %{bulbs: []} end,
        mesh_device_ids: fn -> %{} end,
        mesh_time_synced: fn -> true end,
        mesh_light_states: fn -> [] end
      },
      overrides
    )
  end

  defp store_sources(store) do
    %{
      led_stream_settings: fn -> LedStreamStore.fetch_settings(store) end,
      led_stream_set_enabled: &LedStreamStore.put_settings(%{enabled?: &1}, store)
    }
  end

  describe "advertisement" do
    test "a config switch, only where the LED stream runs (Bluetooth targets)" do
      assert %Proto.ListEntitiesSwitchResponse{
               object_id: @object_id,
               name: "LED stream receiver",
               icon: "mdi:led-strip-variant",
               entity_category: :ENTITY_CATEGORY_CONFIG,
               disabled_by_default: false
             } = find(EP.advertisements(EP.specs(), true))

      refute find(EP.advertisements(EP.specs(), false))
    end

    test "is privileged" do
      command = %Proto.SwitchCommandRequest{key: key(), state: true}
      assert EP.privileged_object_id(command) == @object_id
    end

    test "its key is pinned (HA's unique id: a changed key duplicates the entity)" do
      assert key() == 3_668_668_448
    end
  end

  describe "state responses" do
    test "the setting, or missing while the Store can't be read" do
      assert %Proto.SwitchStateResponse{state: true, missing_state: false} =
               find(EP.state_responses(EP.specs(), %{@object_id => true}, true))

      assert %Proto.SwitchStateResponse{state: false, missing_state: false} =
               find(EP.state_responses(EP.specs(), %{@object_id => false}, true))

      assert %Proto.SwitchStateResponse{state: false, missing_state: true} =
               find(EP.state_responses(EP.specs(), %{}, true))

      refute find(EP.state_responses(EP.specs(), %{@object_id => true}, false))
    end
  end

  describe "provider" do
    setup %{tmp_dir: tmp_dir} do
      server = :"ep_switch_#{System.unique_integer([:positive])}"
      registry = Module.concat(server, "Registry")
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, :subscribers, nil)

      pubsub = :"ep_switch_pubsub_#{System.unique_integer([:positive])}"
      start_supervised!({Phoenix.PubSub, name: pubsub})

      store = :"ep_switch_store_#{System.unique_integer([:positive])}"
      store_opts = [name: store, table: store, dets_path: Path.join(tmp_dir, "led.dets")]

      store_spec =
        Supervisor.child_spec({LedStreamStore, store_opts ++ [pubsub: pubsub]}, id: :led)

      start_supervised!(store_spec)

      %{server: server, pubsub: pubsub, store: store, store_spec: store_spec}
    end

    defp start_provider(ctx, opts \\ []) do
      {extra, opts} = Keyword.pop(opts, :sources, %{})

      pid =
        start_supervised!(
          {EP,
           Keyword.merge(
             [
               name: :"ep_switch_proc_#{System.unique_integer([:positive])}",
               server: ctx.server,
               pubsub: ctx.pubsub,
               poll: false,
               subscribe: false,
               supported?: true,
               display?: false,
               mesh_debounce_ms: 60_000,
               mesh_retry_ms: 60_000,
               mesh_check_ms: 60_000,
               espex_devices: fn _server -> exit(:noproc) end,
               update_device_config: fn _server, _opts -> :ok end,
               disconnect_clients: fn _server -> :ok end,
               mesh_push: fn _server, _struct -> :ok end,
               sources: Map.to_list(sources(Map.merge(store_sources(ctx.store), extra)))
             ],
             opts
           )}
        )

      GenServer.call(pid, :poll_now)
      drain()
      pid
    end

    defp drain do
      receive do
        {:espex_state_update, _} -> drain()
      after
        0 -> :ok
      end
    end

    defp switch(pid, on?) do
      GenServer.cast(pid, {:command, %Proto.SwitchCommandRequest{key: key(), state: on?}})
      _ = :sys.get_state(pid)
    end

    test "lists the switch and reports the stored setting", ctx do
      :ok = LedStreamStore.put_settings(%{enabled?: true}, ctx.store)
      pid = start_provider(ctx)

      assert %Proto.ListEntitiesSwitchResponse{} = find(GenServer.call(pid, :list_entities))

      assert %Proto.SwitchStateResponse{state: true, missing_state: false} =
               find(GenServer.call(pid, :initial_states))
    end

    test "a command writes the setting and echoes it", ctx do
      pid = start_provider(ctx)

      switch(pid, true)
      assert {:ok, %{enabled?: true}} = LedStreamStore.fetch_settings(ctx.store)
      assert_received {:espex_state_update, %Proto.SwitchStateResponse{state: true} = pushed}
      assert pushed.key == key()

      switch(pid, false)
      assert {:ok, %{enabled?: false}} = LedStreamStore.fetch_settings(ctx.store)
      assert_received {:espex_state_update, %Proto.SwitchStateResponse{state: false}}

      # The same state again: written, nothing new to push.
      switch(pid, false)
      refute_received {:espex_state_update, _}
    end

    test "a change made elsewhere is pushed at once, once", ctx do
      pid = start_provider(ctx, subscribe: true)

      # The Store broadcasts before it answers: the notice is queued here.
      :ok = LedStreamStore.put_settings(%{enabled?: true}, ctx.store)
      _ = :sys.get_state(pid)
      assert_received {:espex_state_update, %Proto.SwitchStateResponse{state: true} = pushed}
      assert pushed.key == key()

      # Another setting: the switch didn't change.
      :ok = LedStreamStore.put_settings(%{delay_ms: 100}, ctx.store)
      _ = :sys.get_state(pid)
      refute_received {:espex_state_update, _}
    end

    # The setter the provider calls, recording each call.
    defp recording_setter(store) do
      test = self()

      fn on? ->
        send(test, {:set_enabled, on?})
        LedStreamStore.put_settings(%{enabled?: on?}, store)
      end
    end

    test "an unencrypted connection's command is refused: nothing written", ctx do
      pid =
        start_provider(ctx, sources: %{led_stream_set_enabled: recording_setter(ctx.store)})

      command = %Proto.SwitchCommandRequest{key: key(), state: true}

      log =
        capture_log(fn ->
          assert EP.handle_command(command, %{encrypted?: false}, pid) == :ok
          _ = :sys.get_state(pid)
        end)

      assert log =~ "refusing led_stream_receiver command from an unencrypted client"
      refute_received {:set_enabled, _}
      assert {:ok, %{enabled?: false}} = LedStreamStore.fetch_settings(ctx.store)

      # The same command over an encrypted connection goes through.
      assert EP.handle_command(command, %{encrypted?: true}, pid) == :ok
      _ = :sys.get_state(pid)
      assert_received {:set_enabled, true}
      assert {:ok, %{enabled?: true}} = LedStreamStore.fetch_settings(ctx.store)
    end

    test "a write the Store refuses is logged; the real state stands", ctx do
      test = self()

      pid =
        start_provider(ctx,
          sources: %{
            led_stream_set_enabled: fn on? ->
              send(test, {:set_enabled, on?})
              {:error, {:bad_setting, :enabled?}}
            end
          }
        )

      log = capture_log(fn -> switch(pid, true) end)
      assert_received {:set_enabled, true}
      assert log =~ "LED stream receiver not set: {:error, {:bad_setting, :enabled?}}"
      # Still off: nothing new to push, and HA (not optimistic) stays off.
      refute_received {:espex_state_update, _}
      assert %{@object_id => false} = :sys.get_state(pid).last
    end

    test "a write that times out but lands is echoed as it stands", ctx do
      store = ctx.store

      pid =
        start_provider(ctx,
          sources: %{
            led_stream_set_enabled: fn on? ->
              :ok = LedStreamStore.put_settings(%{enabled?: on?}, store)
              {:error, :timeout}
            end
          }
        )

      log = capture_log(fn -> switch(pid, true) end)
      assert log =~ "LED stream receiver not set: {:error, :timeout}"
      assert_received {:espex_state_update, %Proto.SwitchStateResponse{state: true}}
    end

    test "no Bluetooth: no switch, and its commands are ignored", ctx do
      pid = start_provider(ctx, supported?: false)

      refute find(GenServer.call(pid, :list_entities))
      refute find(GenServer.call(pid, :initial_states))

      switch(pid, true)
      assert {:ok, %{enabled?: false}} = LedStreamStore.fetch_settings(ctx.store)
      refute_received {:espex_state_update, _}
    end

    test "a Store that isn't running: unavailable, and commands don't crash", ctx do
      missing = :"ep_switch_no_store_#{System.unique_integer([:positive])}"
      pid = start_provider(ctx, sources: store_sources(missing))

      assert %Proto.SwitchStateResponse{missing_state: true} =
               find(GenServer.call(pid, :initial_states))

      switch(pid, true)
      assert Process.alive?(pid)
      refute_received {:espex_state_update, _}
    end

    # Fires the armed LED stream retry now; returns its delay.
    defp fire_led_retry(pid) do
      %{led_retry: {token, delay}} = :sys.get_state(pid)
      send(pid, {:led_stream_retry, token})
      _ = :sys.get_state(pid)
      delay
    end

    test "a Store not up yet at boot is read again, backing off, until it answers", ctx do
      store = :"ep_switch_late_store_#{System.unique_integer([:positive])}"
      pid = start_provider(ctx, sources: store_sources(store))

      assert %Proto.SwitchStateResponse{missing_state: true} =
               find(GenServer.call(pid, :initial_states))

      assert fire_led_retry(pid) == 1_000
      assert fire_led_retry(pid) == 2_000
      refute_received {:espex_state_update, _}

      start_supervised!(
        {LedStreamStore,
         name: store,
         table: store,
         dets_path: Path.join(ctx.tmp_dir, "late.dets"),
         pubsub: ctx.pubsub},
        id: :late
      )

      assert fire_led_retry(pid) == 4_000

      assert_received {:espex_state_update,
                       %Proto.SwitchStateResponse{state: false, missing_state: false}}

      assert %{led_retry: nil} = :sys.get_state(pid)
    end

    test "the retry backs off to at most 30 s", ctx do
      missing = :"ep_switch_no_store_#{System.unique_integer([:positive])}"
      pid = start_provider(ctx, sources: store_sources(missing))
      delays = for _ <- 1..8, do: fire_led_retry(pid)
      assert delays == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000, 30_000]
    end

    test "a Store that goes down: the switch turns unavailable, then back", ctx do
      pid = start_provider(ctx)
      stop_supervised!(:led)

      assert %{@object_id => nil} = GenServer.call(pid, :poll_now)
      assert_received {:espex_state_update, %Proto.SwitchStateResponse{missing_state: true}}

      switch(pid, true)
      assert Process.alive?(pid)

      # Back: the retry reads it again, with no write to announce it.
      start_supervised!(ctx.store_spec)
      fire_led_retry(pid)

      assert_received {:espex_state_update,
                       %Proto.SwitchStateResponse{state: false, missing_state: false}}
    end
  end
end
