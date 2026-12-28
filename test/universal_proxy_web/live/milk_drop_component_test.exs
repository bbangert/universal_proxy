defmodule UniversalProxyWeb.MilkDropComponentTest do
  @moduledoc """
  The MilkDrop visualizer section on the Audio tab, against a real
  `UniversalProxy.MilkDrop.Store` (tmp DETS) and `UniversalProxy.MilkDrop.Pack`
  (tmp root, `Req.Test` stub) under their global names, which the host
  leaves free (`MilkDrop.Supervisor` is `:ignore` here). The flag is forced
  on with AudioLive's `:milkdrop_ui_override` app env.
  """

  # async: false — global process names, a shared Req.Test stub, the app
  # env override and global PubSub topics.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import Phoenix.ConnTest

  alias UniversalProxy.MilkDrop
  alias UniversalProxy.MilkDrop.{Pack, Store}

  @endpoint UniversalProxyWeb.Endpoint
  @pubsub UniversalProxy.PubSub
  @stub __MODULE__
  @version "2026.11.1"
  @url "https://example.test/up-milkdrop-pack-2026.11.1.tar.gz"

  @moduletag :tmp_dir

  setup {Req.Test, :set_req_test_to_shared}

  setup %{tmp_dir: tmp_dir} do
    Application.put_env(:universal_proxy, :milkdrop_ui_override, true)
    on_exit(fn -> Application.delete_env(:universal_proxy, :milkdrop_ui_override) end)

    start_supervised!(
      {Store, table: :milkdrop_component_test, dets_path: Path.join(tmp_dir, "settings.dets")}
    )

    {:ok,
     conn: build_conn(), root: Path.join(tmp_dir, "milkdrop"), src: Path.join(tmp_dir, "src")}
  end

  defp start_pack(root, pin) do
    tasks = start_supervised!(Task.Supervisor)

    start_supervised!(
      {Pack, root: root, pin: pin, task_supervisor: tasks, req_options: [plug: {Req.Test, @stub}]}
    )
  end

  defp good_pack(src) do
    File.mkdir_p!(src)
    path = Path.join(src, "pack.tar.gz")

    :ok =
      :erl_tar.create(
        to_charlist(path),
        [{~c"manifest.json", ~s({"presets":[]})}, {~c"presets/a.milk", "x"}],
        [:compressed]
      )

    File.read!(path)
  end

  defp pin(body),
    do: %{version: @version, url: @url, sha256: :crypto.hash(:sha256, body) |> Base.encode16()}

  defp extracted!(root) do
    dir = Path.join(root, @version)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "manifest.json"), "{}")
  end

  defp ready_pack(%{root: root}) do
    extracted!(root)
    start_pack(root, %{version: @version, url: @url, sha256: String.duplicate("a", 64)})
    :ok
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

  defp toggle_checked?(view, selector) do
    view |> element(selector) |> render() =~ ~s(aria-checked="true")
  end

  describe "visibility" do
    test "hidden while MilkDrop is disabled", %{conn: conn, root: root} do
      start_pack(root, nil)
      Application.put_env(:universal_proxy, :milkdrop_ui_override, false)

      {:ok, view, html} = live(conn, "/audio")
      refute html =~ "MilkDrop visualizer"
      refute has_element?(view, "#milkdrop")
    end

    test "hidden on the host without the override (an unsupported target)", %{conn: conn} do
      Application.delete_env(:universal_proxy, :milkdrop_ui_override)
      refute MilkDrop.enabled?()

      {:ok, _view, html} = live(conn, "/audio")
      refute html =~ "MilkDrop visualizer"
    end

    test "shown while enabled, with the defaults", %{conn: conn, root: root} do
      start_pack(root, nil)

      {:ok, view, html} = live(conn, "/audio")
      assert html =~ "MilkDrop visualizer"
      assert has_element?(view, "#milkdrop-rotate[value=\"20\"]")
      assert render(view) =~ "20 s"
      refute toggle_checked?(view, "#milkdrop-high-frequency")
    end
  end

  describe "pack status" do
    test "absent offers Download", %{conn: conn, root: root, src: src} do
      start_pack(root, pin(good_pack(src)))

      {:ok, view, _html} = live(conn, "/audio")
      assert render(view) =~ "Not downloaded"
      assert view |> element("#milkdrop-ensure") |> render() =~ "Download"
    end

    test "ready shows its version and no button", %{conn: conn} = ctx do
      ready_pack(ctx)

      {:ok, view, _html} = live(conn, "/audio")
      html = render(view)
      assert html =~ "Ready"
      assert html =~ "Version #{@version}"
      refute has_element?(view, "#milkdrop-ensure")
    end

    test "downloading and failed statuses arrive over PubSub", %{conn: conn, root: root} do
      start_pack(root, nil)
      {:ok, view, _html} = live(conn, "/audio")

      Phoenix.PubSub.broadcast(
        @pubsub,
        MilkDrop.pack_topic(),
        {:milkdrop_pack, {:downloading, 42}}
      )

      wait_until(fn -> has_element?(view, "#milkdrop-pack-progress[aria-valuenow=\"42\"]") end)
      assert render(view) =~ "Downloading"
      refute has_element?(view, "#milkdrop-ensure")

      Phoenix.PubSub.broadcast(
        @pubsub,
        MilkDrop.pack_topic(),
        {:milkdrop_pack, {:error, :checksum_mismatch}}
      )

      wait_until(fn -> render(view) =~ "The download didn&#39;t match its checksum." end)
      refute has_element?(view, "#milkdrop-pack-progress")
      assert view |> element("#milkdrop-ensure") |> render() =~ "Retry"

      # A restarted Pack announces its starting status the same way.
      Phoenix.PubSub.broadcast(
        @pubsub,
        MilkDrop.pack_topic(),
        {:milkdrop_pack_started, {:ready, "2026.12.0", "/x"}}
      )

      wait_until(fn -> render(view) =~ "Version 2026.12.0" end)
    end

    test "retrying shows why, when it retries, and a Retry button", %{conn: conn, root: root} do
      start_pack(root, nil)
      {:ok, view, _html} = live(conn, "/audio")

      broadcast = fn status ->
        Phoenix.PubSub.broadcast(@pubsub, MilkDrop.pack_topic(), {:milkdrop_pack, status})
      end

      broadcast.({:retrying, :network_down, 5_000})
      wait_until(fn -> render(view) =~ "Waiting for network…" end)
      assert render(view) =~ "Retrying"
      assert view |> element("#milkdrop-ensure") |> render() =~ "Retry"
      refute has_element?(view, "#milkdrop-pack-progress")

      broadcast.({:retrying, {:transport, :nxdomain}, 15_000})
      wait_until(fn -> render(view) =~ "Waiting for network… retrying in 15 s." end)

      broadcast.({:retrying, {:http_status, 503}, 60_000})
      wait_until(fn -> render(view) =~ "The server answered HTTP 503. Retrying in 60 s." end)
    end

    test "the status icon follows the state and is not a control", ctx do
      %{conn: conn, root: root, src: src} = ctx
      start_pack(root, pin(good_pack(src)))
      {:ok, view, _html} = live(conn, "/audio")

      icon = fn name -> has_element?(view, ~s(#milkdrop-pack-icon[data-icon="#{name}"])) end
      assert icon.("package")
      assert has_element?(view, ~s(#milkdrop-pack-icon[aria-hidden="true"]))
      refute has_element?(view, "#milkdrop-pack-icon[phx-click]")

      for {status, name} <- [
            {{:downloading, 10}, "clock"},
            {{:retrying, :network_down, 5_000}, "clock"},
            {{:error, :checksum_mismatch}, "alert"},
            {{:ready, @version, "/x"}, "check"}
          ] do
        Phoenix.PubSub.broadcast(@pubsub, MilkDrop.pack_topic(), {:milkdrop_pack, status})
        wait_until(fn -> icon.(name) end)
      end
    end

    test "Download runs Pack.ensure and follows it to ready", %{conn: conn, root: root, src: src} do
      body = good_pack(src)
      test_pid = self()

      Req.Test.stub(@stub, fn conn ->
        send(test_pid, :pack_requested)
        Plug.Conn.send_resp(conn, 200, body)
      end)

      start_pack(root, pin(body))
      {:ok, view, _html} = live(conn, "/audio")

      view |> element("#milkdrop-ensure") |> render_click()
      render_async(view)

      assert_receive :pack_requested, 2_000
      wait_until(fn -> render(view) =~ "Version #{@version}" end)
      assert {:ready, @version, _dir} = Pack.status()
    end

    test "an ensure failure shows the reason and offers Retry", %{conn: conn, root: root} do
      start_pack(root, nil)
      {:ok, view, _html} = live(conn, "/audio")

      view |> element("#milkdrop-ensure") |> render_click()
      render_async(view)

      wait_until(fn -> render(view) =~ "This firmware doesn&#39;t pin a preset pack." end)
      assert view |> element("#milkdrop-ensure") |> render() =~ "Retry"
    end

    test "an ensure answer from before a Pack restart doesn't overwrite its status",
         %{conn: conn} do
      test_pid = self()

      fake =
        spawn_link(fn ->
          fake_pack = fn fake_pack ->
            receive do
              {:"$gen_call", from, :ensure} ->
                send(test_pid, {:ensure_called, from})
                fake_pack.(fake_pack)

              {:"$gen_call", from, :status} ->
                GenServer.reply(from, :absent)
                fake_pack.(fake_pack)
            end
          end

          fake_pack.(fake_pack)
        end)

      Process.register(fake, Pack)

      {:ok, view, _html} = live(conn, "/audio")
      view |> element("#milkdrop-ensure") |> render_click()
      assert_receive {:ensure_called, from}, 2_000

      Phoenix.PubSub.broadcast(
        @pubsub,
        MilkDrop.pack_topic(),
        {:milkdrop_pack_started, {:ready, "2026.12.0", "/x"}}
      )

      wait_until(fn -> render(view) =~ "Version 2026.12.0" end)

      GenServer.reply(from, {:error, :not_running})
      render_async(view)

      html = render(view)
      assert html =~ "Version 2026.12.0"
      refute html =~ "The visualizer service isn&#39;t running."
    end

    test "a stopped Pack reads as not running", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")
      assert render(view) =~ "The visualizer service isn&#39;t running."
    end
  end

  describe "rotation interval" do
    setup %{root: root} do
      start_pack(root, nil)
      :ok
    end

    test "a change updates the Store", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      view |> form("#milkdrop-rotate-form", %{rotate_s: "45"}) |> render_change()

      assert Store.settings().rotate_s == 45
      assert render(view) =~ "45 s"
    end

    test "an out-of-range or malformed value is refused without a write", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      for bad <- ["5", "121", "abc", "30.5"] do
        html = view |> form("#milkdrop-rotate-form", %{rotate_s: bad}) |> render_change()
        assert html =~ "Rotation interval must be a whole number of seconds from 10 to 120."
      end

      assert Store.settings().rotate_s == 20

      view |> form("#milkdrop-rotate-form", %{rotate_s: "30"}) |> render_change()
      refute has_element?(view, "#milkdrop-error")
    end

    test "a change made elsewhere re-renders over PubSub", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      {:ok, _} = Store.update(%{rotate_s: 90})
      wait_until(fn -> has_element?(view, "#milkdrop-rotate[value=\"90\"]") end)
      assert render(view) =~ "90 s"
    end

    test "a Store that can't write shows an inline error", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")
      stop_supervised!(Store)

      html = view |> form("#milkdrop-rotate-form", %{rotate_s: "45"}) |> render_change()

      assert html =~
               "Couldn&#39;t save the visualizer settings (the settings store isn&#39;t running)."
    end
  end

  describe "minimum frame rate" do
    setup %{root: root} do
      start_pack(root, nil)
      :ok
    end

    defp option_values(view) do
      ~r/<option value="(\d+)"/
      |> Regex.scan(view |> element("#milkdrop-min-fps") |> render())
      |> Enum.map(fn [_, v] -> String.to_integer(v) end)
    end

    test "offers 20 fps up to the board's maximum in steps of 5", %{conn: conn} do
      {:ok, view, html} = live(conn, "/audio")
      assert html =~ "Minimum frame rate"
      assert html =~ "Presets that can&#39;t hold this rate are skipped."
      assert option_values(view) == [20, 25, 30, 35, 40, 45, 50, 55, 60]
      assert has_element?(view, "#milkdrop-min-fps option[value=\"20\"][selected]")
      assert render(view) =~ "60 fps"
    end

    test "a board that presents 30 fps offers 20 to 30", %{conn: conn} do
      Application.put_env(:universal_proxy, :milkdrop_max_min_fps, 30)
      on_exit(fn -> Application.delete_env(:universal_proxy, :milkdrop_max_min_fps) end)

      {:ok, view, _html} = live(conn, "/audio")
      refute has_element?(view, "#milkdrop-profile")
      assert option_values(view) == [20, 25, 30]
    end

    for target <- [:rpi3, :rpi5] do
      test "experimental rendering is opt-in on #{target}", %{conn: conn} do
        Application.put_env(:universal_proxy, :milkdrop_ui_target, unquote(target))
        on_exit(fn -> Application.delete_env(:universal_proxy, :milkdrop_ui_target) end)
        {:ok, view, html} = live(conn, "/audio")
        assert html =~ "Raspberry Pi 3 or Pi 5"
        assert html =~ "next time MilkDrop starts"
        assert html =~ "predictive resolution selection" == (unquote(target) == :rpi5)
        assert has_element?(view, "#milkdrop-optimizations[aria-checked=false]")
        refute Store.settings().experimental_optimizations
        view |> element("#milkdrop-optimizations") |> render_click()
        assert has_element?(view, "#milkdrop-optimizations[aria-checked=true]")
        assert Store.settings().experimental_optimizations
        view |> element("#milkdrop-optimizations") |> render_click()
        refute Store.settings().experimental_optimizations
      end
    end

    test "switches rendering mode without changing the skip threshold", %{conn: conn} do
      {:ok, view, _} = live(conn, "/audio")
      refute has_element?(view, "#milkdrop-optimizations")
      assert has_element?(view, "#milkdrop-profile option[value=performance][selected]")
      view |> form("#milkdrop-profile-form", %{profile: "quality"}) |> render_change()
      assert has_element?(view, "#milkdrop-profile option[value=quality][selected]")
      assert %{profile: "quality", min_fps: 20} = Store.settings()

      assert render_change(element(view, "#milkdrop-profile-form"), %{profile: "invalid"}) =~
               "Choose Performance or Quality"

      assert Store.settings().profile == "quality"
    end

    test "a selection updates the Store", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      view |> form("#milkdrop-min-fps-form", %{min_fps: "35"}) |> render_change()

      assert Store.settings().min_fps == 35
      assert has_element?(view, "#milkdrop-min-fps option[value=\"35\"][selected]")
    end

    test "a value off the list is refused without a write", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      for bad <- ["33", "65", "abc"] do
        html = render_change(view |> element("#milkdrop-min-fps-form"), %{min_fps: bad})
        assert html =~ "Pick a minimum frame rate from the list."
      end

      assert Store.settings().min_fps == 20
    end

    test "a Store that can't write shows an inline error", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")
      stop_supervised!(Store)

      html = view |> form("#milkdrop-min-fps-form", %{min_fps: "25"}) |> render_change()

      assert html =~
               "Couldn&#39;t save the visualizer settings (the settings store isn&#39;t running)."
    end
  end

  describe "fast-flashing presets" do
    setup %{root: root} do
      start_pack(root, nil)
      :ok
    end

    test "turning on asks first, with the photosensitivity warning", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      html = view |> element("#milkdrop-high-frequency") |> render_click()
      assert html =~ "Include fast-flashing presets?"

      assert html =~
               "These presets flash rapidly and may trigger seizures in people with photosensitive epilepsy."

      refute Store.settings().include_high_frequency
      refute toggle_checked?(view, "#milkdrop-high-frequency")

      view |> element("#milkdrop-confirm-high-frequency-button") |> render_click()

      assert Store.settings().include_high_frequency
      assert toggle_checked?(view, "#milkdrop-high-frequency")
      refute has_element?(view, "#milkdrop-confirm-high-frequency")
    end

    test "cancel leaves it off", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")

      view |> element("#milkdrop-high-frequency") |> render_click()
      view |> element("#milkdrop-confirm-high-frequency button", "Cancel") |> render_click()

      refute has_element?(view, "#milkdrop-confirm-high-frequency")
      refute Store.settings().include_high_frequency
    end

    test "turning off needs no confirmation", %{conn: conn} do
      {:ok, _} = Store.update(%{include_high_frequency: true})
      {:ok, view, _html} = live(conn, "/audio")
      assert toggle_checked?(view, "#milkdrop-high-frequency")

      view |> element("#milkdrop-high-frequency") |> render_click()

      refute has_element?(view, "#milkdrop-confirm-high-frequency")
      refute Store.settings().include_high_frequency
      refute toggle_checked?(view, "#milkdrop-high-frequency")
    end
  end

  describe "skipped presets" do
    setup :ready_pack

    test "lists the ready version's skips with reasons, and clears them", %{conn: conn} do
      :ok = Store.skip(@version, "b/bright.milk", "too_bright")
      :ok = Store.skip(Store, @version, "a/slow.milk", "budget", fps: 17.3)
      :ok = Store.skip(@version, "c/hang.milk", "device_reset")
      :ok = Store.skip(@version, "d/stall.milk", "gpu_hang")
      :ok = Store.skip(@version, "e/loop.milk", "hang")
      :ok = Store.skip(@version, "f/crash.milk", "crashed")

      {:ok, view, _html} = live(conn, "/audio")
      assert view |> element("#milkdrop-skipped-count") |> render() =~ "6 skipped presets"
      refute has_element?(view, "#milkdrop-skipped-list")

      html = view |> element("#milkdrop-skipped-toggle") |> render_click()
      assert html =~ "a/slow.milk"
      assert html =~ "Too slow for this device"
      assert html =~ "b/bright.milk"
      assert html =~ "Too bright"
      assert html =~ "c/hang.milk"
      assert html =~ "Reset the device"
      assert html =~ "Hung the GPU"
      assert html =~ "Froze the renderer"
      assert html =~ "Crashed the renderer"
      assert html =~ "Clearing the list puts them back at once"

      assert view |> element("#milkdrop-browse-skipped") |> render() =~
               ~s(href="/audio/milkdrop?filter=skipped")

      view |> element("#milkdrop-clear-skipped") |> render_click()

      assert Store.skipped(@version) == %{}
      assert view |> element("#milkdrop-skipped-count") |> render() =~ "No skipped presets"
      refute has_element?(view, "#milkdrop-clear-skipped")
    end

    test "a skip recorded while open re-renders over PubSub", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/audio")
      assert view |> element("#milkdrop-skipped-count") |> render() =~ "No skipped presets"

      :ok = Store.skip(@version, "c/broken.milk", "shader_error")
      wait_until(fn -> render(view) =~ "1 skipped preset" end)

      # The Store keeps one version: another version's skip replaces ours.
      :ok = Store.skip("2025.01.0", "d/other.milk", "budget")
      wait_until(fn -> render(view) =~ "No skipped presets" end)
      refute render(view) =~ "d/other.milk"
    end

    test "a Store that can't clear shows an inline error", %{conn: conn} do
      :ok = Store.skip(@version, "a/slow.milk", "budget")
      {:ok, view, _html} = live(conn, "/audio")
      stop_supervised!(Store)

      html = view |> element("#milkdrop-clear-skipped") |> render_click()
      assert html =~ "Couldn&#39;t clear skipped presets"
      assert html =~ "1 skipped preset"
    end
  end

  describe "a Store that opens late" do
    test "re-reads its settings and skips once its table opens",
         %{conn: conn, tmp_dir: tmp_dir} = ctx do
      ready_pack(ctx)
      stop_supervised!(Store)
      dir = Path.join(tmp_dir, "late")
      path = Path.join(dir, "settings.dets")

      {:ok, first} = Store.start_link(name: nil, table: :milkdrop_component_late, dets_path: path)
      {:ok, _} = Store.update(first, %{rotate_s: 45})
      :ok = Store.skip(first, @version, "a/slow.milk", "budget")
      GenServer.stop(first)

      File.rename!(dir, dir <> ".away")
      File.write!(dir, "not a directory")

      start_supervised!(
        {Store,
         table: :milkdrop_component_late, dets_path: path, pack_version: @version, retry_ms: 50}
      )

      {:ok, view, _html} = live(conn, "/audio")
      assert has_element?(view, "#milkdrop-rotate[value=\"20\"]")
      assert view |> element("#milkdrop-skipped-count") |> render() =~ "No skipped presets"

      File.rm!(dir)
      File.rename!(dir <> ".away", dir)

      wait_until(fn -> has_element?(view, "#milkdrop-rotate[value=\"45\"]") end)
      assert view |> element("#milkdrop-skipped-count") |> render() =~ "1 skipped preset"
    end
  end

  describe "presets summary" do
    test "without an index there is nothing to count", %{conn: conn} = ctx do
      ready_pack(ctx)
      {:ok, view, _html} = live(conn, "/audio")
      assert view |> element("#milkdrop-presets-summary") |> render() =~ "No presets yet."

      assert view |> element("#milkdrop-browse") |> render() =~ ~s(href="/audio/milkdrop")
    end

    test "counts the pack, uploads and the playlist, kept fresh by the index",
         %{conn: conn} = ctx do
      UniversalProxy.MilkDropIndexFixtures.write_pack!(ctx.root, @version, [
        "a.milk",
        "b.milk",
        "c.milk"
      ])

      start_pack(ctx.root, %{version: @version, url: @url, sha256: String.duplicate("a", 64)})
      Phoenix.PubSub.subscribe(@pubsub, MilkDrop.Index.topic())
      start_supervised!({MilkDrop.Index, batch_ms: 10})
      assert_receive {:milkdrop_index, %{rebuilt: true}}, 2_000

      {:ok, view, _html} = live(conn, "/audio")

      assert view |> element("#milkdrop-presets-summary") |> render() =~
               "3 pack presets · 0 uploaded"

      {:ok, _} = Store.playlist_add("a.milk")
      {:ok, _} = Store.favourite("b.milk", true)
      {:ok, _} = Store.set_playlist_enabled(true)

      wait_until(fn ->
        view |> element("#milkdrop-presets-summary") |> render() =~
          "3 pack presets · 0 uploaded · 1 favourite · playlist on (1)"
      end)
    end
  end
end
