defmodule UniversalProxy.LedStream.FrameBufferTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.FrameBuffer

  test "writes at offsets, zero-fills gaps and keeps earlier bytes" do
    fb = FrameBuffer.new(4)
    fb = FrameBuffer.write(fb, 3, <<4, 5, 6>>)
    assert FrameBuffer.pixels(fb) == <<0, 0, 0, 4, 5, 6>>

    fb = FrameBuffer.write(fb, 0, <<1, 2, 3>>)
    assert FrameBuffer.pixels(fb) == <<1, 2, 3, 4, 5, 6>>

    fb = FrameBuffer.write(fb, 1, <<9>>)
    assert FrameBuffer.pixels(fb) == <<1, 9, 3, 4, 5, 6>>
  end

  test "drops bytes at or past the limit" do
    fb = FrameBuffer.new(2)
    assert FrameBuffer.max_pixels(fb) == 2
    fb = FrameBuffer.write(fb, 3, <<1, 2, 3, 4, 5, 6>>)
    assert FrameBuffer.pixels(fb) == <<0, 0, 0, 1, 2, 3>>
    assert FrameBuffer.write(fb, 6, <<7>>) == fb
    assert FrameBuffer.write(fb, 1_000_000, <<7>>) == fb
  end

  test "an empty write is a no-op, even past the current end" do
    fb = FrameBuffer.write(FrameBuffer.new(4), 0, <<1, 2, 3>>)
    assert FrameBuffer.write(fb, 9, <<>>) == fb
    assert FrameBuffer.write(FrameBuffer.new(4), 6, <<>>) == FrameBuffer.new(4)
  end

  test "pixels/1 returns whole pixels only; reset empties" do
    fb = FrameBuffer.write(FrameBuffer.new(), 0, <<1, 2, 3, 4>>)
    assert FrameBuffer.pixels(fb) == <<1, 2, 3>>
    assert FrameBuffer.pixels(FrameBuffer.reset(fb)) == <<>>
  end

  test "new/1 bounds" do
    assert FrameBuffer.max_pixels(FrameBuffer.new()) == 512
    assert FrameBuffer.max_pixels(FrameBuffer.new(FrameBuffer.hard_max_pixels())) == 4_096
    assert_raise FunctionClauseError, fn -> FrameBuffer.new(0) end
    assert_raise FunctionClauseError, fn -> FrameBuffer.new(4_097) end
  end

  property "never grows past its limit and matches a reference write" do
    check all(
            max <- integer(1..20),
            writes <- list_of({integer(0..80), binary(max_length: 40)}, max_length: 8)
          ) do
      {fb, ref} =
        Enum.reduce(writes, {FrameBuffer.new(max), <<>>}, fn {off, bytes}, {fb, ref} ->
          {FrameBuffer.write(fb, off, bytes), reference_write(ref, off, bytes, max * 3)}
        end)

      assert byte_size(FrameBuffer.pixels(fb)) <= max * 3
      assert fb.data == ref
    end
  end

  defp reference_write(ref, off, _bytes, limit) when off >= limit, do: ref
  defp reference_write(ref, _off, <<>>, _limit), do: ref

  defp reference_write(ref, off, bytes, limit) do
    list = :binary.bin_to_list(ref)
    list = if length(list) < off, do: list ++ List.duplicate(0, off - length(list)), else: list
    chunk = bytes |> :binary.bin_to_list() |> Enum.take(limit - off)

    new =
      Enum.take(list, off) ++ chunk ++ Enum.drop(list, off + length(chunk))

    :binary.list_to_bin(new)
  end
end
