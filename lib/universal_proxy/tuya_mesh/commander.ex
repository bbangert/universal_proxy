defmodule UniversalProxy.TuyaMesh.Commander do
  @moduledoc """
  Runs Home Assistant light commands on the Tuya mesh: maps each one to DP
  batches (`UniversalProxy.TuyaMesh.Commands`) and sends them through
  `UniversalProxy.TuyaBeaconMesh.Lights`, off the `EntityProvider`'s loop
  (`command/2` is a cast).

  One process serialises every command. Its Lights calls are inline (Lights
  is one process too, so nothing is lost), and every wait is a timer, so a
  newer command is always handled before the next step of an older one.

  ## Backlog

  Each frame stays on air for at least 3 s and the Radio's queue is short,
  so a burst of commands outruns it. The backlog is kept here instead: one
  pending command per light (a newer one replaces it, see "Superseding"),
  fed to Lights one action per dispatch, so commands arriving meanwhile are
  handled between frames.

    * **Order:** user frames (a command's batches, and a group's diverted
      direct sends) go first, oldest command first; a confirmation read
      next (it only plans the follow-ups); follow-ups last, one per
      `:followup_gap_ms` (3 s, about one frame's airtime) across every
      command, and only while `Radio.status/1` shows nothing queued
      (polled every `:radio_poll_ms`, 500 ms; unknown counts as busy), so
      a new command never waits behind more than the frame on air. Neither
      gate ever delays user frames.
    * **Capacity:** `{:error, :busy}` or `{:error, :queue_full}` keeps the
      frame where it is and holds every frame for `:retry_ms` (500 ms),
      doubling to `:max_retry_ms` (4 s) while the refusals last, back to
      `:retry_ms` after a frame is accepted. There is no retry count.
    * **Staleness:** a command still not fully sent `:stale_ms` (45 s)
      after it arrived is dropped and logged (what went out is still
      pushed); follow-ups get the same bound from when their pass starts.

  While it has work, and for `:activity_hold_ms` (5 s) after a command
  arrives, it tells `UniversalProxy.TuyaMesh.Presence` to hold off new
  pings (`Presence.command_activity/2`), at least every
  `:keepalive_ms` (2 s).

  ## Sends

  Every batch is an acked set (`ack: true`): the ack draws a DP report,
  the only read-back the bulbs have.

    * **Bulb:** the batches go out in order with `Lights.set/3`.
    * **Group:** the batches go out with `Lights.group_set/3`. A group
      frame reaches only part of the members (4–9 of 10 on hardware), so
      after `:window_ms` every member that hasn't confirmed a DP gets one
      round of direct sets carrying only what it is missing, one every
      `:followup_gap_ms`. A DP is confirmed only by a DP report after the
      command that carried it with the wanted value (Lights stamps each
      reported DP, `dp_reported_at`; a ping reply stamps none).
    * **Broadcast:** `Lights.broadcast_set/2`, only for a shared restore
      frame to every bulb (see "LED stream"), confirmed the same way.

  `{:error, :busy}` and `{:error, :queue_full}` wait for capacity (see
  "Backlog"); any other error stops the command. A direct send that fails
  drops every remaining frame for that bulb.

  ## Direct-frame budget

  A group command sends at most `:max_followups` direct frames in all,
  shared between a diversion (below) and the confirmation pass. Each pass
  plans every member's first frame (on, mode and its value) before any
  member's second (a brightness that didn't fit), members in inventory
  order. What doesn't fit is dropped, not deferred: those bulbs keep what
  the broadcast gave them (or nothing) until the next command.

  ## Superseding

  A newer command for a light replaces the older one's remaining batches,
  retries and follow-ups, so slider drags don't queue up (the Radio
  already coalesces queued frames for the same light and DPs). Every bulb
  carries the id of the latest command that addresses it (its own or a
  group's). A group command replaces its members' bulb commands; a group
  never broadcasts again once a member has a newer command (its remaining
  batches go directly to the other members, or nowhere when every member
  is superseded), and no direct frame goes to a bulb with a newer command.

  ## Mesh identity

  Every command carries its light's sub-device id. The Store allocates
  them (`Store.device_ids/1`): a group's id is new whenever the stored
  mesh changes or the group leaves it (local group ids are reused for
  unrelated groups), and a bulb's follows its MAC, the physical bulb.
  A command is admitted only while its light still has that id, and
  every frame goes out through one function that reads the id back right
  before the Lights call: a command whose light no longer has it is
  dropped, along with the light's kept DPs. Kept DPs are tied to their
  sub-device id and never used for another. On every `{:tuya_mesh_store, _}` broadcast the same
  check drops the stale commands and kept DPs at once (subscribed at
  start; the per-send check is what guarantees it).

  ## Membership changes

  A group command reaches whoever is in the group when it airs. Its
  members are resolved when it is admitted, from the membership the
  Resolver's statuses last reported here; a pending one then follows each
  later status's change against the one before. Admission and changes
  come from the one status stream, in order, so no older status can
  post-date the membership a command was admitted with. A group no
  status has reported yet is resolved through `:members` instead, and
  that command keeps those members (a status already queued may be older
  than that read); a deletion still stops it at its next frame (its
  sub-device id is gone, see "Mesh identity").

    * **Joined:** a bulb that joined gets no direct frame from a command
      issued before it joined (no diversion, no follow-up), but a
      broadcast that airs after the join reaches it: the broadcast counts
      it as a member (the group never broadcasts over its newer command,
      see "Superseding"), and takes the broadcast into its kept state as
      the group's latest command for it.
    * **Left:** a bulb that left gets nothing more from the command (its
      planned direct frames are dropped) and no longer takes the group's
      sends into its kept state; what it already took is still pushed
      (it and its remaining groups follow on the next flush).
    * **Deleted:** a group gone from the status has its command dropped,
      with its kept and pushed state; its members and their other groups
      follow on the next flush, as for a bulb that left. The same holds
      when the Store's change (the group's sub-device id gone) drops the
      command first.

  The group's state is derived again from its current members (see
  "Light state") and pushed when that changes it.

  ## Light state

  This process is the only one that pushes light states to Home
  Assistant. Each light's last known DPs are kept here, with its
  brightness, colour brightness and RGB peak (`Commands.components/2`,
  each kept only once a batch carrying the DP it shapes was accepted:
  `Commands.committed/2`):

    * **Optimistic:** what was sent to it and accepted, over the Lights
      report DPs for a bulb first commanded. A group diverted to direct
      sends records only what at least one member accepted; nothing
      refused is recorded.
    * **Real:** every bulb's reported DPs arrive with the Resolver's
      status (`{:tuya_mesh_status, _}`: `dps`, and `dp_at`, when a DP
      report last carried each). A DP reported since it was last seen
      here is taken unless it was set here after that report (its send
      time against its report time), and the components follow a
      reported colour or brightness (`Commands.reconcile_components/2`).
      A ping reply carries no DPs and moves no DP's time.
    * **Groups** follow their members (`UniversalProxy.TuyaMesh.GroupState`,
      Home Assistant's light-group rules) over the members whose state is
      known; a group with none known shows what was last sent to it.

  A command's accepted sends push its light at once; its members (for a
  group), and every group sharing a bulb with it, follow on the next
  flush. Real reports mark their bulbs and those bulbs' groups, and a
  flush `:push_debounce_ms` (200 ms) later pushes each marked light once,
  bulbs before groups. A push happens only when the state differs from
  the one last pushed, for the light's current sub-device (key and
  `device_id`), and never for a light whose on/off is unknown. What was
  pushed last is kept in an ETS table (`light_states/1`), so a new
  connection's initial states match it.

  The bulbs can't be asked for their state, so every known bulb's state
  DPs (`Commands.state_dps/1`) go to the Store whenever they change, pushed
  or not (`Store.put_light_state/3`, which throttles its writes). On every
  (re)subscription and whenever the Store (re)starts, every known bulb is
  saved again (the Store may have lost held changes), and, then and at
  start, a bulb with no view yet is seeded from what the Store kept. A seeded view counts as
  older than anything live: it has no send times and no report cursor,
  so every DP Lights holds (whatever its report time) and every command
  replaces it. Its groups are derived from it as usual.

  Options: `:name`, `:lights` (module, default `Lights`) and `:lights_opts`
  (extra options to its calls, e.g. `server:`), `:members` (`gid ->
  {:ok, [mac]} | :error`, read at admission for a group no status has
  reported yet, default from `UniversalProxy.TuyaMesh.status/1`; see
  "Membership changes"),
  `:device_ids` (`-> map`, default `Store.device_ids/1`), `:inventory`
  (`-> {:ok, [mac]} | {:error, term}`, the bulbs in the stored inventory,
  default from `Store.inventory_summary/1`; see "LED stream"), `:pubsub` and
  `:subscribe` (default `true`) for the Store broadcasts, `:push` (`struct
  -> any`, default `Espex.push_state/2` on `:server`), `:server`,
  `:presence` (server, default `Presence`), `:radio_status` (`-> {:ok,
  map} | {:error, term}`, default `Radio.status/1` with a 500 ms timeout),
  `:radio_poll_ms`, `:window_ms` (6 s),
  `:retry_ms`, `:max_retry_ms`, `:stale_ms`, `:followup_gap_ms`,
  `:activity_hold_ms`, `:keepalive_ms` (see "Backlog"), `:max_followups`
  (10), `:settings` (`-> Store.settings`), `:status` (`-> status`, read
  on every (re)subscription, default `TuyaMesh.status/1`),
  `:push_debounce_ms`, `:resubscribe_ms` (1 s), `:saved_states` (`-> %{mac
  => dps}`, default `Store.light_states/1`), `:save_state` (`(mac, dps) ->
  any`, default `Store.put_light_state/3`), and
  `:states_table` (`true`, the named table, by default for the registered
  process; `:unnamed`; or `false`), `:release` (`([mac], reply_to) ->
  any`, overriding the overlay's own, for tests), `:release_timeout_ms`
  (1 000), `:owed_retry_ms` (1 000) and `:air_timeout_ms` (30 000;
  all see "LED stream").

  ## LED stream

  An LED stream Hub drives bulbs in music mode (DP2 3, colours on DP13)
  outside this process, so their views here keep the pre-stream state. It
  reports which bulbs it holds with `streaming/2` (`held`: in a stream's
  snapshot, from when it was taken until its restore; `streaming`: streaming now, pushed with the
  effect "Streaming"), along with its pid (`:owner`) and how to ask it to
  let bulbs go (`:release`); the views are what its `led_snapshot/3`
  reads. This module knows the Hub only through that report.

  Who is responsible for each bulb the stream touched, and what is still
  owed to it, is `UniversalProxy.TuyaMesh.LedOverride` (pure, one record
  per bulb, level-triggered); this process feeds it every overlay report,
  Hub death, HA command, release answer, restore request and LED job
  outcome, and carries out what it asks: a release, a bulb job carrying
  a full state (`Commands.restore_batches/1`, so the bulb leaves music
  mode whatever the state sets), a restore answer.

  **Discharged on air.** A frame the Radio accepts may still never air
  (dropped from its queue, refused on air, or a killed Radio), so what a
  frame carries is discharged when it airs, never when it is accepted.
  Every frame that carries something is followed (`notify:`,
  `Radio.send_frame/3`) in `airing`, with what it carries: the LED job
  it is part of (a bulb's restore, an HA command's full state, a free
  bulb's base after a let-go or the Hub's death) and the repair entries
  it would settle. An aired frame discharges both: the repair entries
  leave the ledger, and an LED job whose frames all aired is discharged
  in `LedOverride` (`{:aired, mac, attempt}`; until then a free bulb's
  record stays). A frame replaced by a later followed one to the same
  dest and DPs (the Radio coalesces those) hands its LED job, and every
  answer waiting for it, to that frame, which reaches the same bulb with
  newer values; its repair entries stay owed unless that frame settles
  them itself (a group's or broadcast's reaches the bulbs it reached
  when sent, at its own values). Any other frame that never aired is
  lost, and everything it carried is owed again: its repair entries
  never left; its LED job fails if still sending, else `LedOverride`
  reinstates it (`{:lost, mac, attempt}`: a free bulb's state goes
  again; a held bulb is not restored any more, so its restore isn't
  skipped and its asker restores it again); and its bulbs fail every
  unanswered restore of them. What is accepted still updates the views and pushes to HA at
  once: a loss sends the same state again, so HA already shows what the
  bulb will show. A frame carrying nothing (an HA command for a bulb the
  stream never touched, owed nothing) isn't followed: its loss is an
  ordinary lost command.

    * **HA wins.** A command for a held bulb (or a group with a held
      member) asks the Hub to let the held bulbs go (`:release`, a
      message: this process never waits on the Hub). The commands for
      them wait for its answer, up to `:release_timeout_ms`, and are
      then merged, in the order they were received, over the pre-stream
      state kept here (else the one it answered) and sent in full to
      each bulb. Every command for a bulb the stream touched (a group's
      included, member by member) goes out as a bulb job, behind a
      shared frame where several bulbs are owed the same frames (below).
    * **Effects.** A light reports the effect "Streaming" while the Hub
      streams it (a group: any member) and "None" otherwise, pushed when
      that changes (a bulb the Hub answered a release for stops at
      once). Choosing an effect and nothing else (`Commands.effect_only/1`)
      is no command: "Streaming" changes nothing, and "None" is a
      command that sets nothing for the light's bulbs the Hub still holds
      (`LedOverride.not_let_go?/2`; HA's turn-on with it is dropped), so
      they go back to their pre-stream state; its other bulbs get
      nothing. An effect choice that changes nothing pushes the light's
      state again. A choice with a real change is that change.
    * **Owed until aired.** A full state stays owed until every frame
      of it was accepted after the Hub stopped streaming the bulb (it
      answered, reported the bulb no longer held, or died), and then
      until they aired (see "Discharged on air"): a failed one
      is retried after `:owed_retry_ms`, doubling up to a minute; one
      sent while the Hub may still stream (no answer in time) is sent
      again once it stops, and the release is asked again meanwhile. A
      newer command replaces it, and a bulb that leaves the inventory
      (`:inventory`; its sub-device id stays) owes nothing; while the
      Store can't say which bulbs there are, a send counts as failed.
      A command still waiting for the Hub's answer keeps the light it
      was for: it is dropped when that light's sub-device id changes,
      or (a group's) for a bulb that left the group or when the group
      is deleted, as a pending group command is; the bulb still gets
      its pre-stream state. A bulb the Hub stopped holding with nothing
      accepted since (a Hub that died, or dropped it) gets its
      pre-stream state here.
    * **Shared frames.** Each frame airs alone for 3 s, so bulb jobs
      alone restore ten bulbs over about 30 s. The bulb jobs one event
      starts to put bulbs back (a restore, a Hub's answer or death, a
      report without them, a None: never an HA command's own frames,
      which go per bulb as ever) get shared frames first (`SharedPlan`),
      ahead of that event's other bulb jobs (never ahead of older ones,
      HA commands included):
        * When they are every bulb the Store's inventory and Lights
          (`Lights.all/1`) both know, one broadcast of the frames most
          of them owe, if two or more owe exactly those. The others get
          it too: every one of them was just showing the stream, so a
          bulb showing the majority's state for a few seconds is no
          worse than the stream's colour staying, and it sends its own
          frames right after (those to be left off first), led by a
          frame putting back each value (white temperature, brightness,
          colour) the broadcast set and its own frames don't, from the
          state it is owed (`SharedPlan.repair/3`; a value that state
          doesn't hold has nothing to put back). Only here may a shared
          frame briefly light a bulb to stay dark or show a wrong colour.
          The repair ledger (`repairs`) keeps this whatever happens to
          the bulb's jobs. Its invariant: from the moment a broadcast
          frame is accepted, `repairs[mac]` holds the bulb's own value
          for every value control that frame set on a bulb it wasn't
          for, whatever that bulb's pending frames would set; an entry
          leaves only when a frame setting that control for that bulb
          (its own, or a group frame reaching it) airs, or when its
          sub-device id changes. Such a frame is followed whatever job
          sent it; once accepted, the entry holds the value it sets
          (the bulb's own now), until it airs. An entry owed anew by a
          broadcast accepted after that frame (`owed_at`) stays: the
          broadcast airs later, and the jobs it releases carry it. A
          lost frame leaves its entries owed: an LED job's retry carries
          them, else the bulb's next job does. Every reader of a bulb's
          own state sees its kept state overlaid with the ledger (a
          stream's snapshot, the bases kept for an overlay or a command,
          a bulb command's frames; the entries alone when nothing else
          is known), and every new bulb job is led by the entries it
          doesn't set itself (an HA command, a newer restore, a retry).
          A group frame never reaches a bulb owed values it doesn't set:
          checked with its reach right before each frame, such a bulb (a
          joiner too) gets the rest of the command as its own bulb job,
          and the group's frames go to the others directly, as for a
          member with a newer command.
        * Else bulbs are classed: every bulb to be left off, whatever
          its mode, is one class under the off frame most of them owe
          (dark is dark); bulbs to be lit only with those owed identical
          frames. Each class of two or more gets one group frame per
          group whose reach (its members and the bulbs Lights says may
          still hold it, `Lights.groups/1`) lies wholly inside it
          (disjoint, largest first): a group frame never reaches a bulb
          outside its class.
      Each frame goes only while every bulb it was planned for still
      waits behind it (no newer command or restore replaced its job)
      and, read again just before, its target still reaches exactly
      them; else no more of it goes. Its bulb jobs wait behind it (no
      action, no staleness bound of their own). Once its frames went,
      the bulbs owed other frames send theirs at once. The check comes
      `:window_ms` (6 s) after its last frame was accepted, plus
      `:followup_gap_ms` (one frame's airtime) for each frame the Radio
      then held ahead of it: a bulb owed exactly its frames whose DP
      report since the moment before its first frame went shows every
      DP of a frame (as for a group command) has that frame as if its
      own job had sent it, and sends only the rest; a bulb whose report
      times couldn't be read then confirms nothing. Every frame not
      confirmed (a missed frame, a report lost to the others' replies,
      a key the broadcast can't open, a frame never sent) goes as the
      bulb's own, as before. So in the common case the Radio holds one
      frame, not one per bulb. A shared frame dropped, failed or out of
      time before anything went lets its bulb jobs go on at once, with a
      fresh staleness bound. An accepted frame can't be recalled: a
      stream taking a bulb back in the meantime (the Radio's queue,
      seconds) still sees it aired, as for a bulb's own frame. Each
      restore event logs how it was planned, and each check how many
      bulbs it confirmed (`Logger.info`, one line each).
    * **Restore.** `restore/3` sends each bulb its state as a bulb job
      (behind a shared frame, above). Its result is settled once every
      bulb's frames were accepted, or its report confirmed a shared
      frame (or a newer command took the bulb over): `:ok`, else
      `{:error, {:failed, macs}}`. It is answered (`{tag, result}`) once
      every followed frame (see "Discharged on air") in `airing` by
      then aired, was lost, or (replaced) its replacement did, so the
      asker's restore covers the whole drain. The frames followed
      aren't tied to one restore: an answer waits for every one
      followed when it is due, whichever restore or command sent it.
      HA commands are never held by this, only the answer. A bulb an
      LED job's frame was lost for before the answer fails it (the
      restore's own frame, or any earlier one: at worst the asker
      restores it once more). A frame not reported within
      `:air_timeout_ms` (30 000, more than a full Radio queue's
      airtime; a killed Radio reports nothing) is given up on as lost
      (a late report of it is ignored), and no answer waits longer
      than the last frame it waited for when due would have: one still
      waiting then (on frames that replaced them, each followed for
      its own `:air_timeout_ms`) goes, failing the bulbs of their LED
      jobs among its own. A
      shared frame carries nothing of its own (a waiter it reached is
      confirmed by its report, or sends its own frames), so its loss
      fails nothing. A restore of a bulb the owner holds, to exactly
      the state an earlier restore put it in (`LedOverride.restored?/3`:
      accepted, nothing of it lost since), while a frame carrying it
      (its own, or a shared one) is still on air (the Hub issues its
      restore again without a bulb an HA command took) sends nothing
      more for it; if that frame is then lost, the bulb fails this
      restore too. A restore of a bulb an HA command was received for since
      the stream took it (`led_snapshot/3`) is stale: it counts as done
      and isn't sent, so it never overwrites a newer command. A state
      that isn't a DP map (an older build's) is skipped.
      `cancel_restore/2` drops what is left of one, unanswered, even a
      result waiting for its frames to air; so does the death of the
      process that asked (monitored until the result is settled; an
      answer sent later to a dead process is lost harmlessly).
    * **Views.** Status reports of a bulb with a record there (held,
      being let go, owed a state), and for `:release_timeout_ms` after,
      never reach its view, nor do they later when a status repeats
      them (`LedOverride.screen/4`), so the view keeps the pre-stream
      state; `led_snapshot/3` reads what is owed, else the views, else the
      states kept in the Store, never asking Lights.
    * **A restarted Commander** starts with nothing held, released or
      owed: like every other queued command, what was waiting is lost.
      The Hub's next overlay report (every few seconds) holds its bulbs
      again. An HA command received since it started makes a restore of
      a bulb no stream took here stale (the stream that took it is
      older), and that bulb is taken back from the Hub, as after a cold
      boot, when the Hub's recovered snapshot is older than every
      command.
  """

  use GenServer

  require Logger

  alias Espex.Proto
  alias UniversalProxy.TuyaBeaconMesh.{Lights, Radio}
  alias UniversalProxy.TuyaMesh

  alias UniversalProxy.TuyaMesh.{
    Commands,
    Entities,
    GroupState,
    LedOverride,
    Presence,
    SharedPlan,
    Store
  }

  @retryable [:busy, :queue_full]
  @states_table Module.concat(__MODULE__, States)

  @type target :: {:bulb, String.t()} | {:group, 0..254}
  @type command :: %{
          target: target(),
          key: non_neg_integer(),
          device_id: non_neg_integer(),
          settings: Commands.settings(),
          request: Proto.LightCommandRequest.t()
        }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The light states last pushed to Home Assistant, for a new connection's
  initial states. `[]` when no Commander keeps them.
  """
  @spec light_states(:ets.table()) :: [Proto.LightStateResponse.t()]
  def light_states(table \\ @states_table) do
    for {_target, response} <- :ets.tab2list(table), do: response
  rescue
    ArgumentError -> []
  end

  @typedoc "Where `restore/3` answers: `send(pid, {tag, result})`."
  @type reply_to :: {pid(), term()}

  @typedoc "How a Hub is asked to let bulbs go (see `streaming/2`)."
  @type release :: ([String.t()], reply_to() -> any())

  @doc """
  Whether an LED stream holds any bulb (from its snapshot to its restore):
  it streams one, or holds one still in the inventory (a mesh cleared
  under a stream that ended can't hold up the next upload while the
  restore waits for it); `false` when the Commander isn't running
  (CLAUDE.md `catch :exit`).
  """
  @spec led_holding?(GenServer.server()) :: boolean()
  def led_holding?(server \\ __MODULE__) do
    GenServer.call(server, :led_holding?)
  catch
    :exit, _ -> false
  end

  @doc """
  The kept DP state (`Commands.snapshot_dps/1`) of each of `macs`, for
  an LED stream snapshot: the view here, else the state kept in the
  Store, else `nil` (the caller may know better). Never calls out.
  `{:error, :timeout | :unavailable}` (CLAUDE.md `catch :exit` idiom,
  with a busy Commander told apart from a missing one).
  """
  @spec led_snapshot([String.t()], GenServer.server(), timeout()) ::
          {:ok, %{String.t() => Commands.dps() | nil}} | {:error, :timeout | :unavailable}
  def led_snapshot(macs, server \\ __MODULE__, timeout \\ 5_000) when is_list(macs) do
    {:ok, GenServer.call(server, {:led_snapshot, macs}, timeout)}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Restores `states` (`%{mac => dps | nil}`) through the backlog and answers
  `reply_to` (see "LED stream"). Never blocks; a no-op when not running.
  """
  @spec restore(%{String.t() => Commands.dps() | nil}, reply_to(), GenServer.server()) :: :ok
  def restore(states, reply_to, server \\ __MODULE__) when is_map(states),
    do: GenServer.cast(server, {:led_restore, states, reply_to})

  @doc "Drops what is left of the restore answering `reply_to`, unanswered."
  @spec cancel_restore(reply_to(), GenServer.server()) :: :ok
  def cancel_restore(reply_to, server \\ __MODULE__),
    do: GenServer.cast(server, {:led_cancel_restore, reply_to})

  @doc """
  The bulbs an LED stream holds and streams to (see "LED stream"). An
  `:owner` (the Hub's pid) is monitored: when it goes away nothing stays
  held. `:release` (`([mac], reply_to) -> any`) asks that Hub to let
  bulbs go: it answers `{tag, {:ok, %{mac => dps}}}` to `reply_to`.
  """
  @spec streaming(
          %{
            required(:streaming) => [String.t()],
            required(:held) => [String.t()],
            optional(:owner) => pid() | nil,
            optional(:release) => release() | nil
          },
          GenServer.server()
        ) :: :ok
  def streaming(%{streaming: streaming, held: held} = overlay, server \\ __MODULE__) do
    report = {streaming, held, Map.get(overlay, :owner), Map.get(overlay, :release)}
    GenServer.cast(server, {:led_streaming, report})
  end

  @doc "Queues a light command. Never blocks; a no-op when not running."
  @spec command(command(), GenServer.server()) :: :ok
  def command(command, server \\ __MODULE__), do: GenServer.cast(server, {:command, command})

  # ── GenServer ────────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    server = Keyword.get(opts, :server, Espex.Server)

    state = %{
      lights: Keyword.get(opts, :lights, Lights),
      lights_opts: Keyword.get(opts, :lights_opts, []),
      radio_status: Keyword.get(opts, :radio_status, &default_radio_status/0),
      radio_poll_ms: Keyword.get(opts, :radio_poll_ms, 500),
      members: Keyword.get(opts, :members, &default_members/1),
      device_ids: Keyword.get(opts, :device_ids, &default_device_ids/0),
      inventory: Keyword.get(opts, :inventory, &default_inventory/0),
      pubsub: Keyword.get(opts, :pubsub, UniversalProxy.PubSub),
      push: Keyword.get(opts, :push, &default_push(server, &1)),
      presence: Keyword.get(opts, :presence, Presence),
      window_ms: Keyword.get(opts, :window_ms, 6_000),
      retry_ms: Keyword.get(opts, :retry_ms, 500),
      max_retry_ms: Keyword.get(opts, :max_retry_ms, 4_000),
      stale_ms: Keyword.get(opts, :stale_ms, 45_000),
      followup_gap_ms: Keyword.get(opts, :followup_gap_ms, 3_000),
      activity_hold_ms: Keyword.get(opts, :activity_hold_ms, 5_000),
      keepalive_ms: Keyword.get(opts, :keepalive_ms, 2_000),
      max_followups: Keyword.get(opts, :max_followups, 10),
      settings: Keyword.get(opts, :settings, &Store.settings/0),
      status: Keyword.get(opts, :status, &TuyaMesh.status/0),
      push_debounce_ms: Keyword.get(opts, :push_debounce_ms, 200),
      resubscribe_ms: Keyword.get(opts, :resubscribe_ms, 1_000),
      states: states_table(opts),
      saved_states: Keyword.get(opts, :saved_states, &default_saved_states/0),
      save_state: Keyword.get(opts, :save_state, &default_save_state/2),
      subscribe?: Keyword.get(opts, :subscribe, true),
      release: Keyword.get(opts, :release),
      # The reporting Hub's own `:release`.
      led_release: nil,
      # The Hub reporting the overlay: {pid, monitor} | nil.
      led_owner: nil,
      led:
        LedOverride.new(
          release_timeout_ms: Keyword.get(opts, :release_timeout_ms, 1_000),
          retry_ms: Keyword.get(opts, :owed_retry_ms, 1_000)
        ),
      led_timer: nil,
      restore_monitors: %{},
      saved: %{},
      mesh_groups: %{},
      pushed: %{},
      dirty: MapSet.new(),
      flush: nil,
      next_id: 1,
      jobs: %{},
      views: %{},
      touched: %{},
      # Frames held until then after a refusal for capacity; the hold
      # doubles while refusals last.
      blocked_until: nil,
      backoff_ms: Keyword.get(opts, :retry_ms, 500),
      signalled_at: nil,
      next_followup_at: nil,
      dispatch: nil,
      # Shared frames (see "LED stream"), by id; kept apart from `jobs`.
      shared: %{},
      # Values a broadcast changed on a bulb it wasn't for, owed back
      # (see "LED stream"): MAC => {sub-device id, entries}.
      repairs: %{},
      # When each bulb in `repairs` was last owed values (a broadcast
      # went): MAC => integer, increasing.
      owed_at: %{},
      # Followed frames (see "Restore": an LED bulb job's, a shared
      # frame, one settling repair entries) the Radio accepted and hasn't
      # reported off air yet: notify ref => %{macs (every bulb it carries
      # something to), leds ({mac, attempt} of the LED jobs it is part
      # of), settles (MAC => {DPs it sets, the bulb's `owed_at` when
      # sent}), key (dest and DP ids, as the Radio coalesces), until
      # (given up on then), seq (send order)}. Not tied to one restore:
      # an answer waits for every frame here when it is due.
      airing: %{},
      air_timer: nil,
      # Restores not yet answered: reply_to => %{macs, failed}, `failed`
      # the bulbs whose accepted frame never aired (see "LED stream").
      restoring: %{},
      # Restore answers held until the frames they wait for aired:
      # token => %{reply_to, result, macs, failed, waiting (refs that
      # were in `airing`, each leaving once reported or given up on, or
      # replaced by the frame that replaced it), until (answered then at
      # the latest), order}.
      answers: %{},
      air_timeout_ms: Keyword.get(opts, :air_timeout_ms, 30_000)
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    state = state |> seed() |> arm_flush()
    {:noreply, if(state.subscribe?, do: subscribe(state), else: state)}
  end

  @impl GenServer
  # Identity is checked first: a command for a light that no longer has
  # its sub-device id (an old mesh's group, during the provider's resync)
  # must not touch views, members or other jobs.
  def handle_cast({:command, %{target: target, device_id: device_id} = command}, state) do
    if valid?(read_ids(state), target, device_id) do
      {:noreply, state |> route(command) |> reschedule()}
    else
      Logger.debug(
        "TuyaMesh.Commander: #{describe(target)} command for a stale sub-device; dropped"
      )

      {:noreply, state}
    end
  end

  def handle_cast({:led_restore, states, {pid, _tag} = reply_to}, state) when is_pid(pid) do
    {valid, invalid} =
      Enum.split_with(states, fn {mac, dps} -> is_binary(mac) and (is_map(dps) or is_nil(dps)) end)

    if invalid != [] do
      Logger.warning(
        "TuyaMesh.Commander: #{length(invalid)} LED restore state(s) aren't DP maps; skipped"
      )
    end

    # A bulb no longer in the inventory has nothing to restore (it counts
    # as done).
    present = in_mesh(state)

    states =
      for {mac, dps} <- valid, present.(mac) != :gone, into: %{}, do: {mac, dps}

    # A bulb whose restore to this very state was accepted, with nothing
    # of it lost since, and is still on its way to the air (the same
    # restore asked again: the Hub re-issues it without a bulb an HA
    # command took) needs no frame more; if that frame is lost, this
    # restore fails it.
    state = prune_airing(state)
    airing = airing_macs(state)
    entry = %{macs: MapSet.new(Map.keys(states)), failed: MapSet.new()}
    state = put_in(state.restoring[reply_to], entry)

    {on_the_way, states} =
      Map.split_with(states, fn {mac, dps} ->
        MapSet.member?(airing, mac) and LedOverride.restored?(state.led, mac, dps)
      end)

    if on_the_way != %{} do
      Logger.info(
        "TuyaMesh.Commander: restore of #{map_size(on_the_way)} bulb(s) already airing; not sent again"
      )
    end

    state = state |> signal_activity(true) |> monitor(pid) |> led({:restore, reply_to, states})
    {:noreply, reschedule(state)}
  end

  def handle_cast({:led_cancel_restore, reply_to}, state),
    do:
      {:noreply,
       state |> drop_answers(reply_to) |> led({:cancel_restore, reply_to}) |> reschedule()}

  def handle_cast({:led_streaming, {streaming, held, owner, release}}, state) do
    before = state.led
    state = watch_hub(%{state | led_release: release}, owner)
    ids = read_ids(state)
    views = Map.new(held ++ streaming, &{&1, own_state(state, ids, &1)})
    state = led(state, {:overlay, %{held: held, streaming: streaming, owner: owner}, views})
    {:noreply, state |> mark_streaming(before) |> arm_flush() |> reschedule()}
  end

  def handle_cast(_msg, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:led_holding?, _from, state) do
    present = in_mesh(state)
    {:reply, LedOverride.holding?(state.led, &(present.(&1) == :gone)), state}
  end

  def handle_call({:led_snapshot, macs}, _from, state) do
    {led, owed} = LedOverride.snapshot(state.led, macs)
    state = %{state | led: led}
    ids = read_ids(state)
    {:reply, Map.new(macs, &{&1, owed[&1] || own_state(state, ids, &1)}), state}
  end

  defp admit(state, %{target: target, request: request} = command) do
    state = drop_stale_view(state, target, command.device_id)
    base = base_dps(state, target)

    current =
      own_current(state, target, known(view_dps(state, target, command.device_id)) || base)

    case Commands.batches(request, command.settings, current) do
      [] ->
        Logger.debug("TuyaMesh.Commander: nothing to send for #{inspect(target)}")
        state

      batches ->
        components = Commands.components(request, current)
        start_job(state, command, base, components, batches)
    end
  end

  # A bulb command's frames are computed from the bulb's own state (the
  # repair ledger over its view, see "LED stream").
  defp own_current(state, {:bulb, mac}, current),
    do: repaired(state, read_ids(state), mac, current)

  defp own_current(_state, _group, current), do: current

  @impl GenServer
  def handle_info({:dispatch, token}, %{dispatch: {token, _tref}} = state),
    do: {:noreply, %{state | dispatch: nil} |> dispatch() |> reschedule()}

  # The colour-temperature range or direction changed: every kept light
  # is encoded again (and its kept initial state with it).
  def handle_info({:tuya_mesh_store, :settings_changed}, state) do
    targets = Map.keys(state.views) ++ for(gid <- Map.keys(state.mesh_groups), do: {:group, gid})
    {:noreply, state |> reconcile() |> mark_dirty(targets) |> arm_flush() |> reschedule()}
  end

  # A (re)started Store: it may not have been there to seed from.
  def handle_info({:tuya_mesh_store, :ready}, state),
    do: {:noreply, state |> reconcile() |> resave() |> seed() |> arm_flush() |> reschedule()}

  # The Store may have dropped light states (a clear, another mesh): the
  # next change is saved again, nothing is restored eagerly.
  def handle_info({:tuya_mesh_store, :inventory_changed}, state),
    do: {:noreply, %{state | saved: %{}} |> reconcile() |> arm_flush() |> reschedule()}

  def handle_info({:tuya_mesh_store, _event}, state),
    do: {:noreply, state |> reconcile() |> arm_flush() |> reschedule()}

  def handle_info(:resubscribe, state), do: {:noreply, state |> subscribe() |> reschedule()}

  def handle_info({:tuya_mesh_status, status}, state),
    do: {:noreply, state |> apply_status(status) |> arm_flush() |> reschedule()}

  def handle_info({:flush, token}, %{flush: {token, _tref}} = state),
    do: {:noreply, %{state | flush: nil} |> flush()}

  def handle_info({{:led_release, id}, {:ok, states}}, state) when is_map(states) do
    before = state.led
    state = led(state, {:released, id, states})
    {:noreply, state |> mark_streaming(before) |> arm_flush() |> reschedule()}
  end

  def handle_info({:led_tick, token}, %{led_timer: {token, _tref, _at}} = state),
    do: {:noreply, %{state | led_timer: nil} |> led(:tick) |> reschedule()}

  # An LED frame aired, or left the Radio's queue for good: either way
  # the Radio holds it no more.
  def handle_info({:radio_tx, ref, outcome}, state),
    do: {:noreply, state |> aired(ref, outcome) |> demonitor_idle() |> reschedule()}

  def handle_info({:air_prune, token}, %{air_timer: {token, _tref, _at}} = state),
    do:
      {:noreply, %{state | air_timer: nil} |> prune_airing() |> demonitor_idle() |> reschedule()}

  # The Hub can also be a restore's asker: each monitor has its own DOWN.
  def handle_info({:DOWN, mref, :process, pid, _reason}, state) do
    cond do
      state.led_owner == {pid, mref} ->
        Logger.warning("TuyaMesh.Commander: the LED stream Hub went away; its bulbs are let go")
        before = state.led
        state = led(%{state | led_owner: nil, led_release: nil}, {:owner_down, pid})
        {:noreply, state |> mark_streaming(before) |> arm_flush() |> reschedule()}

      Map.get(state.restore_monitors, pid) == mref ->
        state = %{state | restore_monitors: Map.delete(state.restore_monitors, pid)}
        state = drop_asker(state, pid)

        state =
          for({^pid, _tag} = reply_to <- LedOverride.restore_askers(state.led), do: reply_to)
          |> Enum.reduce(state, &led(&2, {:cancel_restore, &1}))

        {:noreply, reschedule(state)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Jobs ─────────────────────────────────────────────────────────────

  defp start_job(state, command, base, components, batches, led \\ nil) do
    id = state.next_id
    target = command.target
    batches = with_repair(state, target, command.device_id, batches)
    {members, follows?} = members(state, target)

    job = %{
      id: id,
      target: target,
      command: command,
      base: base,
      components: components,
      phase: :send,
      pending: batches,
      sent: [],
      members: members,
      # The group's current membership, joiners included, which a
      # broadcast reaches; `members` are the ones direct frames may go to
      # (no joiners, and a diversion drops the superseded ones).
      resolved: members,
      # Members from the status stream: later statuses' changes apply.
      follows?: follows?,
      snapshot: snapshot(state, target, members),
      sent_at: nil,
      then_check?: false,
      budget: state.max_followups,
      accepted: %{},
      ready_at: now(),
      deadline: now() + state.stale_ms,
      # {mac, attempt} of an LedOverride job (see "LED stream").
      led: led,
      # The shared frame (its job id) this bulb job waits behind.
      wait: nil
    }

    macs = if match?({:bulb, _}, target), do: [elem(target, 1)], else: members

    # A group command replaces its members' own commands.
    jobs = Map.drop(state.jobs, for(mac <- members, do: {:bulb, mac}))
    touched = Map.merge(state.touched, Map.new(macs, &{&1, id}))

    %{
      state
      | next_id: id + 1,
        jobs: Map.put(jobs, target, job),
        touched: touched
    }
  end

  # Every step starts at the execution boundary: a light that is no longer
  # the one commanded gets nothing more.
  defp step(state, %{target: {:shared, _}} = job), do: run_shared(state, job)

  defp step(state, job) do
    if current?(state, job), do: run(state, job), else: abandon(state, job)
  end

  # Never re-broadcast over a member's newer command (its own, or another
  # group's), nor over a bulb owed values it doesn't set (see "LED
  # stream"): the rest goes to the other members directly.
  defp run(state, %{phase: :send, target: {:group, _}} = job) do
    state = take_owed(state, job)

    case Enum.filter(job.resolved, &newer_command?(state, &1, job)) do
      [] -> send_step(state, job)
      superseded -> divert(state, job, job.members -- superseded)
    end
  end

  defp run(state, %{phase: :send} = job), do: send_step(state, job)

  defp run(state, %{phase: :check} = job), do: check(state, job)

  defp run(state, %{phase: :direct, pending: []} = job), do: finish_direct(state, job)

  defp run(state, %{phase: :followup, pending: []} = job), do: done(state, job)

  defp run(state, %{pending: [{mac, batch} | rest]} = job) do
    if newer_command?(state, mac, job),
      do: run(state, %{job | pending: drop_mac(rest, mac)}),
      else: direct_send(state, job, mac, batch, rest)
  end

  # Each bulb the group frame would reach (a joiner too) that is owed
  # values (see "LED stream") the frame doesn't set gets the rest of the
  # command as its own bulb job instead (owed values first): newer there,
  # so no group frame goes over it. An older ready job of its own has
  # already gone (the oldest ready job goes first).
  defp take_owed(state, job) do
    keys = job.pending |> List.flatten() |> Keyword.keys()
    ids = read_ids(state)
    batches = job.pending |> List.flatten() |> Commands.split()

    Enum.reduce(job.resolved, state, fn mac, state ->
      with false <- newer_command?(state, mac, job),
           {id, owed} <- Map.get(state.repairs, mac),
           true <- valid?(ids, {:bulb, mac}, id),
           true <- Enum.any?(owed, fn {key, _v} -> key not in keys end) do
        command = %{target: {:bulb, mac}, device_id: id, settings: job.command.settings}
        start_job(state, command, %{}, job.components, batches)
      else
        _not_owed -> state
      end
    end)
  end

  defp send_step(state, %{pending: [batch | rest]} = job) do
    {result, state} = send_frame(state, job, job.target, batch)

    case result do
      :ok ->
        state = state |> accepted_frame() |> addressed(job) |> record(job, batch)
        job = %{job | pending: rest, sent: job.sent ++ batch, sent_at: now()}
        if rest == [], do: sent_all(state, job), else: continue(state, job, 0)

      :stale ->
        abandon(state, job)

      {:error, reason} when reason in @retryable ->
        hold(state, job)

      {:error, reason} ->
        Logger.info(
          "TuyaMesh.Commander: #{describe(job.target)} command failed: #{inspect(reason)}"
        )

        stop_sending(state, job)
    end
  end

  # The unsent batches go to `live` members directly, within the budget;
  # what was broadcast is still checked after the window.
  defp divert(state, job, []) do
    Logger.debug("TuyaMesh.Commander: #{describe(job.target)} superseded on every member")
    stop_sending(state, job)
  end

  defp divert(state, job, live) do
    Logger.debug("TuyaMesh.Commander: #{describe(job.target)} goes direct to #{length(live)}")
    remaining = List.flatten(job.pending)
    plan = for mac <- live, do: {mac, Commands.split(remaining)}
    {items, budget} = within_budget(job, plan)

    job = %{
      job
      | phase: :direct,
        pending: items,
        budget: budget,
        members: live,
        then_check?: job.sent != []
    }

    run(state, job)
  end

  defp direct_send(state, job, mac, batch, rest) do
    {result, state} = send_frame(state, job, {:bulb, mac}, batch)

    case result do
      :stale ->
        abandon(state, job)

      :ok ->
        {state, job} = state |> accepted_frame() |> accept(job, mac, batch)
        state = if job.phase == :followup, do: followup_sent(state), else: state
        continue(state, %{job | pending: rest}, 0)

      {:error, reason} when reason in @retryable ->
        hold(state, job)

      # A bulb that failed gets none of its later frames either.
      {:error, reason} ->
        Logger.info("TuyaMesh.Commander: direct send to #{mac} failed: #{inspect(reason)}")
        continue(state, %{job | pending: drop_mac(rest, mac)}, 0)
    end
  end

  # A diverted batch a member accepted: kept for that member, and for the
  # group once the diversion is over.
  defp accept(state, %{phase: :direct} = job, mac, batch) do
    ids = read_ids(state)
    state = update_member_view(state, mac, Commands.expected(batch), job.components, ids)
    {state, %{job | accepted: Map.update(job.accepted, mac, batch, &(&1 ++ batch))}}
  end

  defp accept(state, job, _mac, _batch), do: {state, job}

  defp finish_direct(state, job) do
    accepted = job.accepted |> Map.values() |> List.flatten() |> Enum.uniq()

    state =
      if accepted == [],
        do: state,
        else: record_light(state, job, Commands.expected(accepted))

    state = if job.sent != [] or accepted != [], do: push(state, job), else: state

    if job.then_check?,
      do: continue(state, %{job | phase: :check, pending: []}, check_delay(state, job)),
      else: done(state, job)
  end

  defp drop_mac(items, mac), do: Enum.reject(items, &match?({^mac, _batch}, &1))

  # The one way a frame goes out: the job's light is checked against the
  # Store right before every send, since a mesh can change during any
  # earlier call (a confirmation read, a failed send) before its
  # broadcast reaches this process. An LED job's frames are followed
  # until they air (see "LED stream").
  defp send_frame(state, job, dest, batch) do
    if current?(state, job) do
      case carried(state, job, dest, batch) do
        %{leds: [], settles: settles} when settles == %{} ->
          {lights_send(state, dest, batch, []), state}

        carried ->
          tracked_send(state, dest, batch, carried)
      end
    else
      {:stale, state}
    end
  end

  # What a frame of `job` carries (see "Restore"): the LED job it is part
  # of, and the repair entries it would settle on the bulbs it reaches
  # (those whose views it updates).
  defp carried(state, job, dest, batch) do
    leds =
      case job do
        %{led: {mac, _attempt} = led, target: {:bulb, mac}} -> [led]
        _other -> []
      end

    sent = Commands.expected(batch)

    settles =
      for mac <- reached(state, job, dest),
          stamp = owed_stamp(state, mac, sent),
          stamp != nil,
          into: %{},
          do: {mac, {sent, stamp}}

    macs = Enum.uniq(Enum.map(leds, &elem(&1, 0)) ++ Map.keys(settles))
    %{macs: macs, leds: leds, settles: settles}
  end

  defp reached(_state, _job, {:bulb, mac}), do: [mac]

  defp reached(state, job, {:group, _gid}),
    do: Enum.reject(job.resolved, &newer_command?(state, &1, job))

  # The bulb's `owed_at` when a frame setting `sent` would settle some of
  # its repair entries, else nil.
  defp owed_stamp(state, mac, sent) do
    case Map.get(state.repairs, mac) do
      {_id, owed} ->
        if Enum.any?(owed, &Map.has_key?(sent, Commands.dp_id(&1))),
          do: Map.get(state.owed_at, mac)

      nil ->
        nil
    end
  end

  # A send whose frame, once accepted, is in `airing` until the Radio
  # reports it off air (or dropped), carrying `carried` (see "Restore").
  # One whose fate is unknown (a timeout) isn't followed: its late report
  # is ignored.
  defp tracked_send(state, dest, batch, carried) do
    ref = make_ref()

    case lights_send(state, dest, batch, notify: {self(), ref}) do
      :ok ->
        entry =
          Map.merge(carried, %{
            key: {dest, batch |> Keyword.keys() |> Enum.sort() |> Enum.uniq()},
            until: now() + state.air_timeout_ms,
            seq: System.unique_integer([:monotonic])
          })

        state = restate_repairs(state, carried.settles, batch)
        {:ok, arm_air(put_in(state.airing[ref], entry))}

      other ->
        {other, state}
    end
  end

  defp lights_send(state, {:bulb, mac}, batch, opts),
    do: state.lights.set(mac, batch, [ack: true] ++ opts ++ state.lights_opts)

  defp lights_send(state, {:group, gid}, batch, opts),
    do: state.lights.group_set(gid, batch, [ack: true] ++ opts ++ state.lights_opts)

  defp lights_send(state, :broadcast, batch, opts),
    do: state.lights.broadcast_set(batch, [ack: true] ++ opts ++ state.lights_opts)

  # No capacity: the frame stays first in line and every frame waits.
  defp hold(state, job) do
    state = %{
      state
      | blocked_until: now() + state.backoff_ms,
        backoff_ms: min(state.backoff_ms * 2, state.max_retry_ms)
    }

    put_job(state, job)
  end

  defp put_job(state, %{target: {:shared, id}} = job),
    do: %{state | shared: Map.put(state.shared, id, job)}

  defp put_job(state, job), do: %{state | jobs: Map.put(state.jobs, job.target, job)}

  defp accepted_frame(state), do: %{state | blocked_until: nil, backoff_ms: state.retry_ms}

  # What went out still counts: pushed, but no follow-ups for the rest.
  defp stop_sending(state, %{sent: []} = job), do: done(state, job)
  defp stop_sending(state, job), do: done(push(state, job), job)

  defp sent_all(state, %{target: {:bulb, _}} = job), do: done(push(state, job), job)

  defp sent_all(state, %{members: []} = job), do: done(push(state, job), job)

  defp sent_all(state, job),
    do: continue(push(state, job), %{job | phase: :check, pending: []}, state.window_ms)

  defp check_delay(state, job), do: max(job.sent_at + state.window_ms - now(), 0)

  defp now, do: System.monotonic_time(:millisecond)

  # Members that haven't shown the DPs since the command get them directly.
  defp check(state, job) do
    case state.lights.all(state.lights_opts) do
      {:ok, bulbs} ->
        by_mac = Map.new(bulbs, &{&1.mac, &1})

        plan =
          for mac <- job.members, not newer_command?(state, mac, job) do
            {mac, followups_for(mac, Map.get(by_mac, mac), job)}
          end

        {items, budget} = within_budget(job, plan)

        # Only plans: the follow-ups go through the dispatcher, under the
        # capacity hold, the follow-up pacing and user-frame priority.
        continue(
          state,
          %{job | phase: :followup, pending: items, budget: budget, then_check?: false},
          0
        )

      {:error, reason} ->
        Logger.debug("TuyaMesh.Commander: no follow-ups (Lights: #{inspect(reason)})")
        done(state, job)
    end
  end

  # Every member's first frame, then every member's second, cut at the
  # command's remaining budget.
  defp within_budget(job, plan) do
    rounds = plan |> Enum.map(fn {_mac, batches} -> length(batches) end) |> Enum.max(fn -> 0 end)

    items =
      for i <- 0..(rounds - 1)//1,
          {mac, batches} <- plan,
          i < length(batches),
          do: {mac, Enum.at(batches, i)}

    {taken, dropped} = Enum.split(items, job.budget)

    if dropped != [] do
      Logger.debug(
        "TuyaMesh.Commander: #{describe(job.target)}: #{length(dropped)} direct frames over the budget"
      )
    end

    {taken, job.budget - length(taken)}
  end

  defp followups_for(mac, bulb, job) do
    before = Map.get(job.snapshot, mac, %{})
    Commands.split(Commands.unconfirmed(job.sent, SharedPlan.reported_since(bulb, before)))
  end

  defp later?(_at, :error), do: true
  defp later?(at, {:ok, before}), do: at > before

  defp newer_command?(state, mac, job), do: Map.get(state.touched, mac, 0) > job.id

  # A broadcast that aired is the latest command for every current member
  # it reached (a joiner too), so an older command's follow-up never
  # overrides it. Never called with a superseded member (see `run/2`).
  defp addressed(state, %{target: {:group, _}} = job),
    do: %{state | touched: Map.merge(state.touched, Map.new(job.resolved, &{&1, job.id}))}

  defp addressed(state, _bulb_job), do: state

  # The job's next action is due after `delay`; a confirmation pass gets
  # its own staleness bound from when it starts.
  defp continue(state, job, delay) do
    ready_at = now() + delay

    job =
      if job.phase == :check,
        do: %{job | ready_at: ready_at, deadline: ready_at + state.stale_ms},
        else: %{job | ready_at: ready_at}

    put_job(state, job)
  end

  # ── Dispatch ─────────────────────────────────────────────────────────

  # One action per dispatch: commands that arrived meanwhile (even during
  # its calls) are admitted, and supersede, before the next frame. An
  # action makes at most one Lights call, except a shared frame's (up to
  # three: `Lights.all/1`, `Lights.groups/1` and the send; its check one).
  # Every path that has made a call returns here through `continue/3`
  # rather than trying the next frame itself. Frames given up on are
  # lost here, before a job is picked: a loss can replace jobs, and a
  # step writes back the job it picked.
  defp dispatch(state) do
    now = now()
    state = state |> prune_airing() |> wake_waiters() |> expire(now) |> signal_activity(false)

    case next_job(state, now) do
      nil ->
        state

      job ->
        if followup_frame?(job) and not radio_drained?(state),
          do: wait_for_radio(state, now),
          else: step(state, job)
    end
  end

  # A follow-up goes only when the Radio has nothing queued: `:ok` from
  # Lights means the frame entered the Radio's FIFO, so pacing alone would
  # still let several follow-ups queue ahead of a later user command. An
  # unknown status counts as not drained (for follow-ups only).
  defp radio_drained?(state) do
    case state.radio_status.() do
      {:ok, %{queued: 0}} -> true
      _queued_or_unknown -> false
    end
  catch
    :exit, _reason -> false
  end

  # Polled again after `:radio_poll_ms` (user frames are never held).
  defp wait_for_radio(state, now) do
    at = now + state.radio_poll_ms
    %{state | next_followup_at: max(state.next_followup_at || at, at)}
  end

  defp default_radio_status, do: Radio.status(timeout: 500)

  defp next_job(state, now) do
    (active_jobs(state) ++ Map.values(state.shared))
    |> Enum.filter(&(available_at(state, &1) <= now))
    |> Enum.min_by(&{priority(&1), order(&1)}, fn -> nil end)
  end

  # In order received, but a shared frame just ahead of the bulb jobs of
  # the event that planned it (else they'd queue a frame each before it),
  # and the waiters it let go (`release_own/2`) right after it.
  defp order(%{target: {:shared, _}, before: before}), do: {before, 0, 0}
  defp order(%{lead: {before, rank}} = job), do: {before, rank, job.id}
  defp order(job), do: {job.id, 3, 0}

  # Every job but the bulb jobs waiting behind a shared frame: those have
  # no action due and no deadline until it is done (`wake_waiters/1`).
  defp active_jobs(state), do: state.jobs |> Map.values() |> Enum.reject(&waiting?(state, &1))

  defp waiting?(state, %{wait: id}) when is_integer(id), do: Map.has_key?(state.shared, id)

  defp waiting?(_state, _job), do: false

  # When a job's next action may run: frames not during a capacity hold,
  # follow-up frames not before the shared follow-up pacing allows.
  defp available_at(state, job) do
    holds =
      cond do
        followup_frame?(job) -> [state.blocked_until, state.next_followup_at]
        frame?(job) -> [state.blocked_until]
        true -> []
      end

    Enum.max([job.ready_at | Enum.reject(holds, &is_nil/1)])
  end

  defp followup_frame?(job), do: job.phase == :followup and frame?(job)

  # One follow-up per `:followup_gap_ms` across every command, so they
  # never queue more than a frame ahead of a new user command.
  defp followup_sent(state), do: %{state | next_followup_at: now() + state.followup_gap_ms}

  defp priority(%{phase: phase}) when phase in [:send, :direct], do: 0
  defp priority(%{phase: :check}), do: 1
  defp priority(%{phase: :followup}), do: 2

  defp frame?(%{phase: :send}), do: true
  defp frame?(%{phase: phase, pending: [_ | _]}) when phase in [:direct, :followup], do: true
  defp frame?(_job), do: false

  # The next wake-up: the earliest due action (frames not before the
  # capacity hold), the earliest staleness bound, and, with work left, the
  # Presence keepalive (due `:keepalive_ms` after the last signal).
  defp reschedule(%{jobs: jobs, shared: shared} = state)
       when map_size(jobs) == 0 and map_size(shared) == 0,
       do: arm(state, nil)

  defp reschedule(state) do
    now = now()
    active = active_jobs(state) ++ Map.values(state.shared)

    due = for job <- active, do: available_at(state, job)

    deadlines = for job <- active, do: job.deadline + 1

    # From the last signal, so re-arming (every status does) never
    # postpones the keepalive past the Presence hold.
    keepalive = (state.signalled_at || now) + state.keepalive_ms
    at = Enum.min([keepalive | due ++ deadlines])
    arm(state, max(at - now, 0))
  end

  defp arm(state, delay) do
    with {_token, tref} <- state.dispatch, do: Process.cancel_timer(tref)

    case delay do
      nil ->
        %{state | dispatch: nil}

      ms ->
        token = make_ref()
        %{state | dispatch: {token, Process.send_after(self(), {:dispatch, token}, ms)}}
    end
  end

  # A command that couldn't be sent in time is dropped: nothing runs
  # absurdly late. What did go out is still pushed.
  defp expire(state, now) do
    (active_jobs(state) ++ Map.values(state.shared))
    |> Enum.filter(&(&1.deadline < now))
    |> Enum.reduce(state, fn
      %{target: {:shared, _}, phase: :send} = job, state ->
        Logger.info("TuyaMesh.Commander: #{describe(job.dest)} shared frame out of time")
        shared_stopped(state, job)

      %{target: {:shared, _}} = job, state ->
        done(state, job)

      job, state ->
        # A light that is no longer the one commanded gets no push.
        if current?(state, job), do: expire_job(state, job), else: abandon(state, job)
    end)
  end

  defp expire_job(state, %{phase: phase} = job) when phase in [:send, :direct] do
    Logger.info(
      "TuyaMesh.Commander: #{describe(job.target)} command not sent within " <>
        "#{state.stale_ms} ms; dropped"
    )

    if phase == :send,
      do: stop_sending(state, job),
      else: finish_direct(state, %{job | then_check?: false})
  end

  defp expire_job(state, job) do
    Logger.debug("TuyaMesh.Commander: #{describe(job.target)} follow-ups out of time; dropped")
    done(state, job)
  end

  # Presence holds off new pings while there is work (see "Backlog").
  defp signal_activity(state, force?) do
    now = now()

    if force? or ((state.jobs != %{} or state.shared != %{}) and stale_signal?(state, now)) do
      Presence.command_activity(state.presence, state.activity_hold_ms)
      %{state | signalled_at: now}
    else
      state
    end
  end

  defp stale_signal?(%{signalled_at: nil}, _now), do: true
  defp stale_signal?(state, now), do: now - state.signalled_at >= div(state.keepalive_ms, 2)

  defp done(state, %{target: {:shared, id}}),
    do: wake_waiters(%{state | shared: Map.delete(state.shared, id)})

  defp done(state, job) do
    case Map.get(state.jobs, job.target) do
      %{id: id} when id == job.id ->
        led_outcome(%{state | jobs: Map.delete(state.jobs, job.target)}, job)

      _other ->
        state
    end
  end

  # ── Mesh identity ────────────────────────────────────────────────────

  defp current?(state, job), do: valid?(read_ids(state), job.target, job.command.device_id)

  defp valid?(ids, target, device_id), do: Map.get(ids, target) == device_id

  # A broadcast has no sub-device: what it reaches is checked before
  # every frame (`shared_reaches?/3`).
  defp shared_current?(_ids, %{dest: :broadcast}), do: true
  defp shared_current?(ids, job), do: valid?(ids, job.dest, job.device_id)

  defp abandon(state, job) do
    Logger.info(
      "TuyaMesh.Commander: #{describe(job.target)} is no longer the light commanded; dropped"
    )

    state = done(state, job)

    %{state | views: Map.delete(state.views, job.target)}
    |> forget_pushed([job.target])
    |> mark_taken(job.resolved)
  end

  # Drops the commands and kept DPs of every light whose id changed.
  defp reconcile(state) do
    ids = read_ids(state)

    {jobs, stale} =
      Map.split_with(state.jobs, fn {target, job} ->
        Map.get(ids, target) == job.command.device_id
      end)

    # A shared group frame whose group changed is dropped, its bulbs going
    # on, unless a frame of it went: then it sends no more (its target is
    # checked before each frame) but its check still confirms what landed.
    shared =
      Map.filter(state.shared, fn {_id, job} -> job.sent != [] or shared_current?(ids, job) end)

    if stale != %{} do
      Logger.info("TuyaMesh.Commander: mesh changed; dropped #{map_size(stale)} commands")
    end

    {views, stale_views} =
      Map.split_with(state.views, fn {target, view} -> Map.get(ids, target) == view.device_id end)

    stale_pushed =
      for {target, response} <- state.pushed,
          Map.get(ids, target) != response.device_id,
          do: target

    # A light that is still there under a new sub-device (a new mesh can
    # keep a group's local id and members) gets its state again, derived
    # from what is still known; so does a group never pushed.
    renewed =
      (Map.keys(stale_views) ++ stale_pushed)
      |> Enum.filter(&Map.has_key?(ids, &1))

    unpushed =
      for gid <- Map.keys(state.mesh_groups),
          not Map.has_key?(state.pushed, {:group, gid}),
          do: {:group, gid}

    taken = stale |> Map.values() |> Enum.flat_map(& &1.resolved)

    repairs =
      Map.filter(state.repairs, fn {mac, {id, _owed}} -> valid?(ids, {:bulb, mac}, id) end)

    owed_at = Map.take(state.owed_at, Map.keys(repairs))

    %{state | jobs: jobs, views: views, shared: shared, repairs: repairs, owed_at: owed_at}
    |> forget_pushed(stale_pushed)
    |> mark_dirty(renewed ++ unpushed)
    |> mark_taken(Enum.uniq(taken))
    |> led_reconciled(Map.values(stale), ids)
    |> wake_waiters()
  end

  defp read_ids(state) do
    case state.device_ids.() do
      ids when is_map(ids) -> ids
      _unreadable -> %{}
    end
  end

  # Once, at start. The subscription links this process to the PubSub
  # registry, so a registry restart restarts it and it subscribes afresh;
  # without PubSub it runs unsubscribed, the per-send check still holding.
  # Retried every `:resubscribe_ms` while PubSub is down (its lifecycle is
  # independent of this process). Topics already held are skipped: the
  # registry is :duplicate and would deliver twice. Whatever was broadcast
  # meanwhile is lost, so every (re)subscription reads a fresh status. A
  # subscription links this process to the registry: a registry restart
  # restarts it, and it subscribes afresh.
  defp subscribe(state) do
    held = Registry.keys(state.pubsub, self())

    added =
      for topic <- [Store.topic(), TuyaMesh.topic()], topic not in held do
        :ok = Phoenix.PubSub.subscribe(state.pubsub, topic)
        topic
      end

    if added == [],
      do: state,
      else:
        state
        |> reconcile()
        |> resave()
        |> seed()
        |> apply_status(state.status.())
        |> arm_flush()
  rescue
    ArgumentError ->
      Logger.debug("TuyaMesh.Commander: PubSub unavailable; retrying")
      Process.send_after(self(), :resubscribe, state.resubscribe_ms)
      state
  end

  # ── Views and optimistic state ───────────────────────────────────────

  # A kept view belongs to one sub-device: another id's is never used
  # (without Store broadcasts, a replaced mesh's would linger).
  # A view with no values yet (only send times) knows nothing.
  defp known(dps) when dps == %{}, do: nil
  defp known(dps), do: dps

  defp view_dps(state, target, device_id) do
    case Map.get(state.views, target) do
      %{device_id: ^device_id, dps: dps} -> dps
      _none_or_stale -> nil
    end
  end

  defp drop_stale_view(state, target, device_id) do
    case Map.get(state.views, target) do
      %{device_id: id} when id != device_id -> %{state | views: Map.delete(state.views, target)}
      _same_or_none -> state
    end
  end

  # What an accepted batch set, kept for the light (and, after a group
  # batch, for its members already known).
  defp record(state, job, batch) do
    sent = Commands.expected(batch)
    state = record_light(state, job, sent)

    ids = if job.resolved == [], do: %{}, else: read_ids(state)

    job.resolved
    |> Enum.reject(&newer_command?(state, &1, job))
    |> Enum.reduce(state, &update_member_view(&2, &1, sent, job.components, ids))
  end

  defp record_light(state, job, sent) do
    dps =
      (known(view_dps(state, job.target, job.command.device_id)) || job.base)
      |> Map.merge(sent)
      |> Map.merge(Commands.committed(job.components, sent))
      |> Commands.reconcile_components(sent)

    id = job.command.device_id

    view =
      case Map.get(state.views, job.target) do
        %{device_id: ^id} = view -> %{view | dps: dps, sent_at: sent_times(view, id, sent)}
        _none_or_stale -> %{device_id: id, dps: dps, sent_at: sent_times(nil, id, sent)}
      end

    %{state | views: Map.put(state.views, job.target, view)}
  end

  # A member whose state isn't known yet still gets the send times (and
  # no values), so a report older than the group's send can't win later.
  defp update_member_view(state, mac, sent, components, ids) do
    target = {:bulb, mac}

    case Map.fetch(state.views, target) do
      {:ok, %{dps: dps} = view} when dps == %{} ->
        view = %{view | sent_at: sent_times(view, view.device_id, sent)}
        %{state | views: Map.put(state.views, target, view)}

      {:ok, view} ->
        dps =
          view.dps
          |> Map.merge(sent)
          |> Map.merge(Commands.committed(components, sent))
          |> Commands.reconcile_components(sent)

        view = %{view | dps: dps, sent_at: sent_times(view, view.device_id, sent)}
        %{state | views: Map.put(state.views, target, view)}

      :error ->
        case Map.get(ids, target) do
          id when is_integer(id) ->
            view = %{device_id: id, dps: %{}, sent_at: sent_times(nil, id, sent)}
            %{state | views: Map.put(state.views, target, view)}

          nil ->
            state
        end
    end
  end

  # When a DP was last set optimistically: a real report only supersedes
  # it when newer.
  defp sent_times(%{device_id: id, sent_at: at}, id, sent),
    do: Map.merge(at, Map.new(sent, fn {dp, _v} -> {dp, now()} end))

  defp sent_times(_view, _id, sent), do: Map.new(sent, fn {dp, _v} -> {dp, now()} end)

  # A command's accepted sends: the light's state now; its members' and
  # the groups sharing a light with it on the next flush.
  defp push(state, job) do
    ids = read_ids(state)
    state = push_target(state, job.target, job.command.settings, ids)

    related =
      case job.target do
        {:bulb, mac} ->
          groups_of(state, [mac])

        {:group, _gid} ->
          for(mac <- job.resolved, do: {:bulb, mac}) ++ groups_of(state, job.resolved)
      end

    state |> mark_dirty(related -- [job.target]) |> arm_flush()
  end

  # ── Light states ─────────────────────────────────────────────────────

  # Real reports from the Resolver's status: a DP the bulb reported after
  # it was last set here replaces the kept value (see `Commands.reconcile_components/2`).
  defp apply_status(state, %{bulbs: bulbs} = status) when is_list(bulbs) do
    ids = read_ids(state)
    old_groups = state.mesh_groups

    groups =
      Map.new(Map.get(status, :groups, []), fn g -> {g.local_id, Map.get(g, :members, [])} end)

    # A new group, or one whose members changed, is derived again whether
    # or not anything reported; a removed one is forgotten.
    changed =
      for {gid, members} <- groups, Map.get(state.mesh_groups, gid) != members, do: {:group, gid}

    removed =
      for gid <- Map.keys(state.mesh_groups), not Map.has_key?(groups, gid), do: {:group, gid}

    state =
      %{state | mesh_groups: groups, views: Map.drop(state.views, removed)}
      |> forget_pushed(removed)
      |> mark_dirty(changed)
      |> regroup(old_groups, groups)
      |> led_regrouped(old_groups, groups)

    # A bulb the LED stream holds, or is letting go, reports music mode:
    # its view keeps the pre-stream state (see "LED stream"), and those
    # reports stay out when a later status repeats them.
    {live, state} = Enum.map_reduce(bulbs, state, &led_screen(&2, &1))

    {state, macs} =
      Enum.reduce(live, {state, []}, fn bulb, {state, macs} ->
        case real_report(state, bulb, Map.get(ids, {:bulb, bulb.mac})) do
          nil -> {state, macs}
          {:seen, state} -> {state, macs}
          state -> {state, [bulb.mac | macs]}
        end
      end)

    mark_dirty(state, for(mac <- macs, do: {:bulb, mac}) ++ groups_of(state, macs))
  end

  defp apply_status(state, _status), do: state

  defp led_screen(state, %{mac: mac} = bulb) do
    dp_at = for {dp, at} <- Map.get(bulb, :dp_at) || %{}, is_integer(at), into: %{}, do: {dp, at}
    {led, dp_at} = LedOverride.screen(state.led, mac, dp_at, now())
    {Map.put(bulb, :dp_at, dp_at), %{state | led: led}}
  end

  # Per DP: a DP whose report time (`dp_at`) moved since last seen here is
  # taken unless it was set here after that report. A ping moves no DP's
  # time, so it never brings old values back.
  #
  # The cursor (when each DP was last seen, `:reported`) lives in the bulb's
  # view, so it goes wherever the view goes: a view dropped and built again
  # (an identity blip, say, then a group send's send times) starts with
  # none, and the retained DPs are taken again.
  defp real_report(state, %{mac: mac} = bulb, id) when is_integer(id) do
    values = Map.get(bulb, :dps) || %{}
    target = {:bulb, mac}

    view =
      case Map.get(state.views, target) do
        %{device_id: ^id} = view -> view
        _none_or_stale -> %{device_id: id, dps: %{}, sent_at: %{}}
      end

    seen = Map.get(view, :reported, %{})

    fresh =
      for {dp, at} <- Map.get(bulb, :dp_at) || %{},
          is_integer(dp) and is_integer(at),
          Map.has_key?(values, dp),
          later?(at, Map.fetch(seen, dp)),
          into: %{},
          do: {dp, at}

    if fresh == %{} do
      nil
    else
      real =
        for {dp, at} <- fresh,
            later?(at, Map.fetch(view.sent_at, dp)),
            into: %{},
            do: {dp, values[dp]}

      dps = view.dps |> Map.merge(real) |> Commands.reconcile_components(real)

      view =
        Map.merge(view, %{
          dps: dps,
          sent_at: Map.drop(view.sent_at, Map.keys(real)),
          reported: Map.merge(seen, fresh)
        })

      state = %{state | views: Map.put(state.views, target, view)}
      if real == %{}, do: {:seen, state}, else: state
    end
  end

  defp real_report(_state, _bulb, _id), do: nil

  # ── Membership changes ───────────────────────────────────────────────

  # Pending group commands follow what changed between the last status
  # and this one (see "Membership changes"); a group first seen now has
  # nothing to compare.
  defp regroup(state, old_groups, groups) do
    state.jobs
    |> Map.values()
    |> Enum.filter(
      &match?(%{target: {:group, gid}, follows?: true} when is_map_key(old_groups, gid), &1)
    )
    |> Enum.reduce(state, fn %{target: {:group, gid}} = job, state ->
      before = Map.fetch!(old_groups, gid)

      case Map.fetch(groups, gid) do
        {:ok, ^before} -> state
        {:ok, members} -> regroup_job(state, job, members -- before, before -- members)
        :error -> drop_deleted(state, job)
      end
    end)
  end

  defp drop_deleted(state, job) do
    Logger.info("TuyaMesh.Commander: #{describe(job.target)} was deleted; its command dropped")
    state |> done(job) |> mark_taken(job.resolved)
  end

  # Bulbs a job stops tracking (a leave, a deleted or stale group) may
  # hold sends not pushed yet (pushes come when a pass ends): they and
  # their groups follow on the next flush.
  defp mark_taken(state, []), do: state

  defp mark_taken(state, macs) do
    state
    |> mark_dirty(for(mac <- macs, do: {:bulb, mac}) ++ groups_of(state, macs))
    |> arm_flush()
  end

  defp regroup_job(state, job, joined, left) do
    joined = joined -- job.resolved
    left = Enum.filter(left, &(&1 in job.resolved))

    job = %{
      job
      | resolved: (job.resolved ++ joined) -- left,
        members: job.members -- left,
        snapshot: Map.drop(job.snapshot, left),
        accepted: Map.drop(job.accepted, left),
        pending: drop_macs(job, left)
    }

    mark_taken(%{state | jobs: Map.put(state.jobs, job.target, job)}, left)
  end

  # Direct frames are `{mac, batch}`; a broadcast's pending batches aren't.
  defp drop_macs(%{phase: phase, pending: pending}, macs) when phase in [:direct, :followup],
    do: Enum.reject(pending, fn {mac, _batch} -> mac in macs end)

  defp drop_macs(%{pending: pending}, _macs), do: pending

  defp groups_of(state, macs) do
    for {gid, members} <- state.mesh_groups, Enum.any?(macs, &(&1 in members)), do: {:group, gid}
  end

  defp mark_dirty(state, targets),
    do: %{state | dirty: MapSet.union(state.dirty, MapSet.new(targets))}

  # Bursts of reports coalesce into one push per light.
  defp arm_flush(%{flush: nil} = state) do
    if MapSet.size(state.dirty) == 0 do
      state
    else
      token = make_ref()

      %{
        state
        | flush: {token, Process.send_after(self(), {:flush, token}, state.push_debounce_ms)}
      }
    end
  end

  defp arm_flush(state), do: state

  # Bulbs first, so their groups are derived from what was just pushed.
  defp flush(state) do
    ids = read_ids(state)
    settings = state.settings.()
    {bulbs, groups} = state.dirty |> MapSet.to_list() |> Enum.split_with(&match?({:bulb, _}, &1))
    state = %{state | dirty: MapSet.new()}
    Enum.reduce(bulbs ++ groups, state, &push_target(&2, &1, settings, ids))
  end

  # Pushed only when it differs from what Home Assistant last got, and
  # only for the light's current sub-device.
  defp push_target(state, target, settings, ids) do
    {state, response} = response_for(state, target, settings, Map.get(ids, target), ids)

    cond do
      response == nil -> state
      Map.get(state.pushed, target) == response -> save(state, target)
      true -> state |> record_push(target, response) |> save(target)
    end
  end

  defp record_push(state, target, response) do
    state.push.(response)
    if state.states, do: :ets.insert(state.states, {target, response})
    %{state | pushed: Map.put(state.pushed, target, response)}
  end

  # Bulbs only (a group is derived from its members again), and whenever
  # its state DPs changed, even where the response didn't (a colour kept
  # in white mode, say).
  defp save(state, {:bulb, mac} = target) do
    with %{dps: dps} <- Map.get(state.views, target),
         dps = Commands.state_dps(dps),
         false <- Map.get(state.saved, mac) == dps do
      state.save_state.(mac, dps)
      %{state | saved: Map.put(state.saved, mac, dps)}
    else
      _unknown_or_saved -> state
    end
  end

  defp save(state, _group), do: state

  # A Store that (re)started, or was out of reach, may hold older states
  # than the views here (held changes lost in a crash): every bulb whose
  # state is known is saved again; the Store drops what it already has.
  defp resave(state) do
    known = for {{:bulb, _mac} = t, %{dps: dps}} <- state.views, is_boolean(dps[1]), do: t
    Enum.reduce(known, %{state | saved: %{}}, &save(&2, &1))
  end

  # The states the Store kept, for bulbs with no view yet (see "Light
  # state"). With no send times and no report cursor (`:reported`), the
  # seed loses to every report Lights holds and to every command.
  defp seed(state) do
    ids = read_ids(state)

    seeded =
      for {mac, dps} <- saved_states(state),
          not Map.has_key?(state.views, {:bulb, mac}),
          id = Map.get(ids, {:bulb, mac}),
          is_integer(id),
          into: %{},
          do: {{:bulb, mac}, %{device_id: id, dps: dps, sent_at: %{}}}

    macs = for {:bulb, mac} <- Map.keys(seeded), do: mac

    %{state | views: Map.merge(state.views, seeded)}
    |> mark_dirty(Map.keys(seeded) ++ groups_of(state, macs))
  end

  defp saved_states(state) do
    case state.saved_states.() do
      saved when is_map(saved) ->
        for {mac, dps} <- saved, is_binary(mac), is_map(dps), dps != %{}, do: {mac, dps}

      _unreadable ->
        []
    end
  end

  defp forget_pushed(state, targets) do
    if state.states, do: Enum.each(targets, &:ets.delete(state.states, &1))
    %{state | pushed: Map.drop(state.pushed, targets)}
  end

  defp response_for(state, _target, _settings, nil, _ids), do: {state, nil}

  defp response_for(state, {:bulb, mac} = target, settings, id, _ids) do
    case view_dps(state, target, id) do
      nil ->
        {state, nil}

      dps ->
        response = Commands.state_response(dps, settings, light_key(target), id)
        {state, streaming_effect(response, LedOverride.streaming?(state.led, mac))}
    end
  end

  # A group follows its members (Home Assistant's light-group rules); with
  # none known yet, what was last sent to it.
  defp response_for(state, {:group, gid} = target, settings, id, ids) do
    members =
      state.mesh_groups
      |> Map.get(gid, [])
      |> Enum.map(&view_dps(state, {:bulb, &1}, Map.get(ids, {:bulb, &1})))
      |> Enum.reject(&is_nil/1)

    state =
      case GroupState.aggregate(members) do
        nil ->
          state

        agg ->
          dps = with_controls(agg, view_dps(state, target, id))
          %{state | views: Map.put(state.views, target, %{device_id: id, dps: dps, sent_at: %{}})}
      end

    streaming? =
      state.mesh_groups
      |> Map.get(gid, [])
      |> Enum.any?(&LedOverride.streaming?(state.led, &1))

    case view_dps(state, target, id) do
      nil ->
        {state, nil}

      dps ->
        response = Commands.state_response(dps, settings, light_key(target), id)
        {state, streaming_effect(response, streaming?)}
    end
  end

  # The effects advertised (`Entities`): "Streaming" only while a stream
  # streams the light (a member, for a group), from the Hub's reports
  # alone; a bulb's own music-mode reports never set it.
  defp streaming_effect(%Proto.LightStateResponse{} = response, true),
    do: %{response | effect: "Streaming"}

  defp streaming_effect(%Proto.LightStateResponse{} = response, false),
    do: %{response | effect: "None"}

  defp streaming_effect(nil, _streaming?), do: nil

  # Off says nothing about the mode, colour or brightness: an all-off group
  # keeps the ones it had, so a later "on" without a mode keeps them too.
  defp with_controls(%{1 => false} = off, kept) when map_size(off) == 1 and is_map(kept),
    do: Map.put(kept, 1, false)

  defp with_controls(agg, _kept), do: agg

  defp light_key({:bulb, mac}), do: Entities.key_for(Entities.object_id({:bulb, mac, :light}))
  defp light_key({:group, gid}), do: Entities.key_for(Entities.object_id({:group, gid, :light}))

  defp states_table(opts) do
    case Keyword.get(opts, :states_table, Keyword.get(opts, :name, __MODULE__) == __MODULE__) do
      true -> :ets.new(@states_table, [:named_table, :set, :protected, read_concurrency: true])
      :unnamed -> :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
      _none -> nil
    end
  end

  defp default_push(server, struct) do
    Espex.push_state(server, struct)
  rescue
    ArgumentError -> :ok
  end

  # ── LED stream ───────────────────────────────────────────────────────

  # Every LED stream event goes through `LedOverride`; its effects run
  # here (`command` is the HA command an event carries, for `:pass`).
  defp led(state, event, command \\ nil) do
    {led, effects} = LedOverride.handle(state.led, event, now())

    effects
    |> Enum.reduce(%{state | led: led}, &led_effect(&2, &1, command))
    |> share(effects)
    |> demonitor_idle()
    |> arm_led()
  end

  defp led_effect(state, :pass, command), do: admit(state, command)

  defp led_effect(state, {:release, id, macs}, _command) do
    send_release(state, macs, {self(), {:led_release, id}})
    state
  end

  # A bulb job carrying the whole state: it leaves music mode whatever
  # the state sets. It replaces the bulb's job, even when it can't start
  # (and so any shared frame planned with it, see `share/2`).
  defp led_effect(state, {:send, mac, attempt, _seq, dps, batches, _kind}, _command) do
    target = {:bulb, mac}

    case in_mesh(state).(mac) do
      {:present, id} ->
        command = %{target: target, device_id: id, settings: state.settings.()}
        components = Map.take(dps, [:brightness, :color_brightness, :peak])
        start_job(state, command, dps, components, batches, {mac, attempt})

      :gone ->
        Logger.info("TuyaMesh.Commander: #{describe(target)} left the mesh; nothing owed to it")
        led(%{state | jobs: Map.delete(state.jobs, target)}, {:left_mesh, mac})

      # The Store can't say (down, restarting): tried again later.
      :unknown ->
        led(%{state | jobs: Map.delete(state.jobs, target)}, {:job, mac, attempt, :failed})
    end
  end

  defp led_effect(state, {:cancel, mac, attempt}, _command) do
    case Map.get(state.jobs, {:bulb, mac}) do
      %{led: {^mac, ^attempt}} -> %{state | jobs: Map.delete(state.jobs, {:bulb, mac})}
      _other -> state
    end
  end

  # Held until every followed frame the Radio holds now has aired (or a
  # replacement of it has, or it was given up on): then the Radio holds
  # nothing more of this restore. Bulbs whose frame was lost meanwhile
  # turn the result into a failure for them.
  defp led_effect(state, {:answer, reply_to, result}, _command) do
    {entry, restoring} =
      Map.pop(state.restoring, reply_to, %{macs: MapSet.new(), failed: MapSet.new()})

    held = %{
      reply_to: reply_to,
      result: result,
      macs: entry.macs,
      failed: entry.failed,
      waiting: MapSet.new(Map.keys(state.airing)),
      # When the last frame it waits for is given up on: replacements
      # (followed afresh) never hold it longer.
      until: state.airing |> Enum.map(fn {_ref, e} -> e.until end) |> Enum.max(fn -> nil end),
      order: System.unique_integer([:monotonic])
    }

    state = %{state | restoring: restoring}

    if MapSet.size(held.waiting) == 0,
      do: answer(state, held),
      else: %{state | answers: Map.put(state.answers, make_ref(), held)}
  end

  defp answer(state, %{reply_to: {pid, tag}} = held) do
    send(pid, {tag, with_failed(held.result, held.failed)})
    state
  end

  defp with_failed(result, failed) do
    case {MapSet.size(failed), result} do
      {0, result} -> result
      {_n, {:error, {:failed, macs}}} -> {:error, {:failed, merged(macs, failed)}}
      {_n, _ok} -> {:error, {:failed, merged([], failed)}}
    end
  end

  defp merged(macs, failed), do: Enum.sort(Enum.uniq(macs ++ MapSet.to_list(failed)))

  # The Radio reported `ref` (see "Restore"): aired, it discharges what
  # it carried; dropped because a later followed frame to the same dest
  # and DPs replaced it (the Radio coalesces those), its LED jobs and
  # every answer waiting for it move to that frame; else (dropped,
  # refused) it never aired, and what it carried is owed again.
  defp aired(state, ref, outcome) do
    case Map.pop(state.airing, ref) do
      {nil, _airing} ->
        prune_airing(state)

      {entry, airing} ->
        state = %{state | airing: airing}

        case fate(outcome, entry, airing) do
          :aired -> state |> discharge(entry) |> settle([ref])
          {:replaced, by} -> transfer(state, ref, entry, by)
          :lost -> state |> lose([entry]) |> settle([ref])
        end
        |> prune_airing()
    end
  end

  defp fate(:aired, _entry, _airing), do: :aired

  defp fate(:dropped, entry, airing) do
    later = for {ref, e} <- airing, e.key == entry.key, e.seq > entry.seq, do: {e.seq, ref}

    case Enum.min(later, fn -> nil end) do
      {_seq, by} -> {:replaced, by}
      nil -> :lost
    end
  end

  defp fate(_refused, _entry, _airing), do: :lost

  # The replacement has the same destination and DP ids, so it reaches
  # the bulb of every LED job of the replaced frame (already one of its
  # `macs`), with newer values for them: those jobs, and the answers
  # waiting, go with it. Nothing else does: a group or broadcast
  # replacement reaches the bulbs it reached when sent, its own `macs`
  # and `settles` (its values, their debt's stamps).
  defp transfer(state, ref, entry, by) do
    airing =
      Map.update!(state.airing, by, fn later ->
        %{later | leds: Enum.uniq(later.leds ++ entry.leds)}
      end)

    answers =
      Map.new(state.answers, fn {token, held} ->
        if MapSet.member?(held.waiting, ref),
          do: {token, %{held | waiting: held.waiting |> MapSet.delete(ref) |> MapSet.put(by)}},
          else: {token, held}
      end)

    %{state | airing: airing, answers: answers}
  end

  # An aired frame: each repair entry it was sent for is settled if it
  # is still the debt the frame met (owed at that `owed_at`, at the value
  # it set: a newer broadcast's or a later frame's value stays owed, its
  # own frame settles it), and each LED job of it whose frames all aired
  # is discharged in `LedOverride`.
  defp discharge(state, entry) do
    state =
      Enum.reduce(entry.settles, state, fn {mac, {sent, stamp}}, state ->
        if Map.get(state.owed_at, mac) == stamp,
          do: settle_repair(state, mac, sent, :same_value),
          else: state
      end)

    Enum.reduce(entry.leds, state, fn {mac, attempt} = led, state ->
      if carried?(state, led), do: state, else: led(state, {:aired, mac, attempt})
    end)
  end

  # An LED job with a frame still in `airing`. One still sending is
  # discharged once done (`led_outcome/2`): `LedOverride` ignores an
  # attempt not yet settled.
  defp carried?(state, led), do: Enum.any?(state.airing, fn {_ref, e} -> led in e.leds end)

  # Frames that never aired (or were given up on): each LED job of them
  # is owed again (`LedOverride`), so its bulb fails every unanswered
  # restore of it (`{:error, {:failed, macs}}`, the asker restores it
  # again). Their repair entries were never settled: still owed.
  defp lose(state, entries) do
    leds = entries |> Enum.flat_map(& &1.leds) |> Enum.uniq()
    count = entries |> Enum.flat_map(& &1.macs) |> Enum.uniq() |> length()
    Logger.info("TuyaMesh.Commander: an LED frame for #{count} bulb(s) never aired")
    lost = MapSet.new(leds, &elem(&1, 0))

    fail = fn entry ->
      %{entry | failed: MapSet.union(entry.failed, MapSet.intersection(lost, entry.macs))}
    end

    state = %{
      state
      | restoring: Map.new(state.restoring, fn {reply_to, e} -> {reply_to, fail.(e)} end),
        answers: Map.new(state.answers, fn {token, held} -> {token, fail.(held)} end)
    }

    Enum.reduce(leds, state, fn {mac, attempt}, state -> led(state, {:lost, mac, attempt}) end)
  end

  # `refs` are off air or given up on: no held answer waits for them.
  defp settle(state, refs) do
    {ready, waiting} =
      state.answers
      |> Map.new(fn {token, held} ->
        {token, %{held | waiting: Enum.reduce(refs, held.waiting, &MapSet.delete(&2, &1))}}
      end)
      |> Map.split_with(fn {_token, held} -> MapSet.size(held.waiting) == 0 end)

    ready
    |> Enum.sort_by(fn {_token, held} -> held.order end)
    |> Enum.reduce(%{state | answers: waiting}, fn {_token, held}, state ->
      answer(state, held)
    end)
  end

  # A cancelled restore is never answered, even once its frames aired.
  defp drop_answers(state, reply_to), do: drop_answers_by(state, &(&1 == reply_to))

  defp drop_asker(state, pid), do: drop_answers_by(state, &match?({^pid, _tag}, &1))

  defp drop_answers_by(state, asked?) do
    answers = Map.reject(state.answers, fn {_t, held} -> asked?.(held.reply_to) end)
    restoring = Map.reject(state.restoring, fn {reply_to, _entry} -> asked?.(reply_to) end)
    %{state | answers: answers, restoring: restoring}
  end

  # Every bulb a frame still airing (its own, or a shared one reaching
  # it) carried something to.
  defp airing_macs(state),
    do: for({_ref, %{macs: macs}} <- state.airing, mac <- macs, into: MapSet.new(), do: mac)

  # A frame never reported within `:air_timeout_ms` (a killed Radio
  # reports nothing) is given up on: it counts as lost, and holds up no
  # answer any more. Only where no job or LED effect is in hand (a
  # handler's start, `dispatch/1` before it picks a job): a loss can
  # start or replace jobs, which a caller holding one would overwrite.
  defp prune_airing(state) do
    now = now()
    {gone, airing} = Map.split_with(state.airing, fn {_ref, %{until: until}} -> until <= now end)

    state =
      if gone == %{},
        do: state,
        else: %{state | airing: airing} |> lose(Map.values(gone)) |> settle(Map.keys(gone))

    state |> give_up_answers(now) |> arm_air()
  end

  # An answer still waiting at its own `until` waits only for frames that
  # replaced the ones it waited for: it goes, and the bulbs of their LED
  # jobs among its own fail (nothing proved they aired). The frames are
  # still followed for what they carry.
  defp give_up_answers(state, now) do
    {due, answers} = Map.split_with(state.answers, fn {_token, held} -> held.until <= now end)

    due
    |> Enum.sort_by(fn {_token, held} -> held.order end)
    |> Enum.reduce(%{state | answers: answers}, fn {_token, held}, state ->
      failed =
        for ref <- held.waiting,
            %{leds: leds} <- [Map.get(state.airing, ref)],
            {mac, _attempt} <- leds,
            MapSet.member?(held.macs, mac),
            into: held.failed,
            do: mac

      Logger.info(
        "TuyaMesh.Commander: a restore answer outlived its frames' air timeout; answered"
      )

      answer(state, %{held | failed: failed})
    end)
  end

  # One timer, for the first frame in `airing`, or held answer, to be
  # given up on.
  defp arm_air(state) do
    at =
      Enum.min(
        Enum.map(state.airing, fn {_ref, e} -> e.until end) ++
          Enum.map(state.answers, fn {_token, held} -> held.until end),
        fn -> nil end
      )

    case state.air_timer do
      {_token, _tref, ^at} ->
        state

      timer ->
        with {_token, tref, _at} <- timer, do: Process.cancel_timer(tref)

        if at do
          token = make_ref()
          tref = Process.send_after(self(), {:air_prune, token}, max(at - now(), 0))
          %{state | air_timer: {token, tref, at}}
        else
          %{state | air_timer: nil}
        end
    end
  end

  defp route(state, command) do
    case effect_command(state, command) do
      {:ok, command} ->
        state |> signal_activity(true) |> led_command(command)

      {:let_go, macs, command} ->
        state |> signal_activity(true) |> led_command(command, macs)

      :ignore ->
        Logger.debug("TuyaMesh.Commander: #{describe(command.target)} effect changes nothing")
        repush(state, command.target)
    end
  end

  # A choice of effect alone: "Streaming" belongs to the stream (choosing
  # it starts nothing), and "None" lets go the bulbs of the light the
  # stream still holds, each back to its pre-stream state, as a command
  # that sets nothing (the turn-on HA sends with it would switch on a bulb
  # the stream found off). Its other bulbs, and a light with none held
  # (one let go and still being restored included), get nothing.
  defp effect_command(state, %{target: target, request: request} = command) do
    case Commands.effect_only(request) do
      nil ->
        {:ok, command}

      "None" ->
        case Enum.filter(target_macs(state, target), &LedOverride.not_let_go?(state.led, &1)) do
          [] ->
            :ignore

          macs ->
            bare = %Proto.LightCommandRequest{key: request.key, device_id: request.device_id}
            {:let_go, macs, %{command | request: bare}}
        end

      _effect ->
        :ignore
    end
  end

  # HA isn't optimistic, but one that missed a push would keep showing
  # the effect it asked for: the light's state goes out again, once.
  defp repush(state, target),
    do: %{state | pushed: Map.delete(state.pushed, target)} |> mark_dirty([target]) |> arm_flush()

  # A command for a bulb (or group member) the stream touched goes
  # through `LedOverride`; any other is admitted as usual (`:pass`).
  # `macs`: the bulbs it is for, when not all of the target's.
  defp led_command(
         state,
         %{target: target, request: request, settings: settings} = command,
         macs \\ nil
       ) do
    macs = macs || target_macs(state, target)

    views =
      if LedOverride.involved?(state.led, macs),
        do: Map.new(macs, &{&1, kept_state(state, &1)}),
        else: %{}

    origin = {target, command.device_id}
    led(state, {:command, origin, macs, request, settings, views}, command)
  end

  defp kept_state(state, mac) do
    target = {:bulb, mac}
    ids = read_ids(state)
    kept = known(view_dps(state, target, Map.get(ids, target))) || base_dps(state, target)
    repaired(state, ids, mac, kept)
  end

  # An LED job's outcome: every frame accepted, or not (failed, expired,
  # abandoned, dropped with a stale sub-device). Accepted, it is
  # discharged once its frames all aired (at once when none is followed
  # any more: a report confirmed them).
  defp led_outcome(state, %{led: {mac, attempt}, pending: []} = job) do
    state = led(state, {:job, mac, attempt, :ok})
    if carried?(state, job.led), do: state, else: led(state, {:aired, mac, attempt})
  end

  defp led_outcome(state, %{led: {mac, attempt}}), do: led(state, {:job, mac, attempt, :failed})

  defp led_outcome(state, _job), do: state

  # ── Shared frames ────────────────────────────────────────────────────

  # A shared frame (see "LED stream"), kept in `state.shared` by id, never
  # in `jobs`: `dest`, the bulb jobs waiting behind it (`waiters`, MAC =>
  # job id), its frames (`batches`; the waiters owed exactly them have
  # them as `pending`, the others are owed other off frames), those left to
  # send (`pending`) and those accepted (`sent`, whole batches in order),
  # each waiter's report times just before the first frame went
  # (`snapshot`), and the first bulb job of the event that planned it
  # (`before`: it goes ahead of that event's bulb jobs, not of older ones).
  @typep shared :: %{
           id: pos_integer(),
           target: {:shared, pos_integer()},
           dest: SharedPlan.dest(),
           device_id: non_neg_integer() | nil,
           waiters: %{String.t() => pos_integer()},
           before: pos_integer(),
           released: non_neg_integer(),
           batches: [Commands.batch()],
           pending: [Commands.batch()],
           sent: [Commands.batch()],
           snapshot: %{String.t() => SharedPlan.stamps() | :unknown} | nil,
           phase: :send | :check,
           ready_at: integer(),
           deadline: integer()
         }

  @shareable [:restore, :own, :let_go]

  # The restore jobs one event started (never an HA command's), planned
  # into shared frames by `SharedPlan`; their bulb jobs wait behind them.
  defp share(state, effects) do
    started =
      for {:send, mac, attempt, _seq, _dps, _batches, kind} <- effects,
          kind in @shareable,
          match?(
            %{led: {^mac, ^attempt}, sent: [], wait: nil},
            Map.get(state.jobs, {:bulb, mac})
          ),
          do: {mac, state.jobs[{:bulb, mac}].pending}

    case started do
      [] ->
        state

      started ->
        before =
          started |> Enum.map(fn {mac, _b} -> state.jobs[{:bulb, mac}].id end) |> Enum.min()

        targets = plan_shared(state, started)
        log_plan(length(started), targets)
        Enum.reduce(targets, state, &start_shared(&2, &1, before))
    end
  end

  # Every bulb being put back, and no other, gets one broadcast of what
  # most of them owe; else the classes go to groups (or alone). Lights
  # and the Store are read only for what the plan can use.
  defp plan_shared(state, started) do
    inventory = read_inventory(state)
    majority = SharedPlan.majority(started)

    known =
      if majority && SharedPlan.same?(elem(majority, 1), inventory),
        do: known_bulbs(state.lights.all(state.lights_opts))

    if majority && SharedPlan.broadcast?(elem(majority, 1), inventory, known) do
      SharedPlan.targets([majority], inventory, known, [])
    else
      case SharedPlan.partition(started) do
        [] -> []
        classes -> SharedPlan.targets(classes, nil, nil, group_reach(state))
      end
    end
  end

  # One line per restore event, e.g. "restore of 10 bulbs: broadcast
  # (10, 1 own after), 0 per bulb".
  defp log_plan(count, targets) do
    shared =
      for {dest, macs, _frames, exact} <- targets do
        own = length(macs) - length(exact)
        after_ = if own > 0, do: ", #{own} own after", else: ""
        "#{describe(dest)} (#{length(macs)}#{after_})"
      end

    alone = count - Enum.sum(for {_dest, macs, _frames, _exact} <- targets, do: length(macs))

    Logger.info(
      "TuyaMesh.Commander: restore of #{count} bulb(s): " <>
        Enum.join(shared ++ ["#{alone} per bulb"], ", ")
    )
  end

  defp known_bulbs({:ok, bulbs}) when is_list(bulbs), do: for(%{mac: mac} <- bulbs, do: mac)
  defp known_bulbs(_unknown), do: nil

  # Every live group with a sub-device id (or only `gid`), and every
  # bulb a frame to it may reach: its members and the bulbs Lights says
  # may still hold it.
  defp group_reach(state, only \\ nil) do
    ids = read_ids(state)

    case state.lights.groups(state.lights_opts) do
      {:ok, %{groups: groups}} ->
        for %{local_id: gid, deleted: false, members: members, holders: holders} <- groups,
            only == nil or gid == only,
            is_integer(Map.get(ids, {:group, gid})),
            do: {gid, members ++ holders}

      _unknown ->
        []
    end
  end

  defp read_inventory(state) do
    case state.inventory.() do
      {:ok, macs} when is_list(macs) -> macs
      _unknown -> nil
    end
  end

  # Every waiter has a fresh bulb job here: `SharedPlan.targets/4` only
  # returns bulbs of the classes `share/2` built from them.
  defp start_shared(state, {dest, macs, batches, _exact}, before) do
    id = state.next_id

    job = %{
      id: id,
      target: {:shared, id},
      dest: dest,
      device_id: Map.get(read_ids(state), dest),
      waiters: Map.new(macs, &{&1, state.jobs[{:bulb, &1}].id}),
      before: before,
      released: 0,
      batches: batches,
      phase: :send,
      pending: batches,
      sent: [],
      snapshot: nil,
      ready_at: now(),
      deadline: now() + state.stale_ms
    }

    wait = fn bulb_job -> %{bulb_job | wait: id} end
    jobs = Enum.reduce(macs, state.jobs, &Map.update!(&2, {:bulb, &1}, wait))
    %{state | next_id: id + 1, jobs: jobs, shared: Map.put(state.shared, id, job)}
  end

  # Each frame goes only while it reaches exactly the bulbs still waiting
  # for it. The waiters' report times are read right before the first,
  # so only a report after it can confirm it (unreadable: none can).
  @spec run_shared(map(), shared()) :: map()
  defp run_shared(state, %{phase: :send, pending: []} = job), do: shared_stopped(state, job)

  defp run_shared(state, %{phase: :send, pending: [batch | rest]} = job) do
    read = if job.sent == [] or job.dest == :broadcast, do: state.lights.all(state.lights_opts)

    job =
      if job.sent == [],
        do: %{job | snapshot: SharedPlan.baseline(read, Map.keys(job.waiters))},
        else: job

    if shared_intact?(state, job, read),
      do: send_shared(state, job, batch, rest),
      else: shared_stopped(state, job)
  end

  defp run_shared(state, %{phase: :check} = job) do
    state =
      case state.lights.all(state.lights_opts) do
        {:ok, bulbs} ->
          by_key = SharedPlan.by_key(bulbs)
          # After the read: it may have outlived a bulb's sub-device.
          ids = read_ids(state)

          {outcomes, state} =
            Enum.map_reduce(job.waiters, state, &confirm_waiter(&2, job, &1, {by_key, ids}))

          log_check(job, outcomes)
          state

        {:error, reason} ->
          Logger.debug("TuyaMesh.Commander: shared frame unconfirmed (#{inspect(reason)})")
          state
      end

    done(state, job)
  end

  defp send_shared(state, job, batch, rest) do
    carried = %{macs: Map.keys(job.waiters), leds: [], settles: %{}}
    {result, state} = tracked_send(state, job.dest, batch, carried)

    case result do
      :ok ->
        job = %{job | pending: rest, sent: job.sent ++ [batch]}
        state = state |> accepted_frame() |> owe_repairs(job, batch)
        if rest == [], do: to_check(state, job), else: continue(state, job, 0)

      {:error, reason} when reason in @retryable ->
        hold(state, job)

      {:error, reason} ->
        Logger.info("TuyaMesh.Commander: #{describe(job.dest)} failed: #{inspect(reason)}")
        shared_stopped(state, job)
    end
  end

  # No more frames go: what was accepted is still confirmed (the rest of
  # each waiter's frames go out as its own); with nothing accepted the
  # waiters go on at once.
  defp shared_stopped(state, %{sent: []} = job) do
    Logger.debug("TuyaMesh.Commander: #{describe(job.dest)} shared frame dropped")
    done(state, job)
  end

  defp shared_stopped(state, job), do: to_check(state, %{job | pending: []})

  # The check comes `:window_ms` after the frame airs: the frames the
  # Radio holds when it is accepted (each `:followup_gap_ms`, one frame's
  # airtime) air first. An unknown queue counts as empty: a check that
  # comes too early only leaves the bulbs unconfirmed.
  defp to_check(state, job) do
    case release_own(state, job) do
      {state, %{waiters: waiters} = job} when waiters == %{} -> done(state, job)
      {state, job} -> check_later(state, job)
    end
  end

  defp check_later(state, job) do
    queued =
      case radio_status(state) do
        {:ok, %{queued: n}} when is_integer(n) and n > 0 -> n
        _empty_or_unknown -> 0
      end

    ready_at = now() + state.window_ms + queued * state.followup_gap_ms

    put_job(state, %{job | phase: :check, ready_at: ready_at, deadline: ready_at + state.stale_ms})
  end

  defp radio_status(state) do
    state.radio_status.()
  catch
    :exit, _reason -> {:error, :unknown}
  end

  # A waiter owed exactly the shared frames (its `pending` still equals
  # them: it never ran) whose report shows every frame confirmed is done
  # as if its own job had sent them; one with some confirmed keeps only
  # the rest, the landed ones counted as sent (so a later failure still
  # pushes them). A waiter owed other (off) frames sends all its own.
  defp confirm_waiter(state, job, {mac, job_id}, {by_key, ids}) do
    case Map.get(state.jobs, {:bulb, mac}) do
      %{id: ^job_id, wait: wait, pending: pending} = waiter
      when wait == job.id and pending == job.batches ->
        # A stale job is left to fail as any other (`send_frame/4`,
        # `reconcile/1`).
        if valid?(ids, {:bulb, mac}, waiter.command.device_id),
          do: confirm_exact(state, job, waiter, mac, by_key),
          else: {:replaced, state}

      %{id: ^job_id, wait: wait} when wait == job.id ->
        {:own, state}

      _replaced ->
        {:replaced, state}
    end
  end

  defp confirm_exact(state, job, waiter, mac, by_key) do
    bulb = Map.get(by_key, SharedPlan.key(mac))
    rest = SharedPlan.remaining(waiter.pending, job.sent, Map.fetch!(job.snapshot, mac), bulb)
    landed = waiter.pending -- rest
    state = Enum.reduce(landed, state, &record(&2, waiter, &1))
    # Seen in its report: aired.
    state =
      if landed == [],
        do: state,
        else: settle_repair(state, mac, Commands.expected(List.flatten(landed)))

    waiter = %{waiter | pending: rest, sent: waiter.sent ++ List.flatten(landed), sent_at: now()}

    cond do
      landed == [] -> {:unconfirmed, state}
      rest == [] -> {:confirmed, done(push(state, waiter), waiter)}
      true -> {:partly, put_job(state, waiter)}
    end
  end

  # The waiters owed other frames than the shared ones send theirs now,
  # right after it (no check can confirm them): those to be left off
  # first, as a bulb lit that should be dark is the worst state to show.
  # Each first puts back what the shared frames left owed to it.
  defp release_own(state, job) do
    now = now()

    {own, rest} =
      Enum.split_with(job.waiters, fn {mac, job_id} ->
        match?(
          %{id: ^job_id, wait: wait, pending: pending}
          when wait == job.id and pending != job.batches,
          Map.get(state.jobs, {:bulb, mac})
        )
      end)

    jobs =
      Enum.reduce(own, state.jobs, fn {mac, _id}, jobs ->
        Map.update!(jobs, {:bulb, mac}, fn waiter ->
          rank = if SharedPlan.off?(waiter.pending), do: 1, else: 2
          pending = with_repair(state, waiter.target, waiter.command.device_id, waiter.pending)

          %{waiter | pending: pending, wait: nil, ready_at: now, deadline: now + state.stale_ms}
          |> Map.put(:lead, {job.before, rank})
        end)
      end)

    job = %{job | waiters: Map.new(rest), released: job.released + length(own)}
    {%{state | jobs: jobs}, job}
  end

  # A frame of `job` went: each waiter owed other frames (the broadcast
  # wasn't for it) is owed back every value it set, from the state the
  # waiter is owed (its own frames setting one clear it as they land).
  defp owe_repairs(state, job, batch) do
    Enum.reduce(job.waiters, state, fn {mac, job_id}, state ->
      case Map.get(state.jobs, {:bulb, mac}) do
        %{id: ^job_id, pending: pending} = waiter when pending != job.batches ->
          case List.flatten(SharedPlan.repair(batch, [], waiter.base)) do
            [] -> state
            entries -> owe(state, mac, waiter.command.device_id, entries)
          end

        _exact_or_replaced ->
          state
      end
    end)
  end

  defp owe(state, mac, id, entries) do
    owed =
      case Map.get(state.repairs, mac) do
        {^id, old} -> Keyword.merge(old, entries)
        _none_or_stale -> entries
      end

    owed_at = Map.put(state.owed_at, mac, System.unique_integer([:monotonic]))
    %{state | repairs: Map.put(state.repairs, mac, {id, owed}), owed_at: owed_at}
  end

  # A frame setting values owed to a bulb was accepted: until it airs
  # they stay owed, at the values it sets (the bulb's own now).
  defp restate_repairs(state, settles, batch) do
    Enum.reduce(settles, state, fn {mac, _sent}, state ->
      case Map.get(state.repairs, mac) do
        {id, owed} ->
          owed = Enum.map(owed, fn {key, v} -> {key, Keyword.get(batch, key, v)} end)
          %{state | repairs: Map.put(state.repairs, mac, {id, owed})}

        nil ->
          state
      end
    end)
  end

  # A bulb job's frames, led by what is owed to the bulb and not set by
  # them.
  defp with_repair(state, {:bulb, mac}, device_id, batches) do
    case Map.get(state.repairs, mac) do
      {^device_id, owed} ->
        keys = batches |> List.flatten() |> Keyword.keys()
        Commands.split(Enum.reject(owed, fn {key, _v} -> key in keys end)) ++ batches

      _none_or_stale ->
        batches
    end
  end

  defp with_repair(_state, _group, _device_id, batches), do: batches

  # A frame for `mac` that set `sent` (DP => value) aired (or its report
  # showed it): owed no more. `:same_value`: only an entry owed at the
  # value it set.
  defp settle_repair(state, mac, sent, match \\ :any_value) do
    settled? = fn entry ->
      [{dp, value}] = Map.to_list(Commands.expected([entry]))
      Map.has_key?(sent, dp) and (match == :any_value or sent[dp] == value)
    end

    case Map.get(state.repairs, mac) do
      {id, owed} ->
        case Enum.reject(owed, settled?) do
          [] ->
            %{
              state
              | repairs: Map.delete(state.repairs, mac),
                owed_at: Map.delete(state.owed_at, mac)
            }

          rest ->
            %{state | repairs: Map.put(state.repairs, mac, {id, rest})}
        end

      nil ->
        state
    end
  end

  # A bulb's own state: its kept state (`led_state/2`) under what the
  # ledger owes it.
  defp own_state(state, ids, mac), do: repaired(state, ids, mac, led_state(state, mac))

  # `dps` with the ledger's values for `mac` over it (only them, when
  # nothing else is known).
  defp repaired(state, ids, mac, dps) do
    case Map.get(state.repairs, mac) do
      {id, owed} ->
        if valid?(ids, {:bulb, mac}, id),
          do: Map.merge(dps || %{}, Commands.expected(owed)),
          else: dps

      nil ->
        dps
    end
  end

  defp log_check(job, outcomes) do
    counts =
      outcomes |> Enum.frequencies() |> Map.update(:own, job.released, &(&1 + job.released))

    parts =
      for {outcome, label} <- [
            confirmed: "confirmed",
            partly: "partly",
            unconfirmed: "unconfirmed",
            own: "own frames",
            replaced: "replaced"
          ],
          n = Map.get(counts, outcome, 0),
          n > 0,
          do: "#{n} #{label}"

    Logger.info("TuyaMesh.Commander: #{describe(job.dest)} checked: #{Enum.join(parts, ", ")}")
  end

  # After every read before a frame, as `send_frame/4` checks a bulb's
  # job: each waiter still waits behind it, the target still reaches
  # exactly them, and (read last, after the reach) each is still the
  # bulb its job was for (its sub-device id).
  defp shared_intact?(state, job, read) do
    waiting? = Enum.all?(Map.keys(job.waiters), &waiting_behind?(state, job, &1))
    waiting? and shared_reaches?(state, job, read) and waiters_current?(state, job)
  end

  defp waiters_current?(state, job) do
    ids = read_ids(state)

    Enum.all?(Map.keys(job.waiters), fn mac ->
      valid?(ids, {:bulb, mac}, state.jobs[{:bulb, mac}].command.device_id)
    end)
  end

  # Whether `mac`'s bulb job is still the one planned behind `job`.
  defp waiting_behind?(state, job, mac) do
    %{id: shared_id, waiters: %{^mac => job_id}} = job
    match?(%{id: ^job_id, wait: ^shared_id}, Map.get(state.jobs, {:bulb, mac}))
  end

  # A broadcast reaches exactly the bulbs the Store and Lights know; a
  # group frame its members and possible holders.
  defp shared_reaches?(state, %{dest: :broadcast} = job, read),
    do: SharedPlan.broadcast?(Map.keys(job.waiters), read_inventory(state), known_bulbs(read))

  defp shared_reaches?(state, %{dest: {:group, gid} = dest} = job, _read) do
    case group_reach(state, gid) do
      [{^gid, reach}] ->
        valid?(read_ids(state), dest, job.device_id) and
          SharedPlan.reaches?(Map.keys(job.waiters), reach)

      _gone ->
        false
    end
  end

  # Bulb jobs whose shared frame is gone go on alone, from now.
  defp wake_waiters(state) do
    now = now()

    jobs =
      Map.new(state.jobs, fn
        {target, %{wait: id} = job} when is_integer(id) ->
          if Map.has_key?(state.shared, id),
            do: {target, job},
            else: {target, %{job | wait: nil, ready_at: now, deadline: now + state.stale_ms}}

        other ->
          other
      end)

    %{state | jobs: jobs}
  end

  # After a Store change: dropped LED jobs failed, queued commands for a
  # light that lost its sub-device id are revoked (as its own job would
  # be), and bulbs that left the inventory are owed nothing.
  defp led_reconciled(state, stale_jobs, ids) do
    state =
      Enum.reduce(stale_jobs, state, &led_outcome(&2, %{&1 | pending: [:stale]}))

    state =
      state.led
      |> LedOverride.origins()
      |> Enum.reject(fn {target, device_id} -> Map.get(ids, target) == device_id end)
      |> Enum.reduce(state, &led(&2, {:revoke, &1, :all}))

    present = in_mesh(state)

    state.led
    |> LedOverride.macs()
    |> Enum.filter(&(present.(&1) == :gone))
    |> Enum.reduce(state, &led(&2, {:left_mesh, &1}))
  end

  # Queued commands follow their group's membership as its own job would:
  # nothing for a bulb that left it, nothing at all once it is deleted.
  defp led_regrouped(state, old_groups, groups) do
    state.led
    |> LedOverride.origins()
    |> Enum.reduce(state, fn
      {{:group, gid}, _id} = origin, state ->
        case {Map.fetch(old_groups, gid), Map.fetch(groups, gid)} do
          {_old, :error} -> led(state, {:revoke, origin, :all})
          {{:ok, old}, {:ok, new}} when old != new -> led(state, {:revoke, origin, old -- new})
          _unchanged -> state
        end

      _bulb, state ->
        state
    end)
  end

  # Whether a bulb is in the stored inventory (`{:present, id}`), not
  # (`:gone`), or can't be told now (`:unknown`: the inventory unread,
  # whatever ids are kept). Sub-device ids alone can't say: a bulb keeps
  # its id after it leaves.
  defp in_mesh(state) do
    ids = read_ids(state)

    macs =
      case state.inventory.() do
        {:ok, macs} when is_list(macs) -> MapSet.new(macs)
        _unknown -> nil
      end

    fn mac ->
      id = Map.get(ids, {:bulb, mac})

      cond do
        macs == nil -> :unknown
        not MapSet.member?(macs, mac) -> :gone
        is_integer(id) -> {:present, id}
        true -> :unknown
      end
    end
  end

  # Bulbs whose Streaming effect changed, and their groups, are pushed.
  defp mark_streaming(state, before) do
    changed =
      before.streaming
      |> MapSet.symmetric_difference(state.led.streaming)
      |> MapSet.to_list()

    mark_dirty(state, for(mac <- changed, do: {:bulb, mac}) ++ groups_of(state, changed))
  end

  # One timer for every LedOverride deadline.
  defp arm_led(state) do
    at = LedOverride.next_deadline(state.led)

    case state.led_timer do
      {_token, _tref, ^at} ->
        state

      timer ->
        with {_token, tref, _at} <- timer, do: Process.cancel_timer(tref)

        if at do
          token = make_ref()
          tref = Process.send_after(self(), {:led_tick, token}, max(at - now(), 0))
          %{state | led_timer: {token, tref, at}}
        else
          %{state | led_timer: nil}
        end
    end
  end

  # The Hub reporting the overlay is watched; a new one replaces it.
  defp watch_hub(%{led_owner: {pid, _mref}} = state, pid), do: state

  defp watch_hub(state, owner) do
    with {_pid, mref} <- state.led_owner, do: Process.demonitor(mref, [:flush])
    owner = if is_pid(owner), do: {owner, Process.monitor(owner)}
    %{state | led_owner: owner}
  end

  defp target_macs(_state, {:bulb, mac}), do: [mac]
  defp target_macs(state, {:group, _gid} = target), do: elem(members(state, target), 0)

  # No way to ask (no Hub reported one): the release times out.
  defp send_release(state, macs, reply_to) do
    case state.release || state.led_release do
      release when is_function(release, 2) -> release.(macs, reply_to)
      nil -> Logger.debug("TuyaMesh.Commander: no LED stream to release #{inspect(macs)} from")
    end
  catch
    kind, reason ->
      Logger.warning("TuyaMesh.Commander: LED release failed: #{inspect({kind, reason})}")
  end

  defp monitor(state, pid) do
    if Map.has_key?(state.restore_monitors, pid),
      do: state,
      else: put_in(state.restore_monitors[pid], Process.monitor(pid))
  end

  # A pid none of whose restores is left needs no monitor.
  defp demonitor_idle(state) do
    held = Enum.map(state.answers, fn {_token, %{reply_to: reply_to}} -> reply_to end)
    asked = LedOverride.restore_askers(state.led) ++ Map.keys(state.restoring) ++ held
    asking = for {pid, _tag} <- asked, into: MapSet.new(), do: pid

    {keep, idle} =
      Map.split_with(state.restore_monitors, fn {pid, _mref} -> MapSet.member?(asking, pid) end)

    Enum.each(idle, fn {_pid, mref} -> Process.demonitor(mref, [:flush]) end)
    %{state | restore_monitors: keep}
  end

  # The pre-stream state of a bulb: its view, else the state the Store
  # kept for it. Never asks Lights (a call per bulb could hold this
  # process for seconds); the snapshot task falls back to what Lights
  # last heard itself.
  defp led_state(state, mac) do
    target = {:bulb, mac}

    # Saved states seed the views at start; `saved` holds those saved since.
    case known(view_dps(state, target, Map.get(read_ids(state), target))) do
      nil -> Commands.snapshot_dps(Map.get(state.saved, mac))
      dps -> Commands.snapshot_dps(dps)
    end
  end

  # ── Inputs ───────────────────────────────────────────────────────────

  # A bulb first commanded starts from the DPs it last reported.
  defp base_dps(state, {:bulb, mac} = target) do
    case Map.get(state.views, target) do
      %{dps: dps} when dps != %{} ->
        %{}

      _unknown ->
        case state.lights.status(mac, state.lights_opts) do
          {:ok, %{dps: dps}} when is_map(dps) -> dps
          _other -> %{}
        end
    end
  end

  defp base_dps(_state, _target), do: %{}

  defp members(_state, {:bulb, _mac}), do: {[], false}

  defp members(state, {:group, gid}) do
    case Map.fetch(state.mesh_groups, gid) do
      {:ok, macs} -> {macs, true}
      :error -> {read_members(state, gid), false}
    end
  end

  defp read_members(state, gid) do
    case state.members.(gid) do
      {:ok, macs} when is_list(macs) -> macs
      _unknown -> []
    end
  end

  defp snapshot(_state, _target, []), do: %{}

  defp snapshot(state, _target, members) do
    case state.lights.all(state.lights_opts) do
      {:ok, bulbs} ->
        for %{mac: mac} = bulb <- bulbs,
            mac in members,
            into: %{},
            do: {mac, Map.get(bulb, :dp_reported_at) || %{}}

      _error ->
        %{}
    end
  end

  defp default_members(gid) do
    case Enum.find(TuyaMesh.status().groups, &(&1.local_id == gid)) do
      %{members: macs} -> {:ok, macs}
      nil -> :error
    end
  end

  defp default_device_ids, do: Store.device_ids()

  defp default_inventory do
    case Store.inventory_summary() do
      {:ok, %{bulbs: bulbs}} -> {:ok, Enum.map(bulbs, & &1.mac)}
      error -> error
    end
  end

  defp default_saved_states, do: Store.light_states()

  defp default_save_state(mac, dps), do: Store.put_light_state(mac, dps)

  defp describe({:bulb, mac}), do: "bulb #{mac}"
  defp describe({:group, gid}), do: "group #{gid}"
  defp describe(:broadcast), do: "broadcast"
end
