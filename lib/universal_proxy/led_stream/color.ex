defmodule UniversalProxy.LedStream.Color do
  @moduledoc """
  RGB → Tuya HSV and the music-mode DP payloads built from it.

  Beacon bulbs take colour as `h` 0..359 and `s`/`v` 0..100 (the bulb
  multiplies `s`/`v` by 10). Music mode is DP 13, 5 raw bytes `<<mode,
  h::16, s, v>>`: RAM only, no fade, no flash write per frame. Byte 0
  was `0` (jump) in every Phase 0 hardware run; the bulb firmware
  doesn't read it.

  Black is `v = 0` with the bulb still on and in music mode, never DP 1
  off: an off/on pair would cost a full re-assert frame (and a flash
  write in the bulb) every time the music drops out.

  Two DP lists:

    * `music_dps/1`: `[{13, :raw, payload}]`, 7 bytes encoded;
    * `assert_dps/1`: on + mode 3 (music) + colour, `[{1, :bool, true},
      {2, :enum, 3}, {13, :raw, payload}]`, 13 bytes encoded, under the
      16-byte frame payload. On hardware one such frame switches a bulb
      into music mode with no red flash (entering mode 3 resets the
      music colour to red, but DP 13 after DP 2 in the same frame wins).

  Options (`options/1`): `gamma:` (> 0, default 1.0) applied to `v`,
  `brightness:` (0..100 %, default 100) scaling `v` after gamma, and
  `min_v:` (0..100, default 0), a floor for any colour that isn't black.
  Pure: no process.
  """

  @music_dp 13
  @jump 0

  @type rgb :: {byte(), byte(), byte()}
  @type hsv :: {0..359, 0..100, 0..100}
  @type options :: %{gamma: number(), brightness: 0..100, min_v: 0..100}

  @defaults %{gamma: 1.0, brightness: 100, min_v: 0}

  @doc "The default options: no gamma, full brightness, no floor."
  @spec default_options() :: options()
  def default_options, do: @defaults

  @doc """
  Validated options from a keyword list or map (unknown keys refused):
  `{:error, {:bad_option, key}}` names the key, never the value.
  """
  @spec options(keyword() | map()) :: {:ok, options()} | {:error, {:bad_option, term()}}
  def options(opts) when is_list(opts) or is_map(opts) do
    Enum.reduce_while(opts, {:ok, @defaults}, fn
      {key, value}, {:ok, acc} ->
        if valid_option?(key, value),
          do: {:cont, {:ok, Map.put(acc, key, value)}},
          else: {:halt, {:error, {:bad_option, key_shape(key)}}}

      _other, _acc ->
        {:halt, {:error, {:bad_option, :key}}}
    end)
  end

  defp valid_option?(:gamma, g), do: is_number(g) and g > 0
  defp valid_option?(:brightness, b), do: is_integer(b) and b in 0..100
  defp valid_option?(:min_v, v), do: is_integer(v) and v in 0..100
  defp valid_option?(_key, _value), do: false

  defp key_shape(key) when is_atom(key), do: key
  defp key_shape(_key), do: :key

  @doc """
  `{r, g, b}` (0..255 each) as `{h, s, v}`: `h` 0..359, `s` and `v`
  0..100, with `options` applied to `v`. Greys have `h = s = 0`; black
  is `{0, 0, 0}` whatever the options.
  """
  @spec to_hsv(rgb(), options()) :: hsv()
  def to_hsv(rgb, options \\ @defaults)

  def to_hsv({0, 0, 0}, _options), do: {0, 0, 0}

  def to_hsv({r, g, b}, %{gamma: gamma, brightness: brightness, min_v: min_v})
      when r in 0..255 and g in 0..255 and b in 0..255 do
    max = Enum.max([r, g, b])
    delta = max - Enum.min([r, g, b])
    v = round(100 * :math.pow(max / 255, gamma) * brightness / 100)
    {hue(r, g, b, max, delta), round(delta * 100 / max), max(v, min_v)}
  end

  defp hue(_r, _g, _b, _max, 0), do: 0

  defp hue(r, g, b, max, delta) do
    sector =
      cond do
        max == r -> (g - b) / delta
        max == g -> (b - r) / delta + 2
        true -> (r - g) / delta + 4
      end

    sector |> Kernel.*(60) |> round() |> Integer.mod(360)
  end

  @doc "The DP 13 payload for `hsv`: `<<0, h::16, s, v>>` (jump)."
  @spec payload(hsv()) :: <<_::40>>
  def payload({h, s, v}) when h in 0..359 and s in 0..100 and v in 0..100,
    do: <<@jump, h::16, s, v>>

  @doc "Colour only: `[{13, :raw, payload}]` (7 bytes encoded)."
  @spec music_dps(hsv()) :: [UniversalProxy.TuyaBeaconMesh.Dp.dp()]
  def music_dps(hsv), do: [{@music_dp, :raw, payload(hsv)}]

  @doc "On + music mode + colour (13 bytes encoded): enters music mode in one frame."
  @spec assert_dps(hsv()) :: [UniversalProxy.TuyaBeaconMesh.Dp.dp()]
  def assert_dps(hsv), do: [{1, :bool, true}, {2, :enum, 3} | music_dps(hsv)]

  @doc """
  The largest per-channel difference between two colours (0..255): what
  a change threshold compares against.
  """
  @spec distance(rgb(), rgb()) :: 0..255
  def distance({r1, g1, b1}, {r2, g2, b2}),
    do: Enum.max([abs(r1 - r2), abs(g1 - g2), abs(b1 - b2)])
end
