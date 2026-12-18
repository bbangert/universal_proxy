defmodule UniversalProxy.Audio.StoreTest do
  # async: false because DETS table names must be atoms; reusing a single
  # constant atom across tests prevents per-test atom-table growth. The
  # GenServer itself is unnamed (name: nil) so multiple tests can run
  # against the same atom table sequentially without clashing.
  use ExUnit.Case, async: false

  alias UniversalProxy.Audio.Store

  @table :audio_store_test
  @key {"bcm2835 Headphones", nil, nil}
  @usb_key {"Audio Gadget", 0x1D6B, 0x0104}

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "audio_store_test_#{System.unique_integer([:positive])}.dets"
      )

    on_exit(fn -> File.rm(path) end)

    pid = start_supervised!({Store, name: nil, table: @table, dets_path: path})

    {:ok, server: pid, dets_path: path}
  end

  describe "save_config/3 defaults" do
    test "names the Pi's KMS HDMI card \"HDMI\" instead of its driver name", %{server: server} do
      :ok = Store.save_config(server, {"vc4-hdmi", nil, nil}, %{})
      assert {:ok, %{friendly_name: "HDMI"}} = Store.get_config(server, {"vc4-hdmi", nil, nil})

      :ok = Store.save_config(server, {"vc4-hdmi-1", nil, nil}, %{})

      assert {:ok, %{friendly_name: "HDMI 1"}} =
               Store.get_config(server, {"vc4-hdmi-1", nil, nil})

      # Anything that isn't a bare port number keeps the raw card name.
      assert Store.default_friendly_name("vc4-hdmi-x") == "vc4-hdmi-x"
      assert Store.default_friendly_name("bcm2835 Headphones") == "bcm2835 Headphones"
    end

    test "hdmi?/1 and hdmi_port/1 recognise the KMS HDMI cards only" do
      assert Store.hdmi_port({"vc4-hdmi", nil, nil}) == 0
      assert Store.hdmi_port("vc4-hdmi-0") == 0
      assert Store.hdmi_port("vc4-hdmi-1") == 1
      assert Store.hdmi?({"vc4-hdmi-1", nil, nil})

      for other <- ["vc4-hdmi-x", "vc4-hdmi-", "bcm2835 Headphones", "USB Audio"] do
        assert Store.hdmi_port(other) == nil
        refute Store.hdmi?({other, nil, nil})
      end
    end

    test "a persisted friendly_name wins over the HDMI default", %{server: server} do
      key = {"vc4-hdmi", nil, nil}
      :ok = Store.save_config(server, key, %{friendly_name: "Living room AVR"})
      :ok = Store.save_config(server, key, %{})
      assert {:ok, %{friendly_name: "Living room AVR"}} = Store.get_config(server, key)
    end

    test "applies defaults on first save with an empty params map", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      {:ok, cfg} = Store.get_config(server, @key)

      assert cfg.friendly_name == "bcm2835 Headphones"
      assert cfg.enabled == true
      assert cfg.volume == 50
      assert cfg.muted == false
      assert cfg.static_delay_ms == 0
      # client_id is a hex-encoded 16-byte random — 32 lowercase hex chars
      assert is_binary(cfg.client_id)
      assert String.match?(cfg.client_id, ~r/^[0-9a-f]{32}$/)
    end

    test "cec_auto_wake is unset until saved, then kept as a boolean", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      assert {:ok, %{cec_auto_wake: nil}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_auto_wake: false})
      :ok = Store.save_config(server, @key, %{volume: 10})
      assert {:ok, %{cec_auto_wake: false}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{"cec_auto_wake" => "yes"})
      assert {:ok, %{cec_auto_wake: nil}} = Store.get_config(server, @key)
    end

    test "cec_volume is unset until saved, then kept as a boolean", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      assert {:ok, %{cec_volume: nil}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_volume: false})
      :ok = Store.save_config(server, @key, %{volume: 10})
      assert {:ok, %{cec_volume: false}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_volume: nil})
      assert {:ok, %{cec_volume: nil}} = Store.get_config(server, @key)
    end

    test "cec_volume_max is nil (no cap) or clamped to 1..100", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      assert {:ok, %{cec_volume_max: nil}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_volume_max: 60})
      :ok = Store.save_config(server, @key, %{volume: 10})
      assert {:ok, %{cec_volume_max: 60}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_volume_max: 250})
      assert {:ok, %{cec_volume_max: 100}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_volume_max: 0})
      assert {:ok, %{cec_volume_max: 1}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_volume_max: "50"})
      assert {:ok, %{cec_volume_max: nil}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{cec_volume_max: 40})
      :ok = Store.save_config(server, @key, %{cec_volume_max: nil})
      assert {:ok, %{cec_volume_max: nil}} = Store.get_config(server, @key)
    end

    test "display_mode keeps a TV display mode option, nil otherwise", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      assert {:ok, %{display_mode: nil}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{display_mode: "Off"})
      :ok = Store.save_config(server, @key, %{volume: 10})
      assert {:ok, %{display_mode: "Off"}} = Store.get_config(server, @key)

      for bad <- ["off", :off, "Bogus", 3] do
        :ok = Store.save_config(server, @key, %{display_mode: bad})
        assert {:ok, %{display_mode: nil}} = Store.get_config(server, @key)
      end

      :ok = Store.save_config(server, @key, %{"display_mode" => "Party QR"})
      assert {:ok, %{display_mode: "Party QR"}} = Store.get_config(server, @key)
    end

    test "display_mode refuses \"MilkDrop\" while MilkDrop is disabled", %{server: server} do
      refute UniversalProxy.MilkDrop.enabled?()
      :ok = Store.save_config(server, @key, %{display_mode: "MilkDrop"})
      assert {:ok, %{display_mode: nil}} = Store.get_config(server, @key)
    end

    test "round-trips and clamps static_delay_ms (0..5000)", %{server: server} do
      :ok = Store.save_config(server, @key, %{static_delay_ms: 250})
      assert {:ok, %{static_delay_ms: 250}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{static_delay_ms: 9999})
      assert {:ok, %{static_delay_ms: 5000}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{static_delay_ms: -5})
      assert {:ok, %{static_delay_ms: 0}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{static_delay_ms: "nope"})
      assert {:ok, %{static_delay_ms: 0}} = Store.get_config(server, @key)
    end

    test "preserves a caller-supplied friendly_name + volume + muted", %{server: server} do
      :ok =
        Store.save_config(server, @key, %{
          friendly_name: "Kitchen Speakers",
          volume: 80,
          muted: true
        })

      {:ok, cfg} = Store.get_config(server, @key)
      assert cfg.friendly_name == "Kitchen Speakers"
      assert cfg.volume == 80
      assert cfg.muted == true
      assert cfg.enabled == true
    end

    test "keeps client_id stable across re-saves", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      {:ok, %{client_id: original_id}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{volume: 60})
      {:ok, %{client_id: id_after, volume: vol}} = Store.get_config(server, @key)

      assert id_after == original_id
      assert vol == 60
    end

    test "clamps out-of-range volume to 0..100", %{server: server} do
      :ok = Store.save_config(server, @key, %{volume: 999})
      assert {:ok, %{volume: 100}} = Store.get_config(server, @key)

      :ok = Store.save_config(server, @key, %{volume: -1})
      assert {:ok, %{volume: 0}} = Store.get_config(server, @key)
    end

    test "accepts string-keyed params (LiveView form data shape)", %{server: server} do
      :ok = Store.save_config(server, @key, %{"friendly_name" => "Bedroom", "volume" => 33})
      {:ok, cfg} = Store.get_config(server, @key)
      assert cfg.friendly_name == "Bedroom"
      assert cfg.volume == 33
    end
  end

  describe "tuple-key handling" do
    test "stores keys with non-nil VID/PID distinctly", %{server: server} do
      :ok = Store.save_config(server, @key, %{friendly_name: "Built-in"})
      :ok = Store.save_config(server, @usb_key, %{friendly_name: "USB DAC"})

      assert {:ok, %{friendly_name: "Built-in"}} = Store.get_config(server, @key)
      assert {:ok, %{friendly_name: "USB DAC"}} = Store.get_config(server, @usb_key)
    end

    test "get/delete return :error / :ok for missing keys", %{server: server} do
      assert :error = Store.get_config(server, @key)
      assert :ok = Store.delete_config(server, @key)
    end
  end

  describe "delete_config/2" do
    test "removes a saved row", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      assert {:ok, _} = Store.get_config(server, @key)

      :ok = Store.delete_config(server, @key)
      assert :error = Store.get_config(server, @key)
    end
  end

  describe "get_all/1" do
    test "returns every saved row as a %{key => config} map", %{server: server} do
      :ok = Store.save_config(server, @key, %{friendly_name: "A"})
      :ok = Store.save_config(server, @usb_key, %{friendly_name: "B"})

      all = Store.get_all(server)
      assert map_size(all) == 2
      assert all[@key].friendly_name == "A"
      assert all[@usb_key].friendly_name == "B"
    end
  end

  describe "persistence across restart" do
    # The setup-started Store holds an open handle to the
    # `:audio_store_test` DETS atom. `:dets.open_file/2` on an already-
    # open atom is a no-op — it returns the existing handle — so we
    # must stop the setup-owned Store before opening a fresh one,
    # otherwise the "restart" would only exercise in-memory shared
    # state instead of disk persistence.
    test "configs survive process restart", %{dets_path: path} do
      :ok = stop_supervised(UniversalProxy.Audio.Store)

      pid = start_supervised!({Store, name: nil, table: @table, dets_path: path}, id: :first)
      :ok = Store.save_config(pid, @key, %{friendly_name: "Persisted", volume: 75})
      {:ok, %{client_id: original_id}} = Store.get_config(pid, @key)

      :ok = stop_supervised(:first)

      reopened =
        start_supervised!({Store, name: nil, table: @table, dets_path: path}, id: :second)

      {:ok, cfg} = Store.get_config(reopened, @key)

      assert cfg.friendly_name == "Persisted"
      assert cfg.volume == 75
      assert cfg.client_id == original_id
    end

    test "a TV display mode of Off survives a restart", %{dets_path: path} do
      :ok = stop_supervised(UniversalProxy.Audio.Store)
      hdmi = {"vc4-hdmi", nil, nil}

      pid = start_supervised!({Store, name: nil, table: @table, dets_path: path}, id: :first)
      :ok = Store.save_config(pid, hdmi, %{display_mode: "Off"})
      :ok = stop_supervised(:first)

      reopened =
        start_supervised!({Store, name: nil, table: @table, dets_path: path}, id: :second)

      assert {:ok, %{display_mode: "Off"}} = Store.get_config(reopened, hdmi)
    end
  end

  describe "Home Assistant pairing selection" do
    test "is nil until set, and nil clears it", %{server: server} do
      assert Store.get_home_assistant_pairing(server) == {:ok, nil}

      output = %{kind: :output, key: @key, client_id: nil, name: nil}
      :ok = Store.put_home_assistant_pairing(server, output)
      assert Store.get_home_assistant_pairing(server) == {:ok, output}

      input = %{kind: :input, key: @usb_key, client_id: "abc", name: "Line in"}
      :ok = Store.put_home_assistant_pairing(server, input)
      assert Store.get_home_assistant_pairing(server) == {:ok, input}

      :ok = Store.put_home_assistant_pairing(server, nil)
      assert Store.get_home_assistant_pairing(server) == {:ok, nil}
    end

    test "a row written before inputs could be selected reads as an output", %{server: server} do
      table = :sys.get_state(server).table
      :ok = :dets.insert(table, {:home_assistant_pairing, %{key: @usb_key, client_id: "abc"}})

      assert Store.get_home_assistant_pairing(server) ==
               {:ok, %{kind: :output, key: @usb_key, client_id: "abc", name: nil}}
    end

    test "a malformed row reads as none, and is logged", %{server: server} do
      table = :sys.get_state(server).table

      for row <- [
            :garbage,
            %{kind: :speaker, key: @key, client_id: nil},
            %{kind: :output, key: @key, client_id: nil, name: 5},
            %{kind: :output, key: @key},
            # Only the `input_key` form is an input row (see below).
            %{kind: :input, key: @key, client_id: nil, name: nil}
          ] do
        :ok = :dets.insert(table, {:home_assistant_pairing, row})

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert Store.get_home_assistant_pairing(server) == {:ok, nil}
          end)

        assert log =~ "malformed Home Assistant pairing row"
      end
    end

    test "a malformed selection is refused on put", %{server: server} do
      for selection <- [
            %{key: @key, kind: :bogus, client_id: nil},
            %{key: @key, kind: :output, client_id: 5},
            %{key: @key, kind: :output, client_id: nil, name: 5},
            %{kind: :output, client_id: nil}
          ] do
        assert_raise ArgumentError, ~r/malformed/, fn ->
          Store.put_home_assistant_pairing(server, selection)
        end
      end

      assert Store.get_home_assistant_pairing(server) == {:ok, nil}
    end

    test "a put without kind or name is an output with no name", %{server: server} do
      :ok = Store.put_home_assistant_pairing(server, %{key: @key, client_id: "abc"})

      assert Store.get_home_assistant_pairing(server) ==
               {:ok, %{kind: :output, key: @key, client_id: "abc", name: nil}}
    end

    # What the loader of firmware from before inputs could be selected does
    # with the row (`main` before this change): any map with a `key` and a
    # `client_id` is an output selection, anything else none.
    defp legacy_read(table) do
      case :dets.lookup(table, :home_assistant_pairing) do
        [{_, %{key: {slot_sub, _, _}, client_id: id} = selection}]
        when is_binary(slot_sub) and (is_binary(id) or is_nil(id)) ->
          {:ok, selection}

        [] ->
          {:ok, nil}

        [_malformed] ->
          {:ok, nil}
      end
    end

    test "an input selection reads as none on older firmware, an output as itself",
         %{server: server} do
      table = :sys.get_state(server).table

      :ok =
        Store.put_home_assistant_pairing(server, %{
          kind: :input,
          key: @usb_key,
          client_id: "in",
          name: "Line in"
        })

      assert legacy_read(table) == {:ok, nil}

      :ok =
        Store.put_home_assistant_pairing(server, %{
          kind: :output,
          key: @usb_key,
          client_id: "out",
          name: nil
        })

      assert {:ok, %{key: @usb_key, client_id: "out"}} = legacy_read(table)
    end

    test "a row written by older firmware after a rollback is read again", %{server: server} do
      :ok =
        Store.put_home_assistant_pairing(server, %{
          kind: :input,
          key: @usb_key,
          client_id: "in",
          name: nil
        })

      # The older firmware selected an output, writing its own shape.
      table = :sys.get_state(server).table
      :ok = :dets.insert(table, {:home_assistant_pairing, %{key: @key, client_id: "out"}})

      assert Store.get_home_assistant_pairing(server) ==
               {:ok, %{kind: :output, key: @key, client_id: "out", name: nil}}
    end

    test "a read error is an error, not no selection", %{server: server, dets_path: path} do
      :ok =
        Store.put_home_assistant_pairing(server, %{kind: :output, key: @key, client_id: "abc"})

      # Truncating the file under the open table makes DETS reads fail.
      File.write!(path, "")

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, _reason} = Store.get_home_assistant_pairing(server)
      end)
    end

    test "is not an output row", %{server: server} do
      :ok = Store.save_config(server, @key, %{})
      :ok = Store.put_home_assistant_pairing(server, %{kind: :input, key: @key, client_id: "abc"})

      assert server |> Store.get_all() |> Map.keys() == [@key]
    end

    test "survives a restart", %{dets_path: path} do
      :ok = stop_supervised(UniversalProxy.Audio.Store)

      pid = start_supervised!({Store, name: nil, table: @table, dets_path: path}, id: :first)
      input = %{kind: :input, key: @usb_key, client_id: "abc", name: "Line in"}
      :ok = Store.put_home_assistant_pairing(pid, input)
      :ok = stop_supervised(:first)

      reopened =
        start_supervised!({Store, name: nil, table: @table, dets_path: path}, id: :second)

      assert Store.get_home_assistant_pairing(reopened) == {:ok, input}
    end
  end
end
