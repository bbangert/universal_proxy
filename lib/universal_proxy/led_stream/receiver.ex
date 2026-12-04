defmodule UniversalProxy.LedStream.Receiver do
  # VintageNet is target-only: `apply/3` keeps the compiler and Dialyzer from
  # resolving it on host, where every call is gated by Code.ensure_loaded?/1.
  # credo:disable-for-this-file Credo.Check.Refactor.Apply
  @moduledoc """
  One UDP listener for one LED stream protocol: DDP (`protocol: :ddp`,
  UDP 4048, unicast) or E1.31 (`protocol: :e131`, UDP 5568, unicast and
  multicast `239.255.<hi>.<lo>` per universe). Started and stopped by
  `UniversalProxy.LedStream.Receivers.Manager` as the Store settings say.

  ## Per packet

    1. **Allowlist** (`:allowed_sources`, `SourceFilter`): a packet from
       a source address not on it is dropped before anything else
       (`filtered`). Empty = any host.
    2. **Parse** (`Ddp.parse/1`, `E131.parse/2` without the source name).
       A malformed packet is counted (`malformed`, logged rate limited)
       and never arbitrated, so garbage can't make its sender the active
       source. Well-formed traffic of a kind the receivers don't use is
       counted quietly (`unsupported`): DDP queries, replies, storage
       and the control, config and status ids (246, 250, 251); E1.31
       sync and discovery packets, data with another start code (such
       as per-address priority), preview data. Parsing comes before the
       rate limit because the arbiter needs the E1.31 header (CID,
       priority, universe); it is a bounded binary match.
    3. **Useful?** A packet that can't contribute to a frame is dropped
       (`ignored`) before it can claim anything: an E1.31 packet for a
       universe outside `:universes` or a data packet with no slots (a
       terminate packet carries none and still counts), a DDP packet
       whose data lands nowhere in the frame buffer (empty, or past its
       end) unless it is a push from the active DDP source with a frame
       buffered (which re-emits that frame).
    4. **Rate limit and arbitrate** (`SourceArbiter`): a per-IP token
       bucket, a global one the active source is exempt from, and a hard
       ceiling every admitted packet spends (`rate_limited`); the sticky
       active source, E1.31 priority takeover, sequence checks
       (`out_of_order`), per-universe termination (two terminated
       packets, the same sequence number repeated included), the active
       source's universe cap (`universe_limit`: more universes than the
       arbiter tracks, none idle). Anything else refused counts as
       `not_active`.
    5. **Claim** (`Receiver.Claim`): the receivers of the two protocols
       share one claim, so only one protocol feeds the Hub; the other
       takes over after the holder has been silent `takeover_ms`. A
       sender refused here (`not_active`) is dropped from this
       receiver's arbiter again, so it doesn't show as the active source
       or keep this protocol's other senders out.
    6. **Assemble** into a bounded `FrameBuffer` (reset whenever the
       source changes): a DDP frame completes on its push packet. An
       E1.31 frame completes on the packet for the highest universe of
       a refresh (learned from the stream: a universe higher than any
       seen since the reset, or the last one before the numbering
       starts over), so a frame never mixes the universes of two
       refreshes for a sender sending them in ascending order. After a
       reset, a frame goes out only once the universes below its own
       have come in since (or a whole refresh went by), so a stream
       taken over in the middle of a refresh doesn't black out the
       pixels ahead of it. The first frame of a stream starting at its
       first universe goes out at once.
    7. **Decimate**: the completed frame waits in one slot (latest wins)
       until the packets already in the mailbox are handled, then goes
       to the Hub (`Hub.frame/2`, itself latest-wins at the caller). No
       queue of frames forms anywhere. `frames` counts those the Hub
       took, `dropped` those it didn't (not running).

  An E1.31 stream terminated by the active source (every universe it
  sent) is handed to the Hub (`Hub.terminated/1`) after any frame still
  waiting. The Hub maps pixels onto bulbs with its own `PixelMap`.

  ## Scope and bounds

  The receivers are for a trusted LAN and are opt-in (off by default).
  Their limits guard the stream against accidents there: a device
  flooding by mistake, a misconfigured or duplicated controller, a stray
  packet. DDP and E1.31 carry no authentication, so a LAN host
  deliberately sending or spoofing lighting packets can always take or
  stop the stream; that is out of scope. The allowlist
  (`allowed_sources`) keeps out devices that stream here by mistake, and
  enabling only the protocol in use (`protocols`) narrows what is
  accepted at all.

  Memory is bounded: the socket delivers at most
  `:active` packets before it must be re-armed (`{:active, N}`, re-armed
  on `:udp_passive`) and its kernel buffer is small (`:recbuf`), the
  frame buffer holds at most `:max_pixels`, the arbiter's buckets,
  sequence trackers and universes are capped, and one frame waits at
  most. Every packet and every frame handed over runs under a guard:
  anything raised counts as `errors` and the receiver carries on.
  Nothing from a packet becomes an atom. Logging is rate limited per
  kind (`:log_interval_ms`, 60 s), with a count of what was suppressed.

  ## Sockets

  The socket binds `:ip`, by default `{0, 0, 0, 0}`: every IPv4
  interface (Ethernet, Wi-Fi, and any USB gadget or VPN interface), as
  LED controllers on the LAN expect (the streaming apps address the
  device by any of its addresses). IPv6 isn't served. A bind that fails
  (the port in use, no address yet) is logged once and retried with a
  backoff (`:retry_ms` 1 s, doubling to `:max_retry_ms` 30 s); a closed
  socket is reopened the same way, the backoff going back to its start
  only once a socket stayed up `:stable_ms` (30 s). A receive error
  (`udp_error`, such as a transient `ENOBUFS`) leaves a UDP socket open:
  it is counted (`socket_errors`) and the socket kept, unless it is in
  fact gone. The receiver never crashes for any of these.

  E1.31 multicast: the socket joins `239.255.hi.lo` for each universe in
  `:universes` on every interface that is up, multicast-capable, not
  loopback and has an IPv4 address. Joins are by interface index
  (`ip_mreqn`), as the kernel keys memberships: one per interface,
  whatever its addresses, so a membership outlives an address change (a
  DHCP renewal) and a second address doesn't double it. The groups are
  joined again (leaving those on interfaces gone) when an interface's
  addresses change (VintageNet `["interface", _, "addresses"]`), every
  `:rescan_ms` (30 s) as a fallback, and after a reopen. A join refused
  is retried on the next of those; `EADDRINUSE` (already a member)
  counts as joined. The inet driver doesn't pass the kernel's refusals
  on (`:inet.setopts/2` answers `:ok`), so `join_failures` counts only
  those a membership function reports. Linux allows a socket
  `net.ipv4.igmp_max_memberships` memberships (20 by default; read from
  `/proc` at start, or `:max_memberships`): the first universes that
  fit on every interface are joined, the rest are served by unicast only
  (`unicast_only` in `status/2`, logged once at warning level whenever
  that set changes).

  ## Ending the stream

  The receiver traps exits, so a stop (the setting going off, a settings
  change, a shutdown) or a crash runs `terminate/2`: when this receiver
  holds the claim it tells the Hub the stream ended and, once the Hub
  has handled that (at most 500 ms), releases the claim, so the bulbs
  are restored at once instead of after the Hub's silence timeout (and
  the other protocol's first frame can't be taken as the end of this
  stream). A receiver killed outright skips that; the Manager,
  which monitors it, does the same on its DOWN.

  Options: `:protocol` (required), `:port` (4048 / 5568; 0 picks one),
  `:ip`, `:hub` (`{module, server}`, default `{Hub, Hub}`: `module`
  exports `frame/2` and `terminated/1`; for the Hub, `server` is its
  registered name, as `Hub.frame/2` takes frames only by name),
  `:claim` (default a private
  one), `:clock` (monotonic ms), `:send_after` (`(pid, message, ms) ->
  term`, default `Process.send_after/3`), `:active` (32), `:recbuf`
  (32 768), `:max_pixels` (512), `:arbiter` (`SourceArbiter.new/1`
  options), `:allowed_sources` (`[]`), `:start_universe` (1),
  `:universes` (default as many from `:start_universe` as `:max_pixels`
  needs, at most 64), `:interfaces` (`-> [{name, index}]`, default the
  interfaces described above), `:membership` (`(socket, :add | :drop,
  group, index) -> :ok | {:error, reason}`),
  `:max_memberships`, `:retry_ms`, `:max_retry_ms`, `:stable_ms`,
  `:rescan_ms`, `:log_interval_ms`, `:name`.
  """

  use GenServer

  require Logger

  alias UniversalProxy.LedStream.{Ddp, E131, FrameBuffer, Hub, SourceArbiter, SourceFilter}
  alias UniversalProxy.LedStream.Receiver.Claim

  @ports %{ddp: 4048, e131: 5568}
  @addresses_topic ["interface", :_, "addresses"]
  @pixels_per_universe 170
  @max_universes 64
  @igmp_max_memberships "/proc/sys/net/ipv4/igmp_max_memberships"
  @default_max_memberships 20
  @banner_limit 200
  # E1.31 root vector of sync and universe discovery packets.
  @e131_extended 8
  # DDP control, config and status destination ids (JSON).
  @ddp_control_ids [246, 250, 251]
  # Until a reset's first packet.
  @no_refresh %{top: nil, last: nil, wrapped?: false, seen: MapSet.new()}

  @defaults [
    ip: {0, 0, 0, 0},
    active: 32,
    recbuf: 32_768,
    max_pixels: 512,
    start_universe: 1,
    allowed_sources: [],
    retry_ms: 1_000,
    max_retry_ms: 30_000,
    stable_ms: 30_000,
    rescan_ms: 30_000,
    log_interval_ms: 60_000
  ]

  @counters [
    :received,
    :filtered,
    :malformed,
    :unsupported,
    :ignored,
    :rate_limited,
    :not_active,
    :out_of_order,
    :universe_limit,
    :accepted,
    :frames,
    :dropped,
    :terminated,
    :errors,
    :socket_errors,
    :bind_failures,
    :join_failures
  ]

  @type protocol :: :ddp | :e131

  @type status :: %{
          protocol: protocol(),
          ip: :inet.ip4_address(),
          port: :inet.port_number() | nil,
          claim?: boolean(),
          active_source: SourceArbiter.source() | nil,
          universes: [pos_integer()],
          unicast_only: [pos_integer()],
          max_memberships: non_neg_integer(),
          joined: non_neg_integer(),
          counters: %{atom() => non_neg_integer()}
        }

  # -- Client API --

  @doc "Starts a receiver (see the moduledoc for `opts`)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  The receiver's bound port, active source, multicast state and counters:
  `received`, then where each packet went (`filtered` by the allowlist,
  `malformed`, `unsupported`, `ignored` as useless, `rate_limited`,
  `not_active`, `out_of_order`, `universe_limit`, or `accepted`),
  `frames` the Hub took and `dropped` ones it didn't (not running) or
  this receiver no longer held the claim for when they were due,
  `terminated` streams, `errors` (raised and caught), `socket_errors`
  (receive errors and lost sockets), `bind_failures`, `join_failures`. `{:error, :not_running}` when it is
  down, `{:error, :timeout}` when it doesn't answer in time (wedged, not
  off).
  """
  @spec status(GenServer.server(), timeout()) ::
          {:ok, status()} | {:error, :not_running | :timeout}
  def status(server, timeout \\ 1_000) do
    {:ok, GenServer.call(server, :status, timeout)}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_running}
  end

  @doc "The well-known UDP port of `protocol`."
  @spec default_port(protocol()) :: :inet.port_number()
  def default_port(protocol), do: Map.fetch!(@ports, protocol)

  @doc """
  The E1.31 universes holding `max_pixels` pixels from `start` (170 per
  universe), at most #{@max_universes} and never past 63 999.
  """
  @spec universes(pos_integer(), pos_integer()) :: [pos_integer()]
  def universes(max_pixels, start \\ 1) when max_pixels > 0 and start in 1..63_999 do
    count = min(div(max_pixels + @pixels_per_universe - 1, @pixels_per_universe), @max_universes)
    Enum.to_list(start..min(start + count - 1, 63_999))
  end

  @doc """
  The kernel's limit of multicast memberships per socket
  (`net.ipv4.igmp_max_memberships`), #{@default_max_memberships} when it
  can't be read.
  """
  @spec max_memberships() :: non_neg_integer()
  def max_memberships do
    with {:ok, text} <- File.read(@igmp_max_memberships),
         {n, _} when n >= 0 <- Integer.parse(String.trim(text)) do
      n
    else
      _ -> @default_max_memberships
    end
  end

  # -- Server --

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    opts = Keyword.merge(@defaults, opts)
    protocol = Keyword.fetch!(opts, :protocol)

    with {:ok, arbiter} <- SourceArbiter.new(Keyword.get(opts, :arbiter, [])),
         {:ok, allow} <- SourceFilter.new(Keyword.fetch!(opts, :allowed_sources)) do
      {:ok, new_state(protocol, arbiter, allow, opts), {:continue, :open}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp new_state(protocol, arbiter, allow, opts) when protocol in [:ddp, :e131] do
    max_pixels = Keyword.fetch!(opts, :max_pixels)
    start = Keyword.fetch!(opts, :start_universe)

    universes =
      opts
      |> Keyword.get_lazy(:universes, fn -> universes(max_pixels, start) end)
      |> Enum.filter(&(is_integer(&1) and &1 in 1..63_999))
      |> Enum.uniq()
      |> Enum.take(@max_universes)
      |> Enum.sort()

    %{
      protocol: protocol,
      ip: Keyword.fetch!(opts, :ip),
      port: Keyword.get(opts, :port, default_port(protocol)),
      hub: Keyword.get(opts, :hub, {Hub, Hub}),
      claim: Keyword.get_lazy(opts, :claim, &Claim.new/0),
      clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
      send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
      active: Keyword.fetch!(opts, :active),
      recbuf: Keyword.fetch!(opts, :recbuf),
      takeover_ms: arbiter.takeover_ms,
      arbiter: arbiter,
      allow: allow,
      buffer: FrameBuffer.new(max_pixels),
      max_bytes: max_pixels * 3,
      start_universe: start,
      universes: universes,
      universe_set: MapSet.new(universes),
      interfaces: Keyword.get(opts, :interfaces, &interfaces/0),
      membership: Keyword.get(opts, :membership, &membership/4),
      max_memberships: Keyword.get_lazy(opts, :max_memberships, &max_memberships/0),
      unicast_only: [],
      retry_ms: Keyword.fetch!(opts, :retry_ms),
      max_retry_ms: Keyword.fetch!(opts, :max_retry_ms),
      stable_ms: Keyword.fetch!(opts, :stable_ms),
      rescan_ms: Keyword.fetch!(opts, :rescan_ms),
      log_interval_ms: Keyword.fetch!(opts, :log_interval_ms),
      socket: nil,
      bound_port: nil,
      opened_at: nil,
      failures: 0,
      bind_warned?: false,
      retry: nil,
      joined: MapSet.new(),
      pending: nil,
      flush?: false,
      refresh: @no_refresh,
      logged: %{},
      counters: Map.new(@counters, &{&1, 0})
    }
  end

  @impl GenServer
  def handle_continue(:open, state) do
    if state.protocol == :e131 do
      subscribe_addresses()
      schedule_rescan(state)
    end

    {:noreply, open(state)}
  end

  @impl GenServer
  def handle_call(:status, _from, state) do
    e131? = state.protocol == :e131

    reply = %{
      protocol: state.protocol,
      ip: state.ip,
      port: state.bound_port,
      claim?: Claim.owner(state.claim) == state.protocol,
      active_source: SourceArbiter.active(state.arbiter),
      universes: if(e131?, do: state.universes, else: []),
      unicast_only: state.unicast_only,
      max_memberships: state.max_memberships,
      joined: MapSet.size(state.joined),
      counters: state.counters
    }

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info({:udp, socket, ip, _port, data}, %{socket: socket} = state),
    do: {:noreply, guarded(state, ip, data)}

  def handle_info({:udp_passive, socket}, %{socket: socket} = state) do
    case :inet.setopts(socket, active: state.active) do
      :ok -> {:noreply, state}
      {:error, reason} -> {:noreply, socket_lost(state, reason)}
    end
  end

  # A receive error leaves a UDP socket open: only one that is gone (it
  # has no port any more) is reopened.
  def handle_info({:udp_error, socket, reason}, %{socket: socket} = state) do
    case :inet.port(socket) do
      {:ok, _port} ->
        {:noreply,
         state
         |> count(:socket_errors)
         |> log_limited(:socket, :warning, fn ->
           "LedStream.Receiver #{state.protocol}: receive error (#{inspect(reason)})"
         end)}

      {:error, _gone} ->
        {:noreply, socket_lost(state, reason)}
    end
  end

  def handle_info({:udp_closed, socket}, %{socket: socket} = state),
    do: {:noreply, socket_lost(state, :closed)}

  def handle_info({:EXIT, socket, reason}, %{socket: socket} = state),
    do: {:noreply, socket_lost(state, {:closed, reason})}

  def handle_info(:flush, state), do: {:noreply, flush(state)}

  def handle_info({:retry, ref}, %{retry: ref} = state),
    do: {:noreply, open(%{state | retry: nil})}

  def handle_info(:rescan, state) do
    schedule_rescan(state)
    {:noreply, join(state)}
  end

  def handle_info({VintageNet, ["interface", _ifname, "addresses"], _old, _new, _meta}, state),
    do: {:noreply, join(state)}

  # Stale sockets' messages, stale retries, links of closed ports.
  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    end_stream(state)
    if state.socket, do: :gen_udp.close(state.socket)
    :ok
  end

  # -- Packets --

  # The guard: nothing in a packet may crash the receiver.
  defp guarded(state, ip, data) do
    state = count(state, :received)

    try do
      packet(state, ip, data)
    rescue
      error -> caught(state, "packet from #{format_ip(ip)}", :error, error)
    catch
      kind, reason -> caught(state, "packet from #{format_ip(ip)}", kind, reason)
    end
  end

  defp caught(state, what, kind, reason) do
    banner = kind |> Exception.format_banner(reason) |> String.slice(0, @banner_limit)

    state
    |> count(:errors)
    |> log_limited(:errors, :error, fn ->
      "LedStream.Receiver #{state.protocol}: #{what} raised: #{banner}"
    end)
  end

  defp packet(state, ip, data) do
    if SourceFilter.allowed?(state.allow, ip) do
      case parse(state.protocol, data) do
        {:ok, packet} ->
          if useful?(state, ip, packet),
            do: admit(state, ip, packet, now(state)),
            else: count(state, :ignored)

        {:error, reason} ->
          if unsupported?(state.protocol, reason, data),
            do: count(state, :unsupported),
            else: malformed(state, ip, reason)
      end
    else
      count(state, :filtered)
    end
  end

  defp parse(:ddp, data), do: Ddp.parse(data)
  defp parse(:e131, data), do: E131.parse(data, source_name: false)

  defp malformed(state, ip, reason) do
    state
    |> count(:malformed)
    |> log_limited(:malformed, :warning, fn ->
      "LedStream.Receiver #{state.protocol}: malformed packet from " <>
        "#{format_ip(ip)} (#{inspect(reason)})"
    end)
  end

  # Well-formed traffic of a kind the receivers don't use (see the
  # moduledoc), as opposed to a broken packet.
  defp unsupported?(:ddp, reason, _data) when reason in [:query, :reply, :storage], do: true
  defp unsupported?(:ddp, {:unsupported_id, id}, _data) when id in @ddp_control_ids, do: true
  defp unsupported?(:e131, {:bad_vector, :root, @e131_extended}, _data), do: true
  defp unsupported?(:e131, {:start_code, _code}, _data), do: true
  defp unsupported?(:e131, :preview, _data), do: true

  # A sync packet is shorter than any data packet.
  defp unsupported?(
         :e131,
         :short,
         <<0x0010::16, 0::16, _acn::binary-size(12), _length::16, @e131_extended::32, _::binary>>
       ),
       do: true

  defp unsupported?(_protocol, _reason, _data), do: false

  # Only packets that can add to a frame may arbitrate and claim.
  defp useful?(%{protocol: :e131} = state, _ip, %{universe: universe} = packet),
    do:
      MapSet.member?(state.universe_set, universe) and (packet.terminated? or packet.data != <<>>)

  defp useful?(%{protocol: :ddp} = state, ip, %{offset: offset, data: data, push?: push?}) do
    (data != <<>> and offset < state.max_bytes) or
      (push? and SourceArbiter.active(state.arbiter) == {ip, :ddp} and
         FrameBuffer.pixels(state.buffer) != <<>>)
  end

  defp admit(state, ip, packet, now) do
    {result, arbiter} =
      case state.protocol do
        :ddp -> SourceArbiter.admit_ddp(state.arbiter, ip, now)
        :e131 -> SourceArbiter.admit_e131(state.arbiter, ip, packet, now)
      end

    state = %{state | arbiter: arbiter}

    case result do
      :accept ->
        claim(state, ip, packet, now)

      :took_over ->
        claim(reset(state), ip, packet, now)

      :terminated ->
        terminated(state)

      {:reject, :rate_limited} ->
        count(state, :rate_limited)

      {:reject, :out_of_order} ->
        count(state, :out_of_order)

      {:reject, :universe_limit} ->
        count(state, :universe_limit)

      # A priority past 200, which E131.parse/2 already refuses itself.
      {:reject, :bad_priority} ->
        count(state, :malformed)

      # A terminate of the active source that doesn't end its stream yet.
      {:reject, reason} when reason in [:partial_terminate, :terminate_pending] ->
        count(state, :accepted)

      {:reject, _not_active} ->
        count(state, :not_active)
    end
  end

  defp claim(state, ip, packet, now) do
    case Claim.acquire(state.claim, state.protocol, now, state.takeover_ms) do
      :held ->
        state |> count(:accepted) |> assemble(packet)

      :acquired ->
        state |> reset() |> count(:accepted) |> assemble(packet)

      # The other protocol feeds the Hub: this sender isn't active here
      # either (the next packet arbitrates afresh).
      :busy ->
        arbiter = SourceArbiter.release(state.arbiter, {ip, state.protocol})
        count(%{state | arbiter: arbiter}, :not_active)
    end
  end

  defp assemble(%{protocol: :ddp} = state, packet) do
    case Ddp.assemble(state.buffer, packet) do
      {:frame, rgb, buffer} -> pending(%{state | buffer: buffer}, rgb)
      {:more, buffer} -> %{state | buffer: buffer}
    end
  end

  defp assemble(%{protocol: :e131} = state, %{universe: universe} = packet) do
    case E131.assemble(state.buffer, packet, state.start_universe) do
      {:frame, _rgb, buffer} -> refresh(%{state | buffer: buffer}, state.buffer, universe)
      {:ignore, buffer} -> %{state | buffer: buffer}
    end
  end

  # When an E1.31 frame is complete (see the moduledoc). `before` is the
  # buffer ahead of this packet: when the stream sends fewer universes
  # than before, the numbering starting over ends the refresh it holds.
  defp refresh(state, before, universe) do
    %{top: top, last: last, wrapped?: wrapped?, seen: seen} = old = state.refresh
    wrap? = last != nil and universe <= last
    shrunk? = wrap? and last < top

    state =
      if shrunk? and complete?(old, last, state.start_universe),
        do: pending(state, FrameBuffer.pixels(before)),
        else: state

    top = max(if(shrunk?, do: last, else: top || universe), universe)
    wrapped? = wrapped? or wrap?
    seen = if wrapped?, do: MapSet.new(), else: MapSet.put(seen, universe)
    refresh = %{top: top, last: universe, wrapped?: wrapped?, seen: seen}
    state = %{state | refresh: refresh}

    if universe >= top and complete?(refresh, universe, state.start_universe),
      do: pending(state, FrameBuffer.pixels(state.buffer)),
      else: state
  end

  # Every universe up to `universe` came in since the reset (a whole
  # refresh going by counts for all of them).
  defp complete?(%{wrapped?: true}, _universe, _start), do: true

  defp complete?(%{seen: seen}, universe, start),
    do: Enum.all?(start..universe//1, &MapSet.member?(seen, &1))

  # Latest wins: the flush notice queues behind the packets already in
  # the mailbox, so a batch of them hands the Hub one frame.
  defp pending(%{flush?: true} = state, rgb), do: %{state | pending: rgb}

  defp pending(state, rgb) do
    send(self(), :flush)
    %{state | pending: rgb, flush?: true}
  end

  defp flush(%{pending: nil} = state), do: %{state | flush?: false}

  # The claim was checked when the frame was admitted; a receiver held up
  # past `takeover_ms` since may have lost it, and its frame must not
  # overwrite the other protocol's.
  defp flush(%{protocol: protocol} = state) do
    if Claim.owner(state.claim) == protocol,
      do: hand_over(state),
      else: count(%{state | pending: nil, flush?: false}, :dropped)
  end

  defp hand_over(%{hub: {hub, server}} = state) do
    rgb = state.pending
    state = %{state | pending: nil, flush?: false}

    try do
      case hub.frame(rgb, server) do
        :ok -> count(state, :frames)
        :dropped -> count(state, :dropped)
        other -> caught(state, "handing a frame over", :error, {:bad_return, other})
      end
    rescue
      error -> caught(state, "handing a frame over", :error, error)
    catch
      kind, reason -> caught(state, "handing a frame over", kind, reason)
    end
  end

  defp terminated(state) do
    state = if Claim.owner(state.claim) == state.protocol, do: flush(state), else: state
    end_stream(state)
    state |> reset() |> count(:terminated)
  end

  # Tells the Hub the stream ended, if this receiver was feeding it:
  # while still holding the claim, and frees it once the Hub has handled
  # that (`Hub.terminated/1` waits up to 500 ms), so the other protocol's
  # first frame can't be taken as this stream's. The claim is freed even
  # if the Hub module raises.
  defp end_stream(%{hub: {hub, server}} = state) do
    if Claim.owner(state.claim) == state.protocol do
      try do
        hub.terminated(server)
      after
        Claim.release(state.claim, state.protocol)
      end
    end

    :ok
  end

  defp reset(state),
    do: %{state | buffer: FrameBuffer.reset(state.buffer), pending: nil, refresh: @no_refresh}

  # -- Socket --

  defp open(state) do
    options = [:binary, active: state.active, recbuf: state.recbuf, ip: state.ip]

    case :gen_udp.open(state.port, options) do
      {:ok, socket} ->
        {:ok, port} = :inet.port(socket)

        state =
          if state.failures > 0,
            do:
              log_limited(state, :listening, :info, fn ->
                "LedStream.Receiver #{state.protocol}: listening on UDP #{port}"
              end),
            else: state

        join(%{
          state
          | socket: socket,
            bound_port: port,
            opened_at: now(state),
            bind_warned?: false,
            joined: MapSet.new()
        })

      {:error, reason} ->
        unless state.bind_warned?,
          do:
            Logger.warning(
              "LedStream.Receiver #{state.protocol}: can't open UDP #{state.port} " <>
                "(#{inspect(reason)}); retrying"
            )

        %{state | bind_warned?: true} |> count(:bind_failures) |> retry()
    end
  end

  defp socket_lost(state, reason) do
    if state.socket, do: :gen_udp.close(state.socket)

    # A socket that stayed up a while starts the backoff over.
    failures =
      if state.opened_at && now(state) - state.opened_at >= state.stable_ms,
        do: 0,
        else: state.failures

    state
    |> count(:socket_errors)
    |> log_limited(:socket, :warning, fn ->
      "LedStream.Receiver #{state.protocol}: socket lost (#{inspect(reason)}); reopening"
    end)
    |> Map.merge(%{
      socket: nil,
      bound_port: nil,
      opened_at: nil,
      failures: failures,
      joined: MapSet.new()
    })
    |> retry()
  end

  defp retry(state) do
    delay = min(state.max_retry_ms, state.retry_ms * Integer.pow(2, min(state.failures, 16)))
    ref = make_ref()
    state.send_after.(self(), {:retry, ref}, delay)
    %{state | retry: ref, failures: state.failures + 1}
  end

  # -- Multicast (E1.31) --

  # Memberships are keyed `{group, interface index}`, as the kernel's.
  defp join(%{protocol: :e131, socket: socket} = state) when socket != nil do
    interfaces = interfaces(state)
    names = Map.new(interfaces, fn {name, index} -> {index, name} end)

    # Every interface carries the same groups, within the socket's limit.
    fits =
      if interfaces == [],
        do: length(state.universes),
        else: div(state.max_memberships, length(interfaces))

    {joinable, unicast_only} = Enum.split(state.universes, fits)
    state = note_unicast_only(state, unicast_only)

    wanted =
      for {_name, index} <- interfaces,
          universe <- joinable,
          into: MapSet.new(),
          do: {E131.multicast_group(universe), index}

    Enum.each(MapSet.difference(state.joined, wanted), fn {group, index} ->
      state.membership.(socket, :drop, group, index)
    end)

    joined = MapSet.intersection(state.joined, wanted)

    wanted
    |> MapSet.difference(joined)
    |> Enum.reduce(%{state | joined: joined}, fn {group, index} = key, state ->
      case state.membership.(socket, :add, group, index) do
        result when result in [:ok, {:error, :eaddrinuse}] ->
          %{state | joined: MapSet.put(state.joined, key)}

        {:error, reason} ->
          state
          |> count(:join_failures)
          |> log_limited(:join, :warning, fn ->
            "LedStream.Receiver e131: can't join #{format_ip(group)} on " <>
              "#{Map.fetch!(names, index)} (#{inspect(reason)}); will retry"
          end)
      end
    end)
  end

  defp join(state), do: state

  defp note_unicast_only(%{unicast_only: same} = state, same), do: state

  defp note_unicast_only(state, []), do: %{state | unicast_only: []}

  defp note_unicast_only(state, universes) do
    Logger.warning(
      "LedStream.Receiver e131: universes #{inspect(universes)} exceed the socket's " <>
        "#{state.max_memberships} multicast memberships; they are received by unicast only"
    )

    %{state | unicast_only: universes}
  end

  defp interfaces(state) do
    state.interfaces.()
    |> Enum.filter(&match?({name, index} when is_binary(name) and is_integer(index), &1))
    |> Enum.uniq_by(&elem(&1, 1))
  end

  @doc false
  @spec membership(port(), :add | :drop, :inet.ip4_address(), pos_integer()) ::
          :ok | {:error, term()}
  def membership(socket, :add, group, index),
    do: :inet.setopts(socket, [{:add_membership, {group, {0, 0, 0, 0}, index}}])

  def membership(socket, :drop, group, index),
    do: :inet.setopts(socket, [{:drop_membership, {group, {0, 0, 0, 0}, index}}])

  @doc false
  @spec interfaces() :: [{String.t(), pos_integer()}]
  def interfaces do
    case :inet.getifaddrs() do
      {:ok, interfaces} ->
        for {name, props} <- interfaces,
            flags = Keyword.get(props, :flags, []),
            :up in flags and :multicast in flags and :loopback not in flags,
            Enum.any?(Keyword.get_values(props, :addr), &match?({_, _, _, _}, &1)),
            {:ok, index} <- [if_index(name)],
            do: {List.to_string(name), index}

      {:error, _reason} ->
        []
    end
  end

  defp if_index(name) do
    :net.if_name2index(name)
  catch
    # No `net` support in this runtime.
    :error, _ -> :error
  end

  # The rescan timer covers a VintageNet that isn't up (or exits).
  defp subscribe_addresses do
    if Code.ensure_loaded?(VintageNet),
      do: apply(VintageNet, :subscribe, [@addresses_topic])

    :ok
  catch
    kind, reason ->
      Logger.warning(
        "LedStream.Receiver e131: no address events (#{Exception.format_banner(kind, reason)})"
      )

      :ok
  end

  defp schedule_rescan(state), do: state.send_after.(self(), :rescan, state.rescan_ms)

  # -- Helpers --

  defp now(state), do: state.clock.()

  defp count(state, key), do: %{state | counters: Map.update!(state.counters, key, &(&1 + 1))}

  # The first of a kind is logged, then at most one per interval with a
  # count of those suppressed meanwhile. On the system clock, not the
  # injected one: the guard logs through here when anything raised.
  defp log_limited(state, key, level, message) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state.logged, key) do
      {at, suppressed} when now - at < state.log_interval_ms ->
        %{state | logged: Map.put(state.logged, key, {at, suppressed + 1})}

      previous ->
        suppressed = if previous, do: elem(previous, 1), else: 0
        suffix = if suppressed > 0, do: " (#{suppressed} more since the last report)", else: ""
        Logger.log(level, fn -> message.() <> suffix end)
        %{state | logged: Map.put(state.logged, key, {now, 0})}
    end
  end

  defp format_ip(ip) do
    case :inet.ntoa(ip) do
      {:error, _} -> inspect(ip)
      chars -> List.to_string(chars)
    end
  end
end
