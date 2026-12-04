defmodule UniversalProxy.LedStream.SourceFilterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.SourceFilter

  test "an empty list allows every source" do
    {:ok, filter} = SourceFilter.new([])
    assert SourceFilter.allowed?(filter, {10, 1, 2, 3})
  end

  test "addresses and prefixes" do
    {:ok, filter} = SourceFilter.new(["192.168.1.20", "10.0.0.0/8", "172.16.4.0/22"])
    assert SourceFilter.allowed?(filter, {192, 168, 1, 20})
    refute SourceFilter.allowed?(filter, {192, 168, 1, 21})
    assert SourceFilter.allowed?(filter, {10, 200, 3, 4})
    assert SourceFilter.allowed?(filter, {172, 16, 7, 255})
    refute SourceFilter.allowed?(filter, {172, 16, 8, 0})
    refute SourceFilter.allowed?(filter, {0, 0, 0, 0, 0, 0, 0, 1})
  end

  test "IPv4-mapped IPv6 sources match the IPv4 entries" do
    {:ok, filter} = SourceFilter.new(["192.168.1.0/24"])
    assert SourceFilter.allowed?(filter, {0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 0x0105})
    refute SourceFilter.allowed?(filter, {0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 0x0205})
    refute SourceFilter.allowed?(filter, {0, 0, 0, 0, 0, 0, 0xC0A8, 0x0105})
  end

  test "/0 allows everything, host bits in a prefix are ignored" do
    {:ok, filter} = SourceFilter.new(["1.2.3.4/0"])
    assert SourceFilter.allowed?(filter, {8, 8, 8, 8})
    {:ok, filter} = SourceFilter.new(["192.168.1.77/24"])
    assert SourceFilter.allowed?(filter, {192, 168, 1, 1})
  end

  test "prefix boundaries: /31, /32, /0; host bits set" do
    {:ok, f31} = SourceFilter.new(["10.0.0.4/31"])
    assert SourceFilter.allowed?(f31, {10, 0, 0, 4})
    assert SourceFilter.allowed?(f31, {10, 0, 0, 5})
    refute SourceFilter.allowed?(f31, {10, 0, 0, 6})
    refute SourceFilter.allowed?(f31, {10, 0, 0, 3})

    {:ok, f32} = SourceFilter.new(["10.0.0.5/32"])
    assert SourceFilter.allowed?(f32, {10, 0, 0, 5})
    refute SourceFilter.allowed?(f32, {10, 0, 0, 4})

    {:ok, f0} = SourceFilter.new(["0.0.0.0/0"])
    assert SourceFilter.allowed?(f0, {255, 255, 255, 255})
    assert SourceFilter.allowed?(f0, {0, 0, 0, 0})

    {:ok, host_bits} = SourceFilter.new(["10.0.0.5/31"])
    assert SourceFilter.allowed?(host_bits, {10, 0, 0, 4})
  end

  test "refuses anything else" do
    for bad <- [
          "10.0.0.1/",
          "10.0.0.1 ",
          " 10.0.0.1",
          "10.0.0.1/08x",
          "10.0.0.1/1/",
          <<255>>,
          <<"10.0.0.", 255>>,
          "10.0.0.1/" <> <<255>>,
          "10.0.0.1" <> <<0>>,
          "１０.0.0.1",
          "192.168.1",
          "192.168.1.300",
          "10.0.0.0/33",
          "10.0.0.0/-1",
          "10.0.0.0/+8",
          "10.0.0.0/8/8",
          "::1",
          "host.local",
          "",
          42,
          {10, 0, 0, 1}
        ],
        do: assert(SourceFilter.new([bad]) == {:error, {:bad_source, bad}})

    assert SourceFilter.new("10.0.0.1") == {:error, {:bad_source, "10.0.0.1"}}

    too_many = for i <- 1..(SourceFilter.max_entries() + 1), do: "10.0.0.#{i}"
    assert SourceFilter.new(too_many) == {:error, :too_many}
    assert SourceFilter.new([~c"10.0.0.1"]) == {:error, {:bad_source, ~c"10.0.0.1"}}
    improper = ["10.0.0.1" | "10.0.0.2"]
    assert SourceFilter.new(improper) == {:error, {:bad_source, improper}}
  end

  property "new/1 never raises, whatever it is given" do
    check all(
            term <-
              one_of([
                term(),
                list_of(binary(max_length: 24), max_length: 40),
                list_of(string(:printable, max_length: 24), max_length: 4),
                list_of(term(), max_length: 4)
              ])
          ) do
      assert match?({:ok, _}, SourceFilter.new(term)) or
               match?({:error, _}, SourceFilter.new(term))
    end
  end
end
