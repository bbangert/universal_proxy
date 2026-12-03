defmodule UniversalProxy.LedStream.FrameBuffer do
  @moduledoc """
  A bounded RGB pixel buffer that network packets write into at byte
  offsets: a DDP frame arrives as several packets (each at its own
  offset, the last one flagged push), and an E1.31 frame as one packet
  per universe. `write/3` lays a packet's bytes into the buffer and
  `pixels/1` reads the frame back.

  Like the pixel memory of a real controller (WLED), the buffer keeps its
  contents between frames: a sender that only rewrites part of the strip
  leaves the rest as it was. Bytes past the last one written read as
  nothing (the frame is only as long as what was written); a gap left
  before an offset reads as zeros.

  Reset it whenever the source driving the stream changes (see
  `UniversalProxy.LedStream.SourceArbiter`), so a new sender's partial
  writes never mix with the old sender's pixels.

  Bounded: the buffer never holds more than `max_pixels` pixels (3 bytes
  each). Bytes past that are dropped, so a sender claiming a huge offset
  or length costs nothing. `#{inspect(__MODULE__)}` is pure data: no
  process, no I/O.
  """

  @default_max_pixels 512
  @hard_max_pixels 4_096

  @type t :: %__MODULE__{max_bytes: pos_integer(), data: binary()}

  defstruct max_bytes: @default_max_pixels * 3, data: <<>>

  @doc """
  An empty buffer holding at most `max_pixels` pixels (default
  #{@default_max_pixels}, at most #{@hard_max_pixels}).
  """
  @spec new(pos_integer()) :: t()
  def new(max_pixels \\ @default_max_pixels)
      when is_integer(max_pixels) and max_pixels in 1..@hard_max_pixels,
      do: %__MODULE__{max_bytes: max_pixels * 3}

  @doc "The most pixels `new/1` accepts."
  @spec hard_max_pixels() :: pos_integer()
  def hard_max_pixels, do: @hard_max_pixels

  @doc "The most pixels this buffer holds."
  @spec max_pixels(t()) :: pos_integer()
  def max_pixels(%__MODULE__{max_bytes: max}), do: div(max, 3)

  @doc """
  Writes `bytes` at byte `offset`. Bytes that would land at or past the
  buffer's limit are dropped (all of them when `offset` is past it). An
  empty write changes nothing (it never zero-fills up to `offset`).
  """
  @spec write(t(), non_neg_integer(), binary()) :: t()
  def write(%__MODULE__{} = fb, offset, <<>>) when is_integer(offset) and offset >= 0, do: fb

  def write(%__MODULE__{max_bytes: max} = fb, offset, bytes)
      when is_integer(offset) and offset >= max and is_binary(bytes),
      do: fb

  def write(%__MODULE__{max_bytes: max, data: data} = fb, offset, bytes)
      when is_integer(offset) and offset >= 0 and is_binary(bytes) do
    chunk = binary_part(bytes, 0, min(byte_size(bytes), max - offset))
    padded = pad(data, offset)
    prefix = binary_part(padded, 0, offset)
    rest_at = offset + byte_size(chunk)

    suffix =
      if byte_size(padded) > rest_at,
        do: binary_part(padded, rest_at, byte_size(padded) - rest_at),
        else: <<>>

    %{fb | data: prefix <> chunk <> suffix}
  end

  @doc "The buffered frame: every whole pixel written so far, as `r, g, b` bytes."
  @spec pixels(t()) :: binary()
  def pixels(%__MODULE__{data: data}) do
    binary_part(data, 0, div(byte_size(data), 3) * 3)
  end

  @doc "The buffer emptied (same limit)."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = fb), do: %{fb | data: <<>>}

  defp pad(data, offset) when byte_size(data) >= offset, do: data
  defp pad(data, offset), do: data <> :binary.copy(<<0>>, offset - byte_size(data))
end
