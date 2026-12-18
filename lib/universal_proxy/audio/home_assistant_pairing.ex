defmodule UniversalProxy.Audio.HomeAssistantPairing do
  @moduledoc """
  The one Sendspin client reported to Home Assistant, so HA can read its
  pairing token and hand it to Music Assistant
  (`UniversalProxy.ESPHome.Sendspin`, the `Espex.Sendspin` adapter).

  The ESPHome protocol carries one Sendspin client per device, but every
  audio output runs its own player and every audio input its own source.
  So nothing is reported until the user selects one client, an output or
  an input (`kind`: an output and an input of one USB device have the same
  key but are different clients); the selection is persisted in
  `UniversalProxy.Audio.Store` along with the last Sendspin `client_id`
  and name seen for it.

  ## Keeping Home Assistant in step

  Espex has the `:sendspin` adapter only while a selection exists:
  `UniversalProxy.ESPHome.Supervisor.start_espex/2` reads `selected?/1`
  whenever Espex starts, and a change made while it runs is applied with
  `Espex.update_adapters/2`, then `Espex.disconnect_clients/1` so Home
  Assistant reconnects and re-reads the device capabilities. Both steps are
  retried with backoff (Espex down or mid-restart) until they succeed.

  The persisted selection is the source of truth: whenever this process
  starts it applies it again (an earlier run may have died before it had),
  and it monitors `Espex.Server`, which restarts with the adapters Espex was
  started with, to apply it again to each replacement. A selection that
  can't be loaded (the Store down) is not an empty one: the load is retried,
  nothing is applied, and `selection/1`, `select/3`, `toggle/3` and `clear/3`
  answer `{:error, :unavailable}` until it works.

  `toggle/3` and `clear/3` name the client they act on and decide in this
  process, against the current selection, so a page acting on a selection
  another page has since replaced never clears that other one.

  HA reads the `client_id` only when it connects, so a new one for the
  selected client also disconnects the clients. An output's comes from its
  player (`"sendspin:state"`: its first `listening`, or a new keypair); an
  input's is derived from the static keypair in `Audio.Input.Store`
  (`Input.Store.ensure_client_id/3`, so the private key never leaves the
  input subsystem), which is generated when the input is selected or caught
  up with no id cached, if it doesn't exist yet. A keypair generated later
  by anyone (the source or a token request replacing a missing or malformed
  one) is announced by `Input.Store` on `"sendspin:input_client_id"`, and
  HA reconnected to the new id. Whenever the input appears
  (`"sendspin:input_added"`) the id is also read again, without generating
  anything when one is cached (`Input.Store.fetch_client_id/3`). So it
  doesn't depend on the source being connected. The cached `client_id`
  survives unplugs and reboots, so HA keeps seeing the same id while the
  client is away or starting; the token request answers `:not_ready`
  meanwhile.

  Espex connection processes read `selection/1` (through the adapter), so
  the input-side calls made from this loop (on select, on the catch-up
  after a load and on `"sendspin:input_added"`) wait at most `:call_timeout` each; one that
  doesn't answer in time counts as the input subsystem being down: select
  answers `{:error, :unavailable}`, and otherwise the cached values are kept
  until the next `"sendspin:input_added"`.

  ## Unplugged clients

  The selection is kept while its output or input is unplugged, and applies
  again when it comes back. Only a client that is present can be selected.
  One plugged into another USB port has a new key, so a selection of the
  old one never applies again until it is cleared or replaced.

  Changes are broadcast on `topic/0` as `{:home_assistant_pairing, target |
  nil}`, `target` being `%{kind, key, name}` (see `t:target/0`), also when
  only the name changes. The pairing token never passes through this
  process.
  """

  use GenServer

  require Logger

  alias UniversalProxy.Audio.{Input, Server, Store}

  @pubsub UniversalProxy.PubSub
  @topic "sendspin:home_assistant_pairing"
  @state_topic "sendspin:state"
  @input_added_topic "sendspin:input_added"
  @input_client_id_topic "sendspin:input_client_id"
  @default_retry_ms 1_000
  @default_call_timeout 1_000
  @max_retry_ms 30_000

  @type kind :: :output | :input
  @type key :: Store.output_key()
  @type selection :: Store.home_assistant_pairing()

  @typedoc "What is broadcast and shown of a selection: no `client_id`."
  @type target :: %{kind: kind(), key: key(), name: String.t() | nil}

  defstruct selection: nil,
            loaded?: false,
            store: Store,
            audio_server: Server,
            input_server: Input.Server,
            input_store: Input.Store,
            pubsub: @pubsub,
            espex_server: Espex.Server,
            adapter: UniversalProxy.ESPHome.Sendspin,
            update_adapters: nil,
            disconnect_clients: nil,
            pending: nil,
            espex_mon: nil,
            timer: nil,
            retry_ms: @default_retry_ms,
            backoff_ms: @default_retry_ms,
            call_timeout: @default_call_timeout

  # -- Client API --

  @doc """
  Starts the process. Options: `:name` (default `#{inspect(__MODULE__)}`,
  `nil` for none), `:store` and `:audio_server` (the `Audio.Store` and
  `Audio.Server` to use), `:input_server` and `:input_store` (the
  `Audio.Input.Server` and `Audio.Input.Store`), `:pubsub`,
  `:espex_server`, `:adapter` (the module wired as `:sendspin`),
  `:retry_ms`, `:call_timeout` (for each call into the input subsystem,
  default #{@default_call_timeout} ms), and the Espex seams `:update_adapters` (`(server, changes)
  -> :ok | {:error, _}`) and `:disconnect_clients` (`(server) -> :ok`).
  """
  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "The PubSub topic selection changes are broadcast on."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  The current selection (`nil` when nothing is selected), or
  `{:error, :unavailable}` until the persisted one has been loaded.
  """
  @spec selection(GenServer.server()) :: {:ok, selection() | nil} | {:error, :unavailable}
  def selection(server \\ __MODULE__), do: GenServer.call(server, :selection)

  @doc """
  Whether a client is selected; `false` while this process is down (the
  `catch :exit` idiom) or has not loaded the selection yet.
  """
  @spec selected?(GenServer.server()) :: boolean()
  def selected?(server \\ __MODULE__) do
    match?({:ok, %{}}, selection(server))
  catch
    :exit, _ -> false
  end

  @doc """
  Select the output or input (`kind`) `key`, replacing any other selection
  of either kind. `{:error, :not_found}` when it isn't present,
  `{:error, :unavailable}` while its subsystem is down, an input's keypair
  can't be stored, or the persisted selection has not been loaded yet, or
  `{:error, reason}` if DETS rejects the write.
  """
  @spec select(GenServer.server(), kind(), key()) ::
          :ok | {:error, :not_found | :unavailable | term()}
  def select(server \\ __MODULE__, kind, {slot_sub, _vid, _pid} = key)
      when kind in [:output, :input] and is_binary(slot_sub) do
    GenServer.call(server, {:select, kind, key})
  end

  @doc """
  Select the output or input (`kind`) `key` unless it is the one selected,
  and clear the selection if it is, deciding against the current selection
  rather than the caller's copy of it. `{:ok, :selected}` or
  `{:ok, :cleared}`, otherwise the errors of `select/3` and `clear/3`.
  """
  @spec toggle(GenServer.server(), kind(), key()) ::
          {:ok, :selected | :cleared} | {:error, :not_found | :unavailable | term()}
  def toggle(server \\ __MODULE__, kind, {slot_sub, _vid, _pid} = key)
      when kind in [:output, :input] and is_binary(slot_sub) do
    GenServer.call(server, {:toggle, kind, key})
  end

  @doc """
  Clear the selection if it is the output or input (`kind`) `key`:
  `{:error, :not_selected}` (nothing changed) when another client or none
  is selected, `{:error, :unavailable}` until the persisted selection has
  been loaded, `{:error, reason}` if DETS rejects the write.
  """
  @spec clear(GenServer.server(), kind(), key()) ::
          :ok | {:error, :not_selected | :unavailable | term()}
  def clear(server \\ __MODULE__, kind, {slot_sub, _vid, _pid} = key)
      when kind in [:output, :input] and is_binary(slot_sub) do
    GenServer.call(server, {:clear, kind, key})
  end

  @doc "The broadcast form of a selection."
  @spec target(selection() | nil) :: target() | nil
  def target(nil), do: nil
  def target(selection), do: Map.take(selection, [:kind, :key, :name])

  # -- Server Callbacks --

  @impl true
  def init(opts) do
    t = %__MODULE__{
      store: Keyword.get(opts, :store, Store),
      audio_server: Keyword.get(opts, :audio_server, Server),
      input_server: Keyword.get(opts, :input_server, Input.Server),
      input_store: Keyword.get(opts, :input_store, Input.Store),
      pubsub: Keyword.get(opts, :pubsub, @pubsub),
      espex_server: Keyword.get(opts, :espex_server, Espex.Server),
      adapter: Keyword.get(opts, :adapter, UniversalProxy.ESPHome.Sendspin),
      update_adapters: Keyword.get(opts, :update_adapters, &Espex.update_adapters/2),
      disconnect_clients: Keyword.get(opts, :disconnect_clients, &Espex.disconnect_clients/1),
      retry_ms: Keyword.get(opts, :retry_ms, @default_retry_ms),
      backoff_ms: Keyword.get(opts, :retry_ms, @default_retry_ms),
      call_timeout: Keyword.get(opts, :call_timeout, @default_call_timeout)
    }

    Phoenix.PubSub.subscribe(t.pubsub, @state_topic)
    Phoenix.PubSub.subscribe(t.pubsub, @input_added_topic)
    Phoenix.PubSub.subscribe(t.pubsub, @input_client_id_topic)
    {:ok, t, {:continue, :reconcile}}
  end

  # Runs before any call is served, so the persisted selection is normally
  # loaded when `selected?/1` is first answered. A load that fails is
  # retried (`pending: :load`); nothing is applied to Espex until it works
  # and has been caught up, since an unread selection is not an empty one.
  @impl true
  def handle_continue(:reconcile, t), do: {:noreply, apply_pending(%{t | pending: :load})}

  @impl true
  def handle_call(_request, _from, %{loaded?: false} = t),
    do: {:reply, {:error, :unavailable}, t}

  def handle_call(:selection, _from, t), do: {:reply, {:ok, t.selection}, t}

  def handle_call({:select, kind, key}, _from, t), do: select_client(t, kind, key)

  def handle_call({:toggle, kind, key}, _from, %{selection: %{kind: kind, key: key}} = t),
    do: t |> change(nil) |> tag_ok(:cleared)

  def handle_call({:toggle, kind, key}, _from, t),
    do: t |> select_client(kind, key) |> tag_ok(:selected)

  def handle_call({:clear, kind, key}, _from, %{selection: %{kind: kind, key: key}} = t),
    do: change(t, nil)

  def handle_call({:clear, _kind, _key}, _from, t), do: {:reply, {:error, :not_selected}, t}

  @impl true
  def handle_info({:sendspin_state, key, payload}, %{selection: %{kind: :output, key: key}} = t),
    do: {:noreply, observe(t, client_id_of(payload), name_of(payload))}

  # The input is present again (or its row changed).
  def handle_info(
        {:sendspin_input_added, %{key: key} = input},
        %{selection: %{kind: :input, key: key} = selection} = t
      ) do
    id =
      case seen_input_client_id(t, key, selection.client_id) do
        {:ok, id} -> id
        _unknown -> nil
      end

    {:noreply, observe(t, id, name_of(input))}
  end

  # A keypair the input subsystem has generated for the selected input
  # (e.g. replacing a malformed one on a token request).
  def handle_info(
        {:sendspin_input_client_id, %{key: key, client_id: id}},
        %{selection: %{kind: :input, key: key}} = t
      )
      when is_binary(id),
      do: {:noreply, observe(t, id, nil)}

  # Catch up with a `client_id` or name that changed while this process was
  # down. A select or clear made since has read the client afresh.
  def handle_info(:catch_up, %{pending: :catch_up} = t) do
    t = catch_up(t)
    # Pages mounted before the load read no selection.
    broadcast(t, t.selection)

    # A previous run may have died with an update or reconnect still
    # pending, and Espex keeps whatever it was last given: re-apply the
    # persisted selection, then reconnect.
    {:noreply, apply_pending(%{t | pending: :update})}
  end

  def handle_info({:retry, token}, %{timer: token} = t),
    do: {:noreply, apply_pending(%{t | timer: nil})}

  # `Espex.Server` restarts with the adapters Espex was started with, not
  # the ones given since: give it the current selection again.
  # A load still pending applies the selection once it works.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{espex_mon: {_pid2, ref}} = t) do
    pending = if t.pending in [:load, :catch_up], do: t.pending, else: :update
    {:noreply, apply_pending(%{t | espex_mon: nil, pending: pending})}
  end

  def handle_info(_msg, t), do: {:noreply, t}

  # -- Private --

  defp select_client(%{selection: %{kind: kind, key: key}} = t, kind, key), do: {:reply, :ok, t}

  defp select_client(t, kind, key) do
    case lookup(t, kind, key) do
      {:ok, %{client_id: id, name: name}} ->
        change(t, %{kind: kind, key: key, client_id: id, name: name})

      {:error, _reason} = error ->
        {:reply, error, t}
    end
  end

  defp tag_ok({:reply, :ok, t}, tag), do: {:reply, {:ok, tag}, t}
  defp tag_ok(reply, _tag), do: reply

  defp change(t, selection) do
    case store_put(t, selection) do
      :ok ->
        Logger.info(
          "Home Assistant Sendspin pairing: " <>
            if(selection,
              do: "reporting #{selection.kind} #{inspect(selection.key)}",
              else: "cleared"
            )
        )

        broadcast(t, selection)
        {:reply, :ok, apply_pending(%{t | selection: selection, pending: :update})}

      {:error, _reason} = error ->
        {:reply, error, t}
    end
  end

  defp broadcast(t, selection),
    do: Phoenix.PubSub.broadcast(t.pubsub, @topic, {:home_assistant_pairing, target(selection)})

  # The binary's one-shot `listening` event, or `Audio.Server`'s re-publish
  # of it as `%{sendspin_client_id: id}`.
  defp client_id_of(%{event: "listening", client_id: id}) when is_binary(id), do: id
  defp client_id_of(%{sendspin_client_id: id}) when is_binary(id), do: id
  defp client_id_of(_payload), do: nil

  # An output's rename, or an input's row.
  defp name_of(%{friendly_name: name}) when is_binary(name), do: name
  defp name_of(_payload), do: nil

  # `nil` keeps what is cached.
  defp observe(%{selection: selection} = t, id, name) do
    seen = %{selection | client_id: id || selection.client_id, name: name || selection.name}

    cond do
      seen == selection ->
        t

      seen.client_id != selection.client_id ->
        Logger.info(
          "Home Assistant Sendspin pairing: #{seen.kind} #{inspect(seen.key)} has a new " <>
            "client id; reconnecting Home Assistant"
        )

        t = learn(t, seen)
        if seen.name != selection.name, do: broadcast(t, seen)
        # An :update already pending reconnects once it has been applied.
        apply_pending(%{t | pending: t.pending || :reconnect})

      true ->
        t = learn(t, seen)
        broadcast(t, seen)
        t
    end
  end

  defp learn(t, selection) do
    case store_put(t, selection) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Home Assistant Sendspin pairing: could not persist the selection (#{inspect(reason)})"
        )
    end

    %{t | selection: selection}
  end

  defp apply_pending(%{pending: nil} = t), do: t

  # The catch-up reads the selected client's subsystem, which starts after
  # this process: it waits for a message of its own rather than running in
  # `handle_continue/2`, alongside the supervisor's start sequence.
  defp apply_pending(%{pending: :load} = t) do
    case load(t) do
      {:ok, selection} ->
        send(self(), :catch_up)
        %{t | selection: selection, loaded?: true, pending: :catch_up}

      {:error, _reason} = error ->
        retry(t, error)
    end
  end

  defp apply_pending(%{pending: :catch_up} = t), do: t

  # The update goes to the very server that is monitored (resolved once, not
  # by name), so a replacement (restarting with its start-time adapters) is
  # always updated again. No server registered: retried.
  defp apply_pending(%{pending: :update} = t) do
    adapter = if t.selection, do: t.adapter

    case GenServer.whereis(t.espex_server) do
      pid when is_pid(pid) ->
        t = monitor_espex(t, pid)

        case espex(fn -> t.update_adapters.(pid, sendspin: adapter) end) do
          :ok -> apply_pending(%{t | pending: :reconnect})
          error -> retry(t, error)
        end

      _not_running ->
        retry(t, {:error, :not_running})
    end
  end

  defp apply_pending(%{pending: :reconnect} = t) do
    case espex(fn -> t.disconnect_clients.(t.espex_server) end) do
      :ok -> %{t | pending: nil, backoff_ms: t.retry_ms}
      error -> retry(t, error)
    end
  end

  defp retry(%{timer: token} = t, _error) when is_reference(token), do: t

  defp retry(t, error) do
    Logger.debug(
      "Home Assistant Sendspin pairing: #{t.pending} failed (#{inspect(error)}); retrying"
    )

    token = make_ref()
    Process.send_after(self(), {:retry, token}, t.backoff_ms)
    %{t | timer: token, backoff_ms: min(t.backoff_ms * 2, @max_retry_ms)}
  end

  defp monitor_espex(%{espex_mon: {pid, _ref}} = t, pid), do: t

  defp monitor_espex(t, pid) do
    with {_old, ref} <- t.espex_mon, do: Process.demonitor(ref, [:flush])
    %{t | espex_mon: {pid, Process.monitor(pid)}}
  end

  # Espex down or restarting: a call exits, its registry raises.
  defp espex(fun) do
    fun.()
  rescue
    ArgumentError -> {:error, :not_running}
  catch
    :exit, _reason -> {:error, :not_running}
  end

  defp load(t) do
    Store.get_home_assistant_pairing(t.store)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp store_put(t, selection) do
    Store.put_home_assistant_pairing(t.store, selection)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp catch_up(%{selection: nil} = t), do: t

  defp catch_up(%{selection: selection} = t) do
    case lookup(t, selection.kind, selection.key) do
      {:ok, %{client_id: id, name: name}} ->
        seen = %{selection | client_id: id || selection.client_id, name: name || selection.name}
        if seen == selection, do: t, else: learn(t, seen)

      {:error, _absent_or_down} ->
        t
    end
  end

  # What a present client reports: its live `client_id` (an output's is
  # `nil` until its player has listened) and its name.
  defp lookup(t, :output, key) do
    with {:ok, output} <- get_output(t, key) do
      id = Map.get(output, :sendspin_client_id)
      {:ok, %{client_id: if(is_binary(id), do: id), name: name_of(output)}}
    end
  end

  defp lookup(t, :input, key) do
    with {:ok, input} <- get_input(t, key),
         {:ok, id} <- input_client_id(t, key) do
      {:ok, %{client_id: id, name: name_of(input)}}
    end
  end

  defp get_output(t, key) do
    case Server.get_output(t.audio_server, key) do
      {:ok, output} -> {:ok, output}
      :error -> {:error, :not_found}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp get_input(t, key) do
    case Input.Server.get_input(t.input_server, key, t.call_timeout) do
      {:ok, input} -> {:ok, input}
      :error -> {:error, :not_found}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  # Generates the keypair on first use (or replaces a malformed one), as the
  # source itself would. Only asked for a present input, so no row is made
  # up for an absent one.
  defp input_client_id(t, key) do
    case Input.Store.ensure_client_id(t.input_store, key, t.call_timeout) do
      {:ok, id} -> {:ok, id}
      {:error, _reason} -> {:error, :unavailable}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  # With an id cached, an event only reads the keypair: it never rewrites
  # it, and a missing or malformed one keeps the cached id.
  defp seen_input_client_id(t, key, nil), do: input_client_id(t, key)

  defp seen_input_client_id(t, key, _cached) do
    Input.Store.fetch_client_id(t.input_store, key, t.call_timeout)
  catch
    :exit, _reason -> {:error, :unavailable}
  end
end
