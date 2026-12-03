defmodule UniversalProxy.LedStream.Ddp do
  @moduledoc """
  DDP (Distributed Display Protocol, 3waylabs) packets as LedFx, xLights,
  Hyperion and HyperHDR send them to UDP 4048.

  Header (10 bytes, or 14 with a timecode), big-endian:

  | offset | field |
  |---|---|
  | 0 | flags: bits 7–6 version (must be 1), bit 4 timecode, bit 3 storage, bit 2 reply, bit 1 query, bit 0 push |
  | 1 | bits 3–0 sequence number (0 = unused) |
  | 2 | data type: bits 5–3 type (1 = RGB), bits 2–0 bits per element (3 = 8 bits) |
  | 3 | destination id: 1 default display, 255 all displays, 246/250/251 control/config/status |
  | 4 | data offset in bytes (32 bits) |
  | 8 | data length in bytes (16 bits) |
  | 10 | timecode (32 bits), only when the timecode flag is set |

  Only display data is accepted: 8-bit RGB to destination 0, 1 or 255.
  Data type 0 (undefined) and 1 (what LedFx sends, an older reading of
  the field) count as RGB, as WLED treats them; RGBW and every other
  type is refused. Query, reply and storage packets (and the config,
  status and control ids, which carry JSON) are refused too: this
  receiver answers nothing over DDP. Trailing bytes past `length` are
  ignored; a packet shorter than its header says is refused.

  A frame may span packets: `assemble/2` writes each into a
  `UniversalProxy.LedStream.FrameBuffer` and hands the frame out on the
  packet flagged push. A push with no data (`length` 0) re-emits the
  buffered frame: any admitted source can keep a stream alive that way,
  by design (HA's per-bulb release stays the override). Pure: no
  process, no I/O.
  """

  alias UniversalProxy.LedStream.FrameBuffer

  import Bitwise

  @version 1
  @flag_timecode 0x10
  @flag_storage 0x08
  @flag_reply 0x04
  @flag_query 0x02
  @flag_push 0x01

  @rgb_type 1
  @bits_8 3
  @display_ids [0, 1, 255]

  @type packet :: %{
          push?: boolean(),
          seq: 0..15,
          id: byte(),
          offset: non_neg_integer(),
          data: binary(),
          timecode: non_neg_integer() | nil
        }

  @type error ::
          :short
          | :truncated
          | {:bad_version, 0..3}
          | :query
          | :reply
          | :storage
          | {:unsupported_type, byte()}
          | {:unsupported_id, byte()}

  @doc """
  Parses one DDP packet. `{:ok, packet}` carries the push flag, the
  4-bit sequence number, the destination id, the byte offset, exactly
  `length` bytes of data and the timecode (`nil` without one).
  """
  @spec parse(binary()) :: {:ok, packet()} | {:error, error()}
  def parse(<<flags, seq_byte, type, id, offset::32, len::16, rest::binary>>) do
    with {:ok, timecode, data} <- split_timecode(flags, rest),
         :ok <- check_flags(flags),
         :ok <- check_type(type),
         :ok <- check_id(id),
         {:ok, data} <- take(data, len) do
      {:ok,
       %{
         push?: (flags &&& @flag_push) != 0,
         seq: seq_byte &&& 0x0F,
         id: id,
         offset: offset,
         data: data,
         timecode: timecode
       }}
    end
  end

  def parse(bin) when is_binary(bin), do: {:error, :short}

  @doc """
  Writes `packet` into `buffer`; `{:frame, rgb, buffer}` once a packet
  carries push (`rgb` is the whole buffered frame), else `{:more,
  buffer}`. Data past the buffer's limit is dropped.
  """
  @spec assemble(FrameBuffer.t(), packet()) ::
          {:frame, binary(), FrameBuffer.t()} | {:more, FrameBuffer.t()}
  def assemble(%FrameBuffer{} = buffer, %{offset: offset, data: data, push?: push?}) do
    buffer = FrameBuffer.write(buffer, offset, data)
    if push?, do: {:frame, FrameBuffer.pixels(buffer), buffer}, else: {:more, buffer}
  end

  @doc """
  Builds a DDP packet: for tests and tools. `opts`: `push:` (default
  true), `seq:` (0..15, default 1), `offset:` (default 0), `type:`
  (default `0x0B`, 8-bit RGB), `id:` (default 1), `timecode:` (a 32-bit
  value: sets the timecode flag and adds the 4 bytes), `flags:` extra
  flag bits.
  """
  @spec build(binary(), keyword()) :: binary()
  def build(data, opts \\ []) when is_binary(data) do
    push = if Keyword.get(opts, :push, true), do: @flag_push, else: 0

    {tc_flag, tc} =
      case Keyword.get(opts, :timecode) do
        nil -> {0, <<>>}
        timecode -> {@flag_timecode, <<timecode::32>>}
      end

    flags = @version <<< 6 ||| push ||| tc_flag ||| Keyword.get(opts, :flags, 0)

    <<flags, Keyword.get(opts, :seq, 1), Keyword.get(opts, :type, 0x0B),
      Keyword.get(opts, :id, 1), Keyword.get(opts, :offset, 0)::32, byte_size(data)::16,
      tc::binary, data::binary>>
  end

  defp split_timecode(flags, rest) when (flags &&& @flag_timecode) == 0, do: {:ok, nil, rest}
  defp split_timecode(_flags, <<timecode::32, data::binary>>), do: {:ok, timecode, data}
  defp split_timecode(_flags, _rest), do: {:error, :short}

  defp check_flags(flags) do
    cond do
      flags >>> 6 != @version -> {:error, {:bad_version, flags >>> 6}}
      (flags &&& @flag_query) != 0 -> {:error, :query}
      (flags &&& @flag_reply) != 0 -> {:error, :reply}
      (flags &&& @flag_storage) != 0 -> {:error, :storage}
      true -> :ok
    end
  end

  # Type 0/1 as a whole byte are the undefined and legacy-RGB readings;
  # otherwise the type bits must say RGB and the size bits 8 bits.
  defp check_type(type) when type in [0, 1], do: :ok

  defp check_type(type) do
    if (type &&& 0xC0) == 0 and (type >>> 3 &&& 0x07) == @rgb_type and (type &&& 0x07) == @bits_8,
      do: :ok,
      else: {:error, {:unsupported_type, type}}
  end

  defp check_id(id) when id in @display_ids, do: :ok
  defp check_id(id), do: {:error, {:unsupported_id, id}}

  defp take(data, len) when byte_size(data) >= len, do: {:ok, binary_part(data, 0, len)}
  defp take(_data, _len), do: {:error, :truncated}
end
