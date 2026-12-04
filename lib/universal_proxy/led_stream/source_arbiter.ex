defmodule UniversalProxy.LedStream.SourceArbiter do
  @moduledoc """
  Picks the one source whose packets drive the stream, and gates every
  parsed packet before it reaches the frame buffer.

  A source is `{ip, protocol}`; an E1.31 source is also tied to the CID
  it started with (a packet from the same IP under another CID is another
  source). `admit_ddp/3` and `admit_e131/4` run, in this order:

    1. a per-IP limit (`rate`/`burst`, default 250/s, burst 100). The
       active source's IP keeps its bucket: many other senders appearing
       never evict it (see `UniversalProxy.LedStream.RateLimit` for the
       bound on evictions);
    2. a global packet-rate limit (`global_rate`/`global_burst`, default
       1 000/s, burst 200) over all the senders together, spent only by
       packets that passed their own IP's limit, and never by the active
       source (same IP and protocol, and same CID for E1.31): another
       device flooding by mistake can't starve the stream already
       running;
    3. a hard ceiling every admitted packet spends, the active source's
       included (`ceiling_rate`/`ceiling_burst`, default the global plus
       the per-IP figures: 1 250/s, burst 300). Nothing bypasses it, so
       whatever the mix of senders and takeovers, at most
       `ceiling_burst + ceiling_rate * t` packets get past the limits in
       any `t` seconds. With the defaults it doesn't hold back a steady
       active source within its own per-IP limit (the others can spend
       at most the global share of it); just after the active source
       changes, the new one can be held back briefly, by up to its
       burst, while the others' traffic uses the shared ceiling;
    4. arbitration:
       * with no active source, the sender becomes the active one;
       * the active source's packets are accepted (and keep it alive);
       * another source takes over when the active one has been silent
         for `takeover_ms` (default 2 000); so does a silent E1.31
         source itself when it resumes with data (`:took_over`: a new
         stream; its terminate packets and DDP just continue);
       * an E1.31 source with a higher priority (0..200)
         takes over from another E1.31 source only after
         `takeover_packets` (default 5) consecutive higher-priority
         packets, so one stray packet can't take the stream. The
         count restarts on a packet from a different challenger, and on
         the challenger's own packet that doesn't outrank the active
         source; a packet out of order against the challenger's own
         earlier ones (`:out_of_order`) doesn't count, and a streak
         idle for `takeover_ms` starts over. DDP has no priority and is
         never pre-empted by one: E1.31 takes over from DDP (and DDP
         from E1.31) only after silence;
       * everything else is refused (`:not_active`);
    5. for E1.31, the per-source sequence check
       (`UniversalProxy.LedStream.E131.Sequence`, keyed `{ip, cid,
       universe}`), only now that the packet is admitted, so another
       sender reusing the CID can't push the real source's sequence
       ahead. It remembers twice `max_universes` keys, so the active
       source's universes all fit. A stream that has just
       become active (`:took_over`) starts with fresh sequence state for
       its IP and CID. An out-of-order
       packet is refused with no other effect: it neither refreshes the
       active source's silence timer nor counts towards a takeover.

  E1.31 stream termination is per universe: compliant senders send the
  stream-terminated packet three times, so a universe is retired only on
  the `terminate_packets`-th (default 2) terminated packet within
  `terminate_window_ms` (default 1 000) from the active source
  (`{:reject, :terminate_pending}` before that; a data packet for the
  universe cancels it). A terminated packet counts if its sequence
  number is not older than the last one accepted for the universe: the
  same number again counts too, since some senders repeat one number on
  all three (data packets still need a newer number, so a replayed data
  packet is refused). One stray terminated packet ends nothing. The
  stream ends (`:terminated`) only when every universe the source sent
  has been retired (`{:reject, :partial_terminate}` before that). A
  terminated packet never takes over a stream.

  The active source tracks at most `max_universes` (default 64)
  universes. A data packet for one more makes room by dropping the
  universe it sent least recently, if that one has been idle for
  `universe_idle_ms` (default 2 000; it no longer holds the stream
  open), and is refused otherwise (`{:reject, :universe_limit}`). So a
  source can't grow the set (and with it the work an end of stream
  takes) without bound, and a long session moving across many universes
  isn't locked out of new ones.

  Results: `:took_over` (accepted, and the active source just changed:
  reset the `FrameBuffer`), `:accept`, `:terminated` (the active source
  ended its stream: tell the session, reset the buffer), or `{:reject,
  reason}`.

  Scope: these limits protect the stream against accidents on a trusted
  LAN: a device flooding by mistake, a misconfigured or duplicated
  controller, a stray packet. DDP and E1.31 carry no authentication, so
  a LAN host deliberately sending or spoofing lighting packets can
  always take or stop the stream; that is out of scope, and the
  receivers are opt-in for that reason. Pure data: no process, time
  comes in as integer milliseconds from a monotonic clock.
  """

  alias UniversalProxy.LedStream.E131.Sequence
  alias UniversalProxy.LedStream.RateLimit

  @type protocol :: :ddp | :e131
  @type source :: {:inet.ip_address(), protocol()}
  @type reject_reason ::
          :rate_limited
          | :not_active
          | :out_of_order
          | :partial_terminate
          | :terminate_pending
          | :universe_limit
          | :bad_priority
  @type result :: :accept | :took_over | :terminated | {:reject, reject_reason()}

  @type t :: %__MODULE__{
          takeover_ms: pos_integer(),
          takeover_packets: pos_integer(),
          terminate_packets: pos_integer(),
          terminate_window_ms: pos_integer(),
          max_universes: pos_integer(),
          universe_idle_ms: pos_integer(),
          limiter: RateLimit.t(),
          global: RateLimit.t(),
          ceiling: RateLimit.t(),
          sequence: Sequence.t(),
          active:
            nil
            | %{
                source: source(),
                cid: binary() | nil,
                priority: 0..200,
                last_at: integer(),
                universes: %{pos_integer() => last_seen :: integer()},
                terminating: %{pos_integer() => {pos_integer(), integer()}}
              },
          challenger:
            nil
            | %{
                source: source(),
                cid: binary() | nil,
                count: pos_integer(),
                seqs: %{pos_integer() => byte()},
                last_at: integer()
              }
        }

  defstruct takeover_ms: 2_000,
            takeover_packets: 5,
            terminate_packets: 2,
            terminate_window_ms: 1_000,
            max_universes: 64,
            universe_idle_ms: 2_000,
            limiter: %RateLimit{},
            global: %RateLimit{rate: 1_000, burst: 200, max_keys: 1},
            ceiling: %RateLimit{rate: 1_250, burst: 300, max_keys: 1},
            sequence: %Sequence{},
            active: nil,
            challenger: nil

  @doc """
  An arbiter. `opts`: `takeover_ms` (default 2 000), `takeover_packets`
  (5), `terminate_packets` (2), `terminate_window_ms` (1 000),
  `max_universes` (64), `universe_idle_ms` (2 000), `rate`, `burst`,
  `max_ips` (per-IP limit, see `RateLimit.new/1`; `max_ips` at least 2,
  since the active source's IP keeps its slot), `global_rate`,
  `global_burst`, `ceiling_rate`, `ceiling_burst` (default the sums of
  the global and per-IP rates and bursts). `{:error, {:bad_option,
  key}}` on a bad value.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, {:bad_option, atom()}}
  def new(opts \\ []) when is_list(opts) do
    with {:ok, _} <- int_opt(opts, :max_ips, 64, 2, nil),
         {:ok, limiter} <- limiter(opts, rate: :rate, burst: :burst, max_keys: :max_ips),
         {:ok, global} <-
           single(opts, :global_rate, :global_burst, 1_000, 200),
         {:ok, ceiling} <-
           single(
             opts,
             :ceiling_rate,
             :ceiling_burst,
             global.rate + limiter.rate,
             global.burst + limiter.burst
           ),
         {:ok, takeover} <- int_opt(opts, :takeover_ms, 2_000, 1, nil),
         {:ok, packets} <- int_opt(opts, :takeover_packets, 5, 1, nil),
         {:ok, terminates} <- int_opt(opts, :terminate_packets, 2, 1, nil),
         {:ok, window} <- int_opt(opts, :terminate_window_ms, 1_000, 1, nil),
         {:ok, universes} <- int_opt(opts, :max_universes, 64, 1, nil),
         {:ok, idle} <- int_opt(opts, :universe_idle_ms, 2_000, 1, nil) do
      {:ok,
       %__MODULE__{
         limiter: limiter,
         global: global,
         ceiling: ceiling,
         takeover_ms: takeover,
         takeover_packets: packets,
         terminate_packets: terminates,
         terminate_window_ms: window,
         max_universes: universes,
         universe_idle_ms: idle,
         sequence: Sequence.new(universes * 2)
       }}
    end
  end

  @doc "Gates a DDP packet from `ip` at `now` (see the moduledoc)."
  @spec admit_ddp(t(), :inet.ip_address(), integer()) :: {result(), t()}
  def admit_ddp(%__MODULE__{} = arb, ip, now) when is_integer(now),
    do: gate(arb, {ip, :ddp}, nil, 0, nil, now)

  @doc """
  Gates a parsed E1.31 packet (`E131.parse/1`) from `ip` at `now` (see
  the moduledoc). A priority outside 0..200 (which `E131.parse/1` never
  returns) is refused as `:bad_priority`.
  """
  @spec admit_e131(t(), :inet.ip_address(), map(), integer()) :: {result(), t()}
  def admit_e131(%__MODULE__{} = arb, ip, %{cid: cid, priority: p} = packet, now)
      when is_integer(now) and p in 0..200 do
    source = {ip, :e131}

    if packet.terminated? and not active?(arb, source, cid) do
      {{:reject, :not_active}, arb}
    else
      case gate(arb, source, cid, p, packet, now) do
        {{:reject, _} = reject, arb} -> {reject, arb}
        {result, admitted} -> sequence(admitted, arb, ip, packet, result, now)
      end
    end
  end

  def admit_e131(%__MODULE__{} = arb, _ip, %{priority: _}, now) when is_integer(now),
    do: {{:reject, :bad_priority}, arb}

  @doc "Drops `source` if it is the active one (the Hub ended its stream)."
  @spec release(t(), source()) :: t()
  def release(%__MODULE__{active: %{source: source}} = arb, source), do: %{arb | active: nil}
  def release(%__MODULE__{} = arb, _source), do: arb

  @doc "The active source, or `nil`."
  @spec active(t()) :: source() | nil
  def active(%__MODULE__{active: nil}), do: nil
  def active(%__MODULE__{active: %{source: source}}), do: source

  # -- gate ---------------------------------------------------------------

  defp gate(arb, {ip, _} = source, cid, priority, packet, now) do
    active? = active?(arb, source, cid)

    with {:ok, arb} <- limit(arb, :limiter, ip, now, active_ip(arb)),
         {:ok, arb} <- if(active?, do: {:ok, arb}, else: limit(arb, :global, :all, now, nil)),
         {:ok, arb} <- limit(arb, :ceiling, :all, now, nil) do
      arbitrate(arb, source, cid, priority, packet, now)
    else
      {:limited, arb} -> {{:reject, :rate_limited}, arb}
    end
  end

  defp limit(arb, field, key, now, keep) do
    {result, rl} = RateLimit.check(Map.fetch!(arb, field), key, now, keep)
    {result, Map.put(arb, field, rl)}
  end

  defp active_ip(%{active: %{source: {ip, _}}}), do: ip
  defp active_ip(_arb), do: nil

  defp arbitrate(%{active: nil} = arb, source, cid, priority, _packet, now),
    do: take(arb, source, cid, priority, now)

  defp arbitrate(arb, source, cid, priority, packet, now) do
    active = arb.active

    silent? = now - active.last_at >= arb.takeover_ms
    own? = active?(arb, source, cid)

    cond do
      # The silent E1.31 source resuming with data starts a new stream
      # (fresh sequence state, buffer reset). Its terminate packets, and
      # DDP (no sequence numbers), carry on with the running stream.
      own? and silent? and new_stream?(packet) ->
        take(arb, source, cid, priority, now)

      own? ->
        {:accept, %{arb | active: %{active | priority: priority, last_at: now}}}

      # Terminated packets from other sources never get here (admit_e131/4).
      silent? ->
        take(arb, source, cid, priority, now)

      challenges?(arb, source, priority) ->
        challenge(arb, source, cid, priority, packet, now)

      true ->
        {{:reject, :not_active}, %{arb | challenger: drop_streak(arb.challenger, source, cid)}}
    end
  end

  defp new_stream?(%{terminated?: false}), do: true
  defp new_stream?(_packet), do: false

  # The challenger's own non-qualifying packet breaks its streak.
  defp drop_streak(%{source: source, cid: cid}, source, cid), do: nil
  defp drop_streak(challenger, _source, _cid), do: challenger

  defp challenges?(%{active: %{source: {_, :e131}} = active}, {_, :e131}, priority),
    do: priority > active.priority

  defp challenges?(_arb, _source, _priority), do: false

  # Only in-order packets count towards a takeover, judged against the
  # challenger's own sequence numbers (the active source's tracker is not
  # touched). `seqs` holds at most one entry per counted packet, so it is
  # bounded by takeover_packets.
  defp challenge(arb, source, cid, priority, %{universe: u, seq: seq}, now) do
    {count, seqs} =
      case arb.challenger do
        %{source: ^source, cid: ^cid, count: n, seqs: seqs, last_at: at}
        when now - at < arb.takeover_ms ->
          {n, seqs}

        _ ->
          {0, %{}}
      end

    in_order? =
      case seqs do
        %{^u => prev} -> not Sequence.out_of_order?(prev, seq)
        _ -> true
      end

    cond do
      not in_order? ->
        {{:reject, :out_of_order}, arb}

      count + 1 >= arb.takeover_packets ->
        take(arb, source, cid, priority, now)

      true ->
        challenger = %{
          source: source,
          cid: cid,
          count: count + 1,
          seqs: Map.put(seqs, u, seq),
          last_at: now
        }

        {{:reject, :not_active}, %{arb | challenger: challenger}}
    end
  end

  defp take(arb, source, cid, priority, now) do
    active = %{
      source: source,
      cid: cid,
      priority: priority,
      last_at: now,
      universes: %{},
      terminating: %{}
    }

    {:took_over, %{arb | active: active, challenger: nil}}
  end

  defp active?(%{active: %{source: source, cid: cid}}, source, cid), do: true
  defp active?(_arb, _source, _cid), do: false

  # -- E1.31 sequence and termination --------------------------------------

  # `before` is the arbiter ahead of arbitration: an out-of-order packet
  # keeps only the rate-limit charge, not the arbitration it would cause.
  defp sequence(arb, before, ip, packet, result, now) do
    key = {ip, packet.cid, packet.universe}
    cid = packet.cid

    # A stream that just became active starts with fresh numbering; the
    # tracker only judges packets within the current active stream.
    tracker =
      if result == :took_over,
        do: Sequence.drop(arb.sequence, &match?({^ip, ^cid, _}, &1)),
        else: arb.sequence

    case make_room(%{arb | sequence: tracker}, ip, packet, now) do
      :full ->
        # Refused like an out-of-order packet: no arbitration effect.
        {{:reject, :universe_limit},
         %{before | global: arb.global, ceiling: arb.ceiling, limiter: arb.limiter}}

      {:ok, arb} ->
        case Sequence.check(arb.sequence, key, packet.seq, repeat: packet.terminated?) do
          {:out_of_order, seq} ->
            {{:reject, :out_of_order},
             %{arb | sequence: seq, active: before.active, challenger: before.challenger}}

          {:ok, seq} ->
            arb = %{arb | sequence: seq}

            if packet.terminated?,
              do: terminate(arb, key, packet.universe, now),
              else: live(arb, packet.universe, result, now)
        end
    end
  end

  # A data packet for a new universe when the active source already
  # tracks max_universes: drop the least recently sent one if it has been
  # idle for universe_idle_ms, else `:full`. An O(max_universes) scan, only
  # for such packets (which the rate limits bound).
  defp make_room(%{active: active, max_universes: max} = arb, ip, packet, now)
       when not packet.terminated? and map_size(active.universes) >= max and
              not is_map_key(active.universes, packet.universe) do
    {oldest, seen} = Enum.min_by(active.universes, fn {_u, seen} -> seen end)

    if now - seen >= arb.universe_idle_ms do
      active = %{
        active
        | universes: Map.delete(active.universes, oldest),
          terminating: Map.delete(active.terminating, oldest)
      }

      sequence = Sequence.forget(arb.sequence, {ip, active.cid, oldest})
      {:ok, %{arb | active: active, sequence: sequence}}
    else
      :full
    end
  end

  defp make_room(arb, _ip, _packet, _now), do: {:ok, arb}

  defp live(%{active: active} = arb, universe, result, now) do
    active = %{
      active
      | universes: Map.put(active.universes, universe, now),
        terminating: Map.delete(active.terminating, universe)
    }

    {result, %{arb | active: active}}
  end

  defp terminate(%{active: active} = arb, key, universe, now) do
    count =
      case Map.get(active.terminating, universe) do
        {n, first} when now - first <= arb.terminate_window_ms -> {n + 1, first}
        _none_or_stale -> {1, now}
      end

    # A universe the source never sent has nothing to wait for (and so
    # `terminating` stays within `universes`).
    if is_map_key(active.universes, universe) and elem(count, 0) < arb.terminate_packets do
      terminating = Map.put(active.terminating, universe, count)
      {{:reject, :terminate_pending}, %{arb | active: %{active | terminating: terminating}}}
    else
      retire(arb, key, universe)
    end
  end

  defp retire(%{active: active} = arb, key, universe) do
    universes = Map.delete(active.universes, universe)
    arb = %{arb | sequence: Sequence.forget(arb.sequence, key)}

    if map_size(universes) == 0 do
      {:terminated, %{arb | active: nil, challenger: nil}}
    else
      active = %{
        active
        | universes: universes,
          terminating: Map.delete(active.terminating, universe)
      }

      {{:reject, :partial_terminate}, %{arb | active: active}}
    end
  end

  # -- options -----------------------------------------------------------

  defp limiter(opts, names) do
    limiter_opts =
      for {lim_key, opt_key} <- names,
          Keyword.has_key?(opts, opt_key),
          do: {lim_key, Keyword.get(opts, opt_key)}

    case RateLimit.new(limiter_opts) do
      {:ok, rl} -> {:ok, rl}
      {:error, {:bad_option, key}} -> {:error, {:bad_option, Keyword.fetch!(names, key)}}
    end
  end

  # A single-key limiter from `rate_key`/`burst_key`, with defaults.
  defp single(opts, rate_key, burst_key, rate, burst) do
    limiter(
      Keyword.take(opts, [rate_key, burst_key]) ++
        [{rate_key, rate}, {burst_key, burst}, single_keys: 1],
      rate: rate_key,
      burst: burst_key,
      max_keys: :single_keys
    )
  end

  defp int_opt(opts, key, default, min, max) do
    case Keyword.get(opts, key, default) do
      v when is_integer(v) and v >= min and (max == nil or v <= max) -> {:ok, v}
      _ -> {:error, {:bad_option, key}}
    end
  end
end
