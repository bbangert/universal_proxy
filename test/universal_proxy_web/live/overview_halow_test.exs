defmodule UniversalProxyWeb.OverviewHaLowTest do
  @moduledoc "The Wi-Fi HaLow row and drawer on the Overview tab."
  use ExUnit.Case, async: false

  # Saves that change the mode log an audit warning.
  @moduletag :capture_log

  import Phoenix.LiveViewTest
  import Phoenix.ConnTest

  alias UniversalProxy.HaLowStub

  @endpoint UniversalProxyWeb.Endpoint
  @pubsub UniversalProxy.PubSub

  # Never a valid value anywhere on screen: if it shows, a secret leaked.
  @stored_secret "STORED-SECRET-sentinel-9f2c"

  setup do
    {:ok, conn: build_conn()}
  end

  defp present(overrides \\ []),
    do:
      HaLowStub.payload_fixture(
        [present?: true, slot_sub: "1-1.2", ifname: "wlan1", mac: "0c:bf:74:00:11:22"] ++
          overrides
      )

  defp push_state(payload),
    do: Phoenix.PubSub.broadcast(@pubsub, "halow:state", {:halow_state, payload})

  defp open_drawer(view), do: view |> element("tr[phx-click='select_halow']") |> render_click()

  defp change(view, params), do: view |> element("#halow-drawer form") |> render_change(params)

  # The passphrase inputs are `phx-update="ignore"`: a browser keeps the
  # typed value in the DOM and submits it, the test DOM has none, so tests
  # pass it explicitly as a browser would.
  defp submit(view, params \\ %{}),
    do: view |> element("#halow-drawer form") |> render_submit(params)

  # "Save and reconnect" submits the form; the browser sends the DOM's
  # fields plus the typed passphrase.
  defp confirm(view, params) do
    view
    |> form("#halow-drawer form")
    |> put_submitter("#halow-confirm-save")
    |> render_submit(params)
  end

  defp assert_put(expected) do
    assert_receive {:halow_call, :put_settings, [params]}
    assert params == expected
    refute_receive {:halow_call, :put_settings, _}, 50
  end

  describe "row" do
    test "no row when HaLow is unsupported (the host default)", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/")
      refute html =~ "select_halow"
      refute html =~ "Wi-Fi HaLow"
    end

    test "no row when the stub reports unsupported even if configured", %{conn: conn} do
      HaLowStub.install(self(),
        state: HaLowStub.payload_fixture(supported?: false, present?: true, mode: :ap)
      )

      {:ok, _view, html} = live(conn, "/")
      refute html =~ "select_halow"
    end

    test "no row when unplugged and off", %{conn: conn} do
      HaLowStub.install(self())
      {:ok, _view, html} = live(conn, "/")
      refute html =~ "select_halow"
    end

    test "a configured but unplugged adapter shows as Not connected", %{conn: conn} do
      HaLowStub.install(self(),
        state: HaLowStub.payload_fixture(mode: :ap),
        settings:
          HaLowStub.settings_fixture(mode: :ap, ap: %{ssid: "Barn", passphrase_set?: true})
      )

      {:ok, _view, html} = live(conn, "/")
      assert html =~ "select_halow"
      assert html =~ "Wi-Fi HaLow adapter"
      assert html =~ "Not connected"
    end

    test "the adapter counts toward the slot summary at its bus path" do
      alias UniversalProxyWeb.Components.HaLow

      assert HaLow.halow_slot_devices(present()) == [{"1-1.2", false}]

      running = present(mode: :ap, daemon: :running, network: :bridged)
      assert HaLow.status(running).variant == :success
      assert HaLow.halow_slot_devices(running) == [{"1-1.2", true}]

      assert HaLow.halow_slot_devices(HaLowStub.payload_fixture(mode: :ap)) == []
      assert HaLow.halow_slot_devices(present(supported?: false)) == []
      assert HaLow.halow_slot_devices(nil) == []
    end

    test "an attached adapter appears on broadcast", %{conn: conn} do
      HaLowStub.install(self())
      {:ok, view, _html} = live(conn, "/")

      push_state(present())
      html = render(view)
      assert html =~ "select_halow"
      assert html =~ "1-1.2"
      assert html =~ "Morse Micro MM8108 · wlan1"
    end
  end

  describe "drawer" do
    setup do
      HaLowStub.install(self(),
        state: present(),
        settings: HaLowStub.settings_fixture(client: %{ssid: "Upstream", passphrase_set?: true})
      )

      :ok
    end

    test "opens with status, identity and the mode control", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      html = open_drawer(view)

      assert has_element?(view, "#halow-drawer")
      assert has_element?(view, "#halow-status[aria-live='polite']", "Wi-Fi HaLow is off")
      assert html =~ "wlan1"
      assert html =~ "0c:bf:74:00:11:22"
      assert has_element?(view, "button[phx-value-mode='off'][aria-pressed='true']")
      assert has_element?(view, "label[for='halow-country']")
      assert has_element?(view, "#halow-save[disabled]")

      view |> element("#halow-drawer button[phx-click='close_halow_drawer']") |> render_click()
      refute has_element?(view, "#halow-drawer")
    end

    test "is a modal dialog: keyboard-openable, Escape closes it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")

      # The row's name is a native button, so the drawer opens from the keyboard.
      view |> element("tr button[phx-click='select_halow']") |> render_click()
      assert has_element?(view, "#halow-drawer[role='dialog'][aria-modal='true']")
      assert has_element?(view, "#halow-drawer-overlay[phx-mounted][phx-remove]")

      view |> element("#halow-drawer-overlay") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(view, "#halow-drawer")
    end

    test "switching mode shows the matching form and what it needs", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)

      html = view |> element("button[phx-value-mode='ap']") |> render_click()
      assert has_element?(view, "#halow-ap-ssid")
      assert has_element?(view, "label[for='halow-ap-ssid']")
      assert html =~ "Clients join your Ethernet network (bridged)"
      assert html =~ "Connected stations aren&#39;t reported yet"
      assert html =~ "Enter a network name."
      assert has_element?(view, "#halow-save[disabled]")

      view |> element("button[phx-value-mode='client']") |> render_click()
      assert has_element?(view, "#halow-client-ssid[value='Upstream']")
      # Stored client passphrase: no input, a Change affordance instead.
      assert render(view) =~ "Passphrase set"
      refute has_element?(view, "input[name='client_passphrase']")
    end

    test "AP validation errors render inline", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      html =
        change(view, %{
          "_target" => ["ap_passphrase"],
          "ap_ssid" => "",
          "ap_passphrase" => "short"
        })

      assert html =~ "Passphrase must be 8–63 characters."

      html =
        change(view, %{
          "_target" => ["ap_passphrase"],
          "ap_ssid" => "Barn",
          "ap_passphrase" => ~s(abc"defghij)
        })

      assert html =~ "printable ASCII characters only"

      html =
        change(view, %{
          "_target" => ["ap_passphrase"],
          "ap_ssid" => "Barn",
          "ap_passphrase" => "abc|defghij"
        })

      assert html =~ "Passphrase can&#39;t contain |."

      html =
        change(view, %{"_target" => ["ap_ssid"], "ap_ssid" => "", "ap_passphrase" => "longenough"})

      assert html =~ "Enter a network name."
      assert has_element?(view, "#halow-save[disabled]")
    end

    test "a width change repopulates the channel list", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      assert has_element?(
               view,
               "#halow-ap-channel option[value='28'][selected]",
               "28 — 916.0 MHz"
             )

      change(view, %{"_target" => ["ap_width"], "ap_width" => "2", "ap_channel" => "28"})

      assert has_element?(view, "#halow-ap-width option[value='2'][selected]")
      refute has_element?(view, "#halow-ap-channel option[value='28']")
      # Nearest 2 MHz channel to 28 (26 and 30 tie; the lower wins).
      assert has_element?(
               view,
               "#halow-ap-channel option[value='26'][selected]",
               "26 — 915.0 MHz"
             )

      assert has_element?(view, "#halow-ap-channel option[value='50']")
    end

    test "enabling the AP warns about the bridge, then saves exactly the change", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_passphrase"],
        "ap_ssid" => "Barn",
        "ap_passphrase" => "correct horse"
      })

      refute has_element?(view, "#halow-save[disabled]")
      html = submit(view, %{"ap_passphrase" => "correct horse"})
      assert html =~ "This moves the device&#39;s network connection onto a bridge."
      refute_receive {:halow_call, :put_settings, _}, 50

      confirm(view, %{"ap_passphrase" => "correct horse"})

      assert_put(%{mode: :ap, ap: %{ssid: "Barn", passphrase: "correct horse"}})

      html = render(view)
      assert html =~ "Wi-Fi HaLow settings saved."
      refute html =~ "correct horse"
      refute has_element?(view, "#halow-bridge-confirm")
      # Now stored: shown as set, never as a value.
      assert html =~ "Passphrase set"
    end

    test "the confirmed save is of the fields on screen", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_ssid"],
        "ap_ssid" => "Barn",
        "ap_passphrase" => "longenough"
      })

      submit(view, %{"ap_passphrase" => "longenough"})
      assert has_element?(view, "#halow-bridge-confirm")

      # Edited while the warning shows, the debounced change not yet sent.
      confirm(view, %{"ap_ssid" => "Barn 2", "ap_passphrase" => "longenough"})
      assert_put(%{mode: :ap, ap: %{ssid: "Barn 2", passphrase: "longenough"}})
    end

    test "turning an AP off warns that its clients must reconnect elsewhere", %{conn: conn} do
      HaLowStub.install(self(),
        state: present(mode: :ap, daemon: :running, network: :bridged),
        settings:
          HaLowStub.settings_fixture(mode: :ap, ap: %{ssid: "Barn", passphrase_set?: true})
      )

      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='off']") |> render_click()
      assert render(view) =~ "Saving turns off the access point."

      html = submit(view)
      assert html =~ "must reconnect through another network"
      refute html =~ "The connection will drop"
      refute_receive {:halow_call, :put_settings, _}, 50

      confirm(view, %{})
      assert_put(%{mode: :off})
    end

    test "an AP enabled in another tab since the drawer opened still needs confirming",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()
      change(view, %{"_target" => ["client_ssid"], "client_ssid" => "Upstream 2"})

      # Another tab turns the AP on.
      :ok = HaLowStub.put_settings(%{mode: :ap, ap: %{ssid: "Barn", passphrase: "longenough"}})
      assert_receive {:halow_call, :put_settings, [%{mode: :ap}]}

      html = submit(view)
      refute_receive {:halow_call, :put_settings, _}, 50
      assert has_element?(view, "#halow-bridge-confirm")
      assert html =~ "must reconnect through another network"

      confirm(view, %{})
      assert_put(%{mode: :client, client: %{ssid: "Upstream 2"}})
    end

    test "a confirmation armed before another tab changed the mode is not used",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_ssid"],
        "ap_ssid" => "Barn",
        "ap_passphrase" => "longenough"
      })

      submit(view, %{"ap_passphrase" => "longenough"})
      assert has_element?(view, "#halow-bridge-confirm")

      # Another tab moves the device to client mode meanwhile.
      :ok = HaLowStub.put_settings(%{mode: :client})
      assert_receive {:halow_call, :put_settings, [%{mode: :client}]}

      confirm(view, %{"ap_passphrase" => "longenough"})
      refute_receive {:halow_call, :put_settings, _}, 50
      assert has_element?(view, "#halow-bridge-confirm")

      confirm(view, %{"ap_passphrase" => "longenough"})
      assert_put(%{mode: :ap, ap: %{ssid: "Barn", passphrase: "longenough"}})
    end

    test "a save writes only the fields edited here, not another tab's older values",
         %{conn: conn} do
      HaLowStub.install(self(),
        state: present(mode: :ap, daemon: :running, network: :bridged),
        settings:
          HaLowStub.settings_fixture(mode: :ap, ap: %{ssid: "Barn", passphrase_set?: true})
      )

      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      change(view, %{"_target" => ["ap_ssid"], "ap_ssid" => "Barn 2"})

      # Another tab moves the channel meanwhile.
      :ok = HaLowStub.put_settings(%{ap: %{channel: 44}})
      assert_receive {:halow_call, :put_settings, _}

      submit(view)
      assert_put(%{ap: %{ssid: "Barn 2"}})
    end

    test "cancelling the bridge warning saves nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_ssid"],
        "ap_ssid" => "Barn",
        "ap_passphrase" => "longenough"
      })

      submit(view, %{"ap_passphrase" => "longenough"})

      view |> element("button[phx-click='halow_cancel_confirm']") |> render_click()
      refute has_element?(view, "#halow-bridge-confirm")
      refute_receive {:halow_call, :put_settings, _}, 50

      # A crafted confirm without arming only arms the warning.
      submit(view, %{"ap_passphrase" => "longenough", "halow_confirm" => "true"})
      refute_receive {:halow_call, :put_settings, _}, 50
      assert has_element?(view, "#halow-bridge-confirm")
    end

    test "a client change saves without the bridge warning and only its section", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()
      change(view, %{"_target" => ["client_ssid"], "client_ssid" => "Upstream 2"})

      submit(view)
      assert_put(%{mode: :client, client: %{ssid: "Upstream 2"}})
      refute has_element?(view, "#halow-bridge-confirm")
    end

    test "save errors render their copy", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()

      for {reply, copy} <- [
            {{:error, :timeout}, "The device didn&#39;t answer in time."},
            {{:error, :unavailable}, "Wi-Fi HaLow settings are unavailable right now."},
            {{:error, {{:client, :passphrase}, :bad_length}},
             "Passphrase must be 8–63 characters."},
            {{:error, {{:client, :ssid}, :bad_length}}, "Network name must be 1–32 bytes."},
            {{:error, {{:client, :ssid}, :invalid_utf8}}, "Network name must be valid text."},
            {{:error, :not_persisted}, "couldn&#39;t be written to storage"},
            {{:error, {:bogus, make_ref()}}, "The settings couldn&#39;t be saved."}
          ] do
        HaLowStub.put_replies(%{put_settings: reply})
        change(view, %{"_target" => ["client_ssid"], "client_ssid" => "Other"})
        html = submit(view)
        assert_receive {:halow_call, :put_settings, _}
        assert html =~ copy
        refute html =~ "#Reference"
      end
    end

    test "an AP passphrase error from the store lands next to the field", %{conn: conn} do
      HaLowStub.put_replies(%{put_settings: {:error, {{:ap, :passphrase}, :bad_length}}})
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_ssid"],
        "ap_ssid" => "Barn",
        "ap_passphrase" => "longenough"
      })

      submit(view, %{"ap_passphrase" => "longenough"})
      confirm(view, %{"ap_passphrase" => "longenough"})

      assert_receive {:halow_call, :put_settings, _}

      assert has_element?(
               view,
               "#halow-drawer .text-danger",
               "Passphrase must be 8–63 characters."
             )
    end

    test "a state broadcast updates the status but keeps the draft", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_ssid"],
        "ap_ssid" => "Half typed",
        "ap_width" => "4",
        "ap_channel" => "24"
      })

      push_state(present(mode: :ap, daemon: :starting))

      assert has_element?(view, "#halow-status", "Starting…")
      assert has_element?(view, "#halow-ap-ssid[value='Half typed']")
      assert has_element?(view, "#halow-ap-width option[value='4'][selected]")
      assert has_element?(view, "button[phx-value-mode='ap'][aria-pressed='true']")
    end

    test "a running AP lists its stations from the state", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      ap = %{ssid: "Barn", channel: 28, op_class: 71, width_mhz: 8, freq_mhz: 916.0}

      push_state(
        present(mode: :ap, daemon: :running, network: :bridged, ap: Map.put(ap, :stations, []))
      )

      assert render(view) =~ "No stations connected"

      station = %{
        mac: "00:3c:b7:a0:d4:68",
        signal_dbm: -20,
        connected_secs: 482,
        rx_bytes: 10_402,
        tx_bytes: 4021,
        authorized?: true
      }

      push_state(
        present(
          mode: :ap,
          daemon: :running,
          network: :bridged,
          ap: Map.put(ap, :stations, [station])
        )
      )

      assert has_element?(view, "#halow-drawer td", "00:3c:b7:a0:d4:68")
      assert has_element?(view, "#halow-drawer td", "-20 dBm")
      assert has_element?(view, "#halow-drawer td", "8m 2s")
    end

    test "a connected client shows its access point and signal", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()

      client = %{
        ssid: "Upstream",
        state: :completed,
        bssid: "0c:bf:74:00:00:09",
        rssi: -52,
        ip: nil
      }

      push_state(
        present(
          mode: :client,
          daemon: :running,
          network: {:link_only, :ethernet_preferred},
          client: client
        )
      )

      assert has_element?(view, "#halow-drawer dd", "Connected to 0c:bf:74:00:00:09 · -52 dBm")
      assert has_element?(view, "#halow-status", "Connected to 0c:bf:74:00:00:09 · -52 dBm")
    end

    test "discard restores the stored settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()
      change(view, %{"_target" => ["client_ssid"], "client_ssid" => "Changed"})

      view |> element("button[phx-click='halow_discard']") |> render_click()
      assert has_element?(view, "button[phx-value-mode='off'][aria-pressed='true']")
      assert has_element?(view, "#halow-save[disabled]")
    end

    test "an AP save logs the mode change with the client, never the passphrase", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_passphrase"],
        "ap_ssid" => "Barn",
        "ap_passphrase" => "logged-secret-77"
      })

      submit(view, %{"ap_passphrase" => "logged-secret-77"})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          confirm(view, %{"ap_passphrase" => "logged-secret-77"})
        end)

      assert_receive {:halow_call, :put_settings, _}
      assert log =~ "HaLow mode changed from :off to :ap via the web UI (client "
      refute log =~ "logged-secret-77"
    end

    test "a save that keeps the mode logs nothing", %{conn: conn} do
      HaLowStub.install(self(),
        state: present(mode: :client),
        settings:
          HaLowStub.settings_fixture(mode: :client, client: %{ssid: "Up", passphrase_set?: true})
      )

      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      change(view, %{"_target" => ["client_ssid"], "client_ssid" => "Up 2"})

      log = ExUnit.CaptureLog.capture_log(fn -> submit(view) end)

      assert_put(%{client: %{ssid: "Up 2"}})
      refute log =~ "HaLow mode changed"
    end

    test "the audit line names the live mode another tab left, not the drawer's",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()
      change(view, %{"_target" => ["client_ssid"], "client_ssid" => "Upstream 2"})

      :ok = HaLowStub.put_settings(%{mode: :ap, ap: %{ssid: "Barn", passphrase: "longenough"}})
      assert_receive {:halow_call, :put_settings, _}

      submit(view)

      log =
        ExUnit.CaptureLog.capture_log(fn -> confirm(view, %{}) end)

      assert_receive {:halow_call, :put_settings, [%{mode: :client}]}
      assert log =~ "HaLow mode changed from :ap to :client"
    end

    test "no audit line when another tab already set the requested mode", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()
      change(view, %{"_target" => ["client_ssid"], "client_ssid" => "Upstream 2"})

      :ok = HaLowStub.put_settings(%{mode: :client})
      assert_receive {:halow_call, :put_settings, _}

      log = ExUnit.CaptureLog.capture_log(fn -> submit(view) end)

      assert_receive {:halow_call, :put_settings, [%{mode: :client}]}
      refute log =~ "HaLow mode changed"
    end

    test "switching modes away and back drops typed passphrases", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)

      # A stored client passphrase being replaced, and a new AP one typed.
      view |> element("button[phx-value-mode='client']") |> render_click()

      view
      |> element("button[phx-click='halow_edit_passphrase'][phx-value-section='client']")
      |> render_click()

      change(view, %{
        "_target" => ["client_passphrase"],
        "client_ssid" => "Upstream",
        "client_passphrase" => "replacement-pass"
      })

      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["ap_passphrase"],
        "ap_ssid" => "Barn",
        "ap_passphrase" => "typed-ap-pass"
      })

      view |> element("button[phx-value-mode='client']") |> render_click()

      # The stored passphrase shows as set again, not as an empty edit.
      refute has_element?(view, "input[name='client_passphrase']")
      assert render(view) =~ "Passphrase set"
      submit(view)
      assert_put(%{mode: :client})

      # The AP input comes back empty, and so does the draft.
      view |> element("button[phx-value-mode='ap']") |> render_click()
      assert has_element?(view, "input[name='ap_passphrase']")
      change(view, %{"_target" => ["ap_ssid"], "ap_ssid" => "Barn"})
      assert has_element?(view, "#halow-save[disabled]")
    end

    test "keep current drops a typed replacement passphrase", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()

      view
      |> element("button[phx-click='halow_edit_passphrase'][phx-value-section='client']")
      |> render_click()

      assert has_element?(view, "input[name='client_passphrase']")

      change(view, %{
        "_target" => ["client_passphrase"],
        "client_ssid" => "Upstream",
        "client_passphrase" => "replacement-pass"
      })

      view
      |> element("button[phx-click='halow_keep_passphrase'][phx-value-section='client']")
      |> render_click()

      refute has_element?(view, "input[name='client_passphrase']")
      assert render(view) =~ "Passphrase set"

      # Only the mode changed: the typed replacement is gone from the save.
      submit(view)
      assert_put(%{mode: :client})

      # A crafted section is ignored.
      render_click(view, "halow_keep_passphrase", %{"section" => "bogus"})
      render_click(view, "halow_edit_passphrase", %{"section" => "bogus"})
      assert render(view) =~ "Passphrase set"
    end

    test "tampered mode values are ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)

      for mode <- ["bridge", "AP", "", "off; rm -rf"] do
        render_click(view, "halow_set_mode", %{"mode" => mode})
        assert has_element?(view, "button[phx-value-mode='off'][aria-pressed='true']")
      end

      assert has_element?(view, "#halow-save[disabled]")
      refute_receive {:halow_call, :put_settings, _}, 50
    end

    test "tampered country, width and channel values are ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      change(view, %{
        "_target" => ["country"],
        "ap_ssid" => "Barn",
        "country" => "ZZ",
        "ap_width" => "3",
        "ap_channel" => "999"
      })

      assert has_element?(view, "#halow-country option[value='US'][selected]")
      assert has_element?(view, "#halow-ap-width option[value='8'][selected]")
      assert has_element?(view, "#halow-ap-channel option[value='28'][selected]")

      # A channel the current width doesn't offer, and non-integers.
      change(view, %{"_target" => ["ap_channel"], "ap_channel" => "1"})
      change(view, %{"_target" => ["ap_width"], "ap_width" => "eight"})
      assert has_element?(view, "#halow-ap-width option[value='8'][selected]")
      assert has_element?(view, "#halow-ap-channel option[value='28'][selected]")

      # Tampered values on submit never reach the store.
      submit(view, %{
        "ap_passphrase" => "longenough",
        "country" => "ZZ",
        "ap_width" => "3",
        "ap_channel" => "999"
      })

      confirm(view, %{"ap_passphrase" => "longenough"})
      assert_put(%{mode: :ap, ap: %{ssid: "Barn", passphrase: "longenough"}})
    end

    test "errors show their log lines collapsed", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/")

      push_state(
        present(mode: :ap, daemon: {:error, :crashloop}, last_log: ["line one", "line two"])
      )

      html = open_drawer(view)

      assert html =~ "keeps crashing"
      assert has_element?(view, "#halow-drawer details summary", "Last log lines")
      assert html =~ "line one"
    end
  end

  describe "secrets" do
    test "the stored passphrase never reaches the page", %{conn: conn} do
      # A stub that (wrongly) hands the LiveView a passphrase must still
      # never get it rendered: the drawer only reads `passphrase_set?`.
      settings =
        HaLowStub.settings_fixture(mode: :ap, ap: %{ssid: "Barn", passphrase_set?: true})
        |> put_in([:ap, :passphrase], @stored_secret)
        |> put_in([:client, :passphrase], @stored_secret)

      HaLowStub.install(self(), state: present(mode: :ap), settings: settings)

      {:ok, view, html} = live(conn, "/")
      refute html =~ @stored_secret

      html = open_drawer(view)
      refute html =~ @stored_secret
      assert html =~ "Passphrase set"

      view
      |> element("button[phx-click='halow_edit_passphrase'][phx-value-section='ap']")
      |> render_click()

      refute render(view) =~ @stored_secret

      view |> element("button[phx-value-mode='client']") |> render_click()
      refute render(view) =~ @stored_secret
    end

    test "a typed passphrase is never echoed into a value attribute", %{conn: conn} do
      HaLowStub.install(self(), state: present(), settings: HaLowStub.settings_fixture())
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='client']") |> render_click()

      html =
        change(view, %{
          "_target" => ["client_passphrase"],
          "client_ssid" => "Upstream",
          "client_passphrase" => "typed-secret-123"
        })

      refute html =~ "typed-secret-123"

      submit(view, %{"client_passphrase" => "typed-secret-123"})
      assert_put(%{mode: :client, client: %{ssid: "Upstream", passphrase: "typed-secret-123"}})
      refute render(view) =~ "typed-secret-123"
    end

    test "typed passphrases are filtered from LiveView's debug event log", %{conn: conn} do
      HaLowStub.install(self(), state: present(), settings: HaLowStub.settings_fixture())
      {:ok, view, _html} = live(conn, "/")
      open_drawer(view)
      view |> element("button[phx-value-mode='ap']") |> render_click()

      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          change(view, %{
            "_target" => ["ap_passphrase"],
            "ap_ssid" => "Barn",
            "ap_passphrase" => "ap-secret-4567"
          })

          view |> element("button[phx-value-mode='client']") |> render_click()
          submit(view, %{"client_ssid" => "Up", "client_passphrase" => "client-secret-4567"})
        end)

      assert log =~ "halow_change"
      assert log =~ "halow_save"
      assert log =~ "[FILTERED]"
      refute log =~ "ap-secret-4567"
      refute log =~ "client-secret-4567"
    end
  end
end
