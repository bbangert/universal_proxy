defmodule UniversalProxy.HaLow.StatusPollTest do
  # async: false — the fake runner is one named Agent.
  use ExUnit.Case, async: false

  alias UniversalProxy.HaLow.StatusPoll

  defmodule Runner do
    @moduledoc false
    @behaviour UniversalProxy.HaLow.Runner

    use Agent

    def start_link(replies), do: Agent.start_link(fn -> {replies, []} end, name: __MODULE__)
    def calls, do: Agent.get(__MODULE__, fn {_, calls} -> Enum.reverse(calls) end)

    @impl true
    def cmd(binary, args, opts) do
      Agent.get_and_update(__MODULE__, fn {replies, calls} ->
        {Map.get(replies, List.last(args), {"", 1}),
         {replies, [{Path.basename(binary), args, opts[:timeout]} | calls]}}
      end)
    end
  end

  defp read(mode, replies, extra \\ []) do
    start_supervised!({Runner, replies})

    opts =
      [runner: Runner, daemon_opts: [run_dir: "/run/halow", bin_dirs: []], cli_timeout_ms: 1234] ++
        extra

    StatusPoll.read(mode, "wlan1", opts)
  end

  test "AP: all_sta through the hostapd control directory" do
    reply = {"00:3c:b7:a0:d4:68\nflags=[AUTH][ASSOC][AUTHORIZED]\nsignal=-20\n", 0}

    assert %{mode: :ap, stations: [%{mac: "00:3c:b7:a0:d4:68", signal_dbm: -20}]} =
             read(:ap, %{"all_sta" => reply})

    assert Runner.calls() == [
             {"hostapd_cli_s1g", ["-p", "/run/halow/hostapd", "-i", "wlan1", "all_sta"], 1234}
           ]
  end

  test "AP: a failed or timed-out command is nil, not []" do
    assert %{stations: nil} = read(:ap, %{"all_sta" => {"", :timeout}})
  end

  test "AP: a failure printed with exit 0 is nil" do
    reply = {"Failed to connect to hostapd - wpa_ctrl_open: No such file or directory\n", 0}
    assert %{stations: nil} = read(:ap, %{"all_sta" => reply})
  end

  test "client: status then signal_poll once completed" do
    replies = %{
      "status" => {"wpa_state=COMPLETED\nbssid=0c:bf:74:00:00:01\nfreq=5500\n", 0},
      "signal_poll" => {"RSSI=-48\n", 0}
    }

    assert read(:client, replies) == %{
             mode: :client,
             link: %{state: :completed, bssid: "0c:bf:74:00:00:01", ip: nil, rssi: -48}
           }

    assert [
             {"wpa_cli_s1g", ["-p", "/run/halow/wpa", "-i", "wlan1", "status"], 1234},
             {"wpa_cli_s1g", ["-p", "/run/halow/wpa", "-i", "wlan1", "signal_poll"], 1234}
           ] = Runner.calls()
  end

  test "client: no signal_poll before the link completes" do
    assert %{link: %{state: :scanning, rssi: nil}} =
             read(:client, %{"status" => {"wpa_state=SCANNING\n", 0}})

    assert [{"wpa_cli_s1g", [_, _, _, _, "status"], _}] = Runner.calls()
  end

  test "with :dmesg the kernel log is read too; without, never" do
    assert %{kernel_log: {:ok, "[ 1.0] x\n"}} =
             read(:ap, %{"all_sta" => {"", 0}, nil => {"[ 1.0] x\n", 0}}, dmesg: "dmesg")

    assert {"dmesg", [], 5000} in Runner.calls()
    stop_supervised!(Runner)

    assert %{kernel_log: :error} = read(:client, %{nil => {"", :timeout}}, dmesg: "dmesg")
    stop_supervised!(Runner)

    refute Map.has_key?(read(:ap, %{}), :kernel_log)
    refute Enum.any?(Runner.calls(), &match?({"dmesg", _, _}, &1))
  end

  test "client: a failed status is nil; a failed signal_poll keeps the link" do
    assert %{link: nil} = read(:client, %{"status" => {"", :timeout}})
    stop_supervised!(Runner)

    assert %{link: %{state: :completed, rssi: nil}} =
             read(:client, %{
               "status" => {"wpa_state=COMPLETED\n", 0},
               "signal_poll" => {"", :timeout}
             })
  end
end
