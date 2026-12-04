defmodule UniversalProxy.LedStream.StoreTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log
  @moduletag :tmp_dir

  alias UniversalProxy.LedStream.Store

  @snapshot %{bulbs: %{"AA" => %{1 => true}}, dests: %{{:node, "AA"} => ["AA"]}}

  setup %{tmp_dir: tmp_dir} do
    pubsub = :"led_store_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub})

    opts = [
      name: nil,
      table: :"led_store_#{System.unique_integer([:positive])}",
      dets_path: Path.join(tmp_dir, "led.dets"),
      pubsub: pubsub
    ]

    %{opts: opts, pubsub: pubsub, tmp_dir: tmp_dir}
  end

  defp start(opts), do: start_supervised!({Store, opts})

  test "allowed_sources holds a validated allowlist", %{opts: opts} do
    store = start(opts)
    assert %{allowed_sources: []} = Store.settings(store)

    assert {:error, {:bad_setting, :allowed_sources}} =
             Store.put_settings(%{allowed_sources: ["10.0.0.0/33"]}, store)

    assert :ok = Store.put_settings(%{allowed_sources: ["10.0.0.0/8", "192.168.1.5"]}, store)
    assert %{allowed_sources: ["10.0.0.0/8", "192.168.1.5"]} = Store.settings(store)
  end

  describe "fetch_settings/1" do
    test "answers the settings, or tells why it can't", %{opts: opts} do
      store = start(opts)
      assert Store.fetch_settings(store) == {:ok, Store.defaults()}
      :ok = Store.put_settings(%{enabled?: true}, store)
      assert {:ok, %{enabled?: true}} = Store.fetch_settings(store)
    end

    test "a wedged store times out", %{opts: opts} do
      store = start(opts)
      :ok = :sys.suspend(store)
      assert Store.fetch_settings(store) == {:error, :timeout}
      :ok = :sys.resume(store)
      assert {:ok, _} = Store.fetch_settings(store)
    end

    test "an allowlist entry that isn't UTF-8 is refused, not crashed on", %{opts: opts} do
      store = start(opts)

      assert {:error, {:bad_setting, :allowed_sources}} =
               Store.put_settings(%{allowed_sources: [<<255>>]}, store)

      assert {:ok, %{allowed_sources: []}} = Store.fetch_settings(store)
    end

    test "a lookup error on the open table is unavailable; settings/1 reads the defaults",
         %{opts: opts} do
      store = start(opts)
      :ok = Store.put_settings(%{enabled?: true}, store)

      # Overwritten in place under the open table: the next lookup fails.
      path = opts[:dets_path]
      junk = :binary.copy(<<0xAB>>, File.stat!(path).size)
      {:ok, io} = :file.open(to_charlist(path), [:read, :write, :binary, :raw])
      :ok = :file.pwrite(io, 0, junk)
      :ok = :file.close(io)

      assert Store.fetch_settings(store) == {:error, :unavailable}
      assert Store.settings(store) == Store.defaults()
      assert Store.put_settings(%{delay_ms: 5}, store) == {:error, :unavailable}
    end

    test "a degraded store is unavailable, not the defaults", %{opts: opts, tmp_dir: tmp_dir} do
      blocker = Path.join(tmp_dir, "not_a_dir")
      File.write!(blocker, "")
      store = start(Keyword.put(opts, :dets_path, Path.join(blocker, "led.dets")))
      assert Store.settings(store) == Store.defaults()
      assert Store.fetch_settings(store) == {:error, :unavailable}
    end
  end

  test "defaults until something is written", %{opts: opts} do
    store = start(opts)
    assert Store.settings(store) == Store.defaults()
    assert Store.snapshot(store) == {:ok, nil}

    assert {:ok, %{settings: settings, snapshot: nil, last_restore_at: nil}} =
             Store.recovery(store)

    assert settings == Store.defaults()
  end

  test "settings are validated, merged and broadcast", %{opts: opts, pubsub: pubsub} do
    store = start(opts)
    Phoenix.PubSub.subscribe(pubsub, Store.topic())
    map = %{mode: :map, pixels: [{:group, 1}, {:node, "AA"}]}

    assert :ok = Store.put_settings(%{pixel_map: map, delay_ms: 120}, store)
    assert_receive {:led_stream_store, :settings_changed}, 1_000
    assert %{pixel_map: ^map, delay_ms: 120, silence_ms: 2_500} = Store.settings(store)

    assert {:error, {:bad_setting, :delay_ms}} = Store.put_settings(%{delay_ms: 501}, store)

    assert {:error, {:bad_setting, :pixel_map}} =
             Store.put_settings(%{pixel_map: %{mode: :map, pixels: []}}, store)

    assert {:error, {:bad_setting, :window_ms}} = Store.put_settings(%{window_ms: 10}, store)

    assert {:error, {:bad_setting, :protocols}} =
             Store.put_settings(%{protocols: [:artnet]}, store)

    assert {:error, {:bad_setting, :nope}} = Store.put_settings(%{nope: 1}, store)
    assert %{delay_ms: 120} = Store.settings(store)
    # A rejected change is not broadcast.
    refute_received {:led_stream_store, :settings_changed}
  end

  test "stored settings from another build fall back key by key", %{opts: opts} do
    store = start(opts)
    table = opts[:table]
    :ok = :dets.insert(table, {:settings, %{delay_ms: 120, silence_ms: 1, nope: 3}})
    assert %{delay_ms: 120, silence_ms: 2_500} = settings = Store.settings(store)
    refute Map.has_key?(settings, :nope)
    # Settings stored before allowed_sources existed allow every source.
    assert settings.allowed_sources == []

    :ok = :dets.insert(table, {:settings, %{allowed_sources: [<<255>>], delay_ms: 7}})
    assert %{allowed_sources: [], delay_ms: 7} = Store.settings(store)
    assert {:ok, %{allowed_sources: []}} = Store.fetch_settings(store)

    :ok = :dets.insert(table, {:settings, [:not, :a, :map]})
    assert Store.settings(store) == Store.defaults()
  end

  test "the snapshot survives a restart and is cleared", %{opts: opts} do
    store = start(opts)
    assert :ok = Store.put_snapshot(@snapshot, store)
    :ok = Store.put_settings(%{enabled?: true}, store)

    stop_supervised!(Store)
    store = start(opts)
    assert Store.snapshot(store) == {:ok, @snapshot}
    assert %{enabled?: true} = Store.settings(store)

    assert :ok = Store.clear_snapshot(store)
    assert Store.snapshot(store) == {:ok, nil}
  end

  test "requests answer by message, in order", %{opts: opts} do
    store = start(opts)
    put = Store.request({:put_snapshot, @snapshot}, store)
    clear = Store.request(:clear_snapshot, store)
    read = Store.request(:recovery, store)
    Store.note_restore(-42, store)
    last = Store.request(:recovery, store)

    assert {:reply, :ok} = await(put)
    assert {:reply, :ok} = await(clear)
    assert {:reply, {:ok, %{snapshot: nil, last_restore_at: nil}}} = await(read)
    assert {:reply, {:ok, %{last_restore_at: -42}}} = await(last)
    assert :no_reply = Store.response(:something_else, last)
  end

  test "a missing store: defaults, unreadable snapshot, refused writes" do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, _, _, _}, 1_000

    assert Store.settings(pid) == Store.defaults()
    assert Store.fetch_settings(pid) == {:error, :unavailable}
    assert Store.snapshot(pid) == {:error, :unavailable}
    assert Store.recovery(pid) == {:error, :unavailable}
    assert {:error, :unavailable} = Store.put_snapshot(%{}, pid)
    assert {:error, :unavailable} = Store.clear_snapshot(pid)
    assert {:reply, {:error, :unavailable}} = await(Store.request(:clear_snapshot, pid))

    name = :"led_store_unregistered_#{System.unique_integer([:positive])}"
    assert {:reply, {:error, :unavailable}} = await(Store.request(:snapshot, name))
  end

  test "a wedged store times out (the write may still land)", %{opts: opts} do
    store = start(opts)
    :ok = :sys.suspend(store)
    assert {:error, :timeout} = Store.put_snapshot(@snapshot, store)
    :ok = :sys.resume(store)
    assert Store.snapshot(store) == {:ok, @snapshot}
  end

  test "an unopenable path leaves it degraded, retrying until it opens", %{
    opts: opts,
    tmp_dir: tmp_dir
  } do
    # A regular file where the directory should be: ENOTDIR.
    blocker = Path.join(tmp_dir, "blocker")
    File.write!(blocker, "")
    opts = Keyword.merge(opts, dets_path: Path.join(blocker, "led.dets"), reopen_ms: 20)
    store = start(opts)

    assert Process.alive?(store)
    assert Store.settings(store) == Store.defaults()
    assert Store.snapshot(store) == {:error, :unavailable}
    assert Store.recovery(store) == {:error, :unavailable}
    assert {:error, :unavailable} = Store.put_snapshot(@snapshot, store)
    assert {:error, :unavailable} = Store.clear_snapshot(store)
    assert {:error, :unavailable} = Store.put_settings(%{delay_ms: 10}, store)

    File.rm!(blocker)
    assert eventually(fn -> Store.snapshot(store) == {:ok, nil} end)
    assert :ok = Store.put_snapshot(@snapshot, store)
  end

  test "a corrupt settings file is moved aside (one copy kept) and a fresh one opened", %{
    opts: opts,
    tmp_dir: tmp_dir
  } do
    File.write!(opts[:dets_path], "not a dets file at all, just junk bytes")
    store = start(opts)
    assert Store.settings(store) == Store.defaults()
    stop_supervised!(Store)

    File.write!(opts[:dets_path], "junk again")
    store = start(opts)
    assert Store.snapshot(store) == {:ok, nil}
    assert tmp_dir |> File.ls!() |> Enum.filter(&String.contains?(&1, ".bad")) == ["led.dets.bad"]
    assert File.read!(Path.join(tmp_dir, "led.dets.bad")) =~ "junk again"
  end

  test "the snapshot survives a corrupt settings file", %{opts: opts} do
    store = start(opts)
    assert :ok = Store.put_snapshot(@snapshot, store)
    stop_supervised!(Store)

    File.write!(opts[:dets_path], "not a dets file at all, just junk bytes")
    store = start(opts)
    assert Store.snapshot(store) == {:ok, @snapshot}
  end

  # A test-controlled directory sync: reports each call, answers what
  # the agent holds.
  defp dir_sync(answer \\ :ok) do
    test = self()
    agent = start_supervised!({Agent, fn -> answer end}, id: make_ref())

    sync = fn dir ->
      send(test, {:dir_sync, dir})
      Agent.get(agent, & &1)
    end

    {sync, agent}
  end

  test "creating the slots syncs their directory", %{opts: opts, tmp_dir: tmp_dir} do
    {sync, _agent} = dir_sync()
    store = start([sync_dir: sync] ++ opts)
    assert_receive {:dir_sync, ^tmp_dir}, 1_000
    assert File.exists?(Path.join(tmp_dir, "led.snapshot.0"))
    assert File.exists?(Path.join(tmp_dir, "led.snapshot.1"))

    # The entries are durable: a write needs no directory sync.
    assert :ok = Store.put_snapshot(@snapshot, store)
    refute_received {:dir_sync, _}
  end

  # Slots found at start may come from a Store that crashed before its
  # own sync landed.
  test "slots already there are synced again at start", %{opts: opts, tmp_dir: tmp_dir} do
    store = start(opts)
    :ok = Store.put_snapshot(@snapshot, store)
    stop_supervised!(Store)

    {sync, _agent} = dir_sync()
    store = start([sync_dir: sync] ++ opts)
    assert_receive {:dir_sync, ^tmp_dir}, 1_000
    assert Store.snapshot(store) == {:ok, @snapshot}
  end

  test "until the directory syncs, a snapshot write fails", %{opts: opts, tmp_dir: tmp_dir} do
    {sync, agent} = dir_sync({:error, :eio})
    store = start([sync_dir: sync] ++ opts)
    assert_receive {:dir_sync, ^tmp_dir}, 1_000

    assert {:error, {:dir_sync, :eio}} = Store.put_snapshot(@snapshot, store)
    assert_receive {:dir_sync, ^tmp_dir}, 1_000

    Agent.update(agent, fn _ -> :ok end)
    assert :ok = Store.put_snapshot(@snapshot, store)
    assert_receive {:dir_sync, ^tmp_dir}, 1_000
    assert :ok = Store.clear_snapshot(store)
    refute_received {:dir_sync, _}
  end

  test "a slot gone since start is created again, and its directory synced", %{
    opts: opts,
    tmp_dir: tmp_dir
  } do
    {sync, _agent} = dir_sync()
    store = start([sync_dir: sync] ++ opts)
    assert_receive {:dir_sync, _}, 1_000
    File.rm!(Path.join(tmp_dir, "led.snapshot.1"))

    assert :ok = Store.put_snapshot(@snapshot, store)
    assert_receive {:dir_sync, ^tmp_dir}, 1_000
    assert Store.snapshot(store) == {:ok, @snapshot}
  end

  test "the real directory sync works on this file system", %{tmp_dir: tmp_dir} do
    assert Store.sync_dir(tmp_dir) == :ok
    assert {:error, _} = Store.sync_dir(Path.join(tmp_dir, "missing"))
  end

  test "a torn snapshot write leaves the previous snapshot", %{opts: opts, tmp_dir: tmp_dir} do
    store = start(opts)
    newer = %{@snapshot | bulbs: %{"AA" => %{1 => false}}}
    assert :ok = Store.put_snapshot(@snapshot, store)
    assert :ok = Store.put_snapshot(newer, store)
    assert Store.snapshot(store) == {:ok, newer}

    # A power cut in the middle of a write tears its slot: the other one
    # still holds the snapshot written before it. Writes alternate
    # slots, the second write going to slot 0.
    latest = Path.join(tmp_dir, "led.snapshot.0")
    torn = File.read!(latest)
    File.write!(latest, binary_part(torn, 0, div(byte_size(torn), 2)))
    stop_supervised!(Store)
    store = start(opts)
    assert Store.snapshot(store) == {:ok, @snapshot}
  end

  test "a cleared snapshot stays cleared across a restart", %{opts: opts} do
    store = start(opts)
    assert :ok = Store.put_snapshot(@snapshot, store)
    assert :ok = Store.clear_snapshot(store)
    stop_supervised!(Store)
    store = start(opts)
    assert Store.snapshot(store) == {:ok, nil}
  end

  test "unreadable snapshot slots are reported as lost and read as none", %{
    opts: opts,
    tmp_dir: tmp_dir
  } do
    store = start(opts)
    assert :ok = Store.put_snapshot(@snapshot, store)
    stop_supervised!(Store)

    for slot <- Path.wildcard(Path.join(tmp_dir, "led.snapshot.*")),
        do: File.write!(slot, "LEDSNAP1 garbage")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        store = start(opts)
        assert Store.snapshot(store) == {:ok, nil}
      end)

    assert log =~ "[error]"
    assert log =~ "snapshot"
  end

  test "a slot whose payload holds a fun is corrupt, not returned", %{
    opts: opts,
    tmp_dir: tmp_dir
  } do
    store = start(opts)
    assert :ok = Store.put_snapshot(@snapshot, store)
    stop_supervised!(Store)

    # A valid header and CRC around a term that only a non-executable
    # decode rejects.
    payload = :erlang.term_to_binary({:snapshot, fn -> :ok end})
    seq = 99
    crc = :erlang.crc32([<<seq::64>>, payload])
    record = ["LEDSNAP1", <<seq::64, crc::32, byte_size(payload)::32>>, payload]

    for slot <- Path.wildcard(Path.join(tmp_dir, "led.snapshot.*")),
        do: File.write!(slot, record)

    ExUnit.CaptureLog.capture_log(fn ->
      store = start(opts)
      assert Store.snapshot(store) == {:ok, nil}
    end)
  end

  defp await(request) do
    receive do
      message ->
        case Store.response(message, request) do
          :no_reply -> await(request)
          reply -> reply
        end
    after
      1_000 -> flunk("no answer")
    end
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end
end
