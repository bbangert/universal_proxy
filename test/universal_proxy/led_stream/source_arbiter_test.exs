defmodule UniversalProxy.LedStream.SourceArbiterTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias UniversalProxy.LedStream.{RateLimit, SourceArbiter}

  @ip_a {192, 168, 1, 10}
  @ip_b {192, 168, 1, 11}
  @cid_a :binary.copy(<<0xA>>, 16)
  @cid_b :binary.copy(<<0xB>>, 16)

  defp arb(opts \\ []) do
    {:ok, arb} = SourceArbiter.new(opts)
    arb
  end

  defp pkt(opts) do
    Map.merge(
      %{cid: @cid_b, priority: 100, seq: 0, universe: 1, terminated?: false},
      Map.new(opts)
    )
  end

  defp e131(arb, ip, opts, now), do: SourceArbiter.admit_e131(arb, ip, pkt(opts), now)

  # Sends `n` packets from `ip`, numbering them from `seq`.
  defp e131_n(arb, ip, opts, n, now) do
    seq0 = Keyword.get(opts, :seq, 0)

    Enum.map_reduce(0..(n - 1), arb, fn i, arb ->
      e131(arb, ip, Keyword.put(opts, :seq, seq0 + i), now + i)
    end)
  end

  describe "arbitration" do
    test "the first sender becomes active; others are refused while it talks" do
      assert {:took_over, a} = SourceArbiter.admit_ddp(arb(), @ip_a, 0)
      assert SourceArbiter.active(a) == {@ip_a, :ddp}
      assert {:accept, a} = SourceArbiter.admit_ddp(a, @ip_a, 100)
      assert {{:reject, :not_active}, a} = SourceArbiter.admit_ddp(a, @ip_b, 200)
      # Same IP, other protocol: a different source.
      assert {{:reject, :not_active}, a} = e131(a, @ip_a, [], 200)
      assert SourceArbiter.active(a) == {@ip_a, :ddp}
    end

    test "works on a negative monotonic clock" do
      t = -5_000_000
      {:took_over, a} = SourceArbiter.admit_ddp(arb(takeover_ms: 1_000), @ip_a, t)
      assert {{:reject, :not_active}, a} = SourceArbiter.admit_ddp(a, @ip_b, t + 999)
      assert {:took_over, _} = SourceArbiter.admit_ddp(a, @ip_b, t + 1_000)
    end

    test "takeover once the active source has been silent for takeover_ms" do
      {:took_over, a} = SourceArbiter.admit_ddp(arb(takeover_ms: 1_000), @ip_a, 0)
      assert {{:reject, :not_active}, a} = e131(a, @ip_b, [priority: 0], 999)
      assert {:took_over, a} = e131(a, @ip_b, [priority: 0, seq: 1], 1_000)
      assert SourceArbiter.active(a) == {@ip_b, :e131}
    end

    test "last_at is refreshed by every accepted active packet, not by refusals" do
      {:took_over, a} = SourceArbiter.admit_ddp(arb(takeover_ms: 1_000), @ip_a, 0)
      {:accept, a} = SourceArbiter.admit_ddp(a, @ip_a, 900)
      {{:reject, :not_active}, a} = SourceArbiter.admit_ddp(a, @ip_b, 1_500)
      assert {{:reject, :not_active}, a} = SourceArbiter.admit_ddp(a, @ip_b, 1_899)
      assert {:took_over, _} = SourceArbiter.admit_ddp(a, @ip_b, 1_900)
    end

    test "a rate-limited packet from the active source doesn't keep it alive" do
      a = arb(takeover_ms: 1_000, rate: 1, burst: 1)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      {{:reject, :rate_limited}, a} = SourceArbiter.admit_ddp(a, @ip_a, 900)
      assert {:took_over, _} = SourceArbiter.admit_ddp(a, @ip_b, 1_000)
    end

    test "a takeover by silence adopts the newcomer's priority" do
      {:took_over, a} = e131(arb(takeover_ms: 1_000), @ip_a, [cid: @cid_a, priority: 200], 0)
      {:took_over, a} = e131(a, @ip_b, [priority: 10], 1_000)
      # A returning higher-priority source wins back after takeover_packets.
      {results, a} = e131_n(a, @ip_a, [cid: @cid_a, priority: 200, seq: 1], 5, 1_100)
      assert List.last(results) == :took_over
      assert SourceArbiter.active(a) == {@ip_a, :e131}
    end

    test "an out-of-range priority is refused, not crashed on" do
      a = arb()
      assert {{:reject, :bad_priority}, ^a} = e131(a, @ip_b, [priority: 201], 0)
    end

    test "DDP is never pre-empted by E1.31 priority, and doesn't pre-empt E1.31" do
      {:took_over, a} = SourceArbiter.admit_ddp(arb(), @ip_a, 0)
      {results, a} = e131_n(a, @ip_b, [priority: 200], 20, 10)
      assert Enum.all?(results, &(&1 == {:reject, :not_active}))
      assert SourceArbiter.active(a) == {@ip_a, :ddp}

      {:took_over, a} = e131(arb(), @ip_b, [priority: 0], 0)
      {results, _} = Enum.map_reduce(1..20, a, &SourceArbiter.admit_ddp(&2, @ip_a, &1))
      assert Enum.all?(results, &(&1 == {:reject, :not_active}))
    end

    test "a higher E1.31 priority takes over only after takeover_packets in a row" do
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a, priority: 100], 0)
      {results, a} = e131_n(a, @ip_b, [priority: 101], 5, 10)
      assert results == List.duplicate({:reject, :not_active}, 4) ++ [:took_over]
      assert SourceArbiter.active(a) == {@ip_b, :e131}
      # The new active source carries its own priority: A can't win back with 100.
      {results, _} = e131_n(a, @ip_a, [cid: @cid_a, priority: 100, seq: 50], 10, 20)
      assert Enum.all?(results, &(&1 == {:reject, :not_active}))
    end

    test "a different challenger restarts the count" do
      ip_c = {192, 168, 1, 12}
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a], 0)
      {_, a} = e131_n(a, @ip_b, [priority: 150], 4, 10)
      {{:reject, :not_active}, a} = e131(a, ip_c, [priority: 150], 20)
      assert {{:reject, :not_active}, a} = e131(a, @ip_b, [priority: 150, seq: 4], 21)
      {results, a} = e131_n(a, @ip_b, [priority: 150, seq: 5], 4, 22)
      assert List.last(results) == :took_over
      assert SourceArbiter.active(a) == {@ip_b, :e131}
    end

    test "the challenger's own non-qualifying packet breaks its streak" do
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a, priority: 100], 0)
      {results, a} = e131_n(a, @ip_b, [priority: 150], 4, 10)
      assert Enum.all?(results, &(&1 == {:reject, :not_active}))
      {{:reject, :not_active}, a} = e131(a, @ip_b, [priority: 100, seq: 4], 20)
      assert {{:reject, :not_active}, a} = e131(a, @ip_b, [priority: 150, seq: 5], 21)
      assert SourceArbiter.active(a) == {@ip_a, :e131}
      # ...but active-source traffic in between doesn't.
      {_, a} = e131_n(a, @ip_b, [priority: 150, seq: 6], 3, 30)
      {:accept, a} = e131(a, @ip_a, [cid: @cid_a, seq: 1], 40)
      assert {:took_over, _} = e131(a, @ip_b, [priority: 150, seq: 9], 41)
    end

    test "repeated or out-of-order challenger packets don't count" do
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a, priority: 100], 0)

      {results, a} =
        Enum.map_reduce(1..10, a, fn i, a -> e131(a, @ip_b, [priority: 150, seq: 10], i) end)

      assert hd(results) == {:reject, :not_active}
      assert Enum.all?(tl(results), &(&1 == {:reject, :out_of_order}))
      assert SourceArbiter.active(a) == {@ip_a, :e131}
      # In-order packets still count from where the streak stands (1).
      {results, a} = e131_n(a, @ip_b, [priority: 150, seq: 11], 4, 20)
      assert List.last(results) == :took_over
      assert SourceArbiter.active(a) == {@ip_b, :e131}
    end

    test "challenger packets don't advance the active source's sequence state" do
      # B (later active) sent seq 50..53 as a challenger; once it takes over,
      # its own next packets are judged afresh by the main tracker.
      {:took_over, a} = e131(arb(takeover_packets: 2), @ip_a, [cid: @cid_a, priority: 100], 0)

      {{:reject, :not_active}, a} =
        e131(a, @ip_b, [priority: 150, seq: 50], 1)

      {:took_over, a} = e131(a, @ip_b, [priority: 150, seq: 51], 2)
      assert {:accept, _} = e131(a, @ip_b, [priority: 150, seq: 52], 3)
    end

    test "equal priority never takes over" do
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a, priority: 120], 0)
      {results, a} = e131_n(a, @ip_b, [priority: 120], 20, 10)
      assert Enum.all?(results, &(&1 == {:reject, :not_active}))
      assert SourceArbiter.active(a) == {@ip_a, :e131}
    end

    test "the active source's own priority follows its packets" do
      {:took_over, a} = e131(arb(takeover_packets: 1), @ip_a, [cid: @cid_a, priority: 150], 0)
      {:accept, a} = e131(a, @ip_a, [cid: @cid_a, priority: 50, seq: 1], 10)
      assert {:took_over, _} = e131(a, @ip_b, [priority: 60], 20)
    end

    test "another CID from the active IP is another source" do
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a], 0)
      assert {{:reject, :not_active}, a} = e131(a, @ip_a, [cid: @cid_b], 10)
      assert SourceArbiter.active(a) == {@ip_a, :e131}
    end

    test "release/2 frees the active source at once" do
      {:took_over, a} = SourceArbiter.admit_ddp(arb(), @ip_a, 0)
      assert SourceArbiter.release(a, {@ip_b, :ddp}) == a
      a = SourceArbiter.release(a, {@ip_a, :ddp})
      assert SourceArbiter.active(a) == nil
      assert {:took_over, _} = SourceArbiter.admit_ddp(a, @ip_b, 1)
    end
  end

  describe "E1.31 termination" do
    test "the stream ends only once every universe it sent has terminated" do
      {:took_over, a} = e131(arb(terminate_packets: 1), @ip_b, [universe: 1], 0)
      {:accept, a} = e131(a, @ip_b, [universe: 2], 1)

      assert {{:reject, :partial_terminate}, a} =
               e131(a, @ip_b, [universe: 1, seq: 1, terminated?: true], 2)

      assert SourceArbiter.active(a) == {@ip_b, :e131}
      assert {:accept, a} = e131(a, @ip_b, [universe: 2, seq: 1], 3)
      assert {:terminated, a} = e131(a, @ip_b, [universe: 2, seq: 2, terminated?: true], 4)
      assert SourceArbiter.active(a) == nil
    end

    test "terminated packets from anyone but the active source are refused" do
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a], 0)
      assert {{:reject, :not_active}, ^a} = e131(a, @ip_b, [terminated?: true], 10)
      assert {{:reject, :not_active}, ^a} = e131(a, @ip_a, [cid: @cid_b, terminated?: true], 10)
      # ...and never take over, even with no active source or after silence.
      assert {{:reject, :not_active}, _} = e131(arb(), @ip_b, [terminated?: true], 0)
      assert {{:reject, :not_active}, _} = e131(a, @ip_b, [terminated?: true], 60_000)
      assert {{:reject, :not_active}, _} = e131(a, @ip_b, [terminated?: true, priority: 200], 1)
    end
  end

  describe "terminate hardening" do
    test "one terminated packet ends nothing; the second within the window does" do
      {:took_over, a} = e131(arb(), @ip_b, [universe: 1], 0)

      assert {{:reject, :terminate_pending}, a} =
               e131(a, @ip_b, [seq: 1, terminated?: true], 10)

      assert SourceArbiter.active(a) == {@ip_b, :e131}
      assert {:terminated, a} = e131(a, @ip_b, [seq: 2, terminated?: true], 20)
      assert SourceArbiter.active(a) == nil
    end

    test "terminated packets further apart than the window don't add up" do
      {:took_over, a} = e131(arb(terminate_window_ms: 100), @ip_b, [universe: 1], 0)
      {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 1, terminated?: true], 10)
      assert {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 2, terminated?: true], 111)
      assert {:terminated, _} = e131(a, @ip_b, [seq: 3, terminated?: true], 150)
    end

    test "a data packet for the universe cancels a pending terminate" do
      {:took_over, a} = e131(arb(), @ip_b, [universe: 1], 0)
      {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 1, terminated?: true], 10)
      {:accept, a} = e131(a, @ip_b, [seq: 2], 11)
      assert {{:reject, :terminate_pending}, _} = e131(a, @ip_b, [seq: 3, terminated?: true], 12)
    end

    test "an older terminated packet doesn't count; one repeating the last number does" do
      {:took_over, a} = e131(arb(), @ip_b, [universe: 1, seq: 10], 0)
      {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 11, terminated?: true], 1)
      assert {{:reject, :out_of_order}, a} = e131(a, @ip_b, [seq: 10, terminated?: true], 2)
      assert SourceArbiter.active(a) == {@ip_b, :e131}
      assert {:terminated, _} = e131(a, @ip_b, [seq: 11, terminated?: true], 3)
    end

    test "three terminated packets under one number: the second ends the stream" do
      {:took_over, a} = e131(arb(), @ip_b, [universe: 1, seq: 5], 0)
      assert {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 5, terminated?: true], 1)
      assert {:terminated, a} = e131(a, @ip_b, [seq: 5, terminated?: true], 2)
      assert {{:reject, :not_active}, _} = e131(a, @ip_b, [seq: 5, terminated?: true], 3)
    end

    test "three numbered terminated packets: the second ends, the third is refused" do
      {:took_over, a} = e131(arb(), @ip_b, [universe: 1, seq: 5], 0)
      {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 6, terminated?: true], 1)
      assert {:terminated, a} = e131(a, @ip_b, [seq: 7, terminated?: true], 2)
      assert {{:reject, :not_active}, _} = e131(a, @ip_b, [seq: 8, terminated?: true], 3)
    end

    test "a repeated or older data packet is still refused" do
      {:took_over, a} = e131(arb(), @ip_b, [universe: 1, seq: 5], 0)
      assert {{:reject, :out_of_order}, a} = e131(a, @ip_b, [seq: 5], 1)
      assert {{:reject, :out_of_order}, _} = e131(a, @ip_b, [seq: 4], 2)
    end

    test "the window works on a negative clock" do
      t = -5_000_000
      a = arb(terminate_window_ms: 100)
      {:took_over, a} = e131(a, @ip_b, [universe: 1], t)
      {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 1, terminated?: true], t + 10)
      assert {:terminated, _} = e131(a, @ip_b, [seq: 2, terminated?: true], t + 110)

      assert {{:reject, :terminate_pending}, _} =
               e131(a, @ip_b, [seq: 2, terminated?: true], t + 111)
    end

    test "a takeover clears pending terminates" do
      {:took_over, a} = e131(arb(), @ip_b, [universe: 1], 0)
      {{:reject, :terminate_pending}, a} = e131(a, @ip_b, [seq: 1, terminated?: true], 10)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 2_100)
      assert {:took_over, a} = e131(a, @ip_b, [universe: 1, seq: 2], 4_200)
      assert a.active.terminating == %{}

      assert {{:reject, :terminate_pending}, _} =
               e131(a, @ip_b, [seq: 3, terminated?: true], 4_201)
    end

    test "pending terminates are tracked only for universes the source sent" do
      {:took_over, a} = e131(arb(rate: 100_000, burst: 100_000), @ip_b, [universe: 1], 0)

      a =
        Enum.reduce(2..500, a, fn u, a ->
          {{:reject, :partial_terminate}, a} =
            e131(a, @ip_b, [universe: u, seq: 1, terminated?: true], u)

          a
        end)

      assert map_size(a.active.terminating) == 0
    end
  end

  describe "sequence tracking" do
    test "covers every universe the active source may track" do
      a = arb(rate: 100_000, burst: 100_000)
      {:took_over, a} = e131(a, @ip_b, [universe: 1, seq: 10], 0)

      a =
        Enum.reduce(2..64, a, fn u, a ->
          {:accept, a} = e131(a, @ip_b, [universe: u, seq: 10], u)
          a
        end)

      a =
        Enum.reduce(1..64, a, fn u, a ->
          {:accept, a} = e131(a, @ip_b, [universe: u, seq: 11], 100 + u)
          a
        end)

      # Universe 1's last number repeated after 63 others: still caught.
      assert {{:reject, :out_of_order}, _} = e131(a, @ip_b, [universe: 1, seq: 11], 200)
    end
  end

  describe "universe limit" do
    test "the active source can't track more than max_universes" do
      {:took_over, a} = e131(arb(max_universes: 3), @ip_b, [universe: 1], 0)
      {:accept, a} = e131(a, @ip_b, [universe: 2], 1)
      {:accept, a} = e131(a, @ip_b, [universe: 3], 2)
      assert {{:reject, :universe_limit}, a2} = e131(a, @ip_b, [universe: 4], 3)
      assert map_size(a2.active.universes) == 3
      # Known universes carry on.
      assert {:accept, _} = e131(a2, @ip_b, [universe: 2, seq: 1], 4)
    end

    test "a universe idle for universe_idle_ms makes room for a new one" do
      a = arb(max_universes: 2, universe_idle_ms: 100)
      {:took_over, a} = e131(a, @ip_b, [universe: 1], 0)
      {:accept, a} = e131(a, @ip_b, [universe: 2], 50)
      {:accept, a} = e131(a, @ip_b, [universe: 1, seq: 1], 60)
      # Universe 2 (seen at 50) is the least recent; idle 99 ms: no room.
      assert {{:reject, :universe_limit}, _} = e131(a, @ip_b, [universe: 3], 149)
      assert {:accept, a} = e131(a, @ip_b, [universe: 3], 150)
      assert a.active.universes |> Map.keys() |> Enum.sort() == [1, 3]
      # Universe 1 is idle by 160 and makes room for universe 2 again,
      # whose numbering was forgotten: seq 0 a second time is accepted.
      assert {{:reject, :universe_limit}, _} = e131(a, @ip_b, [universe: 2, seq: 0], 159)
      assert {:accept, _} = e131(a, @ip_b, [universe: 2, seq: 0], 160)
    end

    test "the idle rule works on a negative clock" do
      t = -5_000_000
      a = arb(max_universes: 1, universe_idle_ms: 100)
      {:took_over, a} = e131(a, @ip_b, [universe: 1], t)
      assert {{:reject, :universe_limit}, _} = e131(a, @ip_b, [universe: 2], t + 99)
      assert {:accept, a} = e131(a, @ip_b, [universe: 2], t + 100)
      assert Map.keys(a.active.universes) == [2]
    end

    test "a stream ends once its remaining universes terminate" do
      a = arb(max_universes: 1, universe_idle_ms: 100, terminate_packets: 1)
      {:took_over, a} = e131(a, @ip_b, [universe: 1], 0)
      {:accept, a} = e131(a, @ip_b, [universe: 2], 100)
      assert {:terminated, _} = e131(a, @ip_b, [universe: 2, seq: 1, terminated?: true], 101)
    end

    test "a flood of universes stays bounded at the default limit" do
      {:took_over, a} = e131(arb(rate: 100_000, burst: 100_000), @ip_b, [universe: 1], 0)

      a =
        Enum.reduce(2..1_000, a, fn u, a ->
          {_result, a} = e131(a, @ip_b, [universe: u], u)
          a
        end)

      assert map_size(a.active.universes) == 64
    end
  end

  describe "silence boundary" do
    test "a terminate after takeover_ms of silence uses the running stream's universes" do
      {:took_over, a} =
        e131(arb(takeover_ms: 2_000, terminate_packets: 1), @ip_b, [universe: 1], 0)

      {:accept, a} = e131(a, @ip_b, [universe: 2], 1)

      assert {{:reject, :partial_terminate}, a} =
               e131(a, @ip_b, [universe: 1, seq: 1, terminated?: true], 2_001)

      assert SourceArbiter.active(a) == {@ip_b, :e131}
      assert {:terminated, _} = e131(a, @ip_b, [universe: 2, seq: 1, terminated?: true], 2_002)
    end

    test "exactly at takeover_ms: a terminate still ends only its universe" do
      {:took_over, a} =
        e131(arb(takeover_ms: 2_000, terminate_packets: 1), @ip_b, [universe: 1], 0)

      {:accept, a} = e131(a, @ip_b, [universe: 2], 0)

      assert {{:reject, :partial_terminate}, _} =
               e131(a, @ip_b, [universe: 1, seq: 1, terminated?: true], 2_000)
    end

    test "a DDP source resuming after silence just continues" do
      {:took_over, a} = SourceArbiter.admit_ddp(arb(takeover_ms: 1_000), @ip_a, 0)
      assert {:accept, _} = SourceArbiter.admit_ddp(a, @ip_a, 5_000)
    end

    test "takeover by another source is at takeover_ms exactly, not before" do
      {:took_over, a} = e131(arb(takeover_ms: 1_000), @ip_a, [cid: @cid_a], 0)
      assert {{:reject, :not_active}, a} = e131(a, @ip_b, [priority: 0], 999)
      assert {:took_over, _} = e131(a, @ip_b, [priority: 0, seq: 1], 1_000)
    end
  end

  describe "sequence check" do
    test "a released source that restarts its numbering is admitted at once" do
      {:took_over, a} = e131(arb(), @ip_b, [seq: 10], 0)
      a = SourceArbiter.release(a, {@ip_b, :e131})
      assert {:took_over, a} = e131(a, @ip_b, [seq: 0], 10)
      assert SourceArbiter.active(a) == {@ip_b, :e131}
      {results, _} = e131_n(a, @ip_b, [seq: 1], 10, 20)
      assert Enum.all?(results, &(&1 == :accept))
    end

    test "a source that takes over again after silence starts with fresh numbering" do
      {:took_over, a} = e131(arb(takeover_ms: 1_000), @ip_b, [seq: 10], 0)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 1_000)
      assert {:took_over, _} = e131(a, @ip_b, [seq: 3], 2_000)
    end

    test "the active source restarting after takeover_ms of silence is a new stream" do
      {:took_over, a} = e131(arb(takeover_ms: 1_000), @ip_b, [seq: 10], 0)
      assert {:took_over, a} = e131(a, @ip_b, [seq: 0], 1_000)
      assert {:accept, _} = e131(a, @ip_b, [seq: 1], 1_001)
    end

    test "a stale challenger streak expires after takeover_ms" do
      {:took_over, a} = e131(arb(takeover_ms: 1_000), @ip_a, [cid: @cid_a, priority: 100], 0)
      {_, a} = e131_n(a, @ip_b, [priority: 150, seq: 10], 3, 10)
      # Keep A alive; B comes back much later, renumbered from 0.
      a =
        Enum.reduce(1..5, a, fn i, a ->
          {:accept, a} = e131(a, @ip_a, [cid: @cid_a, seq: i], i * 900)
          a
        end)

      {results, a} = e131_n(a, @ip_b, [priority: 150, seq: 0], 5, 4_600)
      assert results == List.duplicate({:reject, :not_active}, 4) ++ [:took_over]
      assert SourceArbiter.active(a) == {@ip_b, :e131}
    end

    test "an out-of-order packet from the active source is refused" do
      {:took_over, a} = e131(arb(), @ip_b, [seq: 10], 0)
      assert {{:reject, :out_of_order}, a} = e131(a, @ip_b, [seq: 9], 1)
      assert {:accept, _} = e131(a, @ip_b, [seq: 11], 2)
    end

    test "an out-of-order packet doesn't keep the active source alive" do
      {:took_over, a} = e131(arb(takeover_ms: 1_000), @ip_b, [seq: 10], 0)
      {{:reject, :out_of_order}, a} = e131(a, @ip_b, [seq: 9], 900)
      assert {:took_over, _} = SourceArbiter.admit_ddp(a, @ip_a, 1_000)
    end

    test "runs only after admission: a refused spoof can't push the sequence" do
      {:took_over, a} = e131(arb(), @ip_a, [cid: @cid_a, seq: 10], 0)
      # Another CID claiming seq 100 is refused before the sequence check...
      {{:reject, :not_active}, a} = e131(a, @ip_a, [cid: @cid_b, seq: 100], 1)
      # ...so the real source's next packet is still in order.
      assert {:accept, _} = e131(a, @ip_a, [cid: @cid_a, seq: 11], 2)
    end
  end

  describe "rate limits" do
    test "per-IP limit applies before arbitration and across protocols" do
      a = arb(rate: 1, burst: 2)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      {:accept, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      assert {{:reject, :rate_limited}, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      assert {{:reject, :rate_limited}, _} = e131(a, @ip_a, [], 0)
    end

    test "a rate-limited newcomer can't take over, even after silence" do
      a = arb(rate: 1, burst: 1, takeover_ms: 100, takeover_packets: 1)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      # B spends its only token being refused while A talks...
      {{:reject, :not_active}, a} = e131(a, @ip_b, [], 0)
      # ...so after A's silence its next packet is rate limited, not a takeover.
      assert {{:reject, :rate_limited}, a} = e131(a, @ip_b, [seq: 1], 100)
      assert SourceArbiter.active(a) == {@ip_a, :ddp}
    end

    test "the per-IP limit comes first: a flooding host doesn't spend the global budget" do
      a = arb(rate: 10, burst: 10, global_rate: 1, global_burst: 20)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)

      # B is never active: its 10 per-IP tokens let 10 packets reach the
      # global budget, the other 990 stop at its own limit.
      {results, a} =
        Enum.map_reduce(1..1_000, a, fn _, a -> SourceArbiter.admit_ddp(a, @ip_b, 0) end)

      assert Enum.count(results, &(&1 == {:reject, :not_active})) == 10

      # A spent 1 global token, B 10: a newcomer still finds one.
      a = SourceArbiter.release(a, {@ip_a, :ddp})
      assert {:took_over, _} = SourceArbiter.admit_ddp(a, {192, 168, 1, 12}, 0)
    end

    test "a flood of new addresses never resets the active source's own bucket" do
      a = arb(rate: 1, burst: 5, max_ips: 4, global_rate: 10_000, global_burst: 10_000)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)

      {_, a} =
        Enum.map_reduce(1..4, a, fn _, a -> SourceArbiter.admit_ddp(a, @ip_a, 0) end)

      assert {{:reject, :rate_limited}, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)

      # Within 250 ms; the eviction budget has refilled by 900 ms.
      a =
        Enum.reduce(1..500, a, fn i, a ->
          {_, a} = SourceArbiter.admit_ddp(a, {10, 0, div(i, 256), rem(i, 256)}, div(i, 2))
          a
        end)

      assert RateLimit.size(a.limiter) <= 4
      # 900 ms refilled 0.9 of a token: still limited, not a fresh burst.
      assert {{:reject, :rate_limited}, _} = SourceArbiter.admit_ddp(a, @ip_a, 900)
    end

    test "the ceiling holds the active source too" do
      a = arb(rate: 1_000, burst: 1_000, ceiling_rate: 1, ceiling_burst: 3)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      {:accept, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      {:accept, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      assert {{:reject, :rate_limited}, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)
      assert {:accept, _} = SourceArbiter.admit_ddp(a, @ip_a, 1_000)
    end

    test "the active source is exempt from the global limit" do
      a = arb(global_rate: 1, global_burst: 5, rate: 1_000, burst: 1_000)
      {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_a, 0)

      # Spoofed addresses drain the global budget...
      {_, a} =
        Enum.map_reduce(1..50, a, fn i, a -> SourceArbiter.admit_ddp(a, {10, 0, 0, i}, 0) end)

      # ...and the active source is not held back by it.
      {results, _} =
        Enum.map_reduce(1..100, a, fn _, a -> SourceArbiter.admit_ddp(a, @ip_a, 0) end)

      assert Enum.all?(results, &(&1 == :accept))
    end

    test "the global limit bounds spoofed source addresses" do
      a = arb(global_rate: 1, global_burst: 10)

      {results, _} =
        Enum.map_reduce(1..50, a, fn i, a -> SourceArbiter.admit_ddp(a, {10, 0, 0, i}, 0) end)

      assert Enum.count(results, &(&1 != {:reject, :rate_limited})) == 10
    end
  end

  # The documented bound with the default limits: ceiling_burst +
  # ceiling_rate per second.
  @ceiling_per_second 300 + 1_250
  # And for the active IP, its own bucket's: burst + rate.
  @active_ip_per_second 100 + 250

  # The attack an LRU-evicted active bucket would allow: 64 new spoofed
  # addresses push the active IP's bucket out of the table, then a burst
  # from the active IP finds a fresh one; 15 times in a second.
  test "spoofed addresses can't refill the active IP's bucket" do
    for proto <- [:ddp, :e131] do
      {:took_over, a} = admit(arb(), proto, @ip_a, @cid_a, 0, 0)

      {active, total, _a} =
        Enum.reduce(0..14, {0, 0, a}, fn cycle, acc ->
          t0 = cycle * 65 + 1

          acc =
            Enum.reduce(0..63, acc, fn i, {active, total, a} ->
              {r, a} = admit(a, proto, spoofed_ip(cycle * 64 + i), @cid_b, 0, t0 + i)
              {active, total + passed(r), a}
            end)

          Enum.reduce(0..119, acc, fn i, {active, total, a} ->
            {r, a} = admit(a, proto, @ip_a, @cid_a, rem(cycle * 120 + i + 1, 256), t0 + 64)
            {active + passed(r), total + passed(r), a}
          end)
        end)

      assert active <= @active_ip_per_second
      assert total <= @ceiling_per_second
    end
  end

  defp passed({:reject, :rate_limited}), do: 0
  defp passed(_result), do: 1

  property "an active source at 80 pps keeps its stream while spoofed hosts flood" do
    check all(
            flood_pps <- integer(1_000..20_000),
            spoofed <- integer(1..500),
            proto <- member_of([:ddp, :e131]),
            max_runs: 20
          ) do
      {:took_over, a} = admit(arb(), proto, @ip_a, @cid_a, 0, 0)

      # 3 s: the active source every 12.5 ms, the flood in between from
      # `spoofed` rotating addresses (never the active one).
      {delivered, admitted, a} =
        flood(a, proto, 3, flood_pps, fn i -> spoofed_ip(rem(i, spoofed)) end)

      assert delivered >= 228
      assert Enum.all?(admitted.all, &(&1 <= @ceiling_per_second))
      assert RateLimit.size(a.limiter) <= 64
    end
  end

  defp spoofed_ip(n), do: {10, 0, div(n, 256), rem(n, 256)}

  # Runs `seconds` of the active source at 80 pps plus a flood at
  # `flood_pps` from `ip.(i)`: the active source's accepted packets, the
  # packets that got past the limits in each whole second, the arbiter.
  defp flood(a, proto, seconds, flood_pps, ip) do
    flood_gap = 1_000_000 / flood_pps

    events =
      Enum.map(1..(80 * seconds), &{round(&1 * 12.5), :real, &1}) ++
        Enum.map(1..(flood_pps * seconds), &{round(&1 * flood_gap / 1_000), :flood, &1})

    {delivered, admitted, a} =
      events
      |> Enum.sort()
      |> Enum.reduce({0, %{}, a}, fn {t, who, i}, {n, admitted, a} ->
        {source, cid} = if who == :real, do: {@ip_a, @cid_a}, else: {ip.(i), @cid_b}
        cid = if who == :flood and source == @ip_a, do: @cid_a, else: cid
        {result, a} = admit(a, proto, source, cid, rem(i, 256), t)

        admitted =
          cond do
            result == {:reject, :rate_limited} ->
              admitted

            source == @ip_a ->
              admitted |> bump({:all, div(t, 1_000)}) |> bump({:a, div(t, 1_000)})

            true ->
              bump(admitted, {:all, div(t, 1_000)})
          end

        n = if who == :real and result == :accept, do: n + 1, else: n
        {n, admitted, a}
      end)

    per_second = fn which -> for {{^which, _}, count} <- admitted, do: count end
    {delivered, %{all: per_second.(:all), a: per_second.(:a)}, a}
  end

  defp bump(map, key), do: Map.update(map, key, 1, &(&1 + 1))

  defp admit(a, :ddp, ip, _cid, _seq, now), do: SourceArbiter.admit_ddp(a, ip, now)

  defp admit(a, :e131, ip, cid, seq, now),
    do: SourceArbiter.admit_e131(a, ip, pkt(cid: cid, seq: seq, priority: 200), now)

  test "the smallest max_ips still lets a newcomer take over after silence" do
    {:took_over, a} = SourceArbiter.admit_ddp(arb(max_ips: 2), @ip_a, 0)
    {:accept, a} = SourceArbiter.admit_ddp(a, @ip_a, 1_000)
    assert {:took_over, a} = SourceArbiter.admit_ddp(a, @ip_b, 3_000)
    assert SourceArbiter.active(a) == {@ip_b, :ddp}
  end

  test "validates options" do
    assert {:error, {:bad_option, :takeover_ms}} = SourceArbiter.new(takeover_ms: 0)
    assert {:error, {:bad_option, :takeover_packets}} = SourceArbiter.new(takeover_packets: 0)
    assert {:error, {:bad_option, :rate}} = SourceArbiter.new(rate: 0)
    assert {:error, {:bad_option, :max_ips}} = SourceArbiter.new(max_ips: 0)
    # The active source's IP keeps its bucket: with one slot nobody else
    # could ever be tracked, so no takeover after silence.
    assert {:error, {:bad_option, :max_ips}} = SourceArbiter.new(max_ips: 1)
    assert {:error, {:bad_option, :max_ips}} = SourceArbiter.new(max_ips: :many)
    assert {:error, {:bad_option, :global_rate}} = SourceArbiter.new(global_rate: 0)
    assert {:error, {:bad_option, :global_burst}} = SourceArbiter.new(global_burst: -1)
    assert {:error, {:bad_option, :terminate_packets}} = SourceArbiter.new(terminate_packets: 0)

    assert {:error, {:bad_option, :terminate_window_ms}} =
             SourceArbiter.new(terminate_window_ms: 0)

    assert {:error, {:bad_option, :max_universes}} = SourceArbiter.new(max_universes: 0)
    assert {:error, {:bad_option, :universe_idle_ms}} = SourceArbiter.new(universe_idle_ms: 0)
    assert {:error, {:bad_option, :ceiling_rate}} = SourceArbiter.new(ceiling_rate: 0)
    assert {:error, {:bad_option, :ceiling_burst}} = SourceArbiter.new(ceiling_burst: nil)
    assert {:ok, %{ceiling: %{rate: 1_250, burst: 300}}} = SourceArbiter.new()
    assert {:ok, %{ceiling: %{rate: 1_010, burst: 220}}} = SourceArbiter.new(rate: 10, burst: 20)
    assert {:ok, %{limiter: %{max_keys: 8}}} = SourceArbiter.new(max_ips: 8)
    assert {:ok, %{global: %{rate: 5, burst: 200}}} = SourceArbiter.new(global_rate: 5)
  end

  property "active is nil or the source of the last :took_over, until released/terminated" do
    ips = [@ip_a, @ip_b]

    packet =
      one_of([
        tuple({constant(:ddp), member_of(ips)}),
        tuple(
          {constant(:e131), member_of(ips),
           fixed_map(%{
             cid: member_of([@cid_a, @cid_b]),
             priority: integer(0..200),
             seq: integer(0..255),
             universe: integer(1..3),
             terminated?: frequency([{5, constant(false)}, {1, constant(true)}])
           })}
        ),
        tuple({constant(:release), member_of(ips), member_of([:ddp, :e131])})
      ])

    check all(
            steps <- list_of(tuple({integer(0..1_500), packet}), max_length: 80),
            packets <- integer(1..5),
            restart_ip <- member_of(ips),
            restart_cid <- member_of([@cid_a, @cid_b]),
            restart_seq <- integer(0..255),
            restart_universe <- integer(1..3)
          ) do
      a = arb(takeover_packets: packets, rate: 1_000, burst: 1_000)

      {a, now, _} = run_arbiter_steps(a, steps)

      # Whatever came before, a (re)started sender is admitted on its first
      # packet once the active stream has been quiet for takeover_ms, and
      # its in-order packets keep being accepted.
      p = %{
        cid: restart_cid,
        priority: 100,
        universe: restart_universe,
        terminated?: false,
        seq: restart_seq
      }

      now = now + 2_000
      assert {:took_over, a} = SourceArbiter.admit_e131(a, restart_ip, p, now)

      Enum.reduce(1..3, a, fn i, a ->
        p = %{p | seq: rem(restart_seq + i, 256)}
        assert {:accept, a} = SourceArbiter.admit_e131(a, restart_ip, p, now + i)
        a
      end)
    end
  end

  defp run_arbiter_steps(a, steps) do
    Enum.reduce(steps, {a, 0, nil}, fn {gap, step}, {a, now, expected} ->
      now = now + gap

      {result, a2, source} =
        case step do
          {:ddp, ip} ->
            {r, a2} = SourceArbiter.admit_ddp(a, ip, now)
            {r, a2, {ip, :ddp}}

          {:e131, ip, p} ->
            {r, a2} = SourceArbiter.admit_e131(a, ip, p, now)
            {r, a2, {ip, :e131}}

          {:release, ip, proto} ->
            {:released, SourceArbiter.release(a, {ip, proto}), {ip, proto}}
        end

      expected =
        case result do
          :took_over -> source
          :terminated -> nil
          :released -> if expected == source, do: nil, else: expected
          _ -> expected
        end

      assert SourceArbiter.active(a2) == expected

      if match?({:reject, _}, result),
        do: assert(SourceArbiter.active(a2) == SourceArbiter.active(a))

      {a2, now, expected}
    end)
  end
end
