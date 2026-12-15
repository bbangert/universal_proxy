defmodule UniversalProxy.HaLow.Regdom do
  @moduledoc """
  Reads the HaLow radio's regulatory domain, so the Server can tell when
  it drifted from the configured country.

  The `morse` driver manages its own regulatory domain (a self-managed
  wiphy) and starts on its `country=` module parameter, but while no AP
  interface exists it also obeys every later *user* regulatory hint. Such
  hints are global: VintageNet's `wpa_supplicant` for the onboard Wi-Fi
  sends one each time it starts (`country=` in its config, `"00"` by
  default). After a `"00"` hint the radio sits in a passive-scan domain:
  `hostapd_s1g` cannot bring the interface up (the driver refuses an AP
  whose domain differs from the module parameter) and `wpa_supplicant_s1g`
  scans fail with `EINVAL`.

  The remedy is a module reload, which starts the radio on its module
  parameter again. A counter-hint (`iw reg set <CC>`) would also work but
  makes the driver restart the chip in place; on hardware that path was
  followed by two kernel-level hangs, the reload never was.

  Options: `:runner` (see `UniversalProxy.HaLow.Runner.resolve/1`) and
  `:iw` (binary, default `"iw"`).
  """

  alias UniversalProxy.HaLow.Runner

  @phy_re ~r/\Aphy[0-9]{1,4}\z/

  @type result :: :ok | {:mismatch, String.t() | nil} | {:error, term()}

  @doc """
  The country of the first regulatory block in `iw phy <phy> reg get`
  output, or `nil`.
  """
  @spec parse_country(String.t()) :: String.t() | nil
  def parse_country(output) when is_binary(output) do
    case Regex.run(~r/^country ([A-Z0-9]{2}):/m, output) do
      [_, country] -> country
      nil -> nil
    end
  end

  @doc "The radio's current country, `{:ok, cc | nil}` or `{:error, reason}`."
  @spec current(term(), keyword()) :: {:ok, String.t() | nil} | {:error, term()}
  def current(phy, opts \\ []) do
    if is_binary(phy) and Regex.match?(@phy_re, phy) do
      case Runner.resolve(opts).cmd(Keyword.get(opts, :iw, "iw"), ["phy", phy, "reg", "get"],
             timeout: 5_000
           ) do
        {out, 0} -> {:ok, parse_country(out)}
        {out, status} -> {:error, {:iw, status, String.slice(String.trim(out), 0, 200)}}
      end
    else
      {:error, {:invalid_phy, phy}}
    end
  end

  @doc """
  `:ok` when radio `phy` uses `country`, `{:mismatch, current}` when it
  does not, `{:error, reason}` when it cannot be read.
  """
  @spec check(term(), String.t(), keyword()) :: result()
  def check(phy, country, opts \\ []) do
    case current(phy, opts) do
      {:ok, ^country} -> :ok
      {:ok, other} -> {:mismatch, other}
      {:error, _} = error -> error
    end
  end
end
