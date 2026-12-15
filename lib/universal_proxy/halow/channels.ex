defmodule UniversalProxy.HaLow.Channels do
  @moduledoc """
  Regulatory Wi-Fi HaLow (802.11ah, S1G) channel tables.

  Pure data and arithmetic — no processes, no I/O. Only the US is shipped
  today; `@countries` is keyed by ISO 3166 alpha-2 code so further
  countries are one map entry each.

  ## US S1G plan

  Taken from Morse Micro's hostap fork (`src/utils/morse.c`). The centre
  frequency of channel `n` is `902 + 0.5 * n` MHz (`freq_khz/2`).

  | global op class | width | channels                    |
  |-----------------|-------|-----------------------------|
  | 68              | 1 MHz | odd 1..51                   |
  | 69              | 2 MHz | 2, 6, 10, ... 50            |
  | 70              | 4 MHz | 8, 16, 24, 32, 40, 48       |
  | 71              | 8 MHz | 12, 28, 44                  |

  ## Channel selection

  A selection is a map with `:country`, `:width_mhz`, `:channel`,
  `:primary_width_mhz` (1 or 2) and `:primary_index` (the 1 MHz sub-channel
  that holds the primary, `0..width_mhz - 1`). A 2 MHz primary is invalid on
  a 1 MHz channel. `:op_class` is optional and, when present, must match
  the table.
  """

  @typedoc "ISO 3166 alpha-2 country code, upper case."
  @type country :: String.t()

  @typedoc "Operating channel width in MHz."
  @type width_mhz :: 1 | 2 | 4 | 8

  @typedoc "A channel selection; see the module doc."
  @type selection :: %{
          required(:country) => country(),
          required(:width_mhz) => width_mhz(),
          required(:channel) => pos_integer(),
          required(:primary_width_mhz) => 1 | 2,
          required(:primary_index) => non_neg_integer(),
          optional(:op_class) => pos_integer()
        }

  @us %{
    1 => %{op_class: 68, channels: Enum.to_list(1..51//2)},
    2 => %{op_class: 69, channels: Enum.to_list(2..50//4)},
    4 => %{op_class: 70, channels: [8, 16, 24, 32, 40, 48]},
    8 => %{op_class: 71, channels: [12, 28, 44]}
  }

  @countries %{"US" => @us}

  @doc "Supported country codes, sorted."
  @spec countries() :: [country()]
  def countries, do: @countries |> Map.keys() |> Enum.sort()

  @doc "Whether `country` is a supported country code (exact, upper case)."
  @spec supported_country?(term()) :: boolean()
  def supported_country?(country) when is_binary(country), do: Map.has_key?(@countries, country)
  def supported_country?(_), do: false

  @doc "Channel widths (MHz) available in `country`, ascending; `[]` if unsupported."
  @spec widths(country()) :: [width_mhz()]
  def widths(country) do
    case Map.fetch(@countries, country) do
      {:ok, table} -> table |> Map.keys() |> Enum.sort()
      :error -> []
    end
  end

  @doc "Channel numbers for `width_mhz` in `country`; `[]` if either is unsupported."
  @spec channels(country(), integer()) :: [pos_integer()]
  def channels(country, width_mhz) do
    case entry(country, width_mhz) do
      %{channels: channels} -> channels
      nil -> []
    end
  end

  @doc "Global operating class for `width_mhz` in `country`, or `nil`."
  @spec op_class(country(), integer()) :: pos_integer() | nil
  def op_class(country, width_mhz) do
    case entry(country, width_mhz) do
      %{op_class: op_class} -> op_class
      nil -> nil
    end
  end

  @doc """
  Centre frequency of `channel` in kHz (`902_000 + 500 * channel`), or `nil`
  when `channel` is not a channel of any width in `country`.
  """
  @spec freq_khz(country(), integer()) :: pos_integer() | nil
  def freq_khz(country, channel) do
    if known_channel?(country, channel), do: 902_000 + 500 * channel
  end

  @doc "Centre frequency of `channel` in MHz (a float), or `nil`; see `freq_khz/2`."
  @spec center_freq_mhz(country(), integer()) :: float() | nil
  def center_freq_mhz(country, channel) do
    case freq_khz(country, channel) do
      nil -> nil
      khz -> khz / 1000
    end
  end

  @doc """
  Whether `selection` (see the module doc) names a real channel of the
  country with a legal primary-channel placement.
  """
  @spec valid?(term()) :: boolean()
  def valid?(%{country: country, width_mhz: width, channel: channel} = selection) do
    entry = entry(country, width)
    prim_width = Map.get(selection, :primary_width_mhz)
    prim_index = Map.get(selection, :primary_index)

    entry != nil and is_integer(channel) and channel in entry.channels and
      prim_width in [1, 2] and not (prim_width == 2 and width == 1) and
      is_integer(prim_index) and prim_index >= 0 and prim_index < width and
      Map.get(selection, :op_class, entry.op_class) == entry.op_class
  end

  def valid?(_), do: false

  @doc """
  The default selection for `country`: 8 MHz, op class 71, channel 28
  (916 MHz), 2 MHz primary at index 0.

  **Provisional** — chosen from the table, not yet validated on hardware.
  Returns `nil` for an unsupported country.
  """
  @spec default(country()) :: selection() | nil
  def default("US") do
    %{
      country: "US",
      width_mhz: 8,
      op_class: 71,
      channel: 28,
      primary_width_mhz: 2,
      primary_index: 0
    }
  end

  def default(_), do: nil

  defp entry(country, width) when is_binary(country) do
    with {:ok, table} <- Map.fetch(@countries, country),
         {:ok, entry} <- Map.fetch(table, width) do
      entry
    else
      _ -> nil
    end
  end

  defp entry(_, _), do: nil

  defp known_channel?(country, channel) do
    case Map.fetch(@countries, country) do
      {:ok, table} -> Enum.any?(table, fn {_w, %{channels: chans}} -> channel in chans end)
      :error -> false
    end
  end
end
