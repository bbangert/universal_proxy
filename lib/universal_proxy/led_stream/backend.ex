defmodule UniversalProxy.LedStream.Backend do
  @moduledoc """
  What `UniversalProxy.LedStream.Hub` drives the lights through. The Hub
  never waits on a back end: every callback returns at once, and work
  that takes time (a snapshot, a restore) answers with a message.

  **Replies.** `snapshot/3` and `restore/3` take a `t:reply_to/0`
  `{pid, tag}` and answer exactly once (unless cancelled) with `send(pid,
  {tag, result})`. A back end that can't start the work answers at once
  with an error; one that loses it (a process restart) may never answer,
  so the Hub bounds both with its own timeouts.

  **Frames.** `send/5` starts one asynchronous frame send and returns a
  request handle; `send_response/3` recognises its reply among the
  caller's messages. With `notify: {pid, ref}` (always given by the Hub)
  an accepted frame also yields one `{:radio_tx, ref, :aired | :dropped |
  {:error, reason}}` message, in either order with the reply (see
  `UniversalProxy.TuyaBeaconMesh.Lights.stream_request/4`).

  **Availability.** `subscribe/1` subscribes the calling process to the
  back end's events and `availability/2` maps each received message to
  `{:available, boolean}` (or `:ignore`); `check_available/2` asks for
  the current answer once, by message (at start).

  **Lost work.** `restore/3` may return a monitor reference on whatever
  carries the restore out: a `:DOWN` for it means the restore was lost
  (and will never be answered), so the Hub retries it at once instead of
  waiting out its timeout.

  Every callback takes the back end's `t:config/0` last (the Hub's
  `backend: {module, config}` option; `[]` for a bare module), so a test
  can point a back end at its own processes.

  Nothing here may call the Hub synchronously: the Hub only ever casts
  to a back end's processes, and they answer by message (the TuyaMesh
  back end's Commander asks for `Hub.release/3` by message too).
  """

  alias UniversalProxy.LedStream.Session
  alias UniversalProxy.TuyaBeaconMesh.Dp

  @type dest :: Session.dest()
  @type mac :: Session.mac()
  @type reply_to :: {pid(), term()}
  @type request :: term()
  @type send_result :: {:ok, term()} | {:error, term()}
  @type config :: term()

  @doc """
  Answers `{tag, boolean}` (whether frames can be sent now) to
  `reply_to`, without blocking the caller.
  """
  @callback check_available(reply_to(), config()) :: :ok

  @doc """
  Subscribes the caller to the back end's availability events; an error
  when that can't be done now (the Hub tries again).
  """
  @callback subscribe(config()) :: :ok | {:error, term()}

  @doc "`{:available, up?}` for an availability event, `:ignore` for anything else."
  @callback availability(message :: term(), config()) :: {:available, boolean()} | :ignore

  @doc "The dests the back end knows (for configuration UIs)."
  @callback dests(config()) :: [dest()]

  @doc """
  Snapshots the bulbs behind `dests`; answers `{:ok, snapshot}` (a
  `t:UniversalProxy.LedStream.Session.snapshot/0`) or `{:error, reason}`.
  """
  @callback snapshot([dest()], reply_to(), config()) :: :ok

  @doc "Starts one frame send to `dest` (see the moduledoc)."
  @callback send(dest(), [Dp.dp()], pos_integer(), notify :: {pid(), reference()}, config()) ::
              {:ok, request()} | {:error, term()}

  @doc "`{:reply, result}` when `message` answers `request`, else `:no_reply`."
  @callback send_response(message :: term(), request(), config()) ::
              {:reply, send_result()} | :no_reply

  @doc """
  The Hub wrote `request` off before its reply (a timeout, or sending
  stopped): release whatever watches for the reply. The frame may still
  air.
  """
  @callback abandon(request(), config()) :: :ok

  @doc """
  Restores the bulbs in `snapshot` (only its `bulbs` matter); answers
  `:ok` or `{:error, reason}`. Returns a monitor reference on the process
  doing it (see "Lost work"), or `nil`.
  """
  @callback restore(Session.snapshot(), reply_to(), config()) :: {:ok, reference() | nil}

  @doc "Drops the restore started with `reply_to` (no answer follows)."
  @callback cancel_restore(reply_to(), config()) :: :ok

  @doc "Keeps the back end's own background traffic quiet while streaming."
  @callback keepalive(config()) :: :ok

  @doc """
  The bulbs the stream holds (`held`: restored by the Hub, so a command
  for one must go through `Hub.release/3`) and those streaming now
  (`streaming`, a subset). Called from the Hub process, so `self()` is
  the Hub (a back end may pass it on, for its consumer to notice the
  Hub going away). The Hub sends an empty overlay once it starts with
  nothing to restore.
  """
  @callback streaming(%{streaming: [mac()], held: [mac()]}, config()) :: :ok
end
