defmodule UniversalProxy.ESPHome.EntityProviderTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.ESPHome.EntityProvider, as: EP
  alias Espex.Proto

  # All BT-gated object_ids, for asserting the gating boundary.
  @bt_object_ids ~w(ble_devices_15m ble_ads_per_sec gatt_connections bluetooth_powered
                     led_stream_receiver)

  defp sample_sources(overrides \\ %{}) do
    Map.merge(
      %{
        metrics: fn ->
          %{
            cpu_temp_c: 47.2,
            mem_used_pct: 31,
            load1: 0.42,
            data_used_pct: 12,
            boot_time_unix: 1_700_000_000
          }
        end,
        wifi: fn -> nil end,
        network_type: fn -> :ethernet end,
        firmware: fn -> %{version: "1.2.3", target: "rpi3"} end,
        ip: fn -> "192.168.1.50" end,
        clients_count: fn -> 2 end,
        audio: fn -> [] end,
        storage: fn -> %{drives: [], mount: nil, share: :off, capacity: nil} end,
        bt_stats: fn -> %{devices_15min: 7, ads_per_s: 5, connections: %{used: 1, limit: 4}} end,
        adapters: fn -> [%{powered: true}] end,
        fw_update: fn -> {:ok, idle_fw_state()} end,
        fw_version: fn -> "1.2.3" end,
        fw_repo: fn -> "bbangert/universal_proxy" end,
        fw_check: fn -> :ok end,
        fw_install: fn -> :ok end,
        fw_alive: fn -> true end,
        led_stream_settings: fn -> {:ok, %{enabled?: false}} end,
        led_stream_set_enabled: fn _on? -> :ok end,
        # Run supervised work inline so tests observe it deterministically.
        task_runner: fn fun -> fun.() end
      },
      overrides
    )
  end

  defp idle_fw_state(overrides \\ %{}) do
    Map.merge(
      %{phase: :idle, pct: nil, message: nil, last_error: nil, last_release: nil},
      overrides
    )
  end

  defp release(overrides \\ %{}) do
    Map.merge(
      %{
        name: "0.9.1",
        tag_name: "0.9.1",
        body: "notes",
        assets: [],
        etag: nil,
        published_at: nil
      },
      overrides
    )
  end

  defp mounted_storage(overrides \\ %{}) do
    Map.merge(
      %{
        drives: [%{key: "usb-1"}],
        mount: "/run/usb-backup",
        share: :running,
        capacity: %{
          total_bytes: 128_000_000_000,
          used_bytes: 53_760_000_000,
          free_bytes: 73_900_000_000,
          used_pct: 42
        }
      },
      overrides
    )
  end

  describe "advertisements/2 (BT gating)" do
    test "includes BT entities when supported" do
      ads = EP.advertisements(all_specs(), true)
      object_ids = Enum.map(ads, & &1.object_id)
      assert Enum.all?(@bt_object_ids, &(&1 in object_ids))
      assert length(ads) == 25
    end

    test "excludes BT entities when unsupported" do
      ads = EP.advertisements(all_specs(), false)
      object_ids = Enum.map(ads, & &1.object_id)
      refute Enum.any?(@bt_object_ids, &(&1 in object_ids))
      assert length(ads) == 20
    end

    test "USB storage entities are advertised regardless of BT support" do
      for supported? <- [true, false] do
        object_ids = Enum.map(EP.advertisements(all_specs(), supported?), & &1.object_id)

        assert "usb_storage_free" in object_ids
        assert "usb_storage_used" in object_ids
        assert "usb_storage_share" in object_ids
      end
    end
  end

  describe "advertisements/2 (struct + flags)" do
    test "factory_reset is a config button, disabled by default" do
      ad = find_ad("factory_reset")
      assert %Proto.ListEntitiesButtonResponse{} = ad
      assert ad.entity_category == :ENTITY_CATEGORY_CONFIG
      assert ad.disabled_by_default == true
      assert ad.key == EP.key_for("factory_reset")
    end

    test "reboot is a config button, enabled" do
      ad = find_ad("reboot")
      assert %Proto.ListEntitiesButtonResponse{} = ad
      assert ad.entity_category == :ENTITY_CATEGORY_CONFIG
      assert ad.disabled_by_default == false
    end

    test "cpu_temperature is a diagnostic measurement sensor" do
      ad = find_ad("cpu_temperature")
      assert %Proto.ListEntitiesSensorResponse{} = ad
      assert ad.device_class == "temperature"
      assert ad.unit_of_measurement == "°C"
      assert ad.accuracy_decimals == 1
      assert ad.state_class == :STATE_CLASS_MEASUREMENT
      assert ad.entity_category == :ENTITY_CATEGORY_DIAGNOSTIC
    end

    test "uptime is a timestamp sensor with no measurement state class" do
      ad = find_ad("uptime")
      assert ad.device_class == "timestamp"
      assert ad.state_class == :STATE_CLASS_NONE
    end

    test "firmware_version is a text sensor" do
      assert %Proto.ListEntitiesTextSensorResponse{} = find_ad("firmware_version")
    end

    test "audio_streaming is a binary sensor" do
      ad = find_ad("audio_streaming")
      assert %Proto.ListEntitiesBinarySensorResponse{} = ad
      assert ad.device_class == "running"
    end

    test "usb_storage_free is a data_size sensor in GB with 1 decimal" do
      ad = find_ad("usb_storage_free")
      assert %Proto.ListEntitiesSensorResponse{} = ad
      assert ad.device_class == "data_size"
      assert ad.unit_of_measurement == "GB"
      assert ad.accuracy_decimals == 1
    end

    test "usb_storage_used is a percent sensor with 0 decimals" do
      ad = find_ad("usb_storage_used")
      assert %Proto.ListEntitiesSensorResponse{} = ad
      assert ad.unit_of_measurement == "%"
      assert ad.accuracy_decimals == 0
    end

    test "usb_storage_share is a running binary sensor" do
      ad = find_ad("usb_storage_share")
      assert %Proto.ListEntitiesBinarySensorResponse{} = ad
      assert ad.device_class == "running"
    end

    test "usb_storage_* entities don't collide with data_storage_used" do
      ids = all_specs() |> Enum.map(& &1.object_id)

      assert "data_storage_used" in ids
      assert "usb_storage_free" in ids
      assert "usb_storage_used" in ids
      assert Enum.uniq(ids) == ids
      assert EP.key_for("data_storage_used") != EP.key_for("usb_storage_used")
    end
  end

  describe "read_values/2" do
    test "maps metrics, firmware, network, and counts" do
      v = EP.read_values(sample_sources(), false)
      assert v["cpu_temperature"] == 47.2
      assert v["memory_used"] == 31
      assert v["load_1min"] == 0.42
      assert v["uptime"] == 1_700_000_000
      assert v["api_clients"] == 2
      assert v["firmware_version"] == "1.2.3"
      assert v["board_target"] == "rpi3"
      assert v["network_type"] == "Ethernet"
      assert v["ip_address"] == "192.168.1.50"
    end

    test "wifi values are nil when not associated" do
      v = EP.read_values(sample_sources(), false)
      assert v["wifi_signal"] == nil
      assert v["wifi_ssid"] == nil
    end

    test "wifi values populated when associated" do
      sources = sample_sources(%{wifi: fn -> %{ssid: "HomeNet", rssi_dbm: -57} end})
      v = EP.read_values(sources, false)
      assert v["wifi_signal"] == -57
      assert v["wifi_ssid"] == "HomeNet"
    end

    test "BT values present only when supported" do
      assert Map.has_key?(EP.read_values(sample_sources(), true), "ble_devices_15m")
      refute Map.has_key?(EP.read_values(sample_sources(), false), "ble_devices_15m")
    end

    test "BT values read from stats and adapters when supported" do
      v = EP.read_values(sample_sources(), true)
      assert v["ble_devices_15m"] == 7
      assert v["ble_ads_per_sec"] == 5
      assert v["gatt_connections"] == 1
      assert v["bluetooth_powered"] == true
    end

    test "the Tuya mesh radio never counts as a powered proxy adapter" do
      adapters = [
        %{address: "AA:BB:CC:DD:EE:FF", powered: true},
        %{address: "11:22:33:44:55:66", powered: false}
      ]

      assert EP.without_mesh_adapter(adapters, nil) == adapters

      only_mesh_powered = EP.without_mesh_adapter(adapters, "AA:BB:CC:DD:EE:FF")
      assert only_mesh_powered == [%{address: "11:22:33:44:55:66", powered: false}]

      v = EP.read_values(sample_sources(%{adapters: fn -> only_mesh_powered end}), true)
      assert v["bluetooth_powered"] == false
    end

    test "audio counts active outputs and streaming flag" do
      audio = fn ->
        [
          %{connection: :connected, stream: %{codec: "flac"}},
          %{connection: :disconnected, stream: nil},
          %{connection: :connected, stream: nil}
        ]
      end

      v = EP.read_values(sample_sources(%{audio: audio}), false)
      assert v["audio_outputs_active"] == 2
      assert v["audio_streaming"] == true
    end

    test "a crashing source degrades to a fallback, not a crash" do
      sources = sample_sources(%{metrics: fn -> raise "boom" end, ip: fn -> exit(:dead) end})
      v = EP.read_values(sources, false)
      assert v["cpu_temperature"] == nil
      assert v["ip_address"] == nil
      # other sources still read
      assert v["firmware_version"] == "1.2.3"
    end

    test "USB storage values are nil/false with no drive mounted (default state)" do
      v = EP.read_values(sample_sources(), false)
      assert v["usb_storage_free"] == nil
      assert v["usb_storage_used"] == nil
      assert v["usb_storage_share"] == false
    end

    test "USB storage values are read from a mounted drive's capacity" do
      sources = sample_sources(%{storage: fn -> mounted_storage() end})
      v = EP.read_values(sources, false)
      assert v["usb_storage_free"] == 73.9
      assert v["usb_storage_used"] == 42
      assert v["usb_storage_share"] == true
    end

    test "USB storage share is false while off even if a drive is mounted" do
      sources =
        sample_sources(%{storage: fn -> mounted_storage(%{share: :off}) end})

      v = EP.read_values(sources, false)
      assert v["usb_storage_share"] == false
    end

    test "USB storage entities are present regardless of BT support" do
      assert Map.has_key?(EP.read_values(sample_sources(), true), "usb_storage_free")
      assert Map.has_key?(EP.read_values(sample_sources(), false), "usb_storage_free")
    end
  end

  describe "state_responses/3 (missing_state)" do
    test "nil numeric/text values are flagged missing" do
      responses = EP.state_responses(all_specs(), EP.read_values(sample_sources(), false), false)
      wifi_signal = find_state(responses, "wifi_signal")
      assert %Proto.SensorStateResponse{} = wifi_signal
      assert wifi_signal.missing_state == true

      wifi_ssid = find_state(responses, "wifi_ssid")
      assert %Proto.TextSensorStateResponse{} = wifi_ssid
      assert wifi_ssid.missing_state == true
    end

    test "present values are not missing and coerce ints to float" do
      responses = EP.state_responses(all_specs(), EP.read_values(sample_sources(), false), false)
      mem = find_state(responses, "memory_used")
      assert mem.state == 31.0
      assert mem.missing_state == false
    end

    test "buttons produce no state response" do
      responses = EP.state_responses(all_specs(), EP.read_values(sample_sources(), false), false)
      refute Enum.any?(responses, &(&1.key == EP.key_for("factory_reset")))
      refute Enum.any?(responses, &(&1.key == EP.key_for("reboot")))
    end

    test "USB storage sensors are missing_state with no drive mounted" do
      responses = EP.state_responses(all_specs(), EP.read_values(sample_sources(), false), false)

      free = find_state(responses, "usb_storage_free")
      assert %Proto.SensorStateResponse{} = free
      assert free.missing_state == true

      used = find_state(responses, "usb_storage_used")
      assert %Proto.SensorStateResponse{} = used
      assert used.missing_state == true

      # The binary sensor always has a real value — false when off/no drive,
      # never missing.
      share = find_state(responses, "usb_storage_share")
      assert %Proto.BinarySensorStateResponse{} = share
      assert share.missing_state == false
      assert share.state == false
    end

    test "USB storage sensors carry real values from a mounted drive" do
      sources = sample_sources(%{storage: fn -> mounted_storage() end})
      values = EP.read_values(sources, false)
      responses = EP.state_responses(all_specs(), values, false)

      free = find_state(responses, "usb_storage_free")
      assert free.missing_state == false
      assert free.state == 73.9

      used = find_state(responses, "usb_storage_used")
      assert used.missing_state == false
      assert used.state == 42.0

      share = find_state(responses, "usb_storage_share")
      assert share.missing_state == false
      assert share.state == true
    end
  end

  describe "firmware update entity" do
    test "advertises as an update entity with the firmware device class" do
      ad = find_ad("firmware_update")
      assert %Proto.ListEntitiesUpdateResponse{} = ad
      assert ad.device_class == "firmware"
      assert ad.entity_category == :ENTITY_CATEGORY_CONFIG
      assert ad.key == EP.key_for("firmware_update")
    end

    test "latest_version falls back to current so no update shows before a check" do
      v = EP.update_value(idle_fw_state(), "1.2.3", "o/r")
      assert v.current_version == "1.2.3"
      assert v.latest_version == "1.2.3"
      assert v.release_url == ""
      refute v.in_progress
    end

    test "a cached release surfaces version, notes and a constructed URL" do
      v =
        EP.update_value(
          idle_fw_state(%{last_release: release()}),
          "0.9.0",
          "bbangert/universal_proxy"
        )

      assert v.current_version == "0.9.0"
      assert v.latest_version == "0.9.1"
      assert v.title == "0.9.1"
      assert v.release_summary == "notes"
      assert v.release_url == "https://github.com/bbangert/universal_proxy/releases/tag/0.9.1"
    end

    test "install phases drive in_progress and the progress bar" do
      v = EP.update_value(idle_fw_state(%{phase: :installing, pct: 42}), "0.9.0", "o/r")
      assert v.in_progress
      assert v.has_progress
      assert v.progress == 42.0

      # downloading counts too, but a nil pct means "no determinate progress"
      v2 = EP.update_value(idle_fw_state(%{phase: :downloading, pct: nil}), "0.9.0", "o/r")
      assert v2.in_progress
      refute v2.has_progress
    end

    test "release notes are capped so progress pushes stay small" do
      body = String.duplicate("x", 5_000)
      v = EP.update_value(idle_fw_state(%{last_release: release(%{body: body})}), "0.9.0", "o/r")
      assert String.length(v.release_summary) == 1_500
    end

    test "an unavailable updater renders as missing_state, not a bogus version" do
      assert EP.update_value(nil, "1.2.3", "o/r") == nil

      responses =
        EP.state_responses(all_specs(), %{"firmware_update" => nil}, false)

      state = find_state(responses, "firmware_update")
      assert %Proto.UpdateStateResponse{} = state
      assert state.missing_state == true
    end

    test "an unavailable updater reports missing, not a phantom up-to-date" do
      sources = sample_sources(%{fw_update: fn -> {:error, :unavailable} end})
      assert EP.read_values(sources, false)["firmware_update"] == nil
    end

    test "state response carries the update fields" do
      values =
        EP.read_values(
          sample_sources(%{
            fw_update: fn -> {:ok, idle_fw_state(%{last_release: release()})} end
          }),
          false
        )

      responses = EP.state_responses(all_specs(), values, false)
      state = find_state(responses, "firmware_update")

      assert %Proto.UpdateStateResponse{} = state
      assert state.missing_state == false
      assert state.current_version == "1.2.3"
      assert state.latest_version == "0.9.1"
      assert state.release_url =~ "releases/tag/0.9.1"
    end
  end

  describe "privileged commands on an unencrypted connection" do
    setup do
      start_supervised!({Registry, keys: :duplicate, name: :"ep_reg_#{System.unique_integer()}"})
      :ok
    end

    test "firmware_update, factory_reset and reboot are identified as privileged" do
      for object_id <- ~w(firmware_update factory_reset reboot) do
        cmd = %Proto.ButtonCommandRequest{key: EP.key_for(object_id)}
        assert EP.privileged_object_id(cmd) == object_id
      end
    end

    test "diagnostic entities are not privileged" do
      # A sensor key isn't a command target, but the guard must not
      # over-reach onto anything that merely shares the message shape.
      cmd = %Proto.ButtonCommandRequest{key: EP.key_for("cpu_temperature")}
      assert EP.privileged_object_id(cmd) == nil
      assert EP.privileged_object_id(%{no_key: true}) == nil
    end

    test "a privileged command from an unencrypted client is refused, not run" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          cmd = %Proto.UpdateCommandRequest{
            key: EP.key_for("firmware_update"),
            command: :UPDATE_COMMAND_UPDATE
          }

          assert EP.handle_command(cmd, %{encrypted?: false}) == :ok
        end)

      assert log =~ "refusing firmware_update command from an unencrypted client"
    end

    test "an encrypted client is not refused" do
      # Routed through to the GenServer (unregistered here, so the cast is
      # a no-op) — the point is that it is NOT short-circuited or logged.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          cmd = %Proto.ButtonCommandRequest{key: EP.key_for("reboot")}
          EP.handle_command(cmd, %{encrypted?: true})
        end)

      refute log =~ "refusing"
    end

    # Deliberate, not an oversight: the gate is per-entity, so the update
    # entity's CHECK is refused along with UPDATE. CHECK reaches
    # FirmwareUpdate.check/0, which hits GitHub with no debounce — leaving
    # it open would let an unauthenticated client drive the API into its
    # secondary rate limits. Pinned here so it isn't "fixed" by accident.
    test "update CHECK is refused too, not just UPDATE" do
      for cmd <- [:UPDATE_COMMAND_UPDATE, :UPDATE_COMMAND_CHECK] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            req = %Proto.UpdateCommandRequest{key: EP.key_for("firmware_update"), command: cmd}
            assert EP.handle_command(req, %{encrypted?: false}) == :ok
          end)

        assert log =~ "refusing firmware_update command from an unencrypted client"
      end
    end

    test "a non-privileged command is allowed even unencrypted" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          cmd = %Proto.ButtonCommandRequest{key: EP.key_for("cpu_temperature")}
          EP.handle_command(cmd, %{encrypted?: false})
        end)

      refute log =~ "refusing"
    end
  end

  describe "poll during an install" do
    test "carries the cached value instead of re-reading the blocked updater" do
      reads = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :poll_reads))

      sources =
        sample_sources(%{
          fw_update: fn ->
            Agent.update(reads, &(&1 + 1))
            {:ok, idle_fw_state()}
          end,
          fw_alive: fn -> true end
        })

      installing = %{
        current_version: "0.9.0",
        latest_version: "0.9.1",
        title: "0.9.1",
        release_summary: "notes",
        release_url: "https://example/releases/tag/0.9.1",
        in_progress: true,
        has_progress: true,
        progress: 42.0
      }

      v = EP.read_values(sources, false, %{"firmware_update" => installing})

      # Untouched: the 30 s tick must not clobber live progress or the
      # release metadata the progress events maintain.
      assert v["firmware_update"] == installing
      assert Agent.get(reads, & &1) == 0
    end

    test "resumes reading once the install is no longer in progress" do
      reads = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :poll_reads2))

      sources =
        sample_sources(%{
          fw_update: fn ->
            Agent.update(reads, &(&1 + 1))
            {:ok, idle_fw_state()}
          end
        })

      idle = %{in_progress: false, progress: 0.0}
      v = EP.read_values(sources, false, %{"firmware_update" => idle})

      assert Agent.get(reads, & &1) == 1
      refute v["firmware_update"] == idle
    end

    test "a dead updater is not pinned to a stale in-progress value" do
      sources =
        sample_sources(%{
          fw_update: fn -> {:error, :unavailable} end,
          fw_alive: fn -> false end
        })

      stale = %{in_progress: true, progress: 42.0}
      v = EP.read_values(sources, false, %{"firmware_update" => stale})

      assert v["firmware_update"] == nil
    end
  end

  describe "changed/2 (diff)" do
    test "returns only keys whose value differs" do
      last = %{"a" => 1, "b" => 2, "c" => nil}
      current = %{"a" => 1, "b" => 3, "c" => 5}
      assert Enum.sort(EP.changed(last, current)) == [{"b", 3}, {"c", 5}]
    end

    test "a value first seen counts as changed" do
      assert EP.changed(%{}, %{"a" => 1}) == [{"a", 1}]
    end

    test "no change yields an empty list" do
      assert EP.changed(%{"a" => 1}, %{"a" => 1}) == []
    end
  end

  describe "handle_command routing" do
    test "known button keys route without crashing (host no-ops)" do
      state = %{keys: key_lookup(), server: nil}

      for object_id <- ~w(factory_reset reboot) do
        cmd = %Proto.ButtonCommandRequest{key: EP.key_for(object_id)}
        assert {:noreply, ^state} = EP.handle_cast({:command, cmd}, state)
      end
    end

    test "unknown button key is ignored" do
      state = %{keys: key_lookup(), server: nil}
      cmd = %Proto.ButtonCommandRequest{key: 999_999}
      assert {:noreply, ^state} = EP.handle_cast({:command, cmd}, state)
    end

    test "non-button commands are ignored" do
      state = %{keys: key_lookup(), server: nil}
      assert {:noreply, ^state} = EP.handle_cast({:command, %{some: :thing}}, state)
    end

    # Asserting a branch-specific effect, not just {:noreply, state} — the
    # catch-all returns that too, so a shape-only assertion would still pass
    # with either mapping deleted.
    test "UPDATE routes to install and CHECK routes to check" do
      state = command_state(self())
      key = EP.key_for("firmware_update")

      assert {:noreply, ^state} =
               EP.handle_cast(
                 {:command,
                  %Proto.UpdateCommandRequest{key: key, command: :UPDATE_COMMAND_UPDATE}},
                 state
               )

      assert_receive :install_called
      refute_receive :check_called, 50

      assert {:noreply, ^state} =
               EP.handle_cast(
                 {:command,
                  %Proto.UpdateCommandRequest{key: key, command: :UPDATE_COMMAND_CHECK}},
                 state
               )

      assert_receive :check_called
      refute_receive :install_called, 50
    end

    test "an update command for an unknown key runs neither" do
      state = command_state(self())
      req = %Proto.UpdateCommandRequest{key: 999_999, command: :UPDATE_COMMAND_UPDATE}

      assert {:noreply, ^state} = EP.handle_cast({:command, req}, state)
      refute_receive :install_called, 50
      refute_receive :check_called, 50
    end

    test "an unknown update command value runs neither" do
      state = command_state(self())
      key = EP.key_for("firmware_update")
      req = %Proto.UpdateCommandRequest{key: key, command: :UPDATE_COMMAND_NONE}

      assert {:noreply, ^state} = EP.handle_cast({:command, req}, state)
      refute_receive :install_called, 50
      refute_receive :check_called, 50
    end
  end

  describe "poll loop diff-push (integration)" do
    test "first poll pushes every stateful value; an unchanged second poll pushes nothing" do
      server = :"ep_test_#{System.unique_integer([:positive])}"
      registry = Module.concat(server, "Registry")
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, :subscribers, nil)

      name = :"ep_proc_#{System.unique_integer([:positive])}"

      pid =
        start_supervised!(
          {EP,
           name: name,
           server: server,
           poll: false,
           supported?: false,
           sources: Map.to_list(sample_sources())}
        )

      # First poll: empty `last` → every stateful (non-button) value pushed.
      GenServer.call(pid, :poll_now)
      assert drain_pushes() == 18

      # Identical second poll: nothing changed → no pushes.
      GenServer.call(pid, :poll_now)
      assert drain_pushes() == 0
    end

    test "a drive appearing between ticks pushes only the changed USB storage entities" do
      server = :"ep_test_#{System.unique_integer([:positive])}"
      registry = Module.concat(server, "Registry")
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, :subscribers, nil)

      {:ok, storage_agent} =
        start_supervised({Agent, fn -> %{drives: [], mount: nil, share: :off, capacity: nil} end})

      storage = fn -> Agent.get(storage_agent, & &1) end

      name = :"ep_proc_#{System.unique_integer([:positive])}"

      pid =
        start_supervised!(
          {EP,
           name: name,
           server: server,
           poll: false,
           supported?: false,
           sources: Map.to_list(sample_sources(%{storage: storage}))}
        )

      GenServer.call(pid, :poll_now)
      _ = drain_pushes()

      Agent.update(storage_agent, fn _ -> mounted_storage() end)
      GenServer.call(pid, :poll_now)

      pushed = drain_all_pushes()
      pushed_keys = Enum.map(pushed, & &1.key)

      assert EP.key_for("usb_storage_free") in pushed_keys
      assert EP.key_for("usb_storage_used") in pushed_keys
      assert EP.key_for("usb_storage_share") in pushed_keys

      free = Enum.find(pushed, &(&1.key == EP.key_for("usb_storage_free")))
      assert free.state == 73.9
      assert free.missing_state == false

      share = Enum.find(pushed, &(&1.key == EP.key_for("usb_storage_share")))
      assert share.state == true
    end

    test "startup seed populates last WITHOUT pushing (no Espex registry → no crash)" do
      # poll: true triggers handle_continue. Deliberately do NOT start the
      # Espex registry: if the seed pushed, push_state would raise and crash
      # the provider. It must seed `last` quietly instead. Regression for the
      # boot-time `unknown registry: Espex.Server.Registry` crash.
      name = :"ep_seed_#{System.unique_integer([:positive])}"

      pid =
        start_supervised!(
          {EP,
           name: name,
           server: :"ep_seed_noreg_#{System.unique_integer([:positive])}",
           poll: true,
           tick_ms: 60_000,
           supported?: false,
           sources: Map.to_list(sample_sources())}
        )

      # Give handle_continue a moment to run, then prove it's alive + seeded.
      _ = :sys.get_state(pid)
      assert Process.alive?(pid)
      assert :sys.get_state(pid).last["cpu_temperature"] == 47.2
    end

    test "the :poll timer reschedules itself (poll: true)" do
      server = :"ep_sched_#{System.unique_integer([:positive])}"
      registry = Module.concat(server, "Registry")
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, :subscribers, nil)

      # A source whose value changes every read, so every tick produces a push.
      {:ok, counter} = start_supervised({Agent, fn -> 0 end})

      metrics = fn ->
        n = Agent.get_and_update(counter, &{&1, &1 + 1})

        %{
          cpu_temp_c: n * 1.0,
          mem_used_pct: nil,
          load1: nil,
          data_used_pct: nil,
          boot_time_unix: 1
        }
      end

      sources = sample_sources(%{metrics: metrics})
      name = :"ep_sched_proc_#{System.unique_integer([:positive])}"

      start_supervised!(
        {EP,
         name: name,
         server: server,
         poll: true,
         tick_ms: 30,
         supported?: false,
         sources: Map.to_list(sources)}
      )

      # Startup seed (handle_continue) produces the first batch of pushes.
      assert_receive {:espex_state_update, _}, 300

      # Clear the mailbox, then confirm a *later* push arrives — only
      # possible if the :poll timer rescheduled itself after the tick.
      flush_mailbox()
      assert_receive {:espex_state_update, _}, 300
    end
  end

  defp flush_mailbox do
    receive do
      _ -> flush_mailbox()
    after
      0 -> :ok
    end
  end

  # Counting pushes is safe with a 50 ms timeout because GenServer.call(:poll_now)
  # is synchronous: it returns only after do_poll/1 has sent every push_state
  # message, so the mailbox is already populated by the time we drain.
  describe "firmware progress push (integration)" do
    test "a progress event pushes only the update entity, and only when it changed" do
      server = :"ep_test_#{System.unique_integer([:positive])}"
      registry = Module.concat(server, "Registry")
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, :subscribers, nil)

      # Counts reads of the updater so we can prove the mid-flash path
      # never touches it (it blocks its whole loop during a real flash).
      reads = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :reads))

      fw_update = fn ->
        Agent.update(reads, &(&1 + 1))
        {:ok, idle_fw_state(%{last_release: release()})}
      end

      # A source that DOES change per tick, so a regression back to a full
      # re-poll would push extra entities instead of the update alone.
      counter = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :counter))
      clients = fn -> Agent.get_and_update(counter, &{&1, &1 + 1}) end

      pid =
        start_supervised!(
          {EP,
           name: :"ep_proc_#{System.unique_integer([:positive])}",
           server: server,
           poll: false,
           subscribe: false,
           supported?: false,
           sources: Map.to_list(sample_sources(%{fw_update: fw_update, clients_count: clients}))}
        )

      # Seed `last` so the first progress event diffs against a real value.
      GenServer.call(pid, :poll_now)
      _ = drain_pushes()
      seeded_reads = Agent.get(reads, & &1)

      # Install starts → exactly one push, and it is the update entity only.
      send(pid, {:fw_update_progress, %{phase: :installing, pct: 10}})
      _ = :sys.get_state(pid)

      assert_receive {:espex_state_update, %Proto.UpdateStateResponse{} = pushed}
      assert pushed.key == EP.key_for("firmware_update")
      assert pushed.in_progress
      assert pushed.progress == 10.0
      # api_clients changes every read, so any full re-poll would show up here.
      assert drain_pushes() == 0

      # The whole point: mid-flash we merge the payload rather than calling
      # into the blocked updater.
      assert Agent.get(reads, & &1) == seeded_reads

      # Progress advances from the payload alone.
      send(pid, {:fw_update_progress, %{phase: :installing, pct: 55}})
      _ = :sys.get_state(pid)
      assert_receive {:espex_state_update, %Proto.UpdateStateResponse{progress: 55.0}}
      assert Agent.get(reads, & &1) == seeded_reads

      # Returning to idle DOES re-read, so a freshly fetched release shows up.
      send(pid, {:fw_update_progress, %{phase: :idle}})
      _ = :sys.get_state(pid)
      assert Agent.get(reads, & &1) > seeded_reads
    end
  end

  defp drain_pushes(count \\ 0) do
    receive do
      {:espex_state_update, _struct} -> drain_pushes(count + 1)
    after
      50 -> count
    end
  end

  defp drain_all_pushes(acc \\ []) do
    receive do
      {:espex_state_update, struct} -> drain_all_pushes([struct | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────

  defp all_specs, do: EP.specs()

  defp key_lookup, do: Map.new(all_specs(), &{EP.key_for(&1.object_id), &1.object_id})

  defp find_ad(object_id) do
    all_specs() |> EP.advertisements(true) |> Enum.find(&(&1.object_id == object_id))
  end

  defp find_state(responses, object_id) do
    Enum.find(responses, &(&1.key == EP.key_for(object_id)))
  end

  # Minimal handle_cast state whose command funs report which branch ran.
  defp command_state(test_pid) do
    %{
      keys: key_lookup(),
      server: nil,
      sources: %{
        fw_check: fn ->
          send(test_pid, :check_called)
          :ok
        end,
        fw_install: fn ->
          send(test_pid, :install_called)
          :ok
        end,
        task_runner: fn fun -> fun.() end
      }
    }
  end
end
