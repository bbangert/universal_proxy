defmodule UniversalProxyWeb.WledController do
  @moduledoc """
  Serves the WLED JSON API face (`UniversalProxy.LedStream.Wled`, whose
  moduledoc says which client reads what): `GET /json/info`,
  `GET /json/cfg`, `GET /json/state`, and `POST /json/state`, which
  answers `{"success": true}` and changes nothing. There is deliberately
  no bare `/json`. While the face is down (`Wled.available?/1`: no DDP
  receiver running, or the settings unreadable) every route answers 404.

  Always JSON, whatever the request's `Accept` header: stream clients
  send none, `*/*` or something odd, and a 406 would lose them.

  `Wled.device/1`'s options come from the conn's `:led_stream_wled`
  private key when set (tests); a request can't set it.
  """

  use UniversalProxyWeb, :controller

  alias UniversalProxy.LedStream.Wled

  def info(conn, _params), do: serve(conn, &Wled.info/1)
  def cfg(conn, _params), do: serve(conn, &Wled.cfg/1)
  def state(conn, _params), do: serve(conn, &Wled.state/1)
  def update_state(conn, _params), do: serve(conn, fn _device -> Wled.state_written() end)

  defp serve(conn, build) do
    device = Wled.device(Map.get(conn.private, :led_stream_wled, []))

    if Wled.available?(device.settings) do
      json(conn, build.(device))
    else
      conn |> put_status(:not_found) |> json(%{errors: %{detail: "Not Found"}})
    end
  end
end
