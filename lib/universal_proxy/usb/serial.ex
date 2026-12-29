defmodule UniversalProxy.USB.Serial do
  @moduledoc "Read-only serial diagnostics, grouped by physical interface."
  alias UniversalProxy.ESPHome.{ZigbeeProxy, ZWaveProxy}
  alias UniversalProxy.UART
  import UniversalProxy.USB.Entities, only: [field: 5]

  def read(rows) do
    Enum.flat_map(rows, fn
      %{kind: :bt_audio} ->
        []

      %{kind: :zigbee, tty_name: tty} ->
        status = ZigbeeProxy.status()
        zigbee(tty, ZigbeeProxy.claimed_port(), status)

      %{kind: :zwave, tty_name: tty} ->
        zwave(tty, ZWaveProxy.claimed_port(), ZWaveProxy.home_id())

      row ->
        uart(interface(row.tty_name), UART.port_info(row.tty_name))
    end)
  catch
    :exit, _ -> []
  end

  defp interface(tty) do
    with {:ok, path} <- File.read_link(Path.join("/sys/class/tty", tty)),
         [_, index] <- Regex.run(~r/:\d+\.(\d+)\//, path),
         do: String.to_integer(index),
         else: (_ -> 0)
  end

  def uart(index, result) do
    config =
      case result do
        {:ok, c} -> c
        _ -> nil
      end

    prefix = if index == 0, do: "", else: "Interface #{index + 1} "
    channel = "uart_#{index}"

    line =
      if config do
        parity = config.parity |> to_string() |> String.first() |> String.upcase()
        "#{config.data_bits}#{parity}#{config.stop_bits}"
      end

    [
      field(channel, :open, prefix <> "Port Open", :binary_sensor, not is_nil(config)),
      field(channel, :baud, prefix <> "Baud Rate", :sensor, config && config.speed),
      field(channel, :format, prefix <> "Line Format", :text_sensor, line),
      field(
        channel,
        :flow,
        prefix <> "Flow Control",
        :text_sensor,
        config && to_string(config.flow_control)
      )
    ]
  end

  def zigbee(tty, claim, status) do
    radio(:zigbee, tty, claim) ++
      [field(:zigbee, :error, "Port Error", :binary_sensor, status.error?)]
  end

  def zwave(tty, claim, home_id) do
    text =
      if match?(%{tty_name: ^tty}, claim) and home_id in 1..0xFFFFFFFF,
        do: Integer.to_string(home_id)

    radio(:zwave, tty, claim) ++ [field(:zwave, :home_id, "Home ID", :text_sensor, text)]
  end

  defp radio(channel, tty, claim) do
    [
      field(channel, :open, "Port Open", :binary_sensor, match?(%{tty_name: ^tty}, claim)),
      field(
        channel,
        :client,
        "Client Connected",
        :binary_sensor,
        match?(%{tty_name: ^tty, subscribed: true}, claim)
      )
    ]
  end
end
