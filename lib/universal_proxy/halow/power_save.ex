defmodule UniversalProxy.HaLow.PowerSave do
  @moduledoc """
  Turns mac80211 power save off on the HaLow station interface.

  With power save on, the `morse` driver lets the USB core runtime-suspend
  the MM8108 while it is a station, and a suspend that lands mid-transfer
  kills the transfer — on a Pi 3 the chip then stays wedged until its hub
  port is power-cycled. An AP is never suspended, so only client mode
  needs this. (The driver's own `enable_ps=0` module parameter would be the
  other lever; it has not been tried on hardware.)

  `iw dev <if> set power_save off` stores the setting on the wireless
  device, and cfg80211 re-applies it each time the interface comes up, so
  it may run before `wpa_supplicant_s1g` brings the interface up. A new
  netdev (module reload, replug, adapter reset) starts with the default
  again, so it is applied before every supplicant start.

  `disable/2` then reads it back (`iw dev <if> get power_save`). Never
  `iw reg set` here: see `UniversalProxy.HaLow.Regdom`.

  Options: `:runner` (see `UniversalProxy.HaLow.Runner.resolve/1`), `:iw`
  (binary, default `"iw"`), `:timeout` (ms per command, default #{5_000}).
  """

  alias UniversalProxy.HaLow.Runner

  @ifname_re ~r/\A[A-Za-z0-9_.-]{1,15}\z/
  @timeout 5_000

  @typedoc "Why power save could not be confirmed off."
  @type error ::
          {:invalid_ifname, term()}
          | {:set | :get, Runner.status(), String.t()}
          | {:still_on, String.t()}

  @doc """
  The power-save state in `iw dev <if> get power_save` output (`:on`,
  `:off`), or `nil`.
  """
  @spec parse(String.t()) :: :on | :off | nil
  def parse(output) when is_binary(output) do
    case Regex.run(~r/^\s*Power save:\s*(on|off)\b/im, output) do
      [_, state] -> if String.downcase(state) == "on", do: :on, else: :off
      nil -> nil
    end
  end

  @doc "Switch power save off on `ifname` and confirm it reads off."
  @spec disable(term(), keyword()) :: :ok | {:error, error()}
  def disable(ifname, opts \\ []) do
    if is_binary(ifname) and Regex.match?(@ifname_re, ifname) do
      with :ok <- iw(:set, ["dev", ifname, "set", "power_save", "off"], opts),
           {:ok, out} <- iw(:get, ["dev", ifname, "get", "power_save"], opts) do
        case parse(out) do
          :off -> :ok
          _ -> {:error, {:still_on, snippet(out)}}
        end
      end
    else
      {:error, {:invalid_ifname, ifname}}
    end
  end

  defp iw(step, args, opts) do
    binary = Keyword.get(opts, :iw, "iw")
    timeout = Keyword.get(opts, :timeout, @timeout)

    case Runner.resolve(opts).cmd(binary, args, timeout: timeout) do
      {_out, 0} when step == :set -> :ok
      {out, 0} -> {:ok, out}
      {out, status} -> {:error, {step, status, snippet(out)}}
    end
  end

  defp snippet(out), do: out |> String.trim() |> String.slice(0, 200)
end
