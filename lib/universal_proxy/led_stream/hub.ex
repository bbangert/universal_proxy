defmodule UniversalProxy.LedStream.Hub do
  @moduledoc """
  The LED stream's one process: takes RGB frames from the receivers,
  maps them onto mesh dests and drives the pure core with them —
  `Session` (when to snapshot, stream and restore), `Playout` (the fixed
  delay) and `Scheduler` (which frame airs next) — through a
  `UniversalProxy.LedStream.Backend` (default `Backend.TuyaMesh`).

  ## Never blocking

  The Hub makes no synchronous call to anything that can wedge: every
  request goes out as a message and is answered by one, each bounded by
  its own deadline. (The only calls are local and immediate, such as the
  back end starting a task under `UniversalProxy.TaskSupervisor`.)

    * **One frame in flight.** At most one `Backend.send/5` request is
      outstanding. The next frame goes once its reply *and* its
      `{:radio_tx, ref, outcome}` notification are both in (they arrive in
      either order; the outcome settles the scheduler). A reply that
      doesn't come within `:reply_timeout_ms` (5 000) writes the frame off
      (as the notification's outcome if that came, else `{:error,
      :timeout}`), and a notification that doesn't come `:tx_timeout_ms`
      (4 000) after the reply as `:dropped`; anything late for a frame
      written off is ignored by its reference. The mesh going down writes
      the frame in flight off at once.
    * **Snapshots and restores** are started with a `{self(), tag}` and
      answered by message, bounded by `:snapshot_timeout_ms` (15 000) and
      `:restore_timeout_ms` (150 000: 120 000 for the restore to be
      sent, plus the Commander's `:air_timeout_ms`, 30 000, for its
      frames to air; a timed-out restore is cancelled and retried by
      the session). A restore whose back end process dies
      (`Backend.restore/3`'s monitor) is retried without waiting that
      out. Tags carry a generation that changes whenever the session is
      rebuilt, so an answer to an older session is ignored.
    * **The Store** (`LedStream.Store.request/2`): the snapshot is
      written and synced before the first music frame (the session waits
      for `{:persisted, id}`), and cleared after the restore is
      confirmed. A write not answered within `:store_timeout_ms`
      (10 000) counts as failed (the session then clears it, or writes
      again: the Store serves requests in order, so either lands after
      the timed-out write); a failed clear is retried every
      `:store_retry_ms` (5 000) until it succeeds or a newer write
      supersedes it.
    * **Frames are coalesced at the caller.** `frame/2` overwrites one
      frame slot (a public ETS table named after the Hub, gone with it)
      and only sends the Hub a notice
      when the slot was empty (an `:atomics` flag the Hub resets when it
      takes the frame): a flood never grows the Hub's mailbox past one
      notice, never delays replies, notifications or releases, and never
      touches the Hub process itself. Overwritten frames count as
      `coalesced` in `status/1`.
    * **One timer.** Every deadline is read from the injected `:clock` and
      served by one timer, whose `{:wake, ref}` carries a fresh reference
      each time it is armed: a wake from an earlier arming is ignored.

  ## Start and boot recovery

  At start the Hub reads its settings, any snapshot left by a stream that
  never restored, and when it last issued a restore, in one Store
  request. Until that answers it starts no session (frames are
  ignored): a snapshot that can't be read (the Store down, degraded or
  wedged) is never taken for "none", which would let a new session
  snapshot bulbs left in music mode over it. The read is retried every
  `:store_retry_ms`.

  No snapshot found: the Hub tells the back end so at once (an empty
  overlay), so nothing the previous Hub held stays marked held.

  A stored term that isn't a valid snapshot (another build's) is logged
  at error level: its valid bulbs are still restored
  (`Session.salvage_snapshot/1`) and what was left out is logged (a bulb
  not keyed by a MAC can't be restored; a dest with such a member is
  dropped, and its other bulbs are restored); a term with nothing usable is logged in full and
  cleared.

  A snapshot found means the previous Hub (or the device) died
  mid-stream: the session starts in `:restoring` with it
  (`Session.recover/4`, spaced `restore_interval_ms` after the last
  restore), restores once the mesh is available and clears it after the
  restore is confirmed. Frames that arrive meanwhile never resume
  streaming against that snapshot: the pixel map, or the mesh behind a
  dest (a group's members, edited while no Hub held them), may have
  changed since it was taken. It is only restored, and the first frame
  after that starts a new session with a fresh snapshot (a crash
  mid-stream costs one restore). Nor does it read the back end's
  snapshot: for the Tuya back end that read marks the bulbs
  as newly taken by a stream (`Commander.led_snapshot/3`), which would
  let this restore overwrite an HA command received while no Hub ran.
  As it is, the Commander acknowledges the restore of such a bulb
  without sending it.

  Availability is asked for once, by message (`Backend.check_available/2`),
  then follows the back end's events. A subscription (to those events, or
  to the Store's change notices) that can't be made at start, PubSub
  not running, is retried every `:resubscribe_ms` (1 000); once made,
  availability is asked again and the settings read again, for what
  was missed meanwhile.

  ## Home Assistant overrides

  `release/3` is how the Commander takes bulbs back for an HA command
  (see `UniversalProxy.TuyaMesh.Commander`, "LED stream"): by message,
  answered `{tag, {:ok, states}}` with the commanded bulbs' pre-stream
  states once the Hub stopped streaming to them and the snapshot
  without them is written (every Store write made before the release
  answered), so boot recovery after a restart doesn't restore them over
  HA's command. A Store that fails the write or doesn't answer within
  `:store_timeout_ms` still gets the release answered (the session
  writes again later), as the Commander sends HA's command anyway after
  its own `:release_timeout_ms`: a restart before the write lands can
  still restore over it. The rest of a released
  group is restored by the session itself (`{:restore_released, …}`),
  so it is restored however late the answer is, or if the asker is gone.
  A release is idempotent: bulbs already let go (asked again) and any
  release while idle, or before boot recovery is done (nothing is held
  then: no overlay was sent), are answered `%{}`.

  No stream frame airs after an HA command it was released for. The Hub
  asks Lights for its frames before it answers the release, and the
  Commander sends HA's command to Lights only once that answer is in (a
  release not answered in time is sent again after the Hub stops).
  Lights is one process handing out every sequence number in the order
  it is asked, and the Radio airs one advert at a time in that order (a
  queued stream frame replaced by a newer one moves to the back, still
  ahead of what was asked later), so HA's frame takes a later number
  and airs after any stream frame already queued.

  A restore answered `{:error, {:failed, macs}}` is retried whole, not
  for `macs` only (the session restores what its snapshot holds, and a
  retry is spaced by `retry_ms`). That is safe: a bulb restored already
  gets the same state again, and one HA commanded meanwhile is let go
  from the snapshot by its release, while the Commander treats its
  restore as stale and answers it without sending, so HA's state
  stands.

  On the Tuya mesh a restore airs one frame at a time (3 s each). When the
  restore covers every bulb, they first get one broadcast of the state
  most of them owe (others too: a few seconds of it is no worse than the
  stream's colour), else bulbs owed the same state (all off, in whatever
  mode, say) get one group frame. Then each bulb owed another state
  sends its own at once (those to be off first; any value the broadcast
  changed that they don't set put back first), and those whose report
  didn't confirm the shared frame theirs after the Commander's check
  (`:window_ms`, 6 s), not one frame per bulb (the Commander's "Shared
  frames").
  The restore is answered once its frames have aired (left the Radio:
  sent for their hold time, dropped or refused), not when the Radio
  accepted them, so `:restoring` (and the snapshot) lasts until the
  Radio holds nothing more of it: a new stream after it never queues
  behind restore frames. A bulb whose frame never aired fails it, so it
  is retried. A recovered session ignores frames meanwhile and starts
  afresh after it; an HA command meanwhile is released as during any
  restore, and the restore issued again without its bulb sends nothing
  for bulbs whose frames are still on air with nothing of them lost
  (the Commander's "Restore").

  The bulbs held (`held`: in the snapshot, from the moment it is taken
  (while it is persisted, before the first music frame) through the
  restore)
  and streaming (`streaming`: the active dests' bulbs while streaming)
  go to `Backend.streaming/2` when they change: at once when a bulb
  joins either list, else at most once per `:overlay_interval_ms`
  (1 000), and again every `:overlay_refresh_ms` (5 000) while non-empty
  (a restarted Commander forgets them).

  While streaming, `Backend.keepalive/1` runs every `:keepalive_ms`
  (2 000), so background traffic (presence pings) stays off the air.

  ## Settings

  A change (`{:led_stream_store, :settings_changed}`) is read from the
  Store by message and applied once the session is idle and no frame is
  in flight, rebuilding the pixel map, session, scheduler and playout.
  The read is bounded by `:store_timeout_ms` like any other; a newer
  notice replaces a read still out. The Store notifies only on a write,
  so a read that fails or times out is read again `:store_retry_ms`
  later, doubling up to a minute, until the settings are in. The new session keeps the hold-off
  of the one that ended (`Session.carry_over/2`), so a change never
  lets a source that churns snapshot again sooner. A frame that arrives
  during the restore grace while a change is waiting is ignored rather
  than resuming the stream: a receiver restarted for a new pixel count
  ends its stream, and a continuous sender would otherwise keep the
  session on the old map indefinitely. The restore runs, the change
  applies, and the next frame starts a session on the new map.

  ## Shutdown

  The Hub doesn't trap exits. When it stops mid-stream (a crash, a
  shutdown) the Commander, which monitors it, restores the bulbs it held
  to their pre-stream state; the next start restores them again from
  the snapshot synced before the first frame (the same state, or
  nothing for a bulb HA commanded meanwhile). After a reboot the
  snapshot alone restores them.

  ## Known limits

  Two orderings are not fully fenced; each costs at most a moment of
  light:

    * A stream end (`terminated/1`) takes the frame waiting in the slot
      first, as one sent before it. The receiver ending the stream waits
      for the Hub to handle it before freeing the claim, so the other
      protocol's first frame comes after; only when the Hub doesn't
      answer within 500 ms can that frame be taken as the old stream's
      and the new stream end at once. Its next frame (streams are
      continuous) resumes it.
    * A frame resuming a stream during its restore (its grace, or while
      the restore's frames air) cancels the restore by message
      (`Backend.cancel_restore/2`): restore frames the back end already
      queued still air first, ahead of the resumed stream's frames, and
      take a bulb out of music mode until its next frame with the mode
      (`Scheduler`'s `assert_ms`, 1 s).

  Options: `:name`, `:backend` (a module or `{module, config}`), `:store`
  (server), `:clock` (`-> integer` monotonic ms), `:pubsub`,
  `:session_opts`, `:scheduler_opts` (merged over the Store's settings:
  where both set an option, these win), and the timeouts above.
  """

  use GenServer

  require Logger

  alias UniversalProxy.LedStream.{Backend, PixelMap, Playout, Scheduler, Session, Store}

  @refused_pause_ms 100
  @max_settings_backoff_ms 60_000

  @timeouts [
    reply_timeout_ms: 5_000,
    tx_timeout_ms: 4_000,
    snapshot_timeout_ms: 15_000,
    restore_timeout_ms: 150_000,
    store_timeout_ms: 10_000,
    store_retry_ms: 5_000,
    keepalive_ms: 2_000,
    overlay_interval_ms: 1_000,
    overlay_refresh_ms: 5_000,
    resubscribe_ms: 1_000
  ]

  @type status :: %{
          phase: Session.phase(),
          recovered?: boolean(),
          mesh_up?: boolean(),
          active_dests: [Session.dest()],
          in_flight: Session.dest() | nil,
          held: [Session.mac()],
          streaming: [Session.mac()],
          stats: %{atom() => non_neg_integer()},
          playout_dropped: non_neg_integer(),
          holdoff_ms: non_neg_integer() | nil,
          send_interval_ms: pos_integer()
        }

  # -- Client API --

  @doc "Starts the Hub (see the moduledoc for `opts`)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  One RGB frame (`r, g, b` per pixel) from a receiver. Never blocks and
  never touches the Hub process: the frame replaces any not yet taken
  (see "Never blocking"). `:dropped` while the Hub isn't running.
  `server` is the Hub's registered name: an unnamed Hub takes no frames.
  """
  @spec frame(binary(), atom()) :: :ok | :dropped
  def frame(rgb, server \\ __MODULE__) when is_binary(rgb) and is_atom(server) do
    case :ets.lookup(server, :intake) do
      [{:intake, pid, slot}] ->
        :ets.insert(server, {:frame, rgb})

        if :atomics.exchange(slot, 1, 1) == 0,
          do: send(pid, :frames),
          else: :atomics.add(slot, 2, 1)

        :ok

      [] ->
        :dropped
    end
  rescue
    # No Hub by that name (its table goes with it).
    ArgumentError -> :dropped
  end

  @doc """
  The active source ended its stream (E1.31 stream terminated). Returns
  once the Hub has handled it, so a receiver frees the claim only after
  (see "Known limits"); waits at most `timeout` ms (500), and is `:ok`
  for a Hub that is down or doesn't answer in time.
  """
  @spec terminated(GenServer.server(), timeout()) :: :ok
  def terminated(server \\ __MODULE__, timeout \\ 500) do
    GenServer.call(server, :terminated, timeout)
  catch
    :exit, _ -> :ok
  end

  @doc """
  An HA command for `macs` wins over the stream (`Session.release/3`).
  Never blocks: the Hub answers `{tag, {:ok, states}}` to `reply_to`
  with the commanded bulbs' pre-stream states (for the caller to merge
  its command over and send), once it stopped streaming to them; the
  rest of a released group it restores itself. Nothing answers while
  the Hub isn't running (the caller bounds its wait).
  """
  @spec release([Session.mac()], Backend.reply_to(), GenServer.server()) :: :ok
  def release(macs, {pid, _tag} = reply_to, server \\ __MODULE__)
      when is_list(macs) and is_pid(pid),
      do: GenServer.cast(server, {:release, macs, reply_to})

  @doc """
  A summary of the Hub's state, or `nil` when it is not running or
  doesn't answer within `timeout` ms. `send_interval_ms` is the shortest
  spacing of two sends (the scheduler's `total_interval_ms`, or its
  window when longer: a frame stays in flight until it has aired).
  """
  @spec status(GenServer.server(), timeout()) :: status() | nil
  def status(server \\ __MODULE__, timeout \\ 5_000) do
    GenServer.call(server, :status, timeout)
  catch
    :exit, _ -> nil
  end

  # -- Server --

  @impl GenServer
  def init(opts) do
    Process.flag(:message_queue_data, :off_heap)
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    {intake, slot} = open_intake(Keyword.get(opts, :name, __MODULE__))

    state =
      Map.merge(
        Map.new(@timeouts, fn {key, default} -> {key, Keyword.get(opts, key, default)} end),
        %{
          backend: backend(Keyword.get(opts, :backend, Backend.TuyaMesh)),
          store: Keyword.get(opts, :store, Store),
          pubsub: Keyword.get(opts, :pubsub, UniversalProxy.PubSub),
          clock: clock,
          session_opts: Keyword.get(opts, :session_opts, []),
          live_session_opts: [],
          unsubscribed: [:backend, :store],
          resub_at: nil,
          scheduler_opts: Keyword.get(opts, :scheduler_opts, []),
          gen: 0,
          settings: Store.defaults(),
          pending_settings: nil,
          settings_req: nil,
          settings_retry_at: nil,
          settings_backoff: nil,
          recovered?: false,
          recovery_req: nil,
          recovery_at: nil,
          recovery_tries: 0,
          pixel_map: PixelMap.default(),
          session: nil,
          scheduler: nil,
          playout: nil,
          mesh_up?: false,
          availability_check: nil,
          flight: nil,
          sched_at: nil,
          snapshot_req: nil,
          restores: %{},
          store_reqs: %{},
          write_seq: 0,
          release_replies: [],
          clear_retry_at: nil,
          clear_failures: 0,
          intake: intake,
          slot: slot,
          keepalive_at: nil,
          overlay: %{streaming: [], held: []},
          overlay_at: nil,
          timer: nil,
          restore_failures: 0,
          stats: %{
            frames_in: 0,
            coalesced: 0,
            ignored: 0,
            sent: 0,
            aired: 0,
            dropped: 0,
            failed: 0
          }
        }
      )

    {:ok, build(state, Store.defaults()), {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    now = now(state)
    {state, _made} = subscribe(state, now)
    state = state |> check_availability() |> request_recovery(now)
    {:noreply, finish(state, now)}
  end

  # Nothing is held before recovery (no overlay was sent yet).
  @impl GenServer
  def handle_cast({:release, _macs, {pid, tag}}, %{recovered?: false} = state) do
    send(pid, {tag, {:ok, %{}}})
    {:noreply, state}
  end

  def handle_cast({:release, macs, {pid, tag}}, state) do
    now = now(state)
    {states, session, effects} = Session.release(state.session, macs, now)
    {state, events} = effects(%{state | session: session}, effects, now)
    state = drain(state, events, now)
    replies = state.release_replies ++ [{state.write_seq, pid, tag, states}]
    {:noreply, finish(%{state | release_replies: replies}, now)}
  end

  # A frame still waiting goes first: it came before the stream ended.
  @impl GenServer
  def handle_call(:terminated, _from, state) do
    state = take_frame(state)
    {:reply, :ok, if(state.recovered?, do: run(state, [:terminated]), else: state)}
  end

  def handle_call(:status, _from, state) do
    now = now(state)

    reply = %{
      phase: Session.phase(state.session),
      recovered?: state.recovered?,
      mesh_up?: state.mesh_up?,
      active_dests: Session.active_dests(state.session),
      in_flight: state.flight && state.flight.dest,
      held: state.overlay.held,
      streaming: state.overlay.streaming,
      stats: %{state.stats | coalesced: :atomics.get(state.slot, 2)},
      playout_dropped: Playout.dropped(state.playout),
      holdoff_ms:
        case Session.holdoff_until(state.session, now) do
          nil -> nil
          at -> at - now
        end,
      send_interval_ms: send_interval_ms(state.scheduler)
    }

    {:reply, reply, state}
  end

  # One frame is in flight until it has aired for its whole window, so
  # two sends are at least the longer of the scheduler's spacing and the
  # window apart.
  defp send_interval_ms(%Scheduler{total_interval_ms: interval, window_ms: window}),
    do: max(interval, window)

  @impl GenServer
  def handle_info(:frames, state), do: {:noreply, take_frame(state)}

  def handle_info({:wake, ref}, %{timer: {ref, _tref}} = state),
    do: {:noreply, wake(%{state | timer: nil})}

  # A wake from an earlier arming (it fired before it could be cancelled).
  def handle_info({:wake, _stale}, state), do: {:noreply, state}

  def handle_info({:radio_tx, ref, outcome}, %{flight: %{ref: ref} = flight} = state) do
    now = now(state)

    state =
      if flight.replied?,
        do: settle(state, outcome, now),
        else: %{state | flight: %{flight | outcome: outcome}}

    {:noreply, finish(state, now)}
  end

  def handle_info({:radio_tx, _ref, _outcome}, state), do: {:noreply, state}

  def handle_info({{:led_stream_snapshot, gen, id}, result}, %{gen: gen} = state) do
    case state.snapshot_req do
      %{id: ^id} ->
        event =
          case result do
            {:ok, snapshot} -> {:snapshot_taken, id, snapshot}
            {:error, reason} -> {:snapshot_failed, id, reason}
            other -> {:snapshot_failed, id, {:bad_reply, other}}
          end

        {:noreply, run(%{state | snapshot_req: nil}, [event])}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({{:led_stream_snapshot, _gen, _id}, _result}, state), do: {:noreply, state}

  def handle_info({{:led_stream_restore, gen, id}, result}, %{gen: gen} = state) do
    case Map.pop(state.restores, id) do
      {%{monitor: monitor}, restores} ->
        demonitor(monitor)

        event =
          case result do
            :ok -> {:restore_confirmed, id}
            {:error, reason} -> restore_failed(id, reason)
            other -> restore_failed(id, {:bad_reply, other})
          end

        state = %{state | restores: restores}

        state =
          if event == {:restore_confirmed, id}, do: %{state | restore_failures: 0}, else: state

        {:noreply, run(note_failure(state, event), [event])}

      {nil, _restores} ->
        {:noreply, state}
    end
  end

  def handle_info({{:led_stream_restore, _gen, _id}, _result}, state), do: {:noreply, state}

  def handle_info({{:led_stream_available, ref}, up?}, %{availability_check: ref} = state),
    do: {:noreply, mesh(%{state | availability_check: nil}, up? == true)}

  def handle_info({{:led_stream_available, _ref}, _up?}, state), do: {:noreply, state}

  def handle_info({:led_stream_store, :settings_changed}, state) do
    now = now(state)
    {:noreply, state |> read_settings(now) |> finish(now)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason} = message, state) do
    case Enum.find(state.restores, fn {_id, r} -> r.monitor == monitor end) do
      {id, _restore} ->
        state = %{state | restores: Map.delete(state.restores, id)}
        event = restore_failed(id, {:lost, reason})
        {:noreply, run(note_failure(state, event), [event])}

      nil ->
        {:noreply, other_message(state, message)}
    end
  end

  def handle_info(message, state), do: {:noreply, other_message(state, message)}

  # Frame replies, Store answers, then the back end's events.
  defp other_message(state, message) do
    with :no_reply <- flight_reply(state, message),
         :no_reply <- store_reply(state, message) do
      case backend(state, :availability, [message]) do
        {:available, up?} -> mesh(%{state | availability_check: nil}, up? == true)
        :ignore -> state
      end
    else
      {:flight, result} -> on_reply(state, result)
      {:store, state} -> state
    end
  end

  defp restore_failed(id, reason), do: {:restore_failed, id, reason}

  # Logged on the 1st, 2nd, 4th, 8th… failure in a row: a bulb that keeps
  # failing doesn't log every retry.
  defp note_failure(state, {:restore_failed, _id, reason}) do
    n = state.restore_failures + 1

    if Bitwise.band(n, n - 1) == 0,
      do: Logger.warning("LedStream.Hub: restore failed (#{inspect(reason)}, #{n}x); retrying")

    %{state | restore_failures: n}
  end

  defp note_failure(state, _event), do: state

  # -- Setup --

  # The back end's events and the Store's change notices. One that can't
  # be made (PubSub not running) is retried every `:resubscribe_ms`; made
  # late, each catches up on what it missed: the settings are read, the
  # availability asked again. A subscription links the Hub to the PubSub
  # registry, so a PubSub restart restarts the Hub, which subscribes
  # afresh.
  defp subscribe(state, now) do
    {made, left} = Enum.split_with(state.unsubscribed, &subscribed?(state, &1))
    resub_at = if left != [], do: now + state.resubscribe_ms
    {%{state | unsubscribed: left, resub_at: resub_at}, made}
  end

  defp subscribed?(state, :backend), do: backend(state, :subscribe, []) == :ok

  # Registry raises (not exits) when PubSub isn't started.
  defp subscribed?(state, :store) do
    Phoenix.PubSub.subscribe(state.pubsub, Store.topic()) == :ok
  rescue
    ArgumentError -> false
  end

  defp resubscribe(%{resub_at: at} = state, now) when is_integer(at) and at <= now do
    {state, made} = subscribe(state, now)
    state = if :store in made, do: read_settings(state, now), else: state
    if :backend in made, do: check_availability(state), else: state
  end

  defp resubscribe(state, _now), do: state

  defp read_settings(state, now) do
    abandon(state.settings_req)
    req = Store.request(:settings, state.store)

    %{
      state
      | settings_req: %{req: req, deadline: now + state.store_timeout_ms},
        settings_retry_at: nil
    }
  end

  # The Store notifies only on a write: a read that failed or timed out
  # is read again, `:store_retry_ms` later, doubling up to a minute.
  defp settings_failed(state, now) do
    backoff =
      case state.settings_backoff do
        nil -> state.store_retry_ms
        ms -> min(ms * 2, @max_settings_backoff_ms)
      end

    %{
      state
      | settings_req: nil,
        settings_backoff: backoff,
        settings_retry_at: now + backoff
    }
  end

  defp check_availability(state) do
    check = make_ref()
    :ok = backend(state, :check_available, [{self(), {:led_stream_available, check}}])
    %{state | availability_check: check}
  end

  # (Re)builds everything that follows from the settings; only while idle.
  # The idle session's hold-off carries over (`Session.carry_over/2`); a
  # restore still out (none is, while idle) is cancelled, not orphaned.
  defp build(state, settings) do
    for {id, %{monitor: monitor}} <- state.restores do
      demonitor(monitor)
      backend(state, :cancel_restore, [restore_tag(state, id)])
    end

    pixel_map =
      case PixelMap.new(settings.pixel_map) do
        {:ok, pixel_map} -> pixel_map
        {:error, _} -> PixelMap.default()
      end

    wanted = session_opts(state, settings)

    {session, live_opts} =
      case Session.new(PixelMap.dests(pixel_map), [mesh_up?: state.mesh_up?] ++ wanted) do
        {:ok, session} ->
          {session, wanted}

        {:error, reason} ->
          Logger.warning("LedStream.Hub: bad session options #{inspect(reason)}; defaults")
          {:ok, session} = Session.new(PixelMap.dests(pixel_map), mesh_up?: state.mesh_up?)
          {session, []}
      end

    session = if state.session, do: Session.carry_over(session, state.session), else: session

    scheduler =
      case Scheduler.new([], scheduler_opts(state, settings)) do
        {:ok, scheduler} ->
          scheduler

        {:error, reason} ->
          Logger.warning("LedStream.Hub: bad scheduler options #{inspect(reason)}; defaults")
          {:ok, scheduler} = Scheduler.new([])
          scheduler
      end

    playout =
      case Playout.new(settings.delay_ms) do
        {:ok, playout} -> playout
        {:error, _} -> elem(Playout.new(0), 1)
      end

    %{
      state
      | settings: settings,
        pixel_map: pixel_map,
        session: session,
        live_session_opts: live_opts,
        scheduler: scheduler,
        playout: playout,
        gen: state.gen + 1,
        pending_settings: nil,
        restores: %{},
        snapshot_req: nil,
        sched_at: nil
    }
  end

  # `:session_opts` win over the settings (in Session the first key wins),
  # as `:scheduler_opts` do (in Scheduler the last one wins); `mesh_up?`
  # is always the Hub's own. What `build/2` validated is kept
  # (`live_session_opts`) for every later session of those settings.
  defp session_opts(state, settings),
    do: state.session_opts ++ [silence_ms: settings.silence_ms]

  defp scheduler_opts(state, %{window_ms: window}) when is_integer(window),
    do: [window_ms: window] ++ state.scheduler_opts

  defp scheduler_opts(state, _settings), do: state.scheduler_opts

  # -- Recovery --

  defp request_recovery(state, now) do
    req = Store.request(:recovery, state.store)
    %{state | recovery_req: %{req: req, deadline: now + state.store_timeout_ms}, recovery_at: nil}
  end

  defp recovered(state, {:ok, %{settings: settings, snapshot: snapshot} = read}, now) do
    state = %{build(state, settings) | recovered?: true, recovery_req: nil, recovery_tries: 0}

    case usable_snapshot(snapshot) do
      {:ok, usable} -> recover(state, usable, read, now)
      :none -> nothing_held(state, now)
      :unusable -> state |> clear_now(now) |> nothing_held(now)
    end
  end

  defp recovered(state, other, now) do
    tries = state.recovery_tries + 1

    if Bitwise.band(tries, tries - 1) == 0 do
      Logger.warning(
        "LedStream.Hub: can't read the Store (#{inspect(other)}, #{tries}x); " <>
          "no stream until it can, retrying"
      )
    end

    %{state | recovery_req: nil, recovery_at: now + state.store_retry_ms, recovery_tries: tries}
  end

  # A snapshot left behind by a stream that never restored: restore it
  # (and never snapshot again, see "Start and boot recovery").
  defp recover(state, snapshot, read, now) do
    dests = PixelMap.dests(state.pixel_map)

    opts =
      [mesh_up?: state.mesh_up?] ++
        state.live_session_opts ++
        [last_restore_at: read[:last_restore_at]]

    case Session.recover(snapshot, dests, now, opts) do
      {:ok, session, effects} ->
        {state, events} = effects(%{state | session: session}, effects, now)
        state = drain(state, events, now)

        # A snapshot with no bulbs left is only cleared: nothing is held.
        if Session.phase(state.session) == :idle do
          nothing_held(state, now)
        else
          Logger.info("LedStream.Hub: restoring the bulbs of an unfinished stream")
          state
        end

      {:error, reason} ->
        Logger.error("LedStream.Hub: stored snapshot unusable (#{inspect(reason)}); cleared")
        state |> clear_now(now) |> nothing_held(now)
    end
  end

  # A stored term from another build: restore what can be (see the
  # moduledoc); what can't be is logged, never silently dropped.
  defp usable_snapshot(nil), do: :none

  defp usable_snapshot(term) do
    if Session.valid_snapshot?(term) do
      {:ok, term}
    else
      case Session.salvage_snapshot(term) do
        {:ok, snapshot, dropped} ->
          Logger.error(
            "LedStream.Hub: stored snapshot partly unusable; restoring its " <>
              "#{map_size(snapshot.bulbs)} valid bulb(s), left out: " <>
              inspect(dropped, charlists: :as_lists)
          )

          {:ok, snapshot}

        :error ->
          Logger.error(
            "LedStream.Hub: stored snapshot unusable, cleared; it was: " <>
              inspect(term, limit: 200, printable_limit: 2_000)
          )

          :unusable
      end
    end
  end

  defp clear_now(state, now) do
    {state, []} = effect(state, :clear_snapshot, now)
    state
  end

  # Whatever an earlier Hub told the back end it held is over.
  defp nothing_held(state, now), do: push_overlay(state, %{streaming: [], held: []}, now)

  # -- Events and effects --

  # The flag is reset before the slot is read: a frame written after
  # that sends a new notice.
  defp take_frame(state) do
    with 1 <- :atomics.exchange(state.slot, 1, 0),
         [{:frame, rgb}] <- :ets.take(state.intake, :frame) do
      state = update_in(state.stats.frames_in, &(&1 + 1))

      if state.recovered? and not settings_waiting?(state),
        do: run(state, [{:frame, PixelMap.map(state.pixel_map, rgb)}]),
        else: update_in(state.stats.ignored, &(&1 + 1))
    else
      _nothing -> state
    end
  end

  # A stream that ended with a change waiting finishes its restore rather
  # than resuming on the old map, so the change gets its idle moment.
  defp settings_waiting?(%{pending_settings: %{}} = state),
    do: Session.phase(state.session) == :restoring

  defp settings_waiting?(_state), do: false

  # The frame slot: a table named after the Hub, which `frame/2` finds by
  # that name and which dies with the Hub (nothing global outlives it).
  # An unnamed Hub's table has no name, so no frame reaches it.
  defp open_intake(name) do
    opts = [:set, :public, read_concurrency: true, write_concurrency: true]
    table = if name, do: :ets.new(name, [:named_table | opts]), else: :ets.new(__MODULE__, opts)
    slot = :atomics.new(2, signed: false)
    :ets.insert(table, {:intake, self(), slot})
    {table, slot}
  end

  defp run(state, events) do
    now = now(state)
    state |> drain(events, now) |> finish(now)
  end

  defp drain(state, [], _now), do: state

  defp drain(state, [event | rest], now) do
    {session, effects} = Session.handle(state.session, event, now)
    {state, more} = effects(%{state | session: session}, effects, now)
    drain(state, more ++ rest, now)
  end

  # Carries out `effects` in order; returns the session events answered
  # on the spot.
  defp effects(state, effects, now) do
    {state, events} =
      Enum.reduce(effects, {state, []}, fn effect, {state, events} ->
        {state, new} = effect(state, effect, now)
        {state, Enum.reverse(new, events)}
      end)

    {state, Enum.reverse(events)}
  end

  defp effect(state, {:snapshot, id, dests}, now) do
    backend(state, :snapshot, [dests, {self(), {:led_stream_snapshot, state.gen, id}}])
    {%{state | snapshot_req: %{id: id, deadline: now + state.snapshot_timeout_ms}}, []}
  end

  # A newer write supersedes a clear waiting for its retry.
  defp effect(state, {:persist, id, snapshot}, now),
    do: {store_write(state, {:put_snapshot, snapshot}, {:persist, state.gen, id}, now), []}

  defp effect(state, :clear_snapshot, now),
    do: {store_write(state, :clear_snapshot, :clear, now), []}

  defp effect(state, {:start_sending, dests}, _now) do
    scheduler = Scheduler.restart(state.scheduler, dests)
    playout = Playout.clear(state.playout)
    {%{state | scheduler: scheduler, playout: playout, keepalive_at: nil}, []}
  end

  defp effect(state, {:put, mapped}, now),
    do: {%{state | playout: Playout.push(state.playout, now, mapped)}, []}

  defp effect(state, {:exclude, dests}, _now),
    do: {%{state | scheduler: Scheduler.exclude(state.scheduler, dests)}, []}

  # The frame in flight is written off at once (settled in the
  # Scheduler, which otherwise carries it over and stays busy); its late
  # answers no longer match anything.
  defp effect(state, :stop_sending, now) do
    state =
      case state.flight do
        nil ->
          state

        flight ->
          state = abandon_flight(state, flight)
          scheduler = Scheduler.settle(state.scheduler, flight.outcome || {:error, :stopped}, now)
          update_in(%{state | scheduler: scheduler}.stats.failed, &(&1 + 1))
      end

    scheduler = Scheduler.reset(state.scheduler)
    playout = Playout.clear(state.playout)
    {%{state | scheduler: scheduler, playout: playout, sched_at: nil, flight: nil}, []}
  end

  defp effect(state, {:restore, id, snapshot}, now) do
    Store.note_restore(now, state.store)
    {start_restore(state, id, snapshot, now), []}
  end

  defp effect(state, {:restore_released, id, states}, now),
    do: {start_restore(state, id, %{bulbs: states, dests: %{}}, now), []}

  defp effect(state, {:cancel_restore, id}, _now) do
    backend(state, :cancel_restore, [restore_tag(state, id)])

    case Map.pop(state.restores, id) do
      {%{monitor: monitor}, restores} ->
        demonitor(monitor)
        {%{state | restores: restores}, []}

      {nil, _} ->
        {state, []}
    end
  end

  defp start_restore(state, id, snapshot, now) do
    {:ok, monitor} = backend(state, :restore, [snapshot, restore_tag(state, id)])
    restore = %{deadline: now + state.restore_timeout_ms, monitor: monitor}
    %{state | restores: Map.put(state.restores, id, restore)}
  end

  defp restore_tag(state, id), do: {self(), {:led_stream_restore, state.gen, id}}

  defp mesh(%{mesh_up?: up?} = state, up?), do: state

  defp mesh(state, up?),
    do: run(%{state | mesh_up?: up?}, [if(up?, do: :mesh_up, else: :mesh_down)])

  # -- Store --

  defp store_write(state, operation, op, now) do
    seq = state.write_seq + 1
    req = Store.request(operation, state.store)
    entry = %{op: op, seq: seq, deadline: now + state.store_timeout_ms}

    %{
      state
      | store_reqs: Map.put(state.store_reqs, req, entry),
        write_seq: seq,
        clear_retry_at: nil
    }
  end

  defp store_reply(state, message) do
    case store_match(state, message) do
      nil -> :no_reply
      {kind, req, result} -> {:store, on_store(state, kind, req, result, now(state))}
    end
  end

  defp store_match(state, message) do
    candidates =
      [{:recovery, state.recovery_req}, {:settings, state.settings_req}]
      |> Enum.flat_map(fn
        {_kind, nil} -> []
        {kind, %{req: req}} -> [{kind, req}]
      end)
      |> Kernel.++(for {req, _} <- state.store_reqs, do: {:write, req})

    Enum.find_value(candidates, fn {kind, req} ->
      case Store.response(message, req) do
        {:reply, result} -> {kind, req, result}
        :no_reply -> nil
      end
    end)
  end

  defp on_store(state, :recovery, _req, result, now),
    do: state |> recovered(result, now) |> finish(now)

  defp on_store(state, :settings, _req, %{} = settings, now) do
    state = %{state | settings_req: nil, pending_settings: settings, settings_backoff: nil}
    finish(state, now)
  end

  defp on_store(state, :settings, _req, _error, now),
    do: finish(settings_failed(state, now), now)

  defp on_store(state, :write, req, result, now) do
    {entry, reqs} = Map.pop(state.store_reqs, req)
    %{state | store_reqs: reqs} |> written(entry, result, now) |> finish(now)
  end

  defp written(%{gen: gen} = state, %{op: {:persist, gen, id}}, :ok, now),
    do: drain(state, [{:persisted, id}], now)

  defp written(%{gen: gen} = state, %{op: {:persist, gen, id}}, error, now) do
    Logger.warning("LedStream.Hub: snapshot not persisted: #{inspect(error)}")
    drain(state, [{:persist_failed, id, reason(error)}], now)
  end

  defp written(state, %{op: :clear}, :ok, _now), do: %{state | clear_failures: 0}

  # Retried unless a newer write was sent since (it supersedes this one);
  # logged on the 1st, 2nd, 4th… failure in a row.
  defp written(state, %{op: :clear, seq: seq}, error, now) do
    failures = state.clear_failures + 1

    if Bitwise.band(failures, failures - 1) == 0 do
      Logger.warning(
        "LedStream.Hub: snapshot not cleared (#{inspect(error)}, #{failures}x); retrying"
      )
    end

    state = %{state | clear_failures: failures}

    if seq == state.write_seq,
      do: %{state | clear_retry_at: now + state.store_retry_ms},
      else: state
  end

  # An older session's write.
  defp written(state, _entry, _result, _now), do: state

  defp reason({:error, reason}), do: reason
  defp reason(other), do: other

  defp abandon(nil), do: :ok
  defp abandon(%{req: req}), do: Store.abandon(req)

  defp demonitor(nil), do: :ok
  defp demonitor(monitor), do: Process.demonitor(monitor, [:flush])

  # -- Timers --

  defp wake(state) do
    now = now(state)
    {state, events} = expire(state, now)

    events =
      case Session.next_tick_at(state.session) do
        at when is_integer(at) and at <= now -> events ++ [:tick]
        _ -> events
      end

    state |> drain(events, now) |> finish(now)
  end

  defp expire(state, now) do
    state =
      state |> expire_flight(now) |> expire_store(now) |> retry_store(now) |> resubscribe(now)

    {state, events} =
      case state.snapshot_req do
        %{id: id, deadline: at} when at <= now ->
          {%{state | snapshot_req: nil}, [{:snapshot_failed, id, :timeout}]}

        _ ->
          {state, []}
      end

    {expired, kept} = Enum.split_with(state.restores, fn {_id, r} -> r.deadline <= now end)
    state = %{state | restores: Map.new(kept)}

    Enum.reduce(expired, {state, events}, fn {id, restore}, {state, events} ->
      demonitor(restore.monitor)
      backend(state, :cancel_restore, [restore_tag(state, id)])
      event = restore_failed(id, :timeout)
      {note_failure(state, event), events ++ [event]}
    end)
  end

  defp expire_flight(%{flight: %{deadline: at} = flight} = state, now) when at <= now do
    outcome =
      if flight.replied?, do: :dropped, else: flight.outcome || {:error, :timeout}

    state |> abandon_flight(flight) |> settle(outcome, now)
  end

  defp expire_flight(state, _now), do: state

  defp expire_store(state, now) do
    {expired, kept} = Enum.split_with(state.store_reqs, fn {_req, e} -> e.deadline <= now end)

    state =
      Enum.reduce(expired, %{state | store_reqs: Map.new(kept)}, fn {req, entry}, acc ->
        Store.abandon(req)
        written(acc, entry, {:error, :timeout}, now)
      end)

    state =
      case state.settings_req do
        %{deadline: at} = req when at <= now ->
          abandon(req)
          settings_failed(state, now)

        _ ->
          state
      end

    state =
      case state.settings_retry_at do
        at when is_integer(at) and at <= now -> read_settings(state, now)
        _ -> state
      end

    case state.recovery_req do
      %{deadline: at} = req when at <= now ->
        abandon(req)
        recovered(state, {:error, :timeout}, now)

      _ ->
        state
    end
  end

  defp retry_store(state, now) do
    state =
      case state.clear_retry_at do
        at when is_integer(at) and at <= now -> store_write(state, :clear_snapshot, :clear, now)
        _ -> state
      end

    case state.recovery_at do
      at when is_integer(at) and at <= now -> request_recovery(state, now)
      _ -> state
    end
  end

  # Settings, playout, the next frame, keepalive, overlay, then the timer.
  defp finish(state, now) do
    state =
      state
      |> answer_releases()
      |> forget_abandoned()
      |> apply_settings()
      |> release_playout(now)
      |> pump(now, 3)
      |> keepalive(now)

    wanted = wanted_overlay(state.session)

    state
    |> overlay(wanted, now)
    |> arm(wanted, now)
  end

  # A release is answered once every Store write made before it is
  # answered (or timed out): HA's command, sent on that answer, is then
  # never older than the snapshot boot recovery would restore.
  defp answer_releases(%{release_replies: []} = state), do: state

  defp answer_releases(state) do
    oldest = state.store_reqs |> Map.values() |> Enum.map(& &1.seq) |> Enum.min(fn -> nil end)

    {due, waiting} =
      Enum.split_with(state.release_replies, fn {upto, _pid, _tag, _states} ->
        oldest == nil or upto < oldest
      end)

    Enum.each(due, fn {_upto, pid, tag, states} -> send(pid, {tag, {:ok, states}}) end)
    %{state | release_replies: waiting}
  end

  # A snapshot the session no longer waits for (it gave up on the entry).
  defp forget_abandoned(%{snapshot_req: %{}} = state) do
    if Session.phase(state.session) == :entering, do: state, else: %{state | snapshot_req: nil}
  end

  defp forget_abandoned(state), do: state

  defp apply_settings(%{pending_settings: %{} = settings, flight: nil} = state) do
    if Session.phase(state.session) == :idle and state.recovered?,
      do: build(state, settings),
      else: state
  end

  defp apply_settings(state), do: state

  defp release_playout(state, now) do
    {entries, playout} = Playout.pop_due(state.playout, now)
    scheduler = Enum.reduce(entries, state.scheduler, &Scheduler.put(&2, &1, now))
    %{state | playout: playout, scheduler: scheduler}
  end

  # -- Frames --

  # A refused send settles at once (the Scheduler requeues the dest and
  # spaces the next attempt); `tries` only bounds a pass, should the
  # Scheduler ever offer another send at once, with a short pause after.
  defp pump(%{flight: nil} = state, now, tries) do
    cond do
      not Session.sending?(state.session) -> %{state | sched_at: nil}
      tries > 0 -> next_frame(state, now, tries)
      true -> %{state | sched_at: now + @refused_pause_ms}
    end
  end

  defp pump(state, _now, _tries), do: %{state | sched_at: nil}

  defp next_frame(state, now, tries) do
    case Scheduler.next(state.scheduler, now) do
      {{:send, dest, dps, window_ms}, scheduler} ->
        ref = make_ref()
        state = %{state | scheduler: scheduler, sched_at: nil}

        case backend(state, :send, [dest, dps, window_ms, {self(), ref}]) do
          {:ok, request} ->
            flight = %{
              ref: ref,
              request: request,
              dest: dest,
              replied?: false,
              outcome: nil,
              deadline: now + state.reply_timeout_ms
            }

            update_in(%{state | flight: flight}.stats.sent, &(&1 + 1))

          {:error, reason} ->
            scheduler = Scheduler.settle(state.scheduler, {:error, reason}, now)

            %{state | scheduler: scheduler}
            |> update_in([:stats, :failed], &(&1 + 1))
            |> pump(now, tries - 1)
        end

      {{:wait, ms}, scheduler} ->
        %{state | scheduler: scheduler, sched_at: now + ms}

      {_idle_or_busy, scheduler} ->
        %{state | scheduler: scheduler, sched_at: nil}
    end
  end

  defp flight_reply(%{flight: %{request: request}} = state, message) do
    case backend(state, :send_response, [message, request]) do
      {:reply, result} -> {:flight, result}
      :no_reply -> :no_reply
    end
  end

  defp flight_reply(_state, _message), do: :no_reply

  defp on_reply(state, {:ok, _sn}) do
    now = now(state)
    %{flight: flight} = state

    state =
      case flight.outcome do
        nil ->
          flight = %{flight | replied?: true, deadline: now + state.tx_timeout_ms}
          %{state | flight: flight}

        outcome ->
          settle(state, outcome, now)
      end

    finish(state, now)
  end

  defp on_reply(state, {:error, reason}) do
    now = now(state)
    state |> settle({:error, reason}, now) |> finish(now)
  end

  # A frame written off before its reply: stop watching for the reply
  # (the request may still air; Lights owns the sequence numbers).
  defp abandon_flight(state, %{replied?: false, request: request}) do
    backend(state, :abandon, [request])
    state
  end

  defp abandon_flight(state, _flight), do: state

  defp settle(state, outcome, now) do
    key =
      case outcome do
        :aired -> :aired
        :dropped -> :dropped
        _error -> :failed
      end

    scheduler = Scheduler.settle(state.scheduler, outcome, now)
    update_in(%{state | scheduler: scheduler, flight: nil}.stats[key], &(&1 + 1))
  end

  # -- Keepalive and overlay --

  defp keepalive(state, now) do
    cond do
      not Session.sending?(state.session) ->
        %{state | keepalive_at: nil}

      state.keepalive_at == nil or now - state.keepalive_at >= state.keepalive_ms ->
        backend(state, :keepalive, [])
        %{state | keepalive_at: now}

      true ->
        state
    end
  end

  defp overlay(state, wanted, now) do
    last = state.overlay

    cond do
      wanted != last and (grows?(wanted, last) or overlay_free?(state, now)) ->
        push_overlay(state, wanted, now)

      wanted.held != [] and wanted == last and
          now - state.overlay_at >= state.overlay_refresh_ms ->
        push_overlay(state, wanted, now)

      true ->
        state
    end
  end

  defp push_overlay(state, wanted, now) do
    backend(state, :streaming, [wanted])
    %{state | overlay: wanted, overlay_at: now}
  end

  defp overlay_free?(%{overlay_at: nil}, _now), do: true
  defp overlay_free?(state, now), do: now - state.overlay_at >= state.overlay_interval_ms

  defp grows?(wanted, last),
    do: wanted.held -- last.held != [] or wanted.streaming -- last.streaming != []

  defp wanted_overlay(session) do
    case {Session.phase(session), Session.snapshot(session)} do
      {phase, %{bulbs: bulbs, dests: dests}} when phase in [:entering, :streaming, :restoring] ->
        held = bulbs |> Map.keys() |> Enum.sort()

        streaming =
          if phase == :streaming do
            session
            |> Session.active_dests()
            |> Enum.flat_map(&Map.get(dests, &1, []))
            |> Enum.filter(&Map.has_key?(bulbs, &1))
            |> Enum.uniq()
            |> Enum.sort()
          else
            []
          end

        %{streaming: streaming, held: held}

      _ ->
        %{streaming: [], held: []}
    end
  end

  # -- Timer --

  defp arm(state, wanted, now) do
    case state.timer do
      {_ref, tref} -> Process.cancel_timer(tref)
      nil -> :ok
    end

    case next_wake(state, wanted) do
      nil ->
        %{state | timer: nil}

      at ->
        ref = make_ref()
        tref = Process.send_after(self(), {:wake, ref}, max(at - now, 0))
        %{state | timer: {ref, tref}}
    end
  end

  defp next_wake(state, wanted) do
    keepalive =
      if Session.sending?(state.session) and state.keepalive_at,
        do: state.keepalive_at + state.keepalive_ms

    overlay =
      cond do
        wanted != state.overlay and state.overlay_at ->
          state.overlay_at + state.overlay_interval_ms

        state.overlay.held != [] and state.overlay_at ->
          state.overlay_at + state.overlay_refresh_ms

        true ->
          nil
      end

    deadlines =
      Enum.map(state.restores, fn {_id, r} -> r.deadline end) ++
        Enum.map(state.store_reqs, fn {_req, e} -> e.deadline end)

    [
      state.sched_at,
      Playout.next_due_at(state.playout),
      Session.next_tick_at(state.session),
      state.flight && state.flight.deadline,
      state.snapshot_req && state.snapshot_req.deadline,
      state.recovery_req && state.recovery_req.deadline,
      state.settings_req && state.settings_req.deadline,
      state.settings_retry_at,
      state.recovery_at,
      state.clear_retry_at,
      state.resub_at,
      keepalive,
      overlay
      | deadlines
    ]
    |> Enum.filter(&is_integer/1)
    |> Enum.min(fn -> nil end)
  end

  defp now(state), do: state.clock.()

  defp backend({module, config}) when is_atom(module), do: {module, config}
  defp backend(module) when is_atom(module), do: {module, []}

  defp backend(%{backend: {module, config}}, fun, args), do: apply(module, fun, args ++ [config])
end
