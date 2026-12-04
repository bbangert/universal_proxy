defmodule UniversalProxy.LedStream.PixelMapTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.PixelMap

  @a {:group, "living"}
  @b {:node, "aa:bb:cc:dd:ee:ff"}
  @c {:group, 3}

  describe "new/1" do
    test "mirror with no dests drives :broadcast" do
      assert {:ok, pm} = PixelMap.new(%{mode: :mirror, pixels: []})
      assert PixelMap.dests(pm) == [:broadcast]
      assert PixelMap.pixel_count(pm) == 1
      assert pm == PixelMap.default()
      assert PixelMap.to_config(pm) == %{mode: :mirror, pixels: []}
    end

    test "mirror to listed dests; map in order" do
      assert {:ok, pm} = PixelMap.new(%{mode: :mirror, pixels: [@a, @b]})
      assert PixelMap.dests(pm) == [@a, @b]
      assert PixelMap.pixel_count(pm) == 1

      assert {:ok, pm} = PixelMap.new(%{mode: :map, pixels: [@a, @b, @c]})
      assert PixelMap.pixel_count(pm) == 3
      assert PixelMap.to_config(pm) == %{mode: :map, pixels: [@a, @b, @c]}
    end

    test "rejects bad configs, naming the pixel by index" do
      assert {:error, :bad_config} = PixelMap.new(%{mode: :map})
      assert {:error, :bad_config} = PixelMap.new(nil)
      assert {:error, :bad_mode} = PixelMap.new(%{mode: :wave, pixels: []})
      assert {:error, :no_pixels} = PixelMap.new(%{mode: :map, pixels: []})
      assert {:error, {:bad_dest, 1}} = PixelMap.new(%{mode: :map, pixels: [@a, {:node, " "}]})
      assert {:error, {:bad_dest, 0}} = PixelMap.new(%{mode: :map, pixels: [{:group, 256}]})
      assert {:error, {:bad_dest, 0}} = PixelMap.new(%{mode: :map, pixels: ["living"]})
      assert {:error, {:duplicate_dest, 2}} = PixelMap.new(%{mode: :map, pixels: [@a, @b, @a]})

      too_many = for i <- 0..255, do: {:group, i}
      assert {:error, :too_many_pixels} = PixelMap.new(%{mode: :map, pixels: too_many})
      assert {:ok, _} = PixelMap.new(%{mode: :map, pixels: Enum.take(too_many, 255)})
    end

    test "one bulb's MAC spelled two ways is a duplicate; labels stay exact" do
      assert {:error, {:duplicate_dest, 1}} =
               PixelMap.new(%{
                 mode: :map,
                 pixels: [{:node, "dc:23:53:0f:b3:4a"}, {:node, "DC23530FB34A"}]
               })

      assert {:error, {:duplicate_dest, 1}} =
               PixelMap.new(%{
                 mode: :mirror,
                 pixels: [{:node, "DC-23-53-0F-B3-4A"}, {:node, "dc23530fb34a"}]
               })

      assert {:ok, _} =
               PixelMap.new(%{mode: :map, pixels: [{:node, "Porch"}, {:node, "porch"}]})
    end

    test "mirror lists are validated the same way" do
      too_many = for i <- 0..255, do: {:group, i}
      assert {:error, :too_many_pixels} = PixelMap.new(%{mode: :mirror, pixels: too_many})
      assert {:error, {:duplicate_dest, 1}} = PixelMap.new(%{mode: :mirror, pixels: [@a, @a]})
      assert {:error, {:bad_dest, 0}} = PixelMap.new(%{mode: :mirror, pixels: [{:node, ""}]})
    end

    test "wrongly typed fields" do
      assert {:error, :bad_config} = PixelMap.new(%{mode: :map, pixels: :x})
      assert {:error, :bad_mode} = PixelMap.new(%{mode: "map", pixels: [@a]})
    end

    test "valid_dest?/1" do
      assert PixelMap.valid_dest?(:broadcast)
      assert PixelMap.valid_dest?({:group, 0})
      assert PixelMap.valid_dest?({:group, 255})
      refute PixelMap.valid_dest?({:group, -1})
      refute PixelMap.valid_dest?({:group, 256})
      refute PixelMap.valid_dest?({:node, ""})
      assert PixelMap.valid_dest?({:node, "porch"})
      refute PixelMap.valid_dest?({:group, ""})
      refute PixelMap.valid_dest?({:node, 1})
      refute PixelMap.valid_dest?(:all)
    end
  end

  describe "map/2" do
    test "mirror sends pixel 0 to every dest, ignoring the rest" do
      {:ok, pm} = PixelMap.new(%{mode: :mirror, pixels: [@a, @b]})
      assert PixelMap.map(pm, <<1, 2, 3, 4, 5, 6>>) == [{@a, {1, 2, 3}}, {@b, {1, 2, 3}}]
      assert PixelMap.map(PixelMap.default(), <<9, 8, 7>>) == [{:broadcast, {9, 8, 7}}]
      assert PixelMap.map(pm, <<1, 2>>) == []
    end

    test "map pairs pixels with dests; short frames leave dests out, long ones are cut" do
      {:ok, pm} = PixelMap.new(%{mode: :map, pixels: [@a, @b, @c]})
      assert PixelMap.map(pm, <<1, 2, 3, 4, 5, 6>>) == [{@a, {1, 2, 3}}, {@b, {4, 5, 6}}]

      assert PixelMap.map(pm, <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12>>) ==
               [{@a, {1, 2, 3}}, {@b, {4, 5, 6}}, {@c, {7, 8, 9}}]

      assert PixelMap.map(pm, <<1, 2, 3, 4>>) == [{@a, {1, 2, 3}}]
      assert PixelMap.map(pm, <<>>) == []
    end

    property "map output is at most one entry per dest, in order" do
      check all(n <- integer(1..20), frame <- binary(max_length: 90)) do
        dests = for i <- 1..n, do: {:group, i}
        {:ok, pm} = PixelMap.new(%{mode: :map, pixels: dests})
        out = PixelMap.map(pm, frame)
        assert length(out) == min(n, div(byte_size(frame), 3))
        assert Enum.map(out, &elem(&1, 0)) == Enum.take(dests, length(out))
      end
    end
  end

  defp dest do
    one_of([
      constant(:broadcast),
      tuple({constant(:group), integer(0..255)}),
      tuple({constant(:group), string(:alphanumeric, min_length: 1, max_length: 8)}),
      tuple({constant(:node), string(:alphanumeric, min_length: 1, max_length: 8)})
    ])
  end

  property "any valid config round-trips through to_config/1" do
    check all(
            mode <- member_of([:mirror, :map]),
            pixels <- uniq_list_of(dest(), max_length: 20),
            mode == :mirror or pixels != []
          ) do
      assert {:ok, pm} = PixelMap.new(%{mode: mode, pixels: pixels})
      assert PixelMap.new(PixelMap.to_config(pm)) == {:ok, pm}
      # Mirror to just :broadcast is stored as the default (no listed dests).
      expected = if {mode, pixels} == {:mirror, [:broadcast]}, do: [], else: pixels
      assert PixelMap.to_config(pm) == %{mode: mode, pixels: expected}
    end
  end

  property "mirror sends pixel 0 to every dest whatever follows it" do
    check all(pixels <- uniq_list_of(dest(), max_length: 10), frame <- binary(max_length: 30)) do
      {:ok, pm} = PixelMap.new(%{mode: :mirror, pixels: pixels})
      out = PixelMap.map(pm, frame)

      case frame do
        <<r, g, b, _::binary>> -> assert out == Enum.map(PixelMap.dests(pm), &{&1, {r, g, b}})
        _ -> assert out == []
      end
    end
  end

  property "map output for a frame prefix is a prefix of the full output" do
    check all(
            pixels <- uniq_list_of(dest(), min_length: 1, max_length: 20),
            frame <- binary(max_length: 90),
            cut <- integer(0..90)
          ) do
      {:ok, pm} = PixelMap.new(%{mode: :map, pixels: pixels})
      full = PixelMap.map(pm, frame)
      part = PixelMap.map(pm, binary_part(frame, 0, min(cut, byte_size(frame))))
      assert List.starts_with?(full, part)
    end
  end
end
