defmodule UniversalProxy.HaLow.SettingsTest do
  # async: false — DETS table names are atoms (unique per test), following
  # Storage.SettingsTest.
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureLog

  alias UniversalProxy.HaLow.Settings

  @moduletag :tmp_dir
  @pass "correct horse battery"

  setup %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "halow_#{System.unique_integer([:positive])}.dets")
    table = :"halow_settings_test_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Settings, name: nil, table: table, dets_path: path})
    :ok = Phoenix.PubSub.subscribe(UniversalProxy.PubSub, Settings.topic())
    {:ok, server: pid, table: table, path: path}
  end

  test "defaults", %{server: server} do
    assert Settings.get_unredacted(server) == %{
             version: 1,
             mode: :off,
             country: "US",
             ap: %{
               ssid: nil,
               passphrase: nil,
               width_mhz: 8,
               channel: 28,
               primary_width_mhz: 2,
               primary_index: 0,
               hidden?: false,
               max_sta: 8,
               topology: :bridged
             },
             client: %{ssid: nil, passphrase: nil}
           }
  end

  test "a stored record is merged over the defaults", %{server: server, table: table} do
    :ok = :dets.insert(table, {:settings, %{mode: :ap, ap: %{ssid: "old"}, junk: 1}})
    settings = Settings.get_unredacted(server)
    assert settings.mode == :ap
    assert settings.ap.ssid == "old"
    assert settings.ap.channel == 28
    assert settings.client == %{ssid: nil, passphrase: nil}
    refute Map.has_key?(settings, :junk)
  end

  describe "put/2" do
    test "partial updates merge and persist across a restart", %{table: table, path: path} do
      server = start_supervised!({Settings, name: nil, table: table, dets_path: path}, id: :s2)
      :ok = Settings.put(server, %{ap: %{ssid: "mesh"}})
      :ok = Settings.put(server, %{ap: %{passphrase: @pass}, mode: :ap})
      :ok = stop_supervised(:s2)

      server = start_supervised!({Settings, name: nil, table: table, dets_path: path}, id: :s3)
      settings = Settings.get_unredacted(server)
      assert settings.mode == :ap
      assert settings.ap.ssid == "mesh"
      assert settings.ap.passphrase == @pass
    end

    test "the active section must be complete", %{server: server} do
      assert {:error, {{:ap, :ssid}, :missing}} = Settings.put(server, %{mode: :ap})

      assert {:error, {{:client, :passphrase}, :missing}} =
               Settings.put(server, %{mode: :client, client: %{ssid: "x"}})

      assert :ok = Settings.put(server, %{mode: :client, client: %{ssid: "x", passphrase: @pass}})
      # Clearing a required field of the active section is refused.
      assert {:error, {{:client, :ssid}, :missing}} =
               Settings.put(server, %{client: %{ssid: nil}})
    end

    test "inactive sections may be incomplete but provided fields must be sane", %{
      server: server
    } do
      assert :ok = Settings.put(server, %{client: %{ssid: "only-ssid"}})

      assert {:error, {{:client, :passphrase}, :bad_length}} =
               Settings.put(server, %{client: %{passphrase: "short"}})

      assert {:error, {{:ap, :ssid}, :bad_length}} =
               Settings.put(server, %{ap: %{ssid: String.duplicate("a", 33)}})

      assert {:error, {{:ap, :passphrase}, :invalid_character}} =
               Settings.put(server, %{ap: %{passphrase: "bad\"quote"}})

      assert {:error, {{:ap, :channel}, :invalid}} = Settings.put(server, %{ap: %{channel: 29}})

      assert {:error, {{:ap, :max_sta}, :out_of_range}} =
               Settings.put(server, %{ap: %{max_sta: 0}})

      assert {:error, {{:ap, :hidden?}, :not_a_boolean}} =
               Settings.put(server, %{ap: %{hidden?: 1}})

      assert {:error, {{:ap, :topology}, :invalid}} = Settings.put(server, %{ap: %{topology: :x}})
    end

    test "mode and country come from closed sets", %{server: server} do
      assert {:error, {:mode, :invalid}} = Settings.put(server, %{mode: :mesh})
      assert {:error, {:mode, :invalid}} = Settings.put(server, %{mode: "ap"})
      assert {:error, {:country, :unsupported}} = Settings.put(server, %{country: "ZZ"})
    end

    test "unknown and string keys are refused without echoing them", %{server: server} do
      assert {:error, {:unknown_field, :unknown}} = Settings.put(server, %{"mode" => "ap"})
      assert {:error, {:unknown_field, :unknown}} = Settings.put(server, %{version: 2})

      assert {:error, {:unknown_field, {:client, :unknown}}} =
               Settings.put(server, %{client: %{"ssid" => "x"}})

      assert {:error, {:unknown_field, {:client, :channel}}} =
               Settings.put(server, %{client: %{channel: 1}})

      assert {:error, {:ap, :not_a_map}} = Settings.put(server, %{ap: "x"})

      assert {:error, {:unknown_field, {:client, :unknown}}} =
               Settings.put(server, %{client: %{nil => "x"}})

      refute_received {:halow_settings_changed, _}
    end

    test "a failed validation leaves the stored record unchanged", %{server: server} do
      before = Settings.get_unredacted(server)
      {:error, _} = Settings.put(server, %{ap: %{ssid: "ok"}, mode: :ap})
      assert Settings.get_unredacted(server) == before
      refute_received {:halow_settings_changed, _}
    end

    test "broadcasts the redacted settings on change", %{server: server} do
      :ok = Settings.put(server, %{ap: %{ssid: "mesh", passphrase: @pass}, mode: :ap})
      assert_receive {:halow_settings_changed, redacted}
      assert redacted.ap.passphrase_set?
      refute inspect(redacted) =~ @pass
    end

    test "an update that changes nothing is :ok, not written, not broadcast", %{
      tmp_dir: tmp_dir
    } do
      test = self()

      server =
        start_supervised!(
          {Settings,
           name: nil,
           table: :"halow_noop_#{System.unique_integer([:positive])}",
           dets_path: Path.join(tmp_dir, "noop.dets"),
           persist_fun: fn table, record ->
             send(test, :persisted)
             with :ok <- :dets.insert(table, record), do: :dets.sync(table)
           end},
          id: :noop
        )

      :ok = Settings.put(server, %{client: %{ssid: "c", passphrase: @pass}})
      assert_receive :persisted
      assert_receive {:halow_settings_changed, _}

      assert :ok = Settings.put(server, %{client: %{ssid: "c"}, mode: :off})
      assert :ok = Settings.put(server, %{})
      refute_received :persisted
      refute_received {:halow_settings_changed, _}
    end

    test "an SSID must be valid UTF-8", %{server: server} do
      for section <- [:ap, :client] do
        assert {:error, {{^section, :ssid}, :invalid_utf8}} =
                 Settings.put(server, %{section => %{ssid: <<0xFF, 0xFE, ?a>>}})
      end

      assert :ok = Settings.put(server, %{client: %{ssid: "café"}})
    end
  end

  test "get/1 redacts passphrases", %{server: server} do
    :ok = Settings.put(server, %{client: %{ssid: "c", passphrase: @pass}})
    redacted = Settings.get(server)
    assert redacted.client == %{ssid: "c", passphrase_set?: true}
    assert redacted.ap.passphrase_set? == false
    refute Map.has_key?(redacted.ap, :passphrase)
    refute inspect(redacted) =~ @pass
  end

  test "a write that fails is :not_persisted and changes nothing", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "failing.dets")

    server =
      start_supervised!(
        {Settings,
         name: nil,
         table: :"halow_failing_#{System.unique_integer([:positive])}",
         dets_path: path,
         persist_fun: fn _table, _record -> {:error, :enospc} end},
        id: :failing
      )

    log =
      capture_log(fn ->
        assert {:error, :not_persisted} =
                 Settings.put(server, %{client: %{ssid: "c", passphrase: @pass}})
      end)

    assert log =~ "save failed"
    refute log =~ @pass
    assert Settings.get_unredacted(server).client.ssid == nil
    refute_received {:halow_settings_changed, _}
  end

  test "a sync that fails after the insert keeps the last committed record", %{
    tmp_dir: tmp_dir
  } do
    fail? = :counters.new(1, [])

    server =
      start_supervised!(
        {Settings,
         name: nil,
         table: :"halow_sync_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "sync.dets"),
         persist_fun: fn table, record ->
           :ok = :dets.insert(table, record)
           if :counters.get(fail?, 1) == 1, do: {:error, :sync_failed}, else: :dets.sync(table)
         end},
        id: :sync_failing
      )

    :ok = Settings.put(server, %{client: %{ssid: "old"}})
    assert_receive {:halow_settings_changed, _}
    :counters.put(fail?, 1, 1)

    capture_log(fn ->
      assert {:error, :not_persisted} = Settings.put(server, %{client: %{ssid: "new"}})
    end)

    assert Settings.get_unredacted(server).client.ssid == "old"
    refute_received {:halow_settings_changed, _}

    # The retry is not mistaken for a no-op: it is written and announced.
    :counters.put(fail?, 1, 0)
    assert :ok = Settings.put(server, %{client: %{ssid: "new"}})
    assert_receive {:halow_settings_changed, %{client: %{ssid: "new"}}}
    assert Settings.get_unredacted(server).client.ssid == "new"
  end

  test "a failed first write leaves no record behind", %{tmp_dir: tmp_dir} do
    server =
      start_supervised!(
        {Settings,
         name: nil,
         table: :"halow_first_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "first.dets"),
         persist_fun: fn table, record ->
           :ok = :dets.insert(table, record)
           {:error, :sync_failed}
         end},
        id: :first_failing
      )

    capture_log(fn ->
      assert {:error, :not_persisted} = Settings.put(server, %{client: %{ssid: "c"}})
    end)

    assert Settings.get_unredacted(server).client.ssid == nil
  end

  describe "file permissions" do
    test "the DETS file is created with mode 0600", %{path: path} do
      assert (File.stat!(path).mode &&& 0o777) == 0o600
    end

    test "a chmod that fails stops init and closes the table", %{tmp_dir: tmp_dir} do
      table = :"halow_chmod_#{System.unique_integer([:positive])}"

      log =
        capture_log(fn ->
          assert {:error, {{:chmod_failed, :eperm}, _}} =
                   start_supervised(
                     {Settings,
                      name: nil,
                      table: table,
                      dets_path: Path.join(tmp_dir, "nochmod.dets"),
                      chmod_fun: fn _path, _mode -> {:error, :eperm} end},
                     id: :nochmod
                   )
        end)

      assert log =~ "could not be restricted to 0600"
      assert :dets.info(table) == :undefined
    end
  end
end
