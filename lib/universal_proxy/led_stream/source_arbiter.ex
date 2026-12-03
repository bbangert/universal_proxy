defmodule UniversalProxy.LedStream.SourceArbiter do
  @moduledoc """
  Picks the one source whose packets drive the stream, and gates every
  parsed packet before it reaches the frame buffer.

  A source is `{ip, protocol}`; an E1.31 source is also tied to the CID
  it started with (a packet from the same IP under another CID is another
  source). `admit_ddp/3` and `admit_e131/4` run, in this order:

    1. a per-IP limit (`rate`/`burst`, default 250/s, burst 100);
    2. a global packet-rate limit (`global_rate`/`global_burst`, default
       1 000/s, burst 200: spoofed source addresses each get a fresh
       per-IP bucket, this bounds them all), spent only by packets that
       passed their own IP's limit, and never by the active source (same
       IP and protocol, and same CID for E1.31): one host flooding, or
       many spoofed ones, can't starve the stream already running;
    3. arbitration:
       * with no active source, the sender becomes the active one;
       * the active source's packets are accepted (and keep it alive);
       * another source takes over when the active one has been silent
         for `takeover_ms` (default 2 000); so does a silent E1.31
         source itself when it resumes with data (`:took_over`: a new
         stream; its terminate packets and DDP just continue);
       * an E1.31 source with a higher priority (0..200)
         takes over from another E1.31 source only after
         `takeover_packets` (default 5) consecutive higher-priority
         packets, so one stray packet can't hijack the stream. The
         count restarts on a packet from a different challenger, and on
         the challenger's own packet that doesn't outrank the active
         source; a packet out of order against the challenger's own
         earlier ones (`:out_of_order`) doesn't count, and a streak
         idle for `takeover_ms` starts over. DDP has no priority and is
         never pre-empted by one: E1.31 takes over from DDP (and DDP
         from E1.31) only after silence;
       * everything else is refused (`:not_active`);
    4. for E1.31, the per-source sequence check
       (`UniversalProxy.LedStream.E131.Sequence`, keyed `{ip, cid,
       universe}`), only now that the packet is admitted, so a spoofer
       can't push the real source's sequence ahead. A stream that has just
       become active (`:took_over`) starts with fresh sequence state for
       its IP and CID. An out-of-order
       packet is refused with no other effect: it neither refreshes the
       active source's silence timer nor counts towards a takeover.

  E1.31 stream termination is per universe: compliant senders send the
  stream-terminated packet three times, so a universe is retired only on
  the `terminate_packets`-th (default 2) in-order terminated packet
  within `terminate_window_ms` (default 1 000) from the active source
  (`{:reject, :terminate_pending}` before that; a data packet for the
  universe cancels it). One forged packet therefore ends nothing. The
  stream ends (`:terminated`) only when every universe the source sent
  has been retired (`{:reject, :partial_terminate}` before that). A
  terminated packet never takes over a stream.

  The active source tracks at most `max_universes` (default 64)
  universes: a data packet for one more is refused
  (`{:reject, :universe_limit}`), so a source can't grow the set (and
  with it the work an end of stream takes) without bound.

  Results: `:took_over` (accepted, and the active source just changed:
  reset the `FrameBuffer`), `:accept`, `:terminated` (the active source
  ended its stream: tell the session, reset the buffer), or `{:reject,
  reason}`. E1.31 priority is unauthenticated: any LAN host can claim
  200, so `takeover_packets` and silence are the only defences; the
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
          limiter: RateLimit.t(),
          global: RateLimit.t(),
          sequence: Sequence.t(),
          active:
            nil
            | %{
                source: source(),
                cid: binary() | nil,
                priority: 0..200,
                last_at: integer(),
                universes: MapSet.t(pos_integer()),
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
            limiter: %RateLimit{},
            global: %RateLimit{rate: 1_000, burst: 200, max_keys: 1},
            sequence: %Sequence{},
            active: nil,
            challenger: nil

  @doc """
  An arbiter. `opts`: `takeover_ms` (default 2 000), `takeover_packets`
  (5), `terminate_packets` (2), `terminate_window_ms` (1 000),
  `max_universes` (64), `rate`, `burst`, `max_ips`
  (per-IP limit, see `RateLimit.new/1`), `global_rate`, `global_burst`.
  `{:error, {:bad_option, key}}` on a bad value.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, {:bad_option, atom()}}
  def new(opts \\ []) when is_list(opts) do
    with {:ok, limiter} <- limiter(opts, rate: :rate, burst: :burst, max_keys: :max_ips),
         {:ok, global} <-
           limiter(
             Keyword.take(opts, [:global_rate, :global_burst]) ++
               [global_rate: 1_000, global_burst: 200, global_keys: 1],
             rate: :global_rate,
             burst: :global_burst,
             max_keys: :global_keys
           ),
         {:ok, takeover} <- int_opt(opts, :takeover_ms, 2_000, 1, nil),
         {:ok, packets} <- int_opt(opts, :takeover_packets, 5, 1, nil),
         {:ok, terminates} <- int_opt(opts, :terminate_packets, 2, 1, nil),
         {:ok, window} <- int_opt(opts, :terminate_window_ms, 1_000, 1, nil),
         {:ok, universes} <- int_opt(opts, :max_universes, 64, 1, nil) do
      {:ok,
       %__MODULE__{
         limiter: limiter,
         global: global,
         takeover_ms: takeover,
         takeover_packets: packets,
         terminate_packets: terminates,
         terminate_window_ms: window,
         max_universes: universes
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
    case RateLimit.check(arb.limiter, ip, now) do
      {:limited, limiter} ->
        {{:reject, :rate_limited}, %{arb | limiter: limiter}}

      {:ok, limiter} ->
        arb = %{arb | limiter: limiter}

        if active?(arb, source, cid) do
          arbitrate(arb, source, cid, priority, packet, now)
        else
          case RateLimit.check(arb.global, :all, now) do
            {:limited, global} ->
              {{:reject, :rate_limited}, %{arb | global: global}}

            {:ok, global} ->
              arbitrate(%{arb | global: global}, source, cid, priority, packet, now)
          end
        end
    end
  end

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
      universes: MapSet.new(),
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

    if over_limit?(arb, packet) do
      # Refused like an out-of-order packet: no arbitration effect.
      {{:reject, :universe_limit}, %{before | global: arb.global, limiter: arb.limiter}}
    else
      case Sequence.check(tracker, key, packet.seq) do
        {:out_of_order, seq} ->
          {{:reject, :out_of_order},
           %{arb | sequence: seq, active: before.active, challenger: before.challenger}}

        {:ok, seq} ->
          arb = %{arb | sequence: seq}

          if packet.terminated?,
            do: terminate(arb, key, packet.universe, now),
            else: live(arb, packet.universe, result)
      end
    end
  end

  # A new universe for an active source already tracking max_universes.
  defp over_limit?(%{active: active, max_universes: max}, %{terminated?: false, universe: u}),
    do: not MapSet.member?(active.universes, u) and MapSet.size(active.universes) >= max

  defp over_limit?(_arb, _packet), do: false

  defp live(%{active: active} = arb, universe, result) do
    active = %{
      active
      | universes: MapSet.put(active.universes, universe),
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
    if MapSet.member?(active.universes, universe) and elem(count, 0) < arb.terminate_packets do
      terminating = Map.put(active.terminating, universe, count)
      {{:reject, :terminate_pending}, %{arb | active: %{active | terminating: terminating}}}
    else
      retire(arb, key, universe)
    end
  end

  defp retire(%{active: active} = arb, key, universe) do
    universes = MapSet.delete(active.universes, universe)
    arb = %{arb | sequence: Sequence.forget(arb.sequence, key)}

    if MapSet.size(universes) == 0 do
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

  defp int_opt(opts, key, default, min, max) do
    case Keyword.get(opts, key, default) do
      v when is_integer(v) and v >= min and (max == nil or v <= max) -> {:ok, v}
      _ -> {:error, {:bad_option, key}}
    end
  end
end
