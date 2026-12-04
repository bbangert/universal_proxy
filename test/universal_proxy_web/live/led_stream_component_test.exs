defmodule UniversalProxyWeb.LedStreamComponentTest do
  @moduledoc """
  The LED stream card under the Tuya mesh card on the Bluetooth tab,
  against a real `UniversalProxy.LedStream.Store` (tmp DETS, under its
  global name, which the host leaves free) or a `FakeStore` in its place
  (refusals, a wedged store), and stand-ins for the Hub and the
  receivers' manager under their registered names. The LED stream
  subtree doesn't run on the host, so without them the card renders as
  on a device whose subsystem is down.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Phoenix.ConnTest

  alias UniversalProxy.Bluetooth.Settings
  alias UniversalProxy.LedStream
  alias UniversalProxy.TuyaMesh
  alias UniversalProxy.TuyaMesh.KeyLeak
  alias UniversalProxyWeb.LedStreamComponent

  @endpoint UniversalProxyWeb.Endpoint

  @mesh_mac "AA:BB:CC:DD:EE:01"
  @mac2 "DC23530FB34A"
  @mac3 "DC23533FCD62"
  @clock_key {__MODULE__, :clock}

  # The names the card talks to; each test puts its own stand-ins there.
  @replaced [
    UniversalProxy.LedStream.Store,
    UniversalProxy.LedStream.Hub,
    UniversalProxy.LedStream.Receivers.Manager
  ]

  @moduletag :tmp_dir

  defmodule FakeStore do
    @moduledoc """
    Stands in for `LedStream.Store` under its name: `fetch_settings`
    answers `:fetch` (`{:ok, settings}`, `{:error, reason}` or `:hang`),
    `put_settings` answers `:put` (`:ok`, `{:error, reason}`, `:hang`, or
    `:hold`, which keeps the call until `release_put/1` answers it).
    Each call is reported to the test as `{:store_call, request}`.
    """
    use GenServer

    @name UniversalProxy.LedStream.Store

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: @name)
    def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
    def set(key, value), do: GenServer.call(@name, {:fake_set, key, value})
    def release_put(reply), do: GenServer.call(@name, {:fake_release, reply})

    @impl GenServer
    def init(opts) do
      {:ok,
       %{
         test: Keyword.fetch!(opts, :test),
         fetch: Keyword.get(opts, :fetch, {:ok, LedStream.Store.defaults()}),
         put: Keyword.get(opts, :put, :ok)
       }}
    end

    @impl GenServer
    def handle_call({:fake_set, key, value}, _from, state),
      do: {:reply, :ok, Map.put(state, key, value)}

    def handle_call({:fake_release, reply}, _from, %{held: from} = state) do
      GenServer.reply(from, reply)
      {:reply, :ok, Map.delete(state, :held)}
    end

    def handle_call(:fetch_settings, _from, state) do
      send(state.test, {:store_call, :fetch_settings})
      answer(state.fetch, state)
    end

    def handle_call({:put_settings, changes}, from, state) do
      send(state.test, {:store_call, {:put_settings, changes}})

      if state.put == :hold,
        do: {:noreply, Map.put(state, :held, from)},
        else: answer(state.put, state)
    end

    defp answer(:hang, state), do: {:noreply, state}
    defp answer(reply, state), do: {:reply, reply, state}
  end

  defmodule FakeHub do
    @moduledoc """
    Answers `Hub.status/2` under the Hub's name with a settable status.
    `:hang` never answers; `:hold` keeps each call until `release/0`.
    Counts the status calls (`calls/0`) and reports each to the test as
    `:hub_status_call`.
    """
    use GenServer

    @name UniversalProxy.LedStream.Hub

    def start_link({test, status}),
      do: GenServer.start_link(__MODULE__, {test, status}, name: @name)

    def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}
    def set(status), do: GenServer.call(@name, {:set, status})
    def calls, do: GenServer.call(@name, :calls)
    def release(status), do: GenServer.call(@name, {:release, status})

    @impl GenServer
    def init({test, status}), do: {:ok, %{test: test, status: status, calls: 0, held: []}}

    @impl GenServer
    def handle_call({:set, status}, _from, state), do: {:reply, :ok, %{state | status: status}}
    def handle_call(:calls, _from, state), do: {:reply, state.calls, state}

    def handle_call({:release, status}, _from, state) do
      Enum.each(state.held, &GenServer.reply(&1, status))
      {:reply, :ok, %{state | status: status, held: []}}
    end

    def handle_call(:status, from, state) do
      send(state.test, :hub_status_call)
      state = %{state | calls: state.calls + 1}

      case state.status do
        :hang -> {:noreply, state}
        :hold -> {:noreply, %{state | held: [from | state.held]}}
        status -> {:reply, status, state}
      end
    end
  end

  defmodule FakeReceiver do
    @moduledoc "Answers `Receiver.status/2` with a fixed status."
    use GenServer

    @impl GenServer
    def init(status), do: {:ok, status}

    @impl GenServer
    def handle_call(:status, _from, status), do: {:reply, status, status}
  end

  defmodule FakeManager do
    @moduledoc """
    Answers `Receivers.status/2` under the Manager's name: the summary
    (`:receivers`) names itself as every running receiver and answers
    their `:status` too (`receiver: :hang` never answers that), or, given
    `receivers: %{protocol => status}`, names a `FakeReceiver` per
    protocol. `:hang` answers nothing; `:garbage` answers a summary
    `Receivers.status/2` can't read (it raises).
    """
    use GenServer

    @name UniversalProxy.LedStream.Receivers.Manager

    def start_link(state), do: GenServer.start_link(__MODULE__, state, name: @name)
    def child_spec(state), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [state]}}

    @impl GenServer
    def init(%{receivers: statuses} = state) do
      pids =
        Map.new(statuses, fn {protocol, status} ->
          {:ok, pid} = GenServer.start_link(FakeReceiver, status)
          {protocol, pid}
        end)

      {:ok, Map.put(state, :pids, pids)}
    end

    def init(state), do: {:ok, state}

    @impl GenServer
    def handle_call(_request, _from, :hang), do: {:noreply, :hang}
    def handle_call(:receivers, _from, :garbage), do: {:reply, :garbage, :garbage}

    def handle_call(:receivers, _from, %{protocols: protocols} = state) do
      summary = %{
        enabled?: true,
        protocols: protocols,
        settings_error: nil,
        receivers: Map.get_lazy(state, :pids, fn -> Map.new(protocols, &{&1, self()}) end)
      }

      {:reply, summary, state}
    end

    def handle_call(:status, _from, %{receiver: :hang} = state), do: {:noreply, state}
    def handle_call(:status, _from, state), do: {:reply, state.receiver, state}
  end

  @doc "The card's clock in tests: what `set_clock/1` last set."
  def clock, do: :persistent_term.get(@clock_key)

  setup %{tmp_dir: tmp_dir} do
    for name <- @replaced do
      assert Process.whereis(name) == nil,
             "#{inspect(name)} runs on the host: these tests put stand-ins under its name"
    end

    n = System.unique_integer([:positive])

    start_supervised!(
      {Settings, table: :"led_ui_bt_#{n}", dets_path: Path.join(tmp_dir, "bt.dets")}
    )

    start_supervised!(
      {TuyaMesh.Store,
       enabled: true, table: :"led_ui_mesh_#{n}", dets_path: Path.join(tmp_dir, "mesh.dets")}
    )

    :ok = Settings.set_role(@mesh_mac, :tuya_mesh)

    set_clock(1_000)
    previous = Application.fetch_env(:universal_proxy, :led_stream_ui)

    # The status loop is driven by the tests (`refresh/1`).
    put_ui_env(
      status_interval_ms: 60_000,
      status_timeout_ms: 50,
      clock: &__MODULE__.clock/0
    )

    on_exit(fn ->
      :persistent_term.erase(@clock_key)

      case previous do
        {:ok, value} -> Application.put_env(:universal_proxy, :led_stream_ui, value)
        :error -> Application.delete_env(:universal_proxy, :led_stream_ui)
      end
    end)

    {:ok, conn: build_conn(), tmp_dir: tmp_dir, n: n}
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  defp put_ui_env(overrides) do
    current = Application.get_env(:universal_proxy, :led_stream_ui, [])
    Application.put_env(:universal_proxy, :led_stream_ui, Keyword.merge(current, overrides))
  end

  defp set_clock(ms), do: :persistent_term.put(@clock_key, ms)

  defp start_store(%{tmp_dir: tmp_dir, n: n}) do
    start_supervised!(
      {LedStream.Store,
       table: :"led_ui_store_#{n}", dets_path: Path.join(tmp_dir, "led_stream.dets")}
    )
  end

  defp start_fake_store(opts), do: start_supervised!({FakeStore, [test: self()] ++ opts})

  # Connected, with the settings read and the first status sample in.
  defp mount_tab(conn) do
    {:ok, view, _html} = live(conn, "/bluetooth")
    _ = render_async(view, 3_000)
    view
  end

  defp send_component(view, assigns) do
    Phoenix.LiveView.send_update(view.pid, LedStreamComponent, [id: "led-stream"] ++ assigns)
  end

  # A new status sample, awaited.
  defp refresh(view) do
    send_component(view, refresh_status: true)
    _ = render(view)
    render_async(view, 3_000)
  end

  # A Store broadcast has been forwarded and its re-read applied: the
  # broadcast is in the LiveView's mailbox before `put_settings` returns,
  # `:sys.get_state/1` has it handled (its `send_update` queued behind),
  # and `render_async/2` asks for the tasks only after that update ran.
  defp settle_broadcast(view) do
    _ = :sys.get_state(view.pid)
    render_async(view, 3_000)
  end

  # Polls a condition that settles on its own (an async task's result
  # with no handle to wait on), for at most a second.
  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("the condition never held")

      true ->
        Process.sleep(10)
        eventually(fun, tries - 1)
    end
  end

  # A Store change notice, waited on until its read is applied (which
  # re-renders the protocols form under a new id) without waiting on a
  # write still out, as `render_async/2` would.
  defp notify_settings_changed(view) do
    before = protocols_form_id(view)

    Phoenix.PubSub.broadcast(
      UniversalProxy.PubSub,
      LedStream.Store.topic(),
      {:led_stream_store, :settings_changed}
    )

    eventually(fn -> protocols_form_id(view) != before end)
  end

  defp drain_store_calls do
    receive do
      {:store_call, _} -> drain_store_calls()
    after
      0 -> :ok
    end
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()

  # An event with exactly these params, as a crafted client could send.
  defp push(view, event, params),
    do: view |> with_target("#led-stream") |> render_click(event, params)

  defp stored, do: LedStream.Store.settings()

  defp add(view, key), do: view |> form("#led-stream-map-add", %{dest: key}) |> render_submit()

  defp row(dest), do: "#led-stream-map li[data-dest='#{dest}']"

  defp rows(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#led-stream-map li[data-dest] span.truncate")
    |> Enum.map(&LazyHTML.text/1)
  end

  defp timing(view, params), do: form(view, "#led-stream-timing", timing: params)

  defp protocols_form(view, params),
    do: form(view, "#led-stream-protocols form", %{protocols: params})

  defp protocols_form_id(view) do
    [id] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#led-stream-protocols form")
      |> LazyHTML.attribute("id")

    id
  end

  defp stat(view, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#led-stream-stat-#{name} .tabular-nums")
    |> LazyHTML.text()
    |> String.trim()
  end

  defp hub_status(overrides \\ %{}) do
    Map.merge(
      %{
        phase: :idle,
        recovered?: true,
        mesh_up?: true,
        active_dests: [],
        in_flight: nil,
        held: [],
        streaming: [],
        stats: stats(),
        playout_dropped: 0,
        holdoff_ms: nil,
        send_interval_ms: 120
      },
      overrides
    )
  end

  defp stats(overrides \\ %{}) do
    Map.merge(
      %{frames_in: 0, coalesced: 0, ignored: 0, sent: 0, aired: 0, dropped: 0, failed: 0},
      overrides
    )
  end

  defp receiver_status(overrides \\ %{}) do
    Map.merge(
      %{
        protocol: :ddp,
        ip: {0, 0, 0, 0},
        port: 4048,
        claim?: false,
        active_source: nil,
        universes: [],
        unicast_only: [],
        max_memberships: 0,
        joined: 0,
        counters: %{}
      },
      overrides
    )
  end

  # ── Subsystem down, loading ─────────────────────────────────────────────

  describe "with the subsystem down" do
    test "says the settings can't be shown, offers no controls, and Retry loads them",
         %{conn: conn} = ctx do
      view = mount_tab(conn)

      assert has_element?(view, "#led-stream-unavailable", "isn't available on this device")
      assert has_element?(view, "#led-stream-state", "Unavailable")
      refute has_element?(view, "#led-stream-enabled")
      refute has_element?(view, "#led-stream-protocols")
      refute has_element?(view, "#led-stream-map")
      refute has_element?(view, "#led-stream-timing")

      start_store(ctx)
      click(view, "#led-stream-retry")
      _ = render_async(view, 3_000)

      refute has_element?(view, "#led-stream-unavailable")
      assert has_element?(view, "#led-stream-enabled[aria-checked=false]")
      # Store up, Hub and receivers not: off is still just off.
      assert has_element?(view, "#led-stream-state", "Off")
    end

    test "Retry while the store is still down keeps saying so", %{conn: conn} do
      view = mount_tab(conn)

      click(view, "#led-stream-retry")
      _ = render_async(view, 3_000)

      assert has_element?(view, "#led-stream-unavailable", "isn't available on this device")
      refute has_element?(view, "#led-stream-enabled")
    end

    test "a store that doesn't answer the read says so", %{conn: conn} do
      put_ui_env(read_timeout_ms: 50)
      start_fake_store(fetch: :hang)

      view = mount_tab(conn)

      assert has_element?(view, "#led-stream-unavailable", "didn't load in time")
      refute has_element?(view, "#led-stream-enabled")
    end

    test "the store is read off the LiveView, and only once connected", %{conn: conn} do
      start_fake_store([])

      html = conn |> get("/bluetooth") |> html_response(200)
      assert html =~ "Loading the LED stream settings"
      refute_received {:store_call, :fetch_settings}

      _view = mount_tab(conn)
      assert_received {:store_call, :fetch_settings}
    end
  end

  # ── Settings ────────────────────────────────────────────────────────────

  describe "settings" do
    setup ctx do
      start_store(ctx)
      {:ok, _} = TuyaMesh.upload(KeyLeak.json())
      :ok
    end

    test "the enable toggle writes the value it shows the user choosing", %{conn: conn} do
      view = mount_tab(conn)
      assert has_element?(view, "#led-stream-enabled[aria-checked=false][phx-value-on=true]")

      click(view, "#led-stream-enabled")
      _ = render_async(view, 3_000)
      assert stored().enabled?
      assert has_element?(view, "#led-stream-enabled[aria-checked=true][phx-value-on=false]")

      click(view, "#led-stream-enabled")
      _ = render_async(view, 3_000)
      refute stored().enabled?
      assert has_element?(view, "#led-stream-enabled[aria-checked=false]")
    end

    test "a click made before another writer's change still writes what it showed",
         %{conn: conn} do
      view = mount_tab(conn)
      # HA turns the receivers on; this tab still shows them off.
      :ok = LedStream.Store.put_settings(%{enabled?: true})

      # The click made while it showed "off" means "on": idempotent.
      push(view, "toggle_enabled", %{"on" => "true"})
      _ = render_async(view, 3_000)
      assert stored().enabled?
    end

    test "protocols write as ticked", %{conn: conn} do
      view = mount_tab(conn)

      view |> protocols_form(["", "ddp"]) |> render_change()
      _ = render_async(view, 3_000)
      assert stored().protocols == [:ddp]
      assert has_element?(view, "#led-stream-protocols input[value=ddp][checked]")
      refute has_element?(view, "#led-stream-protocols input[value=e131][checked]")

      view |> protocols_form(["", "ddp", "e131"]) |> render_change()
      _ = render_async(view, 3_000)
      assert stored().protocols == [:ddp, :e131]
    end

    test "unticking the last protocol is refused and the box re-rendered ticked",
         %{conn: conn} do
      :ok = LedStream.Store.put_settings(%{protocols: [:ddp]})
      view = mount_tab(conn)
      before = protocols_form_id(view)

      view |> protocols_form([""]) |> render_change()

      assert stored().protocols == [:ddp]
      assert has_element?(view, "#led-stream-error", "Keep at least one protocol on.")
      # A new form id: the browser replaces the form, so the box it
      # unticked shows ticked again.
      refute protocols_form_id(view) == before
      assert has_element?(view, "#led-stream-protocols input[value=ddp][checked]")
    end

    test "another writer's change shows without a reload", %{conn: conn} do
      view = mount_tab(conn)

      :ok = LedStream.Store.put_settings(%{enabled?: true, delay_ms: 120})
      settle_broadcast(view)

      assert has_element?(view, "#led-stream-enabled[aria-checked=true]")
      assert has_element?(view, "#led-stream-timing input[name='timing[delay_ms]'][value='120']")
    end

    test "crafted non-text params are ignored, never crash the page", %{conn: conn} do
      view = mount_tab(conn)

      push(view, "timing_change", %{"timing" => %{"delay_ms" => ["9"], "silence_ms" => %{}}})
      push(view, "timing_save", %{"timing" => %{"delay_ms" => ["9"]}})
      push(view, "set_protocols", %{"protocols" => %{"a" => "ddp"}})
      push(view, "toggle_enabled", %{"on" => ["true"]})
      push(view, "map_mode", %{"mode" => ["map"]})
      push(view, "map_add", %{"dest" => %{"x" => "all"}})

      assert Process.alive?(view.pid)
      assert stored() == LedStream.Store.defaults()
    end
  end

  describe "writes against a failing store" do
    test "a refusal the form didn't foresee marks its field", %{conn: conn} do
      start_fake_store(put: {:error, {:bad_setting, :delay_ms}})
      view = mount_tab(conn)

      view |> timing(%{delay_ms: "100"}) |> render_submit()
      _ = render_async(view, 3_000)

      assert_received {:store_call, {:put_settings, %{delay_ms: 100}}}
      assert has_element?(view, "#led-stream-timing-error", "That wasn't saved")
      assert has_element?(view, "#led-stream-timing-delay_ms-field", "Must be from 0 to 500 ms.")
      assert has_element?(view, "input[name='timing[delay_ms]'][value='100']")
    end

    test "a write timeout says it may still land and re-renders the controls",
         %{conn: conn} do
      put_ui_env(write_timeout_ms: 50)
      start_fake_store(put: :hang)
      view = mount_tab(conn)
      before = protocols_form_id(view)

      view |> protocols_form(["", "ddp"]) |> render_change()
      _ = render_async(view, 3_000)

      assert has_element?(view, "#led-stream-error", "didn't answer in time")
      assert has_element?(view, "#led-stream-error", "may still have been applied")
      refute protocols_form_id(view) == before
      assert has_element?(view, "#led-stream-protocols input[value=e131][checked]")

      click(view, "#led-stream-enabled")
      _ = render_async(view, 3_000)
      assert has_element?(view, "#led-stream-error", "didn't answer in time")
      assert has_element?(view, "#led-stream-enabled[aria-checked=false]")
    end

    test "a wedged store doesn't hold up other events", %{conn: conn} do
      # Long enough that a write made in the LiveView would still block
      # every event below.
      put_ui_env(write_timeout_ms: 30_000)
      start_fake_store(put: :hang)
      {:ok, _} = TuyaMesh.upload(KeyLeak.json())
      view = mount_tab(conn)

      click(view, "#led-stream-enabled")
      assert_received {:store_call, {:put_settings, %{enabled?: true}}}
      # Saving is under way: the controls wait for it.
      assert has_element?(view, "#led-stream-enabled[disabled]")

      add(view, "group:1")
      assert rows(view) == ["path and post"]
      view |> timing(%{delay_ms: "80"}) |> render_change()
      assert has_element?(view, "#led-stream-timing button[type=submit]")
      refute has_element?(view, "#led-stream-error")
    end

    test "after a save whose re-read fails, the form keeps the saved values",
         %{conn: conn} do
      start_fake_store([])
      view = mount_tab(conn)
      :ok = FakeStore.set(:fetch, {:error, :unavailable})

      view |> timing(%{delay_ms: "150"}) |> render_submit()
      _ = render_async(view, 3_000)
      # A change notice whose read fails changes nothing shown.
      Phoenix.PubSub.broadcast(
        UniversalProxy.PubSub,
        LedStream.Store.topic(),
        {:led_stream_store, :settings_changed}
      )

      settle_broadcast(view)

      assert has_element?(view, "#led-stream-timing-msg", "Saved.")
      assert has_element?(view, "input[name='timing[delay_ms]'][value='150']")
      refute has_element?(view, "#led-stream-timing button[type=submit]")
    end
  end

  # ── Pixel map ───────────────────────────────────────────────────────────

  describe "a write answered late" do
    setup do
      # The held write must outlast the test.
      put_ui_env(write_timeout_ms: 30_000)
      start_fake_store(put: :hold)
      {:ok, _} = TuyaMesh.upload(KeyLeak.json())
      :ok
    end

    test "a newer value stored elsewhere before the ack wins", %{conn: conn} do
      view = mount_tab(conn)
      click(view, "#led-stream-enabled")
      assert_receive {:store_call, {:put_settings, %{enabled?: true}}}

      # Another writer turns it back off, and its notice is read before
      # this write's ack arrives.
      notify_settings_changed(view)
      drain_store_calls()
      :ok = FakeStore.release_put(:ok)

      assert_receive {:store_call, :fetch_settings}
      eventually(fn -> has_element?(view, "#led-stream-enabled[aria-checked=false]") end)
    end

    test "a timing edit made while saving survives the ack", %{conn: conn} do
      view = mount_tab(conn)
      view |> timing(%{delay_ms: "100"}) |> render_submit()
      assert_receive {:store_call, {:put_settings, %{delay_ms: 100}}}

      view |> timing(%{delay_ms: "200"}) |> render_change()
      :ok = FakeStore.release_put(:ok)
      _ = render_async(view, 3_000)

      assert has_element?(view, "input[name='timing[delay_ms]'][value='200']")
      assert has_element?(view, "#led-stream-timing button[type=submit]")
    end

    test "the same change sent twice from one render is written once, quietly",
         %{conn: conn} do
      view = mount_tab(conn)
      push(view, "toggle_enabled", %{"on" => "true"})
      push(view, "toggle_enabled", %{"on" => "true"})
      assert_receive {:store_call, {:put_settings, %{enabled?: true}}}
      refute_received {:store_call, {:put_settings, _}}
      refute has_element?(view, "#led-stream-error")

      # A different change meanwhile is still refused.
      push(view, "toggle_enabled", %{"on" => "false"})
      assert has_element?(view, "#led-stream-error", "still being saved")
    end

    test "undoing the saved map while saving stays a draft over it", %{conn: conn} do
      view = mount_tab(conn)
      add(view, "group:1")
      click(view, "#led-stream-map-save")
      assert_receive {:store_call, {:put_settings, %{pixel_map: saved}}}
      assert saved == %{mode: :mirror, pixels: [{:group, 1}]}

      # Back to the empty map still stored: a draft against the save.
      click(view, row("group:1") <> " button[phx-click=map_remove]")
      assert render(view) =~ "Unsaved changes."
      :ok = FakeStore.set(:fetch, {:ok, %{LedStream.Store.defaults() | pixel_map: saved}})
      notify_settings_changed(view)
      assert rows(view) == []
      :ok = FakeStore.release_put(:ok)
      _ = render_async(view, 3_000)

      assert rows(view) == []
      assert render(view) =~ "Unsaved changes."
      refute has_element?(view, "#led-stream-map-conflict")
    end

    test "a map edit made while saving stays a draft over the saved map", %{conn: conn} do
      view = mount_tab(conn)
      click(view, "#led-stream-map input[value=map]")
      add(view, "all")
      click(view, "#led-stream-map-save")
      assert_receive {:store_call, {:put_settings, %{pixel_map: saved}}}

      add(view, "group:1")
      # This write's own change notice is read before its ack.
      :ok = FakeStore.set(:fetch, {:ok, %{LedStream.Store.defaults() | pixel_map: saved}})
      notify_settings_changed(view)
      :ok = FakeStore.release_put(:ok)
      _ = render_async(view, 3_000)

      assert rows(view) == ["Every bulb", "path and post"]
      assert render(view) =~ "Unsaved changes."
      refute has_element?(view, "#led-stream-map-conflict")

      # The draft's base is now the saved map: discarding returns to it.
      click(view, "#led-stream-map-discard")
      assert rows(view) == ["Every bulb"]
    end
  end

  describe "pixel map" do
    setup ctx do
      start_store(ctx)
      {:ok, _} = TuyaMesh.upload(KeyLeak.json())
      :ok
    end

    test "add, reorder, remove and save a map in order", %{conn: conn} do
      view = mount_tab(conn)
      assert has_element?(view, "#led-stream-map-hint", "every bulb follows it")

      click(view, "#led-stream-map input[value=map]")
      add(view, "bulb:#{@mac3}")
      add(view, "group:1")
      add(view, "bulb:#{@mac2}")
      assert rows(view) == ["post spot 1", "path and post", "path light 2"]
      assert has_element?(view, "#led-stream-map-hint", "The sender sees 3 pixels.")
      assert has_element?(view, "#led-stream-map", "Unsaved changes.")
      # Nothing is written before Save.
      assert stored().pixel_map == %{mode: :mirror, pixels: []}

      # The first can't go up, the last can't go down.
      assert has_element?(view, row("bulb:#{@mac3}") <> " button[phx-value-dir=up][disabled]")
      assert has_element?(view, row("bulb:#{@mac2}") <> " button[phx-value-dir=down][disabled]")
      push(view, "map_move", %{"dest" => "bulb:#{@mac3}", "dir" => "up"})
      push(view, "map_move", %{"dest" => "bulb:#{@mac2}", "dir" => "down"})
      assert rows(view) == ["post spot 1", "path and post", "path light 2"]

      click(view, row("bulb:#{@mac2}") <> " button[phx-value-dir=up]")
      assert rows(view) == ["post spot 1", "path light 2", "path and post"]
      click(view, row("bulb:#{@mac3}") <> " button[phx-value-dir=down]")
      assert rows(view) == ["path light 2", "post spot 1", "path and post"]
      click(view, row("bulb:#{@mac3}") <> " button[phx-click=map_remove]")
      assert rows(view) == ["path light 2", "path and post"]

      # A light already listed isn't offered again.
      refute has_element?(view, "#led-stream-map-add option[value='bulb:#{@mac2}']")
      assert has_element?(view, "#led-stream-map-add option[value='bulb:#{@mac3}']")

      click(view, "#led-stream-map-save")
      _ = render_async(view, 3_000)

      assert stored().pixel_map == %{mode: :map, pixels: [{:node, @mac2}, {:group, 1}]}
      assert has_element?(view, "#led-stream-msg", "Pixel map saved.")
      refute has_element?(view, "#led-stream-map", "Unsaved changes.")
    end

    test "mirror mode saves its listed lights; Discard drops a draft", %{conn: conn} do
      view = mount_tab(conn)

      add(view, "group:1")
      click(view, "#led-stream-map-save")
      _ = render_async(view, 3_000)
      assert stored().pixel_map == %{mode: :mirror, pixels: [{:group, 1}]}

      add(view, "all")
      assert rows(view) == ["path and post", "Every bulb"]
      click(view, "#led-stream-map-discard")
      assert rows(view) == ["path and post"]
      assert stored().pixel_map == %{mode: :mirror, pixels: [{:group, 1}]}
    end

    test "an empty map is refused inline, naming the problem", %{conn: conn} do
      view = mount_tab(conn)

      click(view, "#led-stream-map input[value=map]")
      click(view, "#led-stream-map-save")

      assert has_element?(view, "#led-stream-map-error", "Map mode needs at least one light.")
      assert stored().pixel_map == %{mode: :mirror, pixels: []}
    end

    test "a stored light no longer in the mesh is labelled and can be removed", %{conn: conn} do
      :ok =
        LedStream.Store.put_settings(%{
          pixel_map: %{mode: :map, pixels: [{:node, "AABBCCDDEEFF"}, {:group, 9}]}
        })

      view = mount_tab(conn)
      assert rows(view) == ["AABBCCDDEEFF (not in the mesh)", "Group 9 (not in the mesh)"]

      click(view, row("bulb:AABBCCDDEEFF") <> " button[phx-click=map_remove]")
      click(view, "#led-stream-map-save")
      _ = render_async(view, 3_000)
      assert stored().pixel_map == %{mode: :map, pixels: [{:group, 9}]}
    end

    test "a light stored by label isn't offered again by MAC", %{conn: conn} do
      :ok =
        LedStream.Store.put_settings(%{
          pixel_map: %{mode: :map, pixels: [{:node, "post spot 1"}]}
        })

      view = mount_tab(conn)

      assert rows(view) == ["post spot 1"]
      refute has_element?(view, "#led-stream-map-add option[value='bulb:#{@mac3}']")
      assert has_element?(view, "#led-stream-map-add option[value='bulb:#{@mac2}']")
    end

    test "a bulb stored by a MAC spelled another way is that bulb", %{conn: conn} do
      :ok =
        LedStream.Store.put_settings(%{
          pixel_map: %{mode: :map, pixels: [{:node, "dc:23:53:0f:b3:4a"}]}
        })

      view = mount_tab(conn)

      assert rows(view) == ["path light 2"]
      refute has_element?(view, "#led-stream-map-add option[value='bulb:#{@mac2}']")
      push(view, "map_add", %{"dest" => "bulb:#{@mac2}"})
      assert rows(view) == ["path light 2"]
    end

    test "crafted adds, duplicates and malformed rows change nothing", %{conn: conn} do
      view = mount_tab(conn)
      add(view, "bulb:#{@mac2}")

      push(view, "map_add", %{"dest" => "bulb:not-a-bulb"})
      # Already listed: not offered, so not added twice.
      push(view, "map_add", %{"dest" => "bulb:#{@mac2}"})
      push(view, "map_remove", %{"dest" => %{"a" => 1}})
      push(view, "map_remove", %{"dest" => "bulb:#{@mac3}"})
      push(view, "map_remove", %{"index" => "0"})
      push(view, "map_move", %{"dest" => ["bulb:#{@mac2}"], "dir" => "down"})
      push(view, "map_move", %{"dest" => "bulb:#{@mac2}", "dir" => "sideways"})

      assert rows(view) == ["path light 2"]
      assert Process.alive?(view.pid)
    end

    test "row events name their light, so clicks on a stale list hit the right one",
         %{conn: conn} do
      view = mount_tab(conn)
      click(view, "#led-stream-map input[value=map]")
      add(view, "bulb:#{@mac3}")
      add(view, "group:1")
      add(view, "bulb:#{@mac2}")
      assert rows(view) == ["post spot 1", "path and post", "path light 2"]

      # Two removes sent from the same render: the first and second rows.
      push(view, "map_remove", %{"dest" => "bulb:#{@mac3}"})
      push(view, "map_remove", %{"dest" => "group:1"})
      assert rows(view) == ["path light 2"]
      # A row already gone is ignored.
      push(view, "map_remove", %{"dest" => "bulb:#{@mac3}"})
      assert rows(view) == ["path light 2"]

      add(view, "group:1")
      add(view, "bulb:#{@mac3}")
      # Two "up" clicks on the last row of one render move that light twice.
      push(view, "map_move", %{"dest" => "bulb:#{@mac3}", "dir" => "up"})
      push(view, "map_move", %{"dest" => "bulb:#{@mac3}", "dir" => "up"})
      assert rows(view) == ["post spot 1", "path light 2", "path and post"]
    end

    test "another writer's change leaves an open draft alone", %{conn: conn} do
      view = mount_tab(conn)
      click(view, "#led-stream-map input[value=map]")
      add(view, "group:1")

      :ok = LedStream.Store.put_settings(%{enabled?: true})
      settle_broadcast(view)

      assert rows(view) == ["path and post"]
      assert has_element?(view, "#led-stream-map", "Unsaved changes.")
      refute has_element?(view, "#led-stream-map-conflict")
      assert has_element?(view, "#led-stream-enabled[aria-checked=true]")
    end

    test "a draft another writer saved as it is stops being a draft", %{conn: conn} do
      view = mount_tab(conn)
      add(view, "group:1")
      assert has_element?(view, "#led-stream-map", "Unsaved changes.")

      :ok = LedStream.Store.put_settings(%{pixel_map: %{mode: :mirror, pixels: [{:group, 1}]}})
      settle_broadcast(view)

      refute has_element?(view, "#led-stream-map", "Unsaved changes.")
      refute has_element?(view, "#led-stream-map-conflict")
      assert rows(view) == ["path and post"]
    end

    test "a draft over a map changed elsewhere says so; Save or Discard decides",
         %{conn: conn} do
      view = mount_tab(conn)
      add(view, "group:1")

      other = %{mode: :map, pixels: [{:node, @mac3}]}
      :ok = LedStream.Store.put_settings(%{pixel_map: other})
      settle_broadcast(view)

      assert has_element?(view, "#led-stream-map-conflict", "changed elsewhere")
      assert rows(view) == ["path and post"]
      assert stored().pixel_map == other

      click(view, "#led-stream-map-discard")
      assert rows(view) == ["post spot 1"]
      refute has_element?(view, "#led-stream-map-conflict")

      add(view, "group:1")
      :ok = LedStream.Store.put_settings(%{pixel_map: %{mode: :mirror, pixels: []}})
      settle_broadcast(view)
      assert has_element?(view, "#led-stream-map-conflict")

      click(view, "#led-stream-map-save")
      _ = render_async(view, 3_000)
      assert stored().pixel_map == %{mode: :map, pixels: [{:node, @mac3}, {:group, 1}]}
      refute has_element?(view, "#led-stream-map-conflict")
    end
  end

  # ── Timing and sources ──────────────────────────────────────────────────

  describe "timing and sources" do
    setup ctx do
      start_store(ctx)
      :ok
    end

    test "shows the stored values; Save is offered only for a valid change", %{conn: conn} do
      view = mount_tab(conn)

      assert has_element?(view, "input[name='timing[delay_ms]'][value='0']")
      assert has_element?(view, "input[name='timing[silence_ms]'][value='2500']")
      assert has_element?(view, "input[name='timing[window_ms]'][value='']")
      assert has_element?(view, "label[for='led-stream-timing_delay_ms']", "Delay (ms)")
      refute has_element?(view, "#led-stream-timing button[type=submit]")

      view |> timing(%{delay_ms: "80"}) |> render_change()
      assert has_element?(view, "#led-stream-timing button[type=submit]")
    end

    test "out-of-range and malformed values are shown on their field and not written",
         %{conn: conn} do
      view = mount_tab(conn)

      view
      |> timing(%{
        delay_ms: "900",
        silence_ms: "abc",
        window_ms: "5",
        allowed_sources: "192.168.1.0/24\nbogus"
      })
      |> render_change()

      assert has_element?(view, "#led-stream-timing-delay_ms-field", "Must be from 0 to 500 ms.")

      assert has_element?(
               view,
               "#led-stream-timing-silence_ms-field",
               "Enter a whole number of milliseconds."
             )

      assert has_element?(
               view,
               "#led-stream-timing-window_ms-field",
               "Must be from 20 to 3000 ms, or blank."
             )

      assert has_element?(
               view,
               "#led-stream-timing-allowed_sources-field",
               "“bogus” isn't an IPv4 address or range."
             )

      refute has_element?(view, "#led-stream-timing button[type=submit]")

      view |> timing(%{}) |> render_submit()
      assert stored() == LedStream.Store.defaults()
    end

    test "a valid save writes only the changed fields", %{conn: conn} do
      view = mount_tab(conn)
      # Another writer's change to a field this form doesn't edit.
      :ok = LedStream.Store.put_settings(%{enabled?: true})
      settle_broadcast(view)

      view
      |> timing(%{
        delay_ms: "150",
        window_ms: "200",
        allowed_sources: "192.168.1.20, 10.0.0.0/8"
      })
      |> render_submit()

      _ = render_async(view, 3_000)

      assert %{
               enabled?: true,
               delay_ms: 150,
               silence_ms: 2_500,
               window_ms: 200,
               allowed_sources: ["192.168.1.20", "10.0.0.0/8"]
             } = stored()

      assert has_element?(view, "#led-stream-timing-msg", "Saved.")
      assert has_element?(view, "textarea[name='timing[allowed_sources]']", "10.0.0.0/8")

      # Blank window goes back to automatic.
      view |> timing(%{window_ms: " "}) |> render_submit()
      _ = render_async(view, 3_000)
      assert stored().window_ms == nil
    end

    test "another writer's change keeps the fields being edited", %{conn: conn} do
      view = mount_tab(conn)
      view |> timing(%{delay_ms: "80"}) |> render_change()

      :ok = LedStream.Store.put_settings(%{silence_ms: 3_000, delay_ms: 40})
      settle_broadcast(view)

      assert has_element?(view, "input[name='timing[delay_ms]'][value='80']")
      assert has_element?(view, "input[name='timing[silence_ms]'][value='3000']")
      assert has_element?(view, "#led-stream-timing button[type=submit]")
    end

    test "a field whose text means the stored value follows another writer",
         %{conn: conn} do
      view = mount_tab(conn)

      view
      |> timing(%{allowed_sources: "192.168.1.20, 10.0.0.0/8", window_ms: " 200 "})
      |> render_submit()

      _ = render_async(view, 3_000)
      assert stored().allowed_sources == ["192.168.1.20", "10.0.0.0/8"]
      # Written differently, but the stored delay and silence.
      view |> timing(%{delay_ms: "000", silence_ms: " 2500"}) |> render_change()

      :ok =
        LedStream.Store.put_settings(%{
          allowed_sources: ["192.168.1.20"],
          window_ms: 300,
          delay_ms: 40,
          silence_ms: 3_000
        })

      settle_broadcast(view)

      refute has_element?(view, "textarea[name='timing[allowed_sources]']", "10.0.0.0/8")
      assert has_element?(view, "input[name='timing[window_ms]'][value='300']")
      assert has_element?(view, "input[name='timing[delay_ms]'][value='40']")
      assert has_element?(view, "input[name='timing[silence_ms]'][value='3000']")
      refute has_element?(view, "#led-stream-timing button[type=submit]")

      # An unrelated save doesn't bring the removed source back.
      view |> timing(%{silence_ms: "4000"}) |> render_submit()
      _ = render_async(view, 3_000)
      assert %{silence_ms: 4_000, allowed_sources: ["192.168.1.20"]} = stored()
    end

    test "a save the store can't take is reported inline", %{conn: conn} do
      view = mount_tab(conn)
      stop_supervised!(LedStream.Store)

      view |> timing(%{delay_ms: "100"}) |> render_submit()
      _ = render_async(view, 3_000)

      assert has_element?(view, "#led-stream-timing-error", "Nothing was saved.")
      assert has_element?(view, "input[name='timing[delay_ms]'][value='100']")
    end
  end

  # ── Live status ─────────────────────────────────────────────────────────

  describe "live status" do
    setup ctx do
      start_store(ctx)
      :ok = LedStream.Store.put_settings(%{enabled?: true})
      :ok
    end

    test "a configured receiver in restart backoff reads as restarting", %{conn: conn} do
      start_supervised!({FakeHub, {self(), hub_status(%{phase: :idle})}})

      # The manager lists only running receivers: E1.31 is between restarts.
      start_supervised!(
        {FakeManager, %{protocols: [:ddp, :e131], receivers: %{ddp: receiver_status()}}}
      )

      view = mount_tab(conn)
      assert has_element?(view, "#led-stream-lines", "DDP: listening on UDP 4048.")
      assert has_element?(view, "#led-stream-lines", "E1.31: restarting.")
      assert has_element?(view, "#led-stream-state", "Listening")
    end

    test "with no configured receiver listening the card doesn't say Listening",
         %{conn: conn} do
      start_supervised!({FakeHub, {self(), hub_status(%{phase: :idle})}})
      start_supervised!({FakeManager, %{protocols: [:ddp, :e131], receivers: %{}}})

      view = mount_tab(conn)
      assert has_element?(view, "#led-stream-lines", "DDP: restarting.")
      assert has_element?(view, "#led-stream-lines", "E1.31: restarting.")
      assert has_element?(view, "#led-stream-state", "Not listening")
      refute has_element?(view, "#led-stream-state", "Listening")
    end

    test "the source is the claiming receiver's, not a silent one's old sender",
         %{conn: conn} do
      start_supervised!(
        {FakeHub, {self(), hub_status(%{phase: :streaming, active_dests: [:broadcast]})}}
      )

      # DDP's sender fell silent and E1.31 took the claim over: DDP still
      # remembers its last sender.
      start_supervised!(
        {FakeManager,
         %{
           protocols: [:ddp, :e131],
           receivers: %{
             ddp: receiver_status(%{active_source: {{192, 168, 1, 50}, :ddp}}),
             e131:
               receiver_status(%{
                 protocol: :e131,
                 port: 5568,
                 claim?: true,
                 active_source: {{192, 168, 1, 60}, :e131}
               })
           }
         }}
      )

      view = mount_tab(conn)
      assert stat(view, "source") == "192.168.1.60 (E1.31)"
    end

    test "with no receiver holding the claim the source is None", %{conn: conn} do
      start_supervised!({FakeHub, {self(), hub_status(%{phase: :idle})}})

      start_supervised!(
        {FakeManager,
         %{
           protocols: [:ddp],
           receiver: receiver_status(%{active_source: {{192, 168, 1, 50}, :ddp}})
         }}
      )

      view = mount_tab(conn)
      assert stat(view, "source") == "None"
    end

    test "streaming: state, source, rates from two samples, drops and budget",
         %{conn: conn} do
      start_supervised!(
        {FakeHub, {self(), hub_status(%{phase: :streaming, active_dests: [:broadcast]})}}
      )

      start_supervised!(
        {FakeManager,
         %{
           protocols: [:ddp],
           receiver: receiver_status(%{claim?: true, active_source: {{192, 168, 1, 50}, :ddp}})
         }}
      )

      view = mount_tab(conn)
      assert has_element?(view, "#led-stream-state", "Streaming")
      assert has_element?(view, "#led-stream-state[aria-live=polite]")
      assert stat(view, "source") == "192.168.1.50 (DDP)"
      assert has_element?(view, "#led-stream-lines", "DDP: listening on UDP 4048.")
      assert has_element?(view, "#led-stream-lines", "Streaming to 1 light.")
      # One sample: no rates yet.
      assert stat(view, "in") == "–"
      assert stat(view, "budget") == "–"

      # 2 s later: 100 frames in, 8 aired, 10 sent at one per 120 ms
      # (8.33/s at most).
      set_clock(3_000)

      FakeHub.set(
        hub_status(%{
          phase: :streaming,
          stats: stats(%{frames_in: 100, sent: 10, aired: 8, dropped: 1, failed: 1}),
          playout_dropped: 3
        })
      )

      refresh(view)

      assert stat(view, "in") == "50.0/s"
      assert stat(view, "out") == "4.0/s"
      assert stat(view, "dropped") == "5"
      assert stat(view, "budget") == "60%"
    end

    test "the budget follows the Hub's real send spacing", %{conn: conn} do
      start_supervised!(
        {FakeHub, {self(), hub_status(%{phase: :streaming, send_interval_ms: 500})}}
      )

      view = mount_tab(conn)
      set_clock(3_000)

      FakeHub.set(
        hub_status(%{phase: :streaming, send_interval_ms: 500, stats: stats(%{sent: 2})})
      )

      refresh(view)

      # 1 send/s against at most 2/s.
      assert stat(view, "budget") == "50%"
    end

    test "rates need two samples of one Hub over some time", %{conn: conn} do
      start_supervised!({FakeHub, {self(), hub_status(%{phase: :streaming})}})
      view = mount_tab(conn)

      # No time between the samples.
      FakeHub.set(hub_status(%{phase: :streaming, stats: stats(%{frames_in: 10})}))
      refresh(view)
      assert stat(view, "in") == "–"

      # The counters went back (the Hub reset them).
      set_clock(2_000)
      FakeHub.set(hub_status(%{phase: :streaming, stats: stats(%{frames_in: 2})}))
      refresh(view)
      assert stat(view, "in") == "–"

      # A new Hub process, even one already past the old counts.
      stop_supervised!(FakeHub)

      start_supervised!(
        {FakeHub, {self(), hub_status(%{phase: :streaming, stats: stats(%{frames_in: 500})})}}
      )

      set_clock(3_000)
      refresh(view)
      assert stat(view, "in") == "–"

      set_clock(4_000)
      FakeHub.set(hub_status(%{phase: :streaming, stats: stats(%{frames_in: 530})}))
      refresh(view)
      assert stat(view, "in") == "30.0/s"
    end

    test "other phases and states of the Hub", %{conn: conn} do
      start_supervised!({FakeHub, {self(), hub_status(%{phase: :entering})}})
      start_supervised!({FakeManager, %{protocols: [:ddp], receiver: receiver_status()}})
      view = mount_tab(conn)
      assert has_element?(view, "#led-stream-state", "Starting")

      FakeHub.set(hub_status(%{phase: :restoring}))
      refresh(view)
      assert has_element?(view, "#led-stream-state", "Restoring bulbs")

      FakeHub.set(hub_status(%{mesh_up?: false}))
      refresh(view)
      assert has_element?(view, "#led-stream-lines", "The mesh isn't running")

      FakeHub.set(hub_status(%{recovered?: false}))
      refresh(view)
      assert has_element?(view, "#led-stream-lines", "restart")

      FakeHub.set(hub_status())
      refresh(view)
      assert has_element?(view, "#led-stream-state", "Listening")
      refute has_element?(view, "#led-stream-lines", "restart")
    end

    test "a wedged Hub or manager reads as not answering", %{conn: conn} do
      start_supervised!({FakeHub, {self(), :hang}})
      start_supervised!({FakeManager, :hang})

      view = mount_tab(conn)
      assert has_element?(view, "#led-stream-lines", "The LED stream service isn't answering.")
      assert has_element?(view, "#led-stream-lines", "The receivers aren't answering.")
      assert has_element?(view, "#led-stream-state", "Unavailable")
    end

    test "a Hub holding the status call doesn't hold up the card", %{conn: conn} do
      put_ui_env(status_timeout_ms: 30_000)
      start_supervised!({FakeHub, {self(), :hold}})

      {:ok, view, _html} = live(conn, "/bluetooth")
      assert_receive :hub_status_call, 1_000
      eventually(fn -> has_element?(view, "#led-stream-enabled") end)
      assert has_element?(view, "#led-stream-state", "Checking…")

      # The sample is still out (for up to 30 s), and the card still
      # takes and saves a change.
      click(view, "#led-stream-enabled")
      eventually(fn -> not stored().enabled? end)
      eventually(fn -> has_element?(view, "#led-stream-enabled[aria-checked=false]") end)
      assert FakeHub.calls() == 1

      :ok = FakeHub.release(hub_status())
    end

    test "one sample at a time: refreshes while one is out are dropped", %{conn: conn} do
      put_ui_env(status_timeout_ms: 30_000)
      start_supervised!({FakeHub, {self(), :hold}})
      start_supervised!({FakeManager, %{protocols: [:ddp], receiver: receiver_status()}})

      {:ok, view, _html} = live(conn, "/bluetooth")
      assert_receive :hub_status_call, 1_000

      send_component(view, refresh_status: true)
      send_component(view, refresh_status: true)
      _ = render(view)

      :ok = FakeHub.release(hub_status())
      _ = render_async(view, 3_000)

      assert FakeHub.calls() == 1
      assert has_element?(view, "#led-stream-state", "Listening")
    end

    test "a sample that crashes reads as unavailable, and the next one recovers",
         %{conn: conn} do
      start_supervised!({FakeHub, {self(), hub_status()}})
      start_supervised!({FakeManager, :garbage})

      # The crashed task's report is expected.
      {view, _log} = with_log(fn -> mount_tab(conn) end)
      assert has_element?(view, "#led-stream-lines", "The status couldn't be read.")
      assert has_element?(view, "#led-stream-state", "Unavailable")

      stop_supervised!(FakeManager)
      start_supervised!({FakeManager, %{protocols: [:ddp], receiver: receiver_status()}})
      refresh(view)

      refute has_element?(view, "#led-stream-lines", "couldn't be read")
      assert has_element?(view, "#led-stream-state", "Listening")
    end

    test "a receiver that doesn't answer is named", %{conn: conn} do
      start_supervised!({FakeHub, {self(), hub_status()}})
      # Manager.status asks each receiver with its own 1 s bound.
      start_supervised!({FakeManager, %{protocols: [:ddp], receiver: :hang}})

      view = mount_tab(conn)

      assert has_element?(view, "#led-stream-lines", "DDP: not answering.")
      assert has_element?(view, "#led-stream-state", "Not listening")
    end

    test "with no Hub or receivers running, an enabled stream reads Unavailable",
         %{conn: conn} do
      view = mount_tab(conn)

      assert has_element?(view, "#led-stream-state", "Unavailable")
      assert has_element?(view, "#led-stream-lines", "The receivers aren't running.")
      refute has_element?(view, "#led-stream-stats")
    end
  end
end
