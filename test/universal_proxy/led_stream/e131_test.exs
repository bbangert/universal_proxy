defmodule UniversalProxy.LedStream.E131Test do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias UniversalProxy.LedStream.{E131, FrameBuffer}

  @cid :binary.copy(<<0xAB>>, 16)

  describe "parse/1" do
    test "a full data packet" do
      slots = :binary.copy(<<1, 2, 3>>, 170) <> <<0, 0>>

      pkt =
        E131.build(slots, cid: @cid, source_name: "xLights", priority: 150, seq: 7, universe: 3)

      assert byte_size(pkt) == 638

      assert {:ok,
              %{
                cid: @cid,
                source_name: "xLights",
                priority: 150,
                sync_address: 0,
                seq: 7,
                terminated?: false,
                force_sync?: false,
                universe: 3,
                data: ^slots
              }} = E131.parse(pkt)
    end

    test "options: terminated and force-sync bits; preview is refused" do
      assert {:ok, %{terminated?: true}} = E131.parse(E131.build(<<>>, options: 0x40))
      assert {:ok, %{force_sync?: true}} = E131.parse(E131.build(<<1>>, options: 0x20))
      assert {:error, :preview} = E131.parse(E131.build(<<1>>, options: 0x80))
    end

    test "short packets and a bad preamble" do
      assert {:error, :short} = E131.parse(<<>>)
      pkt = E131.build(<<1, 2, 3>>)
      assert {:error, :short} = E131.parse(binary_part(pkt, 0, 125))
      assert {:error, :bad_preamble} = E131.parse(put(pkt, 0, <<0x0011::16>>))
      assert {:error, :bad_preamble} = E131.parse(put(pkt, 2, <<1::16>>))
    end

    test "ACN packet identifier" do
      assert {:error, :bad_acn_id} = E131.parse(put(E131.build(<<>>), 4, "ASC-E1.18"))
    end

    test "vectors" do
      pkt = E131.build(<<1>>)
      assert {:error, {:bad_vector, :root, 8}} = E131.parse(put(pkt, 18, <<8::32>>))
      assert {:error, {:bad_vector, :framing, 1}} = E131.parse(put(pkt, 40, <<1::32>>))
      assert {:error, {:bad_vector, :dmp, 1}} = E131.parse(put(pkt, 117, <<1>>))
    end

    test "layer lengths must match the packet" do
      pkt = E131.build(<<1, 2, 3>>)
      assert {:error, :bad_length} = E131.parse(pkt <> <<0>>)
      assert {:error, :bad_length} = E131.parse(put(pkt, 16, <<0x7000 ||| 999::16>>))
      assert {:error, :bad_length} = E131.parse(put(pkt, 38, <<0x6000 ||| 129 - 38::16>>))
    end

    test "each layer's length is checked on its own" do
      pkt = E131.build(<<1, 2, 3>>)
      size = byte_size(pkt)
      # Only the root layer off by one...
      assert {:error, :bad_length} = E131.parse(put(pkt, 16, <<0x7000 ||| size - 16 + 1::16>>))
      # ...only the framing layer...
      assert {:error, :bad_length} = E131.parse(put(pkt, 38, <<0x7000 ||| size - 38 - 1::16>>))
      # ...only the DMP layer.
      assert {:error, :bad_length} = E131.parse(put(pkt, 115, <<0x7000 ||| size - 115 + 1::16>>))
    end

    test "DMP header fields" do
      pkt = E131.build(<<1>>)
      assert {:error, :bad_dmp_header} = E131.parse(put(pkt, 118, <<0xA2>>))
      assert {:error, :bad_dmp_header} = E131.parse(put(pkt, 119, <<1::16>>))
      assert {:error, :bad_dmp_header} = E131.parse(put(pkt, 121, <<2::16>>))
    end

    test "slot count must match the data and stay within 512" do
      pkt = E131.build(<<1, 2>>)
      assert {:error, {:bad_slot_count, 2}} = E131.parse(put(pkt, 123, <<2::16>>))
      assert {:error, {:bad_slot_count, 0}} = E131.parse(put(pkt, 123, <<0::16>>))
    end

    test "513 slots (count 514) is refused even with consistent lengths" do
      pkt = E131.build(:binary.copy(<<7>>, 512)) <> <<7>>
      size = byte_size(pkt)

      pkt =
        pkt
        |> put(16, <<0x7000 ||| size - 16::16>>)
        |> put(38, <<0x7000 ||| size - 38::16>>)
        |> put(115, <<0x7000 ||| size - 115::16>>)
        |> put(123, <<514::16>>)

      assert {:error, {:bad_slot_count, 514}} = E131.parse(pkt)
      assert {:ok, %{data: data}} = E131.parse(E131.build(:binary.copy(<<7>>, 512)))
      assert byte_size(data) == 512
    end

    test "universe, priority and start code" do
      assert {:error, {:bad_universe, 0}} = E131.parse(E131.build(<<1>>, universe: 0))
      assert {:error, {:bad_universe, 64_000}} = E131.parse(E131.build(<<1>>, universe: 64_000))
      assert {:ok, %{universe: 63_999}} = E131.parse(E131.build(<<1>>, universe: 63_999))
      assert {:ok, %{priority: 200}} = E131.parse(E131.build(<<1>>, priority: 200))
      assert {:error, {:bad_priority, 201}} = E131.parse(E131.build(<<1>>, priority: 201))
      assert {:error, {:start_code, 0xDD}} = E131.parse(E131.build(<<1>>, start_code: 0xDD))
    end

    test "source_name: false skips the name" do
      packet = E131.build(<<1, 2, 3>>, source_name: "xLights")

      assert {:ok, %{source_name: nil, data: <<1, 2, 3>>}} =
               E131.parse(packet, source_name: false)

      assert {:ok, %{source_name: "xLights"}} = E131.parse(packet, source_name: true)
    end

    test "source name stops at the first NUL and stays a binary" do
      assert {:ok, %{source_name: ""}} = E131.parse(E131.build(<<>>, source_name: ""))

      assert {:ok, %{source_name: "a"}} =
               E131.parse(E131.build(<<>>, source_name: "a" <> <<0>> <> "b"))
    end

    test "a 64-byte name with no NUL is kept whole" do
      name = String.duplicate("n", 64)
      assert {:ok, %{source_name: ^name}} = E131.parse(E131.build(<<>>, source_name: name))
    end

    test "the source name is sanitised: invalid UTF-8 replaced, control characters dropped" do
      assert {:ok, %{source_name: name}} =
               E131.parse(E131.build(<<>>, source_name: "ab" <> <<0xFF, 0xFE>> <> "c"))

      assert String.valid?(name)
      assert name =~ ~r/^ab.+c$/u

      assert {:ok, %{source_name: "abc"}} =
               E131.parse(E131.build(<<>>, source_name: "a\nb\tc\r"))

      assert {:ok, %{source_name: "x[31my"}} =
               E131.parse(E131.build(<<>>, source_name: "x\e[31my"))
    end

    property "build/parse round-trips" do
      check all(
              slots <- binary(max_length: 512),
              universe <- integer(1..63_999),
              priority <- integer(0..200),
              seq <- integer(0..255),
              cid <- binary(length: 16),
              name <- string(:alphanumeric, max_length: 63)
            ) do
        pkt =
          E131.build(slots,
            universe: universe,
            priority: priority,
            seq: seq,
            cid: cid,
            source_name: name
          )

        assert {:ok,
                %{
                  data: ^slots,
                  universe: ^universe,
                  priority: ^priority,
                  seq: ^seq,
                  cid: ^cid,
                  source_name: ^name
                }} = E131.parse(pkt)
      end
    end

    property "every strict prefix of a valid packet is refused" do
      check all(slots <- binary(max_length: 40), cut <- integer(0..200)) do
        pkt = E131.build(slots)
        cut = rem(cut, byte_size(pkt))
        assert {:error, _} = E131.parse(binary_part(pkt, 0, cut))
      end
    end

    property "anything accepted satisfies the packet invariants" do
      check all(
              slots <- binary(max_length: 64),
              name <- binary(max_length: 64),
              mutations <-
                list_of(tuple({integer(0..189), integer(0..255)}), max_length: 3),
              extra <- binary(max_length: 3)
            ) do
        pkt = E131.build(slots, source_name: name, universe: 1)

        pkt =
          Enum.reduce(mutations, pkt <> extra, fn {at, byte}, pkt ->
            put(pkt, rem(at, byte_size(pkt)), <<byte>>)
          end)

        case E131.parse(pkt) do
          {:ok, p} ->
            assert byte_size(p.cid) == 16
            assert p.universe in 1..63_999
            assert p.priority in 0..200
            assert p.seq in 0..255
            assert byte_size(p.data) <= 512
            assert byte_size(p.data) == byte_size(pkt) - 126
            assert String.valid?(p.source_name)
            refute p.source_name =~ ~r/[[:cntrl:]]/u
            options = :binary.at(pkt, 112)
            assert p.terminated? == ((options &&& 0x40) != 0)
            assert p.force_sync? == ((options &&& 0x20) != 0)

          {:error, _} ->
            :ok
        end
      end
    end

    property "never raises on arbitrary or corrupted input" do
      check all(
              bin <- binary(max_length: 200),
              slots <- binary(max_length: 16),
              at <- integer(0..141),
              byte <- integer(0..255)
            ) do
        assert match?({_, _}, E131.parse(bin))
        pkt = E131.build(slots)
        at = min(at, byte_size(pkt) - 1)
        assert match?({_, _}, E131.parse(put(pkt, at, <<byte>>)))
      end
    end
  end

  describe "assemble/3" do
    test "universes map to consecutive 170-pixel blocks" do
      u1 = :binary.copy(<<1, 1, 1>>, 170) <> <<9, 9>>
      {:ok, p1} = E131.parse(E131.build(u1, universe: 5))
      {:ok, p2} = E131.parse(E131.build(<<2, 2, 2>>, universe: 6))

      fb = FrameBuffer.new(200)
      assert {:frame, frame, fb} = E131.assemble(fb, p1, 5)
      assert frame == :binary.copy(<<1, 1, 1>>, 170)
      assert {:frame, frame, _fb} = E131.assemble(fb, p2, 5)
      assert byte_size(frame) == 171 * 3
      assert binary_part(frame, 510, 3) == <<2, 2, 2>>
    end

    test "ignores terminated packets, universes below the start or past the buffer" do
      fb = FrameBuffer.new(10)
      {:ok, term} = E131.parse(E131.build(<<1, 2, 3>>, options: 0x40))
      {:ok, low} = E131.parse(E131.build(<<1, 2, 3>>, universe: 1))
      {:ok, far} = E131.parse(E131.build(<<1, 2, 3>>, universe: 3))

      assert {:ignore, ^fb} = E131.assemble(fb, term)
      assert {:ignore, ^fb} = E131.assemble(fb, low, 2)
      assert {:ignore, ^fb} = E131.assemble(fb, far, 2)
      assert {:frame, <<1, 2, 3>>, _} = E131.assemble(fb, low)
    end

    test "a short universe overwrites only its own pixels" do
      fb = FrameBuffer.new(200)
      {:ok, full} = E131.parse(E131.build(:binary.copy(<<1>>, 510), universe: 1))
      {:ok, short} = E131.parse(E131.build(<<9, 9, 9>>, universe: 1))
      {:frame, _, fb} = E131.assemble(fb, full)
      assert {:frame, frame, _} = E131.assemble(fb, short)
      assert frame == <<9, 9, 9>> <> :binary.copy(<<1>>, 507)
    end

    test "the last universe that still starts inside the buffer is clipped to it" do
      # 171 pixels: universe 2 starts at pixel 170, so 1 of its pixels fits.
      fb = FrameBuffer.new(171)
      {:ok, u2} = E131.parse(E131.build(:binary.copy(<<5>>, 30), universe: 2))
      assert {:frame, frame, _} = E131.assemble(fb, u2)
      assert byte_size(frame) == 171 * 3
      assert binary_part(frame, 510, 3) == <<5, 5, 5>>

      # Exactly 170 pixels: universe 2 starts at the limit and is ignored.
      fb = FrameBuffer.new(170)
      assert {:ignore, ^fb} = E131.assemble(fb, u2)
    end

    property "the assembled frame never exceeds the buffer" do
      check all(
              max <- integer(1..400),
              packets <-
                list_of(tuple({integer(1..4), binary(max_length: 512)}), max_length: 6),
              start <- integer(1..2)
            ) do
        Enum.reduce(packets, FrameBuffer.new(max), fn {u, slots}, fb ->
          {:ok, p} = E131.parse(E131.build(slots, universe: u))

          case E131.assemble(fb, p, start) do
            {:frame, frame, fb} ->
              assert byte_size(frame) <= max * 3
              assert rem(byte_size(frame), 3) == 0
              fb

            {:ignore, fb} ->
              fb
          end
        end)
      end
    end
  end

  test "multicast_group/1" do
    assert E131.multicast_group(1) == {239, 255, 0, 1}
    assert E131.multicast_group(0x1234) == {239, 255, 0x12, 0x34}
    assert E131.multicast_group(63_999) == {239, 255, 0xF9, 0xFF}
    assert_raise FunctionClauseError, fn -> E131.multicast_group(0) end
    assert_raise FunctionClauseError, fn -> E131.multicast_group(64_000) end
  end

  defp put(bin, at, bytes) do
    tail_at = at + byte_size(bytes)
    binary_part(bin, 0, at) <> bytes <> binary_part(bin, tail_at, byte_size(bin) - tail_at)
  end
end
