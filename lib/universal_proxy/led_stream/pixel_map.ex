defmodule UniversalProxy.LedStream.PixelMap do
  @moduledoc """
  Maps an incoming RGB frame onto mesh destinations.

  A config is `%{mode: :mirror | :map, pixels: [dest]}`, each dest a
  `t:UniversalProxy.TuyaBeaconMesh.Lights.stream_dest/0` (a bulb, a
  group or `:broadcast`):

    * `:map`: pixel `i` of the frame drives `Enum.at(pixels, i)`; the
      sender sees one pixel per dest (`pixel_count/1`, reported to LedFx
      as WLED's `leds.count`). A frame shorter than the map leaves the
      missing dests out (they keep their last colour); pixels past the
      map are ignored.
    * `:mirror`: every dest follows pixel 0, and the sender sees a
      one-pixel strip. With no dests listed it drives `:broadcast`
      (every bulb, one frame per colour: the highest-rate mode); listed
      dests each get pixel 0 (one frame each).

  A dest may appear only once (a bulb's MAC however it is written, as
  `Inventory.normalize_mac/1` reads it). Dests that overlap (a bulb in two mapped
  groups, a group and `:broadcast`) are allowed, but whichever frame
  airs last wins on the shared bulbs. Pure: no process.
  """

  alias UniversalProxy.TuyaBeaconMesh.{Inventory, Lights}

  @max_pixels 255

  @type rgb :: {byte(), byte(), byte()}
  @type dest :: Lights.stream_dest()
  @type config :: %{mode: :mirror | :map, pixels: [dest()]}
  @type t :: %__MODULE__{mode: :mirror | :map, dests: [dest()]}

  @type error ::
          :bad_config
          | :bad_mode
          | :no_pixels
          | :too_many_pixels
          | {:bad_dest, non_neg_integer()}
          | {:duplicate_dest, non_neg_integer()}

  defstruct mode: :mirror, dests: [:broadcast]

  @doc """
  Validates `config` (see the moduledoc). Errors name a pixel by index,
  never by value: `{:bad_dest, i}`, `{:duplicate_dest, i}`; a `:map`
  config needs at least one pixel (`:no_pixels`) and no config more than
  #{@max_pixels} (`:too_many_pixels`).
  """
  @spec new(config() | map()) :: {:ok, t()} | {:error, error()}
  def new(%{mode: mode, pixels: pixels}) when is_list(pixels) do
    with :ok <- check_mode(mode),
         :ok <- check_count(mode, pixels),
         :ok <- check_dests(pixels) do
      {:ok, %__MODULE__{mode: mode, dests: dests(mode, pixels)}}
    end
  end

  def new(_config), do: {:error, :bad_config}

  @doc "The default: mirror to `:broadcast`."
  @spec default() :: t()
  def default, do: %__MODULE__{}

  @doc "The config `new/1` would accept back for this map."
  @spec to_config(t()) :: config()
  def to_config(%__MODULE__{mode: :mirror, dests: [:broadcast]}), do: %{mode: :mirror, pixels: []}
  def to_config(%__MODULE__{mode: mode, dests: dests}), do: %{mode: mode, pixels: dests}

  @doc "Whether `dest` is shaped like a stream dest."
  @spec valid_dest?(term()) :: boolean()
  def valid_dest?(:broadcast), do: true
  def valid_dest?({:node, who}) when is_binary(who), do: String.trim(who) != ""
  def valid_dest?({:group, id}) when is_integer(id), do: id in 0..255
  def valid_dest?({:group, name}) when is_binary(name), do: String.trim(name) != ""
  def valid_dest?(_other), do: false

  @doc "How many pixels the sender should send: the map length, or 1 when mirroring."
  @spec pixel_count(t()) :: pos_integer()
  def pixel_count(%__MODULE__{mode: :mirror}), do: 1
  def pixel_count(%__MODULE__{mode: :map, dests: dests}), do: length(dests)

  @doc "Every dest this map drives, in map order (what a session snapshots)."
  @spec dests(t()) :: [dest()]
  def dests(%__MODULE__{dests: dests}), do: dests

  @doc """
  The colour for each dest from `rgb_frame` (`r, g, b` bytes per pixel;
  a trailing partial pixel is ignored): `[{dest, {r, g, b}}]` in map
  order. Empty when the frame has no pixel the map uses.
  """
  @spec map(t(), binary()) :: [{dest(), rgb()}]
  def map(%__MODULE__{mode: :mirror, dests: dests}, <<r, g, b, _::binary>>),
    do: Enum.map(dests, &{&1, {r, g, b}})

  def map(%__MODULE__{mode: :mirror}, frame) when is_binary(frame), do: []

  def map(%__MODULE__{mode: :map, dests: dests}, frame) when is_binary(frame),
    do: zip(dests, frame, [])

  defp zip([dest | dests], <<r, g, b, rest::binary>>, acc),
    do: zip(dests, rest, [{dest, {r, g, b}} | acc])

  defp zip(_dests, _frame, acc), do: Enum.reverse(acc)

  defp dests(:mirror, []), do: [:broadcast]
  defp dests(_mode, pixels), do: pixels

  defp check_mode(mode) when mode in [:mirror, :map], do: :ok
  defp check_mode(_mode), do: {:error, :bad_mode}

  defp check_count(:map, []), do: {:error, :no_pixels}

  defp check_count(_mode, pixels) when length(pixels) > @max_pixels,
    do: {:error, :too_many_pixels}

  defp check_count(_mode, _pixels), do: :ok

  defp check_dests(pixels) do
    pixels
    |> Enum.with_index()
    |> Enum.reduce_while(MapSet.new(), fn {dest, i}, seen ->
      cond do
        not valid_dest?(dest) -> {:halt, {:error, {:bad_dest, i}}}
        MapSet.member?(seen, identity(dest)) -> {:halt, {:error, {:duplicate_dest, i}}}
        true -> {:cont, MapSet.put(seen, identity(dest))}
      end
    end)
    |> case do
      {:error, _} = error -> error
      _seen -> :ok
    end
  end

  # A bulb's MAC in any form the mesh resolves it by is one bulb.
  defp identity({:node, who} = dest) do
    case Inventory.normalize_mac(who) do
      {:ok, mac} -> {:node, mac}
      :error -> dest
    end
  end

  defp identity(dest), do: dest
end
