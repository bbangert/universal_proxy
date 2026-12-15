defmodule UniversalProxy.HaLow.StatusPoll do
  @moduledoc """
  One status read of a running HaLow daemon through its control socket,
  using `UniversalProxy.HaLow.Runner`. Blocking (each command is bounded
  by `:cli_timeout_ms`): `UniversalProxy.HaLow.Server` runs it in a task,
  never in its own process.

    * AP: `hostapd_cli_s1g -p <ctrl dir> -i <ifname> all_sta`.
    * Client: `wpa_cli_s1g -p <ctrl dir> -i <ifname> status`, then
      `signal_poll` only once the link is `:completed`.

  The control directories are the ones the daemons are started with
  (`UniversalProxy.HaLow.Hostapd.ctrl_dir/1`,
  `UniversalProxy.HaLow.Supplicant.ctrl_dir/1`); without `-p` the CLIs
  cannot find the socket.

  With `:dmesg` (the binary) the kernel log is read too, as
  `kernel_log: {:ok, text} | :error` — for `UniversalProxy.HaLow.Stall`.
  It reads the ring buffer only and never talks to the chip.

  Options: `:runner`, `:daemon_opts` (`:run_dir`, `:bin_dirs`, ...),
  `:cli_timeout_ms` (default #{3_000}), `:dmesg`.
  """

  alias UniversalProxy.HaLow.{CtrlStatus, Daemon, Hostapd, Runner, Supplicant}

  @cli_timeout_ms 3_000
  @dmesg_timeout_ms 5_000

  @typedoc """
  `nil` fields: the read failed (no socket, timeout, garbage).
  `:kernel_log` only with the `:dmesg` option.
  """
  @type result :: %{
          required(:mode) => :ap | :client,
          optional(:stations) => [CtrlStatus.station()] | nil,
          optional(:link) => CtrlStatus.link() | nil,
          optional(:kernel_log) => {:ok, String.t()} | :error
        }

  @doc "Read the status of the `mode` daemon on `ifname`."
  @spec read(:ap | :client, String.t(), keyword()) :: result()
  def read(mode, ifname, opts) do
    result = read_daemon(mode, ifname, opts)

    case Keyword.get(opts, :dmesg) do
      nil -> result
      dmesg -> Map.put(result, :kernel_log, kernel_log(dmesg, opts))
    end
  end

  defp kernel_log(dmesg, opts) do
    case Runner.resolve(opts).cmd(dmesg, [], timeout: @dmesg_timeout_ms) do
      {out, 0} -> {:ok, out}
      {_out, _status} -> :error
    end
  end

  defp read_daemon(:ap, ifname, opts) do
    stations =
      case cli(:ap, ifname, "all_sta", opts) do
        {:ok, out} ->
          case CtrlStatus.parse_all_sta(out) do
            {:ok, stations} -> stations
            :error -> nil
          end

        :error ->
          nil
      end

    %{mode: :ap, stations: stations}
  end

  defp read_daemon(:client, ifname, opts) do
    link =
      with {:ok, out} <- cli(:client, ifname, "status", opts),
           {:ok, link} <- CtrlStatus.parse_wpa_status(out) do
        %{link | rssi: rssi(link, ifname, opts)}
      else
        _ -> nil
      end

    %{mode: :client, link: link}
  end

  defp rssi(%{state: :completed}, ifname, opts) do
    case cli(:client, ifname, "signal_poll", opts) do
      {:ok, out} -> CtrlStatus.parse_signal_poll(out)
      :error -> nil
    end
  end

  defp rssi(_link, _ifname, _opts), do: nil

  # The CLI binary and its control directory for `mode`.
  defp cli_for(:ap, daemon_opts),
    do: {find("hostapd_cli_s1g", daemon_opts), Hostapd.ctrl_dir(daemon_opts)}

  defp cli_for(:client, daemon_opts),
    do: {find("wpa_cli_s1g", daemon_opts), Supplicant.ctrl_dir(daemon_opts)}

  defp cli(mode, ifname, command, opts) do
    {binary, dir} = cli_for(mode, Keyword.get(opts, :daemon_opts, []))
    runner = Runner.resolve(opts)
    timeout = Keyword.get(opts, :cli_timeout_ms, @cli_timeout_ms)

    case runner.cmd(binary, ["-p", dir, "-i", ifname, command], timeout: timeout) do
      {out, 0} -> {:ok, out}
      {_out, _status} -> :error
    end
  end

  defp find(name, daemon_opts), do: Daemon.find(name, daemon_opts) || name
end
