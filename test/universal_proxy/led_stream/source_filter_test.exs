defmodule UniversalProxy.LedStream.SourceFilterTest do
  use ExUnit.Case, async: true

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

  test "/0 allows everything, host bits in a prefix are ignored" do
    {:ok, filter} = SourceFilter.new(["1.2.3.4/0"])
    assert SourceFilter.allowed?(filter, {8, 8, 8, 8})
    {:ok, filter} = SourceFilter.new(["192.168.1.77/24"])
    assert SourceFilter.allowed?(filter, {192, 168, 1, 1})
  end

  test "refuses anything else" do
    for bad <- [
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
  end
end
