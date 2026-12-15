defmodule UniversalProxy.HaLow.CtrlStatus do
  @moduledoc """
  Pure parsers for the output of the Morse control-interface CLIs
  (`hostapd_cli_s1g`, `wpa_cli_s1g`).

  Only what the state payload reports is kept. The S1G daemons also print
  `freq=` / `channel=` values mapped onto fake 5 GHz numbers (`freq=5500`,
  `channel=100` for a 916 MHz channel); those are never returned.

  Every parser accepts any binary: garbage or partial output is an error
  or a missing field, never a raise.
  """

  @mac_re ~r/\A[0-9a-f]{2}(?::[0-9a-f]{2}){5}\z/

  @wpa_states %{
    "DISCONNECTED" => :disconnected,
    "INTERFACE_DISABLED" => :interface_disabled,
    "INACTIVE" => :inactive,
    "SCANNING" => :scanning,
    "AUTHENTICATING" => :authenticating,
    "ASSOCIATING" => :associating,
    "ASSOCIATED" => :associated,
    "4WAY_HANDSHAKE" => :four_way_handshake,
    "GROUP_HANDSHAKE" => :group_handshake,
    "COMPLETED" => :completed
  }

  @typedoc "`wpa_state`, lower-cased; `:unknown` for a value this module does not know."
  @type wpa_state ::
          :disconnected
          | :interface_disabled
          | :inactive
          | :scanning
          | :authenticating
          | :associating
          | :associated
          | :four_way_handshake
          | :group_handshake
          | :completed
          | :unknown

  @typedoc "A client link (`wpa_cli status`, plus `signal_poll`'s RSSI)."
  @type link :: %{
          state: wpa_state(),
          bssid: String.t() | nil,
          ip: String.t() | nil,
          rssi: integer() | nil
        }

  @typedoc "One station associated with the access point (`hostapd_cli all_sta`)."
  @type station :: %{
          mac: String.t(),
          signal_dbm: integer() | nil,
          connected_secs: non_neg_integer() | nil,
          rx_bytes: non_neg_integer() | nil,
          tx_bytes: non_neg_integer() | nil,
          authorized?: boolean()
        }

  @doc """
  `wpa_cli status`: `{:ok, link}` (with `rssi: nil`; see
  `parse_signal_poll/1`), or `:error` when the text has no `wpa_state=`
  line or is a CLI failure.
  """
  @spec parse_wpa_status(String.t()) :: {:ok, link()} | :error
  def parse_wpa_status(text) when is_binary(text) do
    kv = kv(text)

    case {failure?(text), Map.fetch(kv, "wpa_state")} do
      {false, {:ok, state}} ->
        {:ok,
         %{
           state: Map.get(@wpa_states, state, :unknown),
           bssid: mac(kv["bssid"]),
           ip: ipv4(kv["ip_address"]),
           rssi: nil
         }}

      _ ->
        :error
    end
  end

  @doc "`wpa_cli signal_poll`: the `RSSI=` value in dBm, or `nil`."
  @spec parse_signal_poll(String.t()) :: integer() | nil
  def parse_signal_poll(text) when is_binary(text) do
    if failure?(text), do: nil, else: dbm(kv(text)["RSSI"])
  end

  @doc """
  `hostapd_cli all_sta`: `{:ok, stations}` sorted by MAC (`[]` for empty
  output), or `:error` for a CLI failure or non-empty output that names
  no station.

  Each station starts with a line holding only its MAC address; the
  `key=value` lines up to the next MAC line belong to it. Lines before
  the first MAC, and lines that are neither, are ignored.
  """
  @spec parse_all_sta(String.t()) :: {:ok, [station()]} | :error
  def parse_all_sta(text) when is_binary(text) do
    if failure?(text) do
      :error
    else
      stations =
        text
        |> lines()
        |> Enum.reduce([], fn line, acc ->
          case {mac(line), acc} do
            {mac, acc} when is_binary(mac) -> [{mac, %{}} | acc]
            {nil, [{mac, fields} | rest]} -> [{mac, put_kv(fields, line)} | rest]
            {nil, []} -> []
          end
        end)
        |> Enum.map(&station/1)
        |> Enum.sort_by(& &1.mac)

      # No station is `[]` only for empty output; anything else that names
      # no station is not a reply this parser understands.
      if stations == [] and lines(text) != [], do: :error, else: {:ok, stations}
    end
  end

  defp station({mac, kv}) do
    %{
      mac: mac,
      signal_dbm: dbm(kv["signal"]),
      connected_secs: count(kv["connected_time"]),
      rx_bytes: count(kv["rx_bytes"]),
      tx_bytes: count(kv["tx_bytes"]),
      authorized?: String.contains?(kv["flags"] || "", "[AUTHORIZED]")
    }
  end

  # The wpa_ctrl client's own failures: no socket, a refused command, a
  # timeout. A daemon answers a bad command with a bare `FAIL`/`UNKNOWN
  # COMMAND` line. Only lines that are not `key=value` are checked, so an
  # SSID such as `ssid=timed out` is not a failure.
  defp failure?(text) do
    text
    |> lines()
    |> Enum.reject(&String.contains?(&1, "="))
    |> Enum.any?(fn line ->
      line in ["FAIL", "UNKNOWN COMMAND"] or
        String.contains?(line, "Failed to connect") or
        String.contains?(line, "wpa_ctrl") or
        String.contains?(line, "timed out")
    end)
  end

  defp lines(text) do
    text
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp kv(text), do: text |> lines() |> Enum.reduce(%{}, &put_kv(&2, &1))

  defp put_kv(map, line) do
    case String.split(line, "=", parts: 2) do
      [key, value] when key != "" -> Map.put(map, key, value)
      _ -> map
    end
  end

  defp mac(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()
    if Regex.match?(@mac_re, value), do: value
  end

  defp mac(_), do: nil

  defp ipv4(value) when is_binary(value) do
    case :inet.parse_ipv4strict_address(String.to_charlist(value)) do
      {:ok, ip} -> ip |> :inet.ntoa() |> to_string()
      {:error, _} -> nil
    end
  end

  defp ipv4(_), do: nil

  # dBm: a plausible negative-ish integer.
  defp dbm(value) do
    case int(value) do
      n when is_integer(n) and n >= -150 and n <= 30 -> n
      _ -> nil
    end
  end

  defp count(value) do
    case int(value) do
      n when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  defp int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_), do: nil
end
