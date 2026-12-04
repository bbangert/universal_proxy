defmodule UniversalProxy.LedStream.Receivers.Manager do
  @moduledoc """
  Runs the UDP receivers the Store settings ask for: one
  `UniversalProxy.LedStream.Receiver` per protocol in `protocols` while
  `enabled?` is true, none otherwise (the default). Each is a
  `:temporary` child of the receivers' `DynamicSupervisor`, started and
  stopped here, so a settings change never restarts the Hub.

  **Settings.** Read (`Store.fetch_settings/1`) at start and on every
  `{:led_stream_store, :settings_changed}` (`Store.topic/0`). A read that
  fails (the Store down, degraded or wedged) changes nothing: the
  receivers keep the last settings read (none at start: nothing runs),
  and the read is retried with a backoff (`:settings_retry_ms` 1 s,
  doubling to `:max_settings_retry_ms` 30 s) until it succeeds, so a
  Store recovering from a degraded start brings the receivers up without
  any broadcast. A subscription that can't be made at start (PubSub not
  running) is retried every `:resubscribe_ms` (1 s); once made, the
  settings are read again for what was missed meanwhile. A subscription
  links the manager to the PubSub registry, so a PubSub restart takes the
  manager down with it (it doesn't trap exits): the receivers' supervisor
  starts a new one, which subscribes afresh and reads the settings.

  A receiver is started at once when its protocol is switched on and
  stopped at once when it is switched off (or `enabled?` goes off). One
  whose configuration changed (the pixel count sizes its frame buffer
  and, for E1.31, the universes it joins; the source allowlist) is
  restarted `:debounce_ms` (1 s) after the last such change, so editing
  the pixel map doesn't end the stream at every keystroke, but no later
  than `:max_debounce_ms` (5 s) after the first, so a stream of other
  settings changes can't put it off for good.

  **Ending streams.** A stopped receiver tells the Hub its stream ended
  (`Hub.terminated/1`) if it was the one feeding it (it holds the shared
  `Receiver.Claim`), so the bulbs are restored at once. A receiver that
  dies without running its `terminate/2` (killed) is caught by its
  monitor here: if it still holds the claim, the Hub is told the same
  and the claim freed. Either way no session is stranded: even with no
  message at all the Hub ends a stream after `silence_ms` without
  frames.

  **Restarts.** A receiver that dies (or doesn't start) is started again
  after a backoff (`:restart_ms` 1 s, doubling to `:max_restart_ms`
  30 s; back to the start once one has run `:stable_ms`, 60 s). Settings
  changes don't cut the backoff short, but a protocol switched off
  forgets it: switched on again, its receiver starts at once.

  **Crash loop.** The receivers' supervisor gives up past its restart
  budget (see `UniversalProxy.LedStream.Receivers`, "Containment"); OTP
  reports that as a SASL report, which the default logger drops. A
  manager crash that spends the budget (one in a callback: it runs
  `terminate/2`) is therefore logged here at error level.

  Options: `:supervisor` (the `UniversalProxy.LedStream.Receivers`
  supervisor whose `DynamicSupervisor` child runs the receivers),
  `:store`, `:pubsub`, `:hub` (`{module, server}`, see `Receiver`),
  `:clock`, `:send_after` (`(pid, message, ms) -> term`), `:receiver_opts`
  (`%{ddp: keyword, e131: keyword}` merged into each receiver's options:
  ports, bind address, test hooks), `:debounce_ms`, `:max_debounce_ms`,
  `:restart_ms`, `:max_restart_ms`, `:stable_ms`, `:settings_retry_ms`,
  `:max_settings_retry_ms`, `:resubscribe_ms`, `:crashes` (set by
  `Receivers`), `:name`.
  """

  use GenServer

  require Logger

  alias UniversalProxy.LedStream.{Hub, PixelMap, Receiver, Store}
  alias UniversalProxy.LedStream.Receiver.Claim

  @type receiver_status :: {:ok, Receiver.status()} | {:error, :not_running | :timeout}
  @type status :: %{
          enabled?: boolean(),
          protocols: [Receiver.protocol()],
          settings_error: term() | nil,
          receivers: %{Receiver.protocol() => receiver_status()}
        }

  @doc "Starts the manager (see the moduledoc for `opts`)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  What the receivers are doing: the settings in force (`settings_error`
  is why the last read failed, `nil` after a good one) and each running
  receiver's `Receiver.status/2`. `{:error, :not_running}` when the
  manager is down, `{:error, :timeout}` when it doesn't answer in time
  (busy, for instance waiting on a wedged Store: not off).
  """
  @spec status(GenServer.server(), timeout()) ::
          {:ok, status()} | {:error, :not_running | :timeout}
  def status(server \\ __MODULE__, timeout \\ 2_000) do
    %{receivers: pids} = summary = GenServer.call(server, :receivers, timeout)
    {:ok, %{summary | receivers: Map.new(pids, fn {p, pid} -> {p, Receiver.status(pid)} end)}}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_running}
  end

  @doc """
  Whether `protocol`'s receiver runs with its socket bound, asking only
  that receiver (a stalled other one can't hold the answer up). The
  manager and the receiver share one `timeout`; `false` when either is
  down or doesn't answer in time.
  """
  @spec ready?(GenServer.server(), Receiver.protocol(), timeout()) :: boolean()
  def ready?(server, protocol, timeout \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    case GenServer.call(server, {:receiver, protocol}, timeout) do
      pid when is_pid(pid) ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)
        match?({:ok, %{port: port}} when is_integer(port), Receiver.status(pid, left))

      nil ->
        false
    end
  catch
    :exit, _ -> false
  end

  @doc false
  @spec receivers(GenServer.server()) :: %{Receiver.protocol() => pid()}
  def receivers(server), do: GenServer.call(server, :receivers).receivers

  # -- Server --

  @impl GenServer
  def init(opts) do
    state = %{
      supervisor: Keyword.fetch!(opts, :supervisor),
      dynamic: nil,
      store: Keyword.get(opts, :store, Store),
      pubsub: Keyword.get(opts, :pubsub, UniversalProxy.PubSub),
      hub: Keyword.get(opts, :hub, {Hub, Hub}),
      clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
      send_after: Keyword.get(opts, :send_after, &Process.send_after/3),
      claim: Claim.new(),
      receiver_opts: Keyword.get(opts, :receiver_opts, %{}),
      debounce_ms: Keyword.get(opts, :debounce_ms, 1_000),
      max_debounce_ms: Keyword.get(opts, :max_debounce_ms, 5_000),
      restart_ms: Keyword.get(opts, :restart_ms, 1_000),
      max_restart_ms: Keyword.get(opts, :max_restart_ms, 30_000),
      stable_ms: Keyword.get(opts, :stable_ms, 60_000),
      settings_retry_ms: Keyword.get(opts, :settings_retry_ms, 1_000),
      max_settings_retry_ms: Keyword.get(opts, :max_settings_retry_ms, 30_000),
      resubscribe_ms: Keyword.get(opts, :resubscribe_ms, 1_000),
      crashes: Keyword.get(opts, :crashes),
      subscribed?: false,
      # nil until the first good read: nothing runs before it.
      settings: nil,
      settings_error: nil,
      settings_failures: 0,
      settings_retry: nil,
      debounce: nil,
      # When the pending debounce's first change came.
      debounce_since: nil,
      # protocol => %{pid, monitor, config, started_at}
      running: %{},
      # protocol => %{ref (while waiting), failures}
      restarts: %{}
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    state = subscribe(state)
    {:noreply, read_settings(%{state | dynamic: dynamic(state.supervisor)})}
  end

  @impl GenServer
  def handle_call(:receivers, _from, state) do
    settings = state.settings || %{enabled?: false, protocols: []}

    reply = %{
      enabled?: settings.enabled?,
      protocols: settings.protocols,
      settings_error: state.settings_error,
      receivers: Map.new(state.running, fn {p, r} -> {p, r.pid} end)
    }

    {:reply, reply, state}
  end

  def handle_call({:receiver, protocol}, _from, state) do
    reply =
      case Map.fetch(state.running, protocol) do
        {:ok, %{pid: pid}} -> pid
        :error -> nil
      end

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info({:led_stream_store, :settings_changed}, state),
    do: {:noreply, read_settings(state)}

  def handle_info({:read_settings, ref}, %{settings_retry: ref} = state),
    do: {:noreply, read_settings(%{state | settings_retry: nil})}

  def handle_info({:reconcile, ref}, %{debounce: ref} = state),
    do: {:noreply, reconcile(%{state | debounce: nil, debounce_since: nil}, :now)}

  def handle_info({:DOWN, monitor, :process, pid, reason}, state) do
    case Enum.find(state.running, fn {_p, r} -> r.monitor == monitor end) do
      {protocol, receiver} ->
        Logger.warning(
          "LedStream.Receivers: #{protocol} receiver #{inspect(pid)} died " <>
            "(#{inspect(reason)}); restarting"
        )

        end_stream(state, protocol)
        state = %{state | running: Map.delete(state.running, protocol)}
        {:noreply, schedule_restart(state, protocol, receiver)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:restart, protocol, ref}, state) do
    case state.restarts do
      %{^protocol => %{ref: ^ref, failures: failures}} ->
        restarts = Map.put(state.restarts, protocol, %{failures: failures})
        {:noreply, reconcile(%{state | restarts: restarts}, :debounce)}

      _stale ->
        {:noreply, state}
    end
  end

  # Subscribed already: a second subscription would double every notice.
  def handle_info(:resubscribe, %{subscribed?: true} = state), do: {:noreply, state}

  def handle_info(:resubscribe, state) do
    case subscribe(state) do
      # Notices were missed meanwhile: read again, unless a read retry is
      # already pending.
      %{subscribed?: true, settings_retry: nil} = state -> {:noreply, read_settings(state)}
      state -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(reason, state) do
    if crash?(reason), do: note_crash(state.crashes, reason)
    :ok
  end

  # -- Settings --

  defp read_settings(state) do
    case Store.fetch_settings(state.store) do
      {:ok, settings} ->
        reconcile(
          %{
            state
            | settings: settings,
              settings_error: nil,
              settings_failures: 0,
              settings_retry: nil
          },
          :debounce
        )

      {:error, reason} ->
        if state.settings_failures == 0,
          do:
            Logger.warning(
              "LedStream.Receivers: can't read the settings (#{inspect(reason)}); " <>
                "keeping the last ones and retrying"
            )

        delay =
          min(
            state.max_settings_retry_ms,
            state.settings_retry_ms * Integer.pow(2, min(state.settings_failures, 16))
          )

        ref = make_ref()
        state.send_after.(self(), {:read_settings, ref}, delay)

        %{
          state
          | settings_error: reason,
            settings_failures: state.settings_failures + 1,
            settings_retry: ref
        }
    end
  end

  # `:debounce` defers restarts for a changed configuration; `:now`
  # applies them.
  defp reconcile(state, mode) do
    wanted = wanted(state.settings)
    # A protocol switched off forgets its pending restart and backoff.
    state = %{state | restarts: Map.take(state.restarts, Map.keys(wanted))}

    state =
      Enum.reduce(state.running, state, fn {protocol, receiver}, state ->
        case Map.fetch(wanted, protocol) do
          {:ok, config} when config == receiver.config -> state
          {:ok, _changed} when mode == :debounce -> debounce(state)
          _gone_or_changed -> stop(state, protocol, receiver)
        end
      end)

    Enum.reduce(wanted, state, fn {protocol, config}, state ->
      if Map.has_key?(state.running, protocol) or waiting?(state, protocol),
        do: state,
        else: start(state, protocol, config)
    end)
  end

  # `debounce_ms` after this change, but within `max_debounce_ms` of the
  # pending debounce's first.
  defp debounce(state) do
    now = now(state)
    since = state.debounce_since || now
    delay = max(min(state.debounce_ms, since + state.max_debounce_ms - now), 0)
    ref = make_ref()
    state.send_after.(self(), {:reconcile, ref}, delay)
    %{state | debounce: ref, debounce_since: since}
  end

  # protocol => the receiver options derived from the settings.
  defp wanted(%{enabled?: true} = settings) do
    max_pixels =
      case PixelMap.new(settings.pixel_map) do
        {:ok, map} -> max(PixelMap.pixel_count(map), 1)
        {:error, _} -> 1
      end

    allowed = Map.get(settings, :allowed_sources, [])

    Map.new(settings.protocols, fn
      :ddp ->
        {:ddp, [max_pixels: max_pixels, allowed_sources: allowed]}

      :e131 ->
        {:e131,
         [
           max_pixels: max_pixels,
           allowed_sources: allowed,
           universes: Receiver.universes(max_pixels)
         ]}
    end)
  end

  defp wanted(_off_or_unread), do: %{}

  defp waiting?(state, protocol), do: match?(%{ref: _}, Map.get(state.restarts, protocol))

  defp start(state, protocol, config) do
    opts =
      config ++
        Map.get(state.receiver_opts, protocol, []) ++
        [protocol: protocol, hub: state.hub, claim: state.claim, clock: state.clock]

    spec = %{
      id: protocol,
      start: {Receiver, :start_link, [opts]},
      restart: :temporary,
      shutdown: 5_000
    }

    case DynamicSupervisor.start_child(state.dynamic, spec) do
      {:ok, pid} ->
        receiver = %{
          pid: pid,
          monitor: Process.monitor(pid),
          config: config,
          started_at: now(state)
        }

        %{state | running: Map.put(state.running, protocol, receiver)}

      {:error, reason} ->
        Logger.warning(
          "LedStream.Receivers: #{protocol} receiver didn't start (#{inspect(reason)})"
        )

        schedule_restart(state, protocol, nil)
    end
  end

  # Its `terminate/2` tells the Hub, if it was feeding it.
  defp stop(state, protocol, receiver) do
    Process.demonitor(receiver.monitor, [:flush])
    _ = DynamicSupervisor.terminate_child(state.dynamic, receiver.pid)
    end_stream(state, protocol)
    %{state | running: Map.delete(state.running, protocol)}
  end

  # For a receiver gone without its terminate/2 (killed): the Hub is told
  # while the claim is still the dead receiver's, then it is freed.
  defp end_stream(%{hub: {hub, server}} = state, protocol) do
    if Claim.owner(state.claim) == protocol do
      try do
        hub.terminated(server)
      after
        Claim.release(state.claim, protocol)
      end
    end

    :ok
  end

  defp schedule_restart(state, protocol, receiver) do
    failures =
      case receiver do
        %{started_at: at} when is_integer(at) ->
          if now(state) - at >= state.stable_ms, do: 0, else: previous_failures(state, protocol)

        _ ->
          previous_failures(state, protocol)
      end

    delay = min(state.max_restart_ms, state.restart_ms * Integer.pow(2, min(failures, 16)))
    ref = make_ref()
    state.send_after.(self(), {:restart, protocol, ref}, delay)
    %{state | restarts: Map.put(state.restarts, protocol, %{ref: ref, failures: failures + 1})}
  end

  defp previous_failures(state, protocol) do
    case Map.get(state.restarts, protocol) do
      %{failures: n} -> n
      nil -> 0
    end
  end

  # -- Setup --

  # PubSub's registry raises ArgumentError when it isn't running.
  defp subscribe(state) do
    :ok = Phoenix.PubSub.subscribe(state.pubsub, Store.topic())
    %{state | subscribed?: true}
  rescue
    ArgumentError ->
      state.send_after.(self(), :resubscribe, state.resubscribe_ms)
      state
  end

  defp dynamic(supervisor) do
    Enum.find_value(Supervisor.which_children(supervisor), fn
      {:dynamic, pid, :supervisor, _} when is_pid(pid) -> pid
      _ -> nil
    end) || exit(:no_dynamic_supervisor)
  end

  defp now(state), do: state.clock.()

  # -- Crash loop --

  defp crash?(:normal), do: false
  defp crash?(:shutdown), do: false
  defp crash?({:shutdown, _}), do: false
  defp crash?(_reason), do: true

  # `crashes` holds the times of the last `max` crashes (real time, as
  # the supervisor counts) and, last, how many there were. This one
  # replaces the oldest: if that is within the period too, this crash is
  # the one past the supervisor's budget.
  defp note_crash(nil, _reason), do: :ok

  defp note_crash({ring, max, period_ms}, reason) do
    now = System.monotonic_time(:millisecond)
    slot = rem(:atomics.add_get(ring, max + 1, 1) - 1, max) + 1
    oldest = :atomics.exchange(ring, slot, now)

    if now - oldest <= period_ms do
      Logger.error(
        "LedStream.Receivers: the manager crashed #{max + 1} times within " <>
          "#{div(period_ms, 1_000)} s (last: #{inspect(reason, limit: 10)}); the receivers " <>
          "stay off until the Store or the Hub restarts"
      )
    end

    :ok
  end
end
