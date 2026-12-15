defmodule UniversalProxy.HaLow.RunnerTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.Runner

  test "resolve/1 prefers the option, then the default" do
    assert Runner.resolve(runner: Foo) == Foo
    assert Runner.resolve([]) == Runner.Default
  end

  test "default runner merges stderr and reports status" do
    assert {"out\nerr\n", 3} =
             Runner.Default.cmd("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], [])
  end

  test "default runner maps a missing binary and a timeout" do
    assert {"", :enoent} = Runner.Default.cmd("definitely-not-a-binary-xyz", [], [])
    assert {_, :timeout} = Runner.Default.cmd("/bin/sh", ["-c", "sleep 5"], timeout: 100)
  end
end
