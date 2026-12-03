defmodule UniversalProxy.LedStream.E131 do
  @moduledoc """
  E1.31 (sACN, ANSI E1.31-2018) data packets as xLights, Hyperion,
  HyperHDR and LedFx send them to UDP 5568, unicast or multicast
  `239.255.<universe hi>.<universe lo>`.

  Three nested layers, big-endian; every `flags & length` field is
  `0x7` in its top 4 bits and, in the low 12, the byte count from that
  field to the end of the packet:

  | offset | layer | field |
  |---|---|---|
  | 0 | root | preamble size `0x0010`, post-amble size `0x0000` |
  | 4 | root | ACN packet identifier `"ASC-E1.17\\0\\0\\0"` |
  | 16 | root | flags & length, vector `4` (data), CID (16 bytes) |
  | 38 | framing | flags & length, vector `2` (data packet) |
  | 44 | framing | source name (64 bytes, NUL-padded UTF-8) |
  | 108 | framing | priority (0..200), sync address, sequence number |
  | 112 | framing | options: bit 7 preview data, bit 6 stream terminated, bit 5 force sync |
  | 113 | framing | universe (1..63999) |
  | 115 | DMP | flags & length, vector `2`, address/data type `0xA1`, first address 0, increment 1 |
  | 123 | DMP | property value count (1 + slots), start code, up to 512 slots |

  Refused: any other root vector (`8` is sync/discovery, which this
  receiver doesn't use), framing or DMP vector, layer lengths that don't
  match the packet, universes outside 1..63999, priorities over 200, a
  non-zero start code (e.g. `0xDD` per-address priority), and preview
  packets, which the standard says must not drive live output. A packet
  with the stream-terminated bit is returned (`terminated?: true`) so
  the caller can end the stream at once; the standard says its slot data
  must be ignored, and `assemble/3` does.

  The source name stays a binary (never an atom: it comes off the
  network), cut at the first NUL, with invalid UTF-8 replaced and control
  characters dropped, and copied so it doesn't keep the packet alive: it
  is safe to log or JSON-encode. Sequence numbers are checked per source
  by `UniversalProxy.LedStream.SourceArbiter` (with
  `UniversalProxy.LedStream.E131.Sequence`), after the source is admitted.

  Synchronisation (the sync address, force-sync, sync packets) is parsed
  but not honoured: every universe packet updates the frame as it
  arrives (`assemble/3` emits a frame per packet), so the caller should
  coalesce frames (latest wins) before acting on them. Pure: no process,
  no I/O.
  """

  alias UniversalProxy.LedStream.FrameBuffer

  import Bitwise

  @acn_id "ASC-E1.17" <> <<0, 0, 0>>
  @root_vector 4
  @framing_vector 2
  @dmp_vector 2
  @address_data_type 0xA1
  @header_bytes 126
  @max_slots 512
  @max_count @max_slots + 1
  @max_priority 200
  @universes 1..63_999
  @opt_preview 0x80
  @opt_terminated 0x40
  @opt_force_sync 0x20

  # A universe carries 170 RGB pixels: 510 of its 512 slots.
  @pixel_slots 510

  @type packet :: %{
          cid: <<_::128>>,
          source_name: binary() | nil,
          priority: 0..200,
          sync_address: 0..0xFFFF,
          seq: byte(),
          terminated?: boolean(),
          force_sync?: boolean(),
          universe: 1..63_999,
          data: binary()
        }

  @type error ::
          :short
          | :bad_preamble
          | :bad_acn_id
          | :bad_length
          | {:bad_vector, :root | :framing | :dmp, non_neg_integer()}
          | :bad_dmp_header
          | {:bad_universe, non_neg_integer()}
          | {:bad_priority, byte()}
          | {:bad_slot_count, non_neg_integer()}
          | {:start_code, byte()}
          | :preview

  @doc """
  Parses one E1.31 data packet; `data` is the DMX slots after the start
  code (0..512 bytes).

  `opts`: `source_name: false` skips decoding the source name (it is
  then `nil`): a receiver that never shows it saves that work on every
  packet, before any rate limit applies.
  """
  @spec parse(binary(), keyword()) :: {:ok, packet()} | {:error, error()}
  def parse(bin, opts \\ [])

  def parse(
        <<0x0010::16, 0x0000::16, acn_id::binary-size(12), root_fl::16, root_vector::32,
          cid::binary-size(16), framing_fl::16, framing_vector::32, name::binary-size(64),
          priority, sync_address::16, seq, options, universe::16, dmp_fl::16, dmp_vector,
          address_data_type, first_address::16, increment::16, count::16, start_code,
          slots::binary>> = bin,
        opts
      ) do
    size = byte_size(bin)

    with :ok <- check(acn_id == @acn_id, :bad_acn_id),
         :ok <- check_vector(:root, root_vector, @root_vector),
         :ok <- check_vector(:framing, framing_vector, @framing_vector),
         :ok <- check_vector(:dmp, dmp_vector, @dmp_vector),
         :ok <-
           check_lengths([{root_fl, size - 16}, {framing_fl, size - 38}, {dmp_fl, size - 115}]),
         :ok <-
           check(
             address_data_type == @address_data_type and first_address == 0 and increment == 1,
             :bad_dmp_header
           ),
         :ok <- check_count(count, byte_size(slots)),
         :ok <- check(universe in @universes, {:bad_universe, universe}),
         :ok <- check(priority <= @max_priority, {:bad_priority, priority}),
         :ok <- check(start_code == 0, {:start_code, start_code}),
         :ok <- check((options &&& @opt_preview) == 0, :preview) do
      {:ok,
       %{
         cid: cid,
         source_name: if(Keyword.get(opts, :source_name, true), do: source_name(name)),
         priority: priority,
         sync_address: sync_address,
         seq: seq,
         terminated?: (options &&& @opt_terminated) != 0,
         force_sync?: (options &&& @opt_force_sync) != 0,
         universe: universe,
         data: slots
       }}
    end
  end

  def parse(<<pre::16, post::16, _::binary>> = bin, _opts)
      when byte_size(bin) >= @header_bytes and (pre != 0x0010 or post != 0),
      do: {:error, :bad_preamble}

  def parse(bin, _opts) when is_binary(bin), do: {:error, :short}

  @doc """
  Writes `packet`'s slots into `buffer` as RGB pixels: universe
  `start_universe` holds pixels 0..169, the next one 170..339, and so on
  (170 pixels in slots 1..510; slots 511 and 512 are unused). `{:frame,
  rgb, buffer}` with the whole buffered frame, or `{:ignore, buffer}` for
  a terminated packet, a universe below `start_universe`, or one past
  the buffer's limit.
  """
  @spec assemble(FrameBuffer.t(), packet(), pos_integer()) ::
          {:frame, binary(), FrameBuffer.t()} | {:ignore, FrameBuffer.t()}
  def assemble(buffer, packet, start_universe \\ 1)

  def assemble(%FrameBuffer{} = buffer, %{terminated?: true}, _start), do: {:ignore, buffer}

  def assemble(%FrameBuffer{} = buffer, %{universe: universe}, start)
      when is_integer(start) and universe < start,
      do: {:ignore, buffer}

  def assemble(%FrameBuffer{} = buffer, %{universe: universe, data: data}, start)
      when is_integer(start) do
    offset = (universe - start) * @pixel_slots

    if offset >= FrameBuffer.max_pixels(buffer) * 3 do
      {:ignore, buffer}
    else
      pixels = binary_part(data, 0, min(byte_size(data), @pixel_slots))
      buffer = FrameBuffer.write(buffer, offset, pixels)
      {:frame, FrameBuffer.pixels(buffer), buffer}
    end
  end

  @doc "The multicast group a universe is sent to: `239.255.hi.lo`."
  @spec multicast_group(1..63_999) :: :inet.ip4_address()
  def multicast_group(universe) when universe in @universes,
    do: {239, 255, universe >>> 8, universe &&& 0xFF}

  @doc """
  Builds an E1.31 data packet: for tests and tools. `opts`: `cid:` (16
  bytes), `source_name:`, `priority:` (default 100), `seq:`,
  `universe:` (default 1), `options:` (raw options byte), `start_code:`.
  """
  @spec build(binary(), keyword()) :: binary()
  def build(slots, opts \\ []) when is_binary(slots) and byte_size(slots) <= @max_slots do
    size = @header_bytes + byte_size(slots)
    name = Keyword.get(opts, :source_name, "test")
    name = name <> :binary.copy(<<0>>, 64 - byte_size(name))

    <<0x0010::16, 0::16, @acn_id::binary, flags_length(size - 16)::16, @root_vector::32,
      Keyword.get(opts, :cid, :binary.copy(<<1>>, 16))::binary-size(16),
      flags_length(size - 38)::16, @framing_vector::32, name::binary-size(64),
      Keyword.get(opts, :priority, 100), 0::16, Keyword.get(opts, :seq, 0),
      Keyword.get(opts, :options, 0), Keyword.get(opts, :universe, 1)::16,
      flags_length(size - 115)::16, @dmp_vector, @address_data_type, 0::16, 1::16,
      byte_size(slots) + 1::16, Keyword.get(opts, :start_code, 0), slots::binary>>
  end

  defp flags_length(len), do: 0x7000 ||| len

  defp check(true, _error), do: :ok
  defp check(false, error), do: {:error, error}

  defp check_vector(_layer, vector, vector), do: :ok
  defp check_vector(layer, vector, _expected), do: {:error, {:bad_vector, layer, vector}}

  defp check_lengths(pairs) do
    if Enum.all?(pairs, fn {fl, len} -> fl == (0x7000 ||| len) end),
      do: :ok,
      else: {:error, :bad_length}
  end

  defp check_count(count, slots) when count in 1..@max_count and count - 1 == slots,
    do: :ok

  defp check_count(count, _slots), do: {:error, {:bad_slot_count, count}}

  defp source_name(name) do
    [name | _] = :binary.split(name, <<0>>)

    name
    |> String.replace_invalid()
    |> String.replace(~r/[[:cntrl:]]/u, "")
    |> :binary.copy()
  end
end
