defmodule UniversalProxyWeb.WledControllerTest do
  use ExUnit.Case, async: true
  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2, put_private: 3, put_req_header: 3]

  @moduletag :tmp_dir

  alias UniversalProxy.LedStream.{ReceiversStub, Store}

  @endpoint UniversalProxyWeb.Endpoint

  @identity %{name: "node-under-test", mac: "B8:27:EB:07:50:7F"}
  @pixels [{:group, 1}, {:group, 2}, {:group, 3}, {:group, 4}]

  # Each test reads its own unregistered Store and a fixed identity,
  # handed to the controller through the conn (see WledController).
  setup %{tmp_dir: tmp_dir} do
    pubsub = :"wled_ctl_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Phoenix.PubSub, name: pubsub})

    store =
      start_supervised!(
        {Store,
         name: nil,
         table: :"wled_ctl_#{System.unique_integer([:positive])}",
         dets_path: Path.join(tmp_dir, "led.dets"),
         pubsub: pubsub}
      )

    :ok =
      Store.put_settings(
        %{enabled?: true, protocols: [:ddp, :e131], pixel_map: %{mode: :map, pixels: @pixels}},
        store
      )

    %{store: store, receivers: start_supervised!(ReceiversStub)}
  end

  defp conn(ctx, opts \\ []) do
    face =
      Keyword.merge(
        [store: ctx.store, receivers: ctx.receivers, config_fun: fn -> @identity end],
        opts
      )

    put_private(build_conn(), :led_stream_wled, face)
  end

  test "GET /json/info is WLED's info with the device's identity", ctx do
    body = ctx |> conn() |> get("/json/info") |> json_response(200)

    assert %{
             "brand" => "WLED",
             "name" => "node-under-test",
             "mac" => "b827eb07507f",
             "vid" => vid,
             "leds" => %{"count" => 4, "rgbw" => false},
             "udpport" => 21_324
           } = body

    assert vid >= 2_110_060
  end

  test "GET /json/cfg carries the LED total and DDP's port", ctx do
    conn = ctx |> conn() |> get("/json/cfg")

    assert %{
             "hw" => %{"led" => %{"total" => 4}},
             "if" => %{"live" => %{"en" => true, "port" => 4048}}
           } = json_response(conn, 200)
  end

  test "GET /json/state has one segment per mapped pixel", ctx do
    body = ctx |> conn() |> get("/json/state") |> json_response(200)
    assert %{"on" => true, "bri" => 255, "seg" => segs} = body
    assert Enum.map(segs, & &1["start"]) == [0, 1, 2, 3]
  end

  test "POST /json/state says success and changes nothing", ctx do
    settings = Store.settings(ctx.store)
    state = ctx |> conn() |> get("/json/state") |> json_response(200)

    assert %{"success" => true} =
             ctx
             |> conn()
             |> put_req_header("content-type", "application/json")
             |> post("/json/state", Jason.encode!(%{on: false, bri: 10}))
             |> json_response(200)

    # LedFx posts form-encoded.
    assert %{"success" => true} =
             ctx |> conn() |> post("/json/state", %{"on" => "false"}) |> json_response(200)

    assert Store.settings(ctx.store) == settings
    assert ctx |> conn() |> get("/json/state") |> json_response(200) == state
  end

  test "any Accept header, or none, gets JSON with nosniff", ctx do
    for accept <- [nil, "*/*", "application/json", "text/html", "garbage/;;"],
        path <- ["/json/info", "/json/cfg", "/json/state"] do
      conn = if accept, do: put_req_header(conn(ctx), "accept", accept), else: conn(ctx)
      conn = get(conn, path)

      assert conn.status == 200, "Accept #{inspect(accept)} on #{path} got #{conn.status}"
      assert ["application/json" <> _] = get_resp_header(conn, "content-type")
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert ["default-src 'none'" <> _] = get_resp_header(conn, "content-security-policy")
    end
  end

  test "a trailing slash reaches the same routes", ctx do
    assert %{"brand" => "WLED"} = ctx |> conn() |> get("/json/info/") |> json_response(200)
  end

  test "a malformed body is a 400, not a crash", ctx do
    assert_error_sent(400, fn ->
      ctx
      |> conn()
      |> put_req_header("content-type", "application/json")
      |> post("/json/state", "{not json")
    end)
  end

  # Unmatched routes render the endpoint's "Not Found" (render_errors).
  test "there is no bare /json (Home Assistant's WLED discovery gives up)", ctx do
    for path <- ["/json", "/json/"] do
      conn = ctx |> conn() |> get(path)
      assert {conn.status, conn.resp_body} == {404, "Not Found"}
    end
  end

  test "no other verbs on the face's routes", ctx do
    for {verb, path} <- [
          {:post, "/json/info"},
          {:post, "/json/cfg"},
          {:put, "/json/state"},
          {:patch, "/json/state"},
          {:delete, "/json/state"}
        ] do
      conn = dispatch(conn(ctx), @endpoint, verb, path, %{})
      assert conn.status == 404, "#{verb} #{path} got #{conn.status}"
    end
  end

  describe "the face is down (404) unless a DDP receiver runs" do
    for {label, settings} <- [
          {"E1.31 only", %{enabled?: true, protocols: [:e131]}},
          {"receivers off", %{enabled?: false, protocols: [:ddp]}}
        ] do
      test label, ctx do
        :ok = Store.put_settings(unquote(Macro.escape(settings)), ctx.store)

        for {verb, path} <- [
              {:get, "/json/info"},
              {:get, "/json/cfg"},
              {:get, "/json/state"},
              {:post, "/json/state"}
            ] do
          conn = dispatch(conn(ctx), @endpoint, verb, path, %{})
          assert json_response(conn, 404) == %{"errors" => %{"detail" => "Not Found"}}
        end
      end
    end

    test "a down Store reads as the defaults: down", ctx do
      assert ctx |> conn(store: :no_such_store) |> get("/json/info") |> json_response(404)
    end

    test "a wedged Store doesn't hold the request past the face's deadline", ctx do
      :ok = :sys.suspend(ctx.store)
      conn = ctx |> conn(deadline_ms: 50) |> get("/json/info")
      :ok = :sys.resume(ctx.store)
      assert conn.status == 404
    end

    test "a wedged identity read doesn't either", ctx do
      wedged = fn -> receive(do: (:never -> @identity)) end
      conn = ctx |> conn(deadline_ms: 50, config_fun: wedged) |> get("/json/info")
      assert conn.status == 404
    end

    # Settings still enabled, but the receivers gave up or aren't bound.
    test "no DDP receiver listening", ctx do
      for port <- [nil, :none] do
        :ok = ReceiversStub.set_port(ctx.receivers, port)
        assert ctx |> conn() |> get("/json/info") |> json_response(404)
      end

      assert ctx |> conn(receivers: :no_such_manager) |> get("/json/info") |> json_response(404)
    end
  end
end
