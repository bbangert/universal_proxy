defmodule UniversalProxy.LedStream.ReceiverTest do
  # Most tests hand the receiver its packets as the messages its socket
  # would deliver (`inject/3`), so what it saw is known exactly and a
  # status call afterwards is ordered behind them. A few smoke tests go
  # through real loopback sockets (one sender socket each, where the
  # kernel keeps the order).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias UniversalProxy.LedStream.{Ddp, E131, Receiver}
  alias UniversalProxy.LedStream.Receiver.Claim

  # Stands in for the Hub: every frame and termination goes to the test.
  defmodule FakeHub do
    def frame(rgb, pid) do
      send(pid, {:hub_frame, rgb})
      :ok
    end

    def terminated(pid) do
      send(pid, :hub_terminated)
      :ok
    end
  end

  # Reports who held the claim when the Hub was told the stream ended.
  defmodule OwnerHub do
    def frame(_rgb, _server), do: :ok

    def terminated({pid, claim}) do
      send(pid, {:terminated_while, Claim.owner(claim)})
      :ok
    end
  end

  # A Hub that isn't running: every frame dropped.
  defmodule DownHub do
    def frame(_rgb, _server), do: :dropped
    def terminated(_server), do: :ok
  end

  # A Hub whose terminated/1 raises.
  defmodule RaisingHub do
    def frame(_rgb, _server), do: :ok
    def terminated(_server), do: raise("terminated")
  end

  # A Hub whose frame/2 misbehaves.
  defmodule BadHub do
    def frame(_rgb, pid) do
      send(pid, :bad_frame)
      :error
    end

    def terminated(_pid), do: :ok
  end

  @loopback {127, 0, 0, 1}
  @other {127, 0, 0, 2}
  @red <<255, 0, 0>>
  @green <<0, 255, 0>>
  @blue <<0, 0, 255>>
  @terminate 0x40

  setup do
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, 1_000_000)
    %{clock: clock}
  end

  defp start(ctx, protocol, opts \\ []) do
    test = self()

    defaults = [
      protocol: protocol,
      port: 0,
      ip: @loopback,
      hub: {FakeHub, test},
      clock: fn -> :atomics.get(ctx.clock, 1) end,
      interfaces: fn -> [] end,
      membership: fn _socket, op, group, index ->
        send(test, {:membership, op, group, index})
        :ok
      end
    ]

    rx =
      start_supervised!({Receiver, Keyword.merge(defaults, opts)},
        id: make_ref(),
        restart: :temporary
      )

    {:ok, %{port: port}} = Receiver.status(rx)
    {rx, port}
  end

  # Timers reported to the test instead of armed.
  defp timers do
    test = self()

    fn _pid, message, ms ->
      send(test, {:timer, message, ms})
      make_ref()
    end
  end

  defp sender(ip \\ @loopback) do
    {:ok, socket} = :gen_udp.open(0, [:binary, ip: ip])
    on_exit(fn -> :gen_udp.close(socket) end)
    socket
  end

  defp put(socket, port, packet), do: :ok = :gen_udp.send(socket, @loopback, port, packet)

  # The message the receiver's socket would deliver for `data` from `ip`.
  # The socket is looked up once per receiver (memoized in the test).
  defp inject(rx, ip, data) do
    send(rx, {:udp, socket_of(rx), ip, 40_000, data})
  end

  defp socket_of(rx) do
    case Process.get({:socket, rx}) do
      nil ->
        %{socket: socket} = :sys.get_state(rx)
        Process.put({:socket, rx}, socket)
        socket

      socket ->
        socket
    end
  end

  defp advance(ctx, ms), do: :atomics.add(ctx.clock, 1, ms)

  defp status(rx) do
    {:ok, status} = Receiver.status(rx)
    status
  end

  defp counters(rx), do: status(rx).counters

  # Frames handed over, oldest first, up to and including `last` (a flush
  # is queued behind the packets waiting, so it may still be on its way).
  defp frames_until(last, acc \\ []) do
    assert_receive {:hub_frame, rgb}, 1_000
    if rgb == last, do: Enum.reverse([rgb | acc]), else: frames_until(last, [rgb | acc])
  end

  # Frames already handed over, oldest first.
  defp drain(acc \\ []) do
    receive do
      {:hub_frame, rgb} -> drain([rgb | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp e131(slots, opts), do: E131.build(slots, opts)

  # The two terminate packets that end a universe.
  defp terminate(rx, ip, seq, opts \\ []) do
    for s <- [seq, seq + 1],
        do: inject(rx, ip, e131(<<>>, Keyword.merge([seq: s, options: @terminate], opts)))
  end

  describe "basics" do
    test "default ports" do
      assert Receiver.default_port(:ddp) == 4048
      assert Receiver.default_port(:e131) == 5568
    end

    test "universes are derived from the pixel count, 170 per universe, at most 64" do
      assert Receiver.universes(1) == [1]
      assert Receiver.universes(170) == [1]
      assert Receiver.universes(171) == [1, 2]
      assert Receiver.universes(340, 7) == [7, 8]
      assert length(Receiver.universes(1_000_000)) == 64
      assert Receiver.universes(1_000, 63_998) == [63_998, 63_999]
    end

    test "status tells a stopped receiver from a wedged one", ctx do
      {rx, _port} = start(ctx, :ddp)
      :sys.suspend(rx)
      assert Receiver.status(rx, 50) == {:error, :timeout}
      :sys.resume(rx)
      :ok = GenServer.stop(rx)
      assert Receiver.status(rx) == {:error, :not_running}
    end

    test "max_memberships/0 reads the kernel's limit" do
      expected =
        case File.read("/proc/sys/net/ipv4/igmp_max_memberships") do
          {:ok, text} -> text |> String.trim() |> String.to_integer()
          {:error, _} -> 20
        end

      assert Receiver.max_memberships() == expected
    end
  end

  describe "DDP" do
    test "a frame over a real socket reaches the Hub", ctx do
      {rx, port} = start(ctx, :ddp)
      put(sender(), port, Ddp.build(@red <> @green))
      assert_receive {:hub_frame, <<255, 0, 0, 0, 255, 0>>}, 1_000
      assert %{received: 1, accepted: 1, frames: 1} = counters(rx)
    end

    test "a multi-packet frame goes out on its push packet, not before", ctx do
      {rx, _port} = start(ctx, :ddp)
      inject(rx, @loopback, Ddp.build(@red, push: false, offset: 0))
      inject(rx, @loopback, Ddp.build(@green, push: false, offset: 3))
      assert %{accepted: 2, frames: 0} = counters(rx)
      refute_received {:hub_frame, _}

      inject(rx, @loopback, Ddp.build(@blue, push: true, offset: 6))
      assert_receive {:hub_frame, frame}, 1_000
      assert frame == @red <> @green <> @blue
      assert %{accepted: 3, frames: 1} = counters(rx)
    end

    test "an empty push re-emits what the active source buffered", ctx do
      {rx, _port} = start(ctx, :ddp)
      inject(rx, @loopback, Ddp.build(@red, push: false))
      inject(rx, @loopback, Ddp.build(<<>>, push: true, offset: 3))
      assert_receive {:hub_frame, @red}, 1_000
    end

    test "a second source is refused while the first is active", ctx do
      {rx, _port} = start(ctx, :ddp)
      inject(rx, @loopback, Ddp.build(@red))
      inject(rx, @other, Ddp.build(@green))
      inject(rx, @loopback, Ddp.build(@blue))
      assert %{not_active: 1, accepted: 2} = counters(rx)
      # Red may be coalesced into blue's flush; green never goes out.
      assert @green not in frames_until(@blue)
      assert %{active_source: {@loopback, :ddp}} = status(rx)

      # After the active source's silence the other one takes over.
      advance(ctx, 2_000)
      inject(rx, @other, Ddp.build(@green))
      assert_receive {:hub_frame, @green}, 1_000
      assert %{active_source: {@other, :ddp}} = status(rx)
    end

    test "packets that can't add to a frame never claim the stream", ctx do
      claim = Claim.new()
      {ddp, _} = start(ctx, :ddp, claim: claim, max_pixels: 2)
      {e131, _} = start(ctx, :e131, claim: claim)

      # Nothing, data past the 2-pixel buffer, an empty push with
      # nothing buffered: ignored, not arbitrated, no claim.
      inject(ddp, @other, Ddp.build(<<>>, push: false))
      inject(ddp, @other, Ddp.build(@red, offset: 6))
      inject(ddp, @other, Ddp.build(<<>>, push: true))
      assert %{ignored: 3, accepted: 0} = counters(ddp)
      assert %{active_source: nil, claim?: false} = status(ddp)

      inject(e131, @loopback, e131(@green, seq: 1))
      assert_receive {:hub_frame, @green}, 1_000

      # Data straddling the buffer's end still counts.
      advance(ctx, 2_000)
      inject(ddp, @other, Ddp.build(@red <> @red, offset: 3))
      assert_receive {:hub_frame, <<0, 0, 0, 255, 0, 0>>}, 1_000
    end
  end

  describe "E1.31" do
    test "a universe packet over a real socket is a frame", ctx do
      {rx, port} = start(ctx, :e131)
      put(sender(), port, e131(@red, seq: 1))
      assert_receive {:hub_frame, @red}, 1_000
      assert %{claim?: true} = status(rx)
    end

    test "one terminate packet ends nothing; the second tells the Hub", ctx do
      {rx, _port} = start(ctx, :e131)
      inject(rx, @loopback, e131(@red, seq: 1))
      assert_receive {:hub_frame, @red}, 1_000
      inject(rx, @loopback, e131(<<>>, seq: 2, options: @terminate))
      assert %{accepted: 2, terminated: 0, claim?: true} = Map.merge(counters(rx), status(rx))
      refute_received :hub_terminated

      inject(rx, @loopback, e131(<<>>, seq: 3, options: @terminate))
      assert_receive :hub_terminated, 1_000
      assert %{claim?: false, counters: %{terminated: 1}} = status(rx)
    end

    test "terminate packets repeating one sequence number end the stream", ctx do
      {rx, _port} = start(ctx, :e131)
      inject(rx, @loopback, e131(@red, seq: 7))
      assert_receive {:hub_frame, @red}, 1_000

      for _ <- 1..3, do: inject(rx, @loopback, e131(<<>>, seq: 7, options: @terminate))
      assert_receive :hub_terminated, 1_000
      assert %{claim?: false, counters: %{terminated: 1, out_of_order: 0}} = status(rx)
    end

    test "a frame still waiting goes to the Hub before the end of its stream", ctx do
      {rx, _port} = start(ctx, :e131)
      :sys.suspend(rx)
      inject(rx, @loopback, e131(@red, seq: 1))
      terminate(rx, @loopback, 2)
      :sys.resume(rx)

      assert_receive message, 1_000
      assert message == {:hub_frame, @red}
      assert_receive :hub_terminated, 1_000
    end

    test "universes assemble into one frame", ctx do
      {_rx, port} = start(ctx, :e131, max_pixels: 340)
      s = sender()
      one = :binary.copy(@red, 170)
      two = :binary.copy(@green, 170)
      put(s, port, e131(one, universe: 1, seq: 1))
      put(s, port, e131(two, universe: 2, seq: 1))
      assert await_frame(&(&1 == one <> two))
    end

    test "a universe outside the configured ones is ignored before arbitration", ctx do
      {rx, _port} = start(ctx, :e131, universes: [1])
      inject(rx, @other, e131(@red, universe: 60_000, seq: 1, priority: 200))
      terminate(rx, @other, 2, universe: 60_000)
      assert %{ignored: 3, accepted: 0} = counters(rx)
      assert %{active_source: nil, claim?: false} = status(rx)

      inject(rx, @loopback, e131(@green, seq: 1))
      assert_receive {:hub_frame, @green}, 1_000
    end

    test "a data packet with no slots is ignored; an empty terminate still ends", ctx do
      claim = Claim.new()
      {e131, _} = start(ctx, :e131, claim: claim)
      {ddp, _} = start(ctx, :ddp, claim: claim)

      for seq <- 1..3, do: inject(e131, @other, e131(<<>>, seq: seq))
      assert %{ignored: 3, accepted: 0} = counters(e131)
      assert %{active_source: nil, claim?: false} = status(e131)
      assert Claim.owner(claim) == nil

      inject(ddp, @loopback, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000
      :ok = GenServer.stop(ddp)
      assert_receive :hub_terminated, 1_000

      inject(e131, @loopback, e131(@green, seq: 1))
      assert_receive {:hub_frame, @green}, 1_000
      terminate(e131, @loopback, 2)
      assert_receive :hub_terminated, 1_000
    end

    test "out-of-order and duplicate packets are dropped", ctx do
      {rx, _port} = start(ctx, :e131)
      inject(rx, @loopback, e131(@red, seq: 10))
      inject(rx, @loopback, e131(@green, seq: 5))
      inject(rx, @loopback, e131(@green, seq: 10))
      inject(rx, @loopback, e131(@blue, seq: 11))
      assert %{out_of_order: 2, accepted: 2} = counters(rx)
      assert frames_until(@blue) |> Enum.uniq() |> Enum.reject(&(&1 == @red)) == [@blue]
    end

    test "a higher priority takes over after five consecutive packets", ctx do
      {rx, _port} = start(ctx, :e131)
      b_cid = :binary.copy(<<2>>, 16)
      inject(rx, @loopback, e131(@red, seq: 1, priority: 100))

      for seq <- 1..4,
          do: inject(rx, @other, e131(<<seq, 0, 0>>, seq: seq, priority: 150, cid: b_cid))

      inject(rx, @loopback, e131(@blue, seq: 2, priority: 100))
      assert %{not_active: 4} = counters(rx)
      frames_until(@blue)

      # A's packet came between, but only B's own packets break its streak.
      inject(rx, @other, e131(<<5, 0, 0>>, seq: 5, priority: 150, cid: b_cid))
      assert_receive {:hub_frame, <<5, 0, 0>>}, 1_000
      assert %{active_source: {@other, :e131}} = status(rx)
    end

    test "a refresh's frame goes out on its last universe, not between", ctx do
      {rx, _port} = start(ctx, :e131, max_pixels: 340)
      [r1, r2, g1, g2] = for c <- [@red, @red, @green, @blue], do: :binary.copy(c, 170)
      inject(rx, @loopback, e131(r1, universe: 1, seq: 1))
      inject(rx, @loopback, e131(r2, universe: 2, seq: 1))
      assert frames_until(r1 <> r2) |> List.last() == r1 <> r2

      # The next refresh's first universe alone is no frame.
      inject(rx, @loopback, e131(g1, universe: 1, seq: 2))
      sync_flush(rx)
      assert drain() == []

      inject(rx, @loopback, e131(g2, universe: 2, seq: 2))
      assert_receive {:hub_frame, frame}, 1_000
      assert frame == g1 <> g2
    end

    test "a stream sending fewer universes still completes its frames", ctx do
      {rx, _port} = start(ctx, :e131, max_pixels: 340)
      [r1, r2, g1, b1] = for c <- [@red, @red, @green, @blue], do: :binary.copy(c, 170)
      inject(rx, @loopback, e131(r1, universe: 1, seq: 1))
      inject(rx, @loopback, e131(r2, universe: 2, seq: 1))
      frames_until(r1 <> r2)

      # Universe 1 only from now on: the numbering starting over ends
      # the refresh before it.
      inject(rx, @loopback, e131(g1, universe: 1, seq: 2))
      inject(rx, @loopback, e131(b1, universe: 1, seq: 3))
      assert await_frame(&(&1 == b1 <> r2))
    end

    test "a takeover mid-refresh doesn't black out the universes ahead", ctx do
      {rx, _port} = start(ctx, :e131, max_pixels: 340)
      b_cid = :binary.copy(<<2>>, 16)
      a1 = :binary.copy(@red, 170)
      [b1, b2] = for c <- [@green, @blue], do: :binary.copy(c, 170)

      # A's frame is still waiting when B takes over (by priority) with
      # its universe 2: neither A's frame nor a frame with universe 1
      # zeroed goes out.
      :sys.suspend(rx)
      inject(rx, @loopback, e131(a1, universe: 1, seq: 1))

      for seq <- 1..5,
          do: inject(rx, @other, e131(b2, universe: 2, seq: seq, priority: 150, cid: b_cid))

      :sys.resume(rx)
      sync_flush(rx)
      assert drain() == []
      assert %{active_source: {@other, :e131}, counters: %{frames: 0}} = status(rx)

      inject(rx, @other, e131(b1, universe: 1, seq: 6, priority: 150, cid: b_cid))
      inject(rx, @other, e131(b2, universe: 2, seq: 7, priority: 150, cid: b_cid))
      assert_receive {:hub_frame, frame}, 1_000
      assert frame == b1 <> b2
    end
  end

  describe "multicast" do
    test "joins each universe's group on every interface, again on a change", ctx do
      interfaces = :atomics.new(1, signed: false)
      :atomics.put(interfaces, 1, 1)

      list = fn ->
        if :atomics.get(interfaces, 1) == 1, do: [{"eth0", 2}], else: [{"wlan0", 3}]
      end

      {rx, _port} = start(ctx, :e131, universes: [1, 2], interfaces: list)
      assert_receive {:membership, :add, {239, 255, 0, 1}, 2}, 1_000
      assert_receive {:membership, :add, {239, 255, 0, 2}, 2}, 1_000
      assert %{joined: 2, universes: [1, 2], unicast_only: []} = status(rx)

      :atomics.put(interfaces, 1, 2)
      send(rx, {VintageNet, ["interface", "eth0", "addresses"], [], [], %{}})
      assert_receive {:membership, :drop, {239, 255, 0, 1}, 2}, 1_000
      assert_receive {:membership, :drop, {239, 255, 0, 2}, 2}, 1_000
      assert_receive {:membership, :add, {239, 255, 0, 1}, 3}, 1_000
      assert_receive {:membership, :add, {239, 255, 0, 2}, 3}, 1_000
      assert %{joined: 2} = status(rx)
    end

    test "memberships are per interface: one each, kept across address changes", ctx do
      # Two entries for one interface (two addresses), the second
      # interface listed twice: joined once per interface.
      list = fn -> [{"eth0", 2}, {"eth0", 2}, {"wlan0", 3}, {"wlan0", 3}] end

      {rx, _port} =
        start(ctx, :e131, universes: [1, 2, 3], interfaces: list, max_memberships: 6)

      assert %{joined: 6, unicast_only: []} = status(rx)

      # An address change on an interface (the same index): nothing to
      # leave or join again.
      send(rx, {VintageNet, ["interface", "eth0", "addresses"], [], [], %{}})
      assert %{joined: 6, counters: %{join_failures: 0}} = status(rx)
      assert length(drain_memberships()) == 6
    end

    test "a membership the socket already has counts as joined", ctx do
      test = self()

      membership = fn _socket, op, group, index ->
        send(test, {:membership, op, group, index})
        {:error, :eaddrinuse}
      end

      log =
        capture_log(fn ->
          {rx, _port} =
            start(ctx, :e131,
              universes: [1],
              interfaces: fn -> [{"eth0", 2}] end,
              membership: membership
            )

          send(rx, :rescan)
          assert %{joined: 1, counters: %{join_failures: 0}} = status(rx)
        end)

      refute log =~ "can't join"
      assert [{:add, _, 2}] = drain_memberships()
    end

    test "a failed join is retried on the next rescan", ctx do
      test = self()
      fail = :atomics.new(1, signed: false)
      :atomics.put(fail, 1, 1)

      membership = fn _socket, op, group, index ->
        send(test, {:membership, op, group, index})
        if :atomics.get(fail, 1) == 1, do: {:error, :enodev}, else: :ok
      end

      log =
        capture_log(fn ->
          {rx, _port} =
            start(ctx, :e131,
              universes: [7],
              interfaces: fn -> [{"eth0", 2}] end,
              membership: membership,
              send_after: timers()
            )

          Process.put(:rx, rx)
          assert %{joined: 0, counters: %{join_failures: 1}} = status(rx)
        end)

      assert log =~ "can't join 239.255.0.7 on eth0 (:enodev)"
      rx = Process.get(:rx)
      assert_receive {:timer, :rescan, 30_000}, 1_000
      assert_receive {:membership, :add, {239, 255, 0, 7}, 2}, 1_000

      :atomics.put(fail, 1, 0)
      send(rx, :rescan)
      assert_receive {:timer, :rescan, 30_000}, 1_000
      assert_receive {:membership, :add, {239, 255, 0, 7}, 2}, 1_000
      assert %{joined: 1} = status(rx)
    end

    test "never asks for more memberships than the socket allows", ctx do
      interfaces = :atomics.new(1, signed: false)
      :atomics.put(interfaces, 1, 2)

      list = fn ->
        Enum.take([{"eth0", 2}, {"wlan0", 3}], :atomics.get(interfaces, 1))
      end

      log =
        capture_log(fn ->
          {rx, _port} =
            start(ctx, :e131, universes: [1, 2, 3], interfaces: list, max_memberships: 4)

          # 4 memberships over 2 interfaces: universes 1 and 2 on each.
          assert %{joined: 4, unicast_only: [3], max_memberships: 4} = status(rx)
          send(rx, :rescan)
          assert %{joined: 4} = status(rx)
          Process.put(:rx, rx)
        end)

      assert log =~ "universes [3] exceed the socket's 4 multicast memberships"
      assert length(String.split(log, "exceed the socket's")) == 2
      refute_received {:membership, :add, {239, 255, 0, 3}, _}

      # One interface left: all three fit.
      rx = Process.get(:rx)
      :atomics.put(interfaces, 1, 1)
      send(rx, :rescan)
      assert %{joined: 3, unicast_only: []} = status(rx)
      assert_received {:membership, :add, {239, 255, 0, 3}, 2}
    end

    test "groups are joined again after the socket is reopened", ctx do
      {rx, _port} =
        start(ctx, :e131,
          universes: [1],
          interfaces: fn -> [{"eth0", 2}] end,
          send_after: timers()
        )

      assert_receive {:membership, :add, {239, 255, 0, 1}, 2}, 1_000
      %{socket: socket} = :sys.get_state(rx)
      send(rx, {:udp_closed, socket})
      assert_receive {:timer, {:retry, ref}, 1_000}, 1_000
      assert %{joined: 0, port: nil} = status(rx)
      send(rx, {:retry, ref})
      assert_receive {:membership, :add, {239, 255, 0, 1}, 2}, 1_000
      assert %{joined: 1} = status(rx)
    end

    # The real membership calls, checked in the kernel's table: the
    # loopback interface takes a group joined by its index.
    test "the default membership joins and leaves by interface index", ctx do
      {:ok, lo} = :net.if_name2index(~c"lo")
      universe = 60_000 + rem(System.unique_integer([:positive]), 3_999)
      group = E131.multicast_group(universe)
      interfaces = :atomics.new(1, signed: false)
      :atomics.put(interfaces, 1, 1)
      list = fn -> if :atomics.get(interfaces, 1) == 1, do: [{"lo", lo}], else: [] end

      {rx, _port} =
        start(ctx, :e131,
          universes: [universe],
          max_pixels: 170,
          start_universe: universe,
          interfaces: list,
          membership: &Receiver.membership/4
        )

      assert %{joined: 1} = status(rx)
      assert member?("lo", group)

      :atomics.put(interfaces, 1, 0)
      send(rx, :rescan)
      assert %{joined: 0} = status(rx)
      refute member?("lo", group)
    end

    test "interfaces/0 lists the multicast interfaces with an IPv4 address by index" do
      {:ok, all} = :inet.getifaddrs()

      for {name, index} <- Receiver.interfaces() do
        props = all |> List.keyfind(String.to_charlist(name), 0) |> elem(1)
        assert {:ok, ^index} = :net.if_name2index(String.to_charlist(name))
        assert :multicast in props[:flags] and :loopback not in props[:flags]
        assert Enum.any?(Keyword.get_values(props, :addr), &match?({_, _, _, _}, &1))
      end

      refute Enum.any?(Receiver.interfaces(), fn {name, _} -> name == "lo" end)
    end
  end

  describe "robustness" do
    test "a burst is rate limited and handed over as one frame", ctx do
      {rx, _port} = start(ctx, :ddp)
      :sys.suspend(rx)
      for i <- 1..3_000, do: inject(rx, @loopback, Ddp.build(<<rem(i, 256), div(i, 256), 0>>))
      :sys.resume(rx)

      # The clock is frozen: the per-IP burst (100) gets in, the rest is
      # refused. The flush is queued behind the packets already waiting,
      # so they hand over one frame, the 100th.
      assert_receive {:hub_frame, frame}, 1_000
      assert frame == <<100, 0, 0>>
      assert %{received: 3_000, accepted: 100, rate_limited: 2_900, frames: 1} = counters(rx)
      assert drain() == []

      advance(ctx, 1_000)
      inject(rx, @loopback, Ddp.build(<<1, 2, 3>>))
      assert_receive {:hub_frame, <<1, 2, 3>>}, 1_000
    end

    test "frames are decimated: a batch of packets hands the Hub the latest", ctx do
      {rx, _port} = start(ctx, :e131)
      :sys.suspend(rx)
      for seq <- 1..20, do: inject(rx, @loopback, e131(<<seq, 0, 0>>, seq: seq))
      :sys.resume(rx)

      # The flush is queued behind the packets already waiting.
      assert_receive {:hub_frame, frame}, 1_000
      assert frame == <<20, 0, 0>>
      assert %{accepted: 20, frames: 1} = counters(rx)
      assert drain() == []
    end

    test "a flooding host doesn't starve the active source", ctx do
      {rx, _port} = start(ctx, :ddp)
      inject(rx, @loopback, Ddp.build(@red))

      for i <- 1..5_000 do
        inject(rx, @other, Ddp.build(<<rem(i, 256), 0, 0>>))
        if rem(i, 100) == 0, do: inject(rx, @loopback, Ddp.build(<<0, 0, div(i, 100)>>))
      end

      frames_until(<<0, 0, 50>>)
      assert %{accepted: 51} = counters(rx)
    end

    test "malformed packets are counted, never arbitrated", ctx do
      {rx, _port} = start(ctx, :ddp)
      inject(rx, @other, "garbage")
      inject(rx, @other, <<0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 3, 1, 2, 3>>)
      inject(rx, @other, Ddp.build(@red, type: 0x1B))
      assert %{malformed: 3, accepted: 0, errors: 0} = counters(rx)
      assert %{active_source: nil} = status(rx)

      inject(rx, @loopback, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000
      assert %{active_source: {@loopback, :ddp}} = status(rx)
    end

    test "well-formed traffic the receivers don't use is counted quietly", ctx do
      {ddp, _port} = start(ctx, :ddp)
      {e131, _port} = start(ctx, :e131)

      log =
        capture_log(fn ->
          # DDP: a status query, a reply, a config write.
          inject(ddp, @other, Ddp.build(<<>>, id: 251, flags: 0x02, push: false))
          inject(ddp, @other, Ddp.build("{}", id: 251, flags: 0x04, push: false))
          inject(ddp, @other, Ddp.build("{}", id: 250, push: false))

          # E1.31: sync, discovery (extended root vector), per-address
          # priority (start code 0xDD), preview data.
          inject(e131, @other, sync_packet())
          inject(e131, @other, extended(e131(@red, seq: 1)))
          inject(e131, @other, e131(@red, seq: 1, start_code: 0xDD))
          inject(e131, @other, e131(@red, seq: 1, options: 0x80))

          assert %{unsupported: 3, malformed: 0} = counters(ddp)
          assert %{unsupported: 4, malformed: 0} = counters(e131)
        end)

      refute log =~ "malformed"
      assert %{active_source: nil} = status(e131)
    end

    test "a source past the arbiter's universe cap is counted as such", ctx do
      {rx, _port} =
        start(ctx, :e131, universes: [1, 2], max_pixels: 340, arbiter: [max_universes: 1])

      inject(rx, @loopback, e131(@red, universe: 1, seq: 1))
      inject(rx, @loopback, e131(@green, universe: 2, seq: 1))
      assert %{universe_limit: 1, not_active: 0, accepted: 1} = counters(rx)
    end

    test "the allowlist drops other hosts before parsing", ctx do
      {rx, _port} = start(ctx, :ddp, allowed_sources: ["127.0.0.1/32"])
      inject(rx, @other, Ddp.build(@red))
      inject(rx, @other, "garbage")
      inject(rx, @loopback, Ddp.build(@green))
      assert %{filtered: 2, malformed: 0, accepted: 1} = counters(rx)
      assert frames_until(@green) == [@green]
    end

    test "a bad allowlist refuses to start" do
      Process.flag(:trap_exit, true)

      assert {:error, {:bad_source, "nope"}} =
               Receiver.start_link(protocol: :ddp, port: 0, allowed_sources: ["nope"])
    end

    test "anything raised while handling a packet is counted, not fatal", ctx do
      boom = :atomics.new(1, signed: false)

      clock = fn ->
        if :atomics.exchange(boom, 1, 0) == 1, do: raise("boom"), else: 1_000_000
      end

      {rx, _port} = start(ctx, :ddp, clock: clock)
      # The next packet's clock read raises.
      :atomics.put(boom, 1, 1)
      inject(rx, @loopback, Ddp.build(@green))
      inject(rx, @loopback, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000
      assert %{errors: 1, accepted: 1} = counters(rx)
    end

    test "a Hub that misbehaves on a frame is counted, not fatal", ctx do
      {rx, _port} = start(ctx, :ddp, hub: {BadHub, self()})
      inject(rx, @loopback, Ddp.build(@red))
      assert_receive :bad_frame, 1_000
      assert %{errors: 1, frames: 0} = counters(rx)
    end

    test "the socket is re-armed after every :active batch", ctx do
      {rx, port} = start(ctx, :ddp, active: 3)
      s = sender()
      for i <- 1..10, do: put(s, port, Ddp.build(<<i, 0, 0>>))
      assert await_frame(&(&1 == <<10, 0, 0>>))
      assert %{received: 10} = counters(rx)
    end

    test "a port in use is retried with a growing backoff until it is free", ctx do
      {:ok, blocker} = :gen_udp.open(0, [:binary, ip: @loopback])
      {:ok, port} = :inet.port(blocker)

      {rx, nil} =
        start(ctx, :ddp, port: port, retry_ms: 10, max_retry_ms: 40, send_after: timers())

      for delay <- [10, 20, 40, 40] do
        assert_receive {:timer, {:retry, ref}, ^delay}, 1_000
        send(rx, {:retry, ref})
      end

      assert_receive {:timer, {:retry, ref}, 40}, 1_000
      assert %{port: nil, counters: %{bind_failures: 5}} = status(rx)

      :ok = :gen_udp.close(blocker)
      send(rx, {:retry, ref})
      assert %{port: ^port} = status(rx)
      put(sender(), port, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000
    end

    test "a closed socket is reopened", ctx do
      {rx, _port} = start(ctx, :ddp, send_after: timers())
      %{socket: socket} = :sys.get_state(rx)
      :ok = :gen_udp.close(socket)
      # Armed while handling the loss: the status is asked after it.
      assert_receive {:timer, {:retry, ref}, 1_000}, 1_000
      assert %{port: nil, counters: %{socket_errors: 1}} = status(rx)

      send(rx, {:retry, ref})
      %{port: port} = status(rx)
      assert is_integer(port)
      put(sender(), port, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000
    end

    test "a lost socket is reopened; the backoff restarts only after it stayed up", ctx do
      {rx, _port} = start(ctx, :ddp, send_after: timers(), retry_ms: 10, stable_ms: 5_000)

      %{socket: socket} = :sys.get_state(rx)
      send(rx, {:EXIT, socket, :ebadf})
      assert_receive {:timer, {:retry, ref}, 10}, 1_000
      send(rx, {:retry, ref})

      # Lost again at once: the backoff grows.
      %{socket: socket} = :sys.get_state(rx)
      send(rx, {:udp_closed, socket})
      assert_receive {:timer, {:retry, ref}, 20}, 1_000
      send(rx, {:retry, ref})

      # Up for stable_ms (once the reopen has happened), then lost: back
      # to the start.
      %{port: port} = status(rx)
      assert is_integer(port)
      advance(ctx, 5_000)
      %{socket: socket} = :sys.get_state(rx)
      send(rx, {:udp_closed, socket})
      assert_receive {:timer, {:retry, _ref}, 10}, 1_000
      assert %{counters: %{socket_errors: 3}} = status(rx)
    end

    test "a receive error is counted; the socket is kept", ctx do
      {rx, port} = start(ctx, :ddp, send_after: timers())
      %{socket: socket} = :sys.get_state(rx)
      send(rx, {:udp_error, socket, :enobufs})
      assert %{port: ^port, counters: %{socket_errors: 1}} = status(rx)
      refute_received {:timer, {:retry, _}, _}

      put(sender(), port, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000
    end

    test "a socket that can't be re-armed is reopened", ctx do
      {rx, _port} = start(ctx, :ddp, send_after: timers())
      # The receiver's socket swapped for one already closed.
      {:ok, dead} = :gen_udp.open(0, [:binary, ip: @loopback])
      :ok = :gen_udp.close(dead)
      :sys.replace_state(rx, &%{&1 | socket: dead})

      send(rx, {:udp_passive, dead})
      assert_receive {:timer, {:retry, _ref}, 1_000}, 1_000
      assert %{port: nil, counters: %{socket_errors: 1}} = status(rx)
    end

    test "frames the Hub didn't take are counted as dropped", ctx do
      {rx, _port} = start(ctx, :ddp, hub: {DownHub, nil})
      inject(rx, @loopback, Ddp.build(@red))
      # The flush is queued behind the packet: a second status call is
      # answered after it.
      _ = status(rx)
      assert %{frames: 0, dropped: 1, accepted: 1} = counters(rx)
    end

    test "a Hub raising on the end of a stream still frees the claim", ctx do
      claim = Claim.new()
      {rx, _port} = start(ctx, :e131, claim: claim, hub: {RaisingHub, nil})
      inject(rx, @loopback, e131(@red, seq: 1))
      assert %{claim?: true} = status(rx)

      terminate(rx, @loopback, 2)
      assert %{errors: 1} = counters(rx)
      assert Claim.owner(claim) == nil
    end

    test "repeated log lines are suppressed, then reported with their count", ctx do
      {rx, _port} = start(ctx, :ddp)

      log =
        capture_log(fn ->
          for _ <- 1..3, do: inject(rx, @other, "garbage")
          _ = status(rx)
        end)

      assert length(String.split(log, "malformed packet")) == 2

      # The interval elapsed (the entry aged instead of waiting it out).
      :sys.replace_state(rx, fn state ->
        update_in(state.logged.malformed, fn {at, n} -> {at - 60_000, n} end)
      end)

      log =
        capture_log(fn ->
          inject(rx, @other, "garbage")
          _ = status(rx)
        end)

      assert log =~ "(2 more since the last report)"
    end
  end

  describe "ending the stream" do
    test "a receiver feeding the Hub tells it the stream ended when it stops", ctx do
      {rx, _port} = start(ctx, :ddp)
      inject(rx, @loopback, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000
      :ok = GenServer.stop(rx)
      assert_receive :hub_terminated, 1_000
    end

    test "the Hub is told while the receiver still holds the claim", ctx do
      claim = Claim.new()
      {rx, _port} = start(ctx, :ddp, claim: claim, hub: {OwnerHub, {self(), claim}})
      inject(rx, @loopback, Ddp.build(@red))
      assert %{claim?: true} = status(rx)
      :ok = GenServer.stop(rx)
      assert_receive {:terminated_while, :ddp}, 1_000
      assert Claim.owner(claim) == nil
    end

    test "a receiver that fed nothing stops quietly", ctx do
      {rx, _port} = start(ctx, :ddp)
      :ok = GenServer.stop(rx)
      # Synchronous stop: anything it sent is already here.
      refute_received :hub_terminated
    end

    test "only the receiver holding the shared claim feeds or ends the stream", ctx do
      claim = Claim.new()
      {ddp, _} = start(ctx, :ddp, claim: claim)
      {e131, _} = start(ctx, :e131, claim: claim)

      inject(ddp, @loopback, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000

      # E1.31 doesn't get the claim: its sender isn't kept as active
      # either, so neither its frame nor the end of its stream reaches
      # the Hub (its terminate packets aren't from an active source).
      inject(e131, @loopback, e131(@green, seq: 1))
      assert %{active_source: nil, claim?: false} = status(e131)
      terminate(e131, @loopback, 2)
      assert %{not_active: 3, terminated: 0} = counters(e131)
      refute_received {:hub_frame, @green}
      refute_received :hub_terminated
      assert Claim.owner(claim) == :ddp

      # E1.31 takes over once DDP has been silent; stopping DDP then
      # doesn't end E1.31's stream.
      advance(ctx, 2_000)
      inject(e131, @loopback, e131(@green, seq: 4))
      assert_receive {:hub_frame, @green}, 1_000
      assert Claim.owner(claim) == :e131
      :ok = GenServer.stop(ddp)
      refute_received :hub_terminated
      :ok = GenServer.stop(e131)
      assert_receive :hub_terminated, 1_000
    end

    test "a frame still waiting when the other protocol takes over is discarded", ctx do
      claim = Claim.new()
      {ddp, _} = start(ctx, :ddp, claim: claim)
      {e131, _} = start(ctx, :e131, claim: claim)
      inject(ddp, @loopback, Ddp.build(@red))
      assert_receive {:hub_frame, @red}, 1_000

      # DDP's next frame is waiting for its flush (the receiver held up
      # past takeover_ms) when E1.31 takes the claim and delivers.
      _ = :sys.replace_state(ddp, &%{&1 | pending: @blue, flush?: true})
      advance(ctx, 2_000)
      inject(e131, @loopback, e131(@green, seq: 1))
      assert_receive {:hub_frame, @green}, 1_000

      send(ddp, :flush)
      assert %{dropped: 1, frames: 1} = counters(ddp)
      refute_received {:hub_frame, @blue}
      assert Claim.owner(claim) == :e131
    end
  end

  # -- helpers --

  # Two status calls: the second is answered after any flush the
  # packets before the first had queued.
  defp sync_flush(rx) do
    _ = status(rx)
    _ = status(rx)
    :ok
  end

  defp drain_memberships(acc \\ []) do
    receive do
      {:membership, op, group, index} -> drain_memberships([{op, group, index} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # An E1.31 synchronization packet (root vector 8, 49 bytes).
  defp sync_packet do
    acn = "ASC-E1.17" <> <<0, 0, 0>>

    <<0x0010::16, 0::16, acn::binary, 0x7021::16, 8::32, :binary.copy(<<1>>, 16)::binary,
      0x700B::16, 1::32, 0, 7::16, 0::16>>
  end

  # A data packet turned into an extended one (discovery's root vector).
  defp extended(<<head::binary-size(18), _vector::32, rest::binary>>),
    do: <<head::binary, 8::32, rest::binary>>

  # Whether the kernel lists `group` among `interface`'s memberships.
  defp member?(interface, {a, b, c, d}) do
    hex = Base.encode16(<<d, c, b, a>>)

    "/proc/net/igmp"
    |> File.read!()
    |> String.split(~r/\n(?=\d)/)
    |> Enum.any?(&(&1 =~ ~r/\A\d+\s+#{interface}\s*:/ and String.contains?(&1, hex)))
  end

  defp await_frame(fun) do
    receive do
      {:hub_frame, rgb} -> if fun.(rgb), do: true, else: await_frame(fun)
    after
      1_000 -> flunk("no matching frame")
    end
  end
end
