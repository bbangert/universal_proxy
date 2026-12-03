defmodule UniversalProxy.LedStream.DdpTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.{Ddp, FrameBuffer}

  describe "parse/1" do
    test "a plain RGB packet with push" do
      pkt = <<0x41, 0x05, 0x0B, 0x01, 0, 0, 0, 3, 0, 6, 1, 2, 3, 4, 5, 6>>

      assert {:ok,
              %{push?: true, seq: 5, id: 1, offset: 3, data: <<1, 2, 3, 4, 5, 6>>, timecode: nil}} =
               Ddp.parse(pkt)
    end

    test "no push; sequence keeps only the low nibble" do
      assert {:ok, %{push?: false, seq: 0x0A}} =
               Ddp.parse(Ddp.build(<<1, 2, 3>>, push: false, seq: 0xFA))
    end

    test "timecode flag makes a 14-byte header" do
      pkt = <<0x51, 1, 0x0B, 1, 0::32, 3::16, 0xDEADBEEF::32, 7, 8, 9>>
      assert {:ok, %{timecode: 0xDEADBEEF, data: <<7, 8, 9>>, push?: true}} = Ddp.parse(pkt)
      assert {:error, :short} = Ddp.parse(<<0x51, 1, 0x0B, 1, 0::32, 0::16, 1, 2>>)
    end

    test "timecode and push round-trip through build/2" do
      for push <- [true, false] do
        pkt = Ddp.build(<<1, 2, 3>>, timecode: 0x0102_0304, push: push)
        assert byte_size(pkt) == 14 + 3

        assert {:ok, %{timecode: 0x0102_0304, push?: ^push, data: <<1, 2, 3>>}} =
                 Ddp.parse(pkt)
      end
    end

    test "short, truncated, and trailing bytes" do
      assert {:error, :short} = Ddp.parse(<<>>)
      assert {:error, :short} = Ddp.parse(<<0x41, 1, 0x0B, 1, 0, 0, 0, 0, 0>>)
      assert {:error, :truncated} = Ddp.parse(<<0x41, 1, 0x0B, 1, 0::32, 6::16, 1, 2, 3>>)
      assert {:error, :truncated} = Ddp.parse(<<0x41, 1, 0x0B, 1, 0::32, 0xFFFF::16, 1, 2, 3>>)

      assert {:ok, %{data: <<1, 2, 3>>}} =
               Ddp.parse(<<0x41, 1, 0x0B, 1, 0::32, 3::16, 1, 2, 3, 99, 99>>)
    end

    test "a push-only packet with no data" do
      assert {:ok, %{push?: true, data: <<>>}} = Ddp.parse(Ddp.build(<<>>))
    end

    test "version must be 1" do
      for v <- [0, 2, 3] do
        <<_::2, rest::bitstring>> = Ddp.build(<<1, 2, 3>>)
        assert {:error, {:bad_version, ^v}} = Ddp.parse(<<v::2, rest::bitstring>>)
      end
    end

    test "query, reply and storage packets are refused" do
      assert {:error, :query} = Ddp.parse(Ddp.build(<<>>, flags: 0x02))
      assert {:error, :reply} = Ddp.parse(Ddp.build(<<>>, flags: 0x04))
      assert {:error, :storage} = Ddp.parse(Ddp.build(<<>>, flags: 0x08))
    end

    test "only 8-bit RGB data types" do
      for type <- [0x00, 0x01, 0x0B],
          do: assert({:ok, _} = Ddp.parse(Ddp.build(<<>>, type: type)))

      for type <- [0x1B, 0x1A, 0x0A, 0x0C, 0x13, 0x4B, 0x8B, 0x02] do
        assert {:error, {:unsupported_type, ^type}} = Ddp.parse(Ddp.build(<<>>, type: type))
      end
    end

    test "only display destination ids" do
      for id <- [0, 1, 255], do: assert({:ok, %{id: ^id}} = Ddp.parse(Ddp.build(<<>>, id: id)))

      for id <- [2, 246, 249, 250, 251, 254] do
        assert {:error, {:unsupported_id, ^id}} = Ddp.parse(Ddp.build(<<>>, id: id))
      end
    end

    property "build/parse round-trips" do
      check all(
              data <- binary(max_length: 1_440),
              offset <- integer(0..0xFFFF_FFFF),
              seq <- integer(0..15),
              push <- boolean(),
              id <- member_of([0, 1, 255])
            ) do
        pkt = Ddp.build(data, offset: offset, seq: seq, push: push, id: id)

        assert {:ok, %{data: ^data, offset: ^offset, seq: ^seq, push?: ^push, id: ^id}} =
                 Ddp.parse(pkt)
      end
    end

    property "never raises on arbitrary input" do
      check all(bin <- binary(max_length: 64)) do
        assert match?({:ok, _}, Ddp.parse(bin)) or match?({:error, _}, Ddp.parse(bin))
      end
    end

    property "any header: never raises, and anything accepted is consistent" do
      check all(
              flags <- integer(0..255),
              seq <- integer(0..255),
              type <- one_of([member_of([0x00, 0x01, 0x0B]), integer(0..255)]),
              id <- one_of([member_of([0, 1, 255]), integer(0..255)]),
              offset <- integer(0..0xFFFF_FFFF),
              len <- one_of([integer(0..40), integer(0..0xFFFF)]),
              tail <- binary(max_length: 48)
            ) do
        bin = <<flags, seq, type, id, offset::32, len::16, tail::binary>>

        case Ddp.parse(bin) do
          {:ok, p} ->
            assert byte_size(p.data) == len
            assert p.seq in 0..15 and p.seq == Bitwise.band(seq, 0x0F)
            assert p.offset == offset
            assert p.id in [0, 1, 255]
            assert p.push? == (Bitwise.band(flags, 0x01) == 1)
            header = if p.timecode == nil, do: 10, else: 14
            assert byte_size(bin) >= header + len

          {:error, reason} ->
            assert reason in [:short, :truncated, :query, :reply, :storage] or
                     match?(
                       {tag, _} when tag in [:bad_version, :unsupported_type, :unsupported_id],
                       reason
                     )
        end
      end
    end

    property "every strict prefix of a packet's header + data is refused" do
      check all(
              data <- binary(min_length: 1, max_length: 40),
              timecode <- one_of([constant(nil), integer(0..0xFFFF_FFFF)]),
              cut <- integer(0..60)
            ) do
        pkt = Ddp.build(data, timecode: timecode)
        cut = rem(cut, byte_size(pkt))
        assert {:error, reason} = Ddp.parse(binary_part(pkt, 0, cut))
        assert reason in [:short, :truncated]
      end
    end
  end

  describe "assemble/2" do
    test "collects packets until push" do
      fb = FrameBuffer.new(4)
      {:ok, p1} = Ddp.parse(Ddp.build(<<1, 2, 3, 4, 5, 6>>, push: false))
      {:ok, p2} = Ddp.parse(Ddp.build(<<7, 8, 9>>, offset: 6))

      assert {:more, fb} = Ddp.assemble(fb, p1)
      assert {:frame, <<1, 2, 3, 4, 5, 6, 7, 8, 9>>, fb} = Ddp.assemble(fb, p2)

      # The next frame rewrites only pixel 0: the rest stay.
      {:ok, p3} = Ddp.parse(Ddp.build(<<0, 0, 0>>))
      assert {:frame, <<0, 0, 0, 4, 5, 6, 7, 8, 9>>, _fb} = Ddp.assemble(fb, p3)
    end

    test "data past the limit is dropped; push still completes" do
      fb = FrameBuffer.new(2)
      {:ok, p} = Ddp.parse(Ddp.build(<<1, 2, 3, 4, 5, 6, 7, 8, 9>>))
      assert {:frame, <<1, 2, 3, 4, 5, 6>>, fb} = Ddp.assemble(fb, p)

      {:ok, far} = Ddp.parse(Ddp.build(<<9, 9, 9>>, offset: 0xFFFF_0000))
      assert {:frame, <<1, 2, 3, 4, 5, 6>>, _} = Ddp.assemble(fb, far)
    end
  end

  property "a frame split into chunks assembles back to the whole" do
    check all(
            pixels <- integer(1..60),
            frame <- binary(length: pixels * 3),
            cuts <- list_of(integer(0..(pixels * 3)), max_length: 5)
          ) do
      bounds = Enum.uniq(Enum.sort([0 | cuts] ++ [pixels * 3]))
      chunks = Enum.chunk_every(bounds, 2, 1, :discard)
      last = length(chunks) - 1

      {result, _} =
        chunks
        |> Enum.with_index()
        |> Enum.reduce({nil, FrameBuffer.new(pixels)}, fn {[from, to], i}, {_, fb} ->
          data = binary_part(frame, from, to - from)
          {:ok, p} = Ddp.parse(Ddp.build(data, offset: from, push: i == last))

          case Ddp.assemble(fb, p) do
            {:more, fb} -> {:more, fb}
            {:frame, out, fb} -> {{:frame, out}, fb}
          end
        end)

      assert result == {:frame, frame}
    end
  end
end
