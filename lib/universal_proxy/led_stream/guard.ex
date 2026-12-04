defmodule UniversalProxy.LedStream.Guard do
  @moduledoc """
  Brings the LED stream subtree back after it gave up.

  `LedStream.Supervisor` is a `:temporary` child of the application's
  supervisor: a crash loop past its own budget (10 restarts per 60 s)
  stops it without drawing on the application's budget (see its
  "Isolation"). Alone, that would leave LED streaming off, and any bulb
  the stream held in music mode, until the next boot. This process
  watches the subtree and, when it stops, starts it again under the
  application's supervisor after a backoff: 30 s, doubling to 5 min, back
  to 30 s once a subtree lived 10 min. The restarted Hub restores any
  snapshot the old one left (boot recovery).

  Started after the subtree; `:ignore` where the subtree is off (`:enabled`,
  default `UniversalProxy.Bluetooth.supported?/0`, as the subtree's own).
  A Guard that (re)starts while the subtree is enabled but not running
  (it crashed while the subtree waited out a backoff) starts it after
  the minimum backoff. It never restarts anything itself:
  `Supervisor.start_child/2` on the application's supervisor, so no new
  escalation path.

  On shutdown the application's supervisor stops its children in reverse
  start order: the Guard first while the subtree is the one started at
  boot, but a subtree the Guard started sits after it and stops first.
  A subtree stopping with `:shutdown` (so stopped by its supervisor, or
  by itself once its restart budget is spent) is therefore logged at
  info; any other reason at error. OTP's report of a spent budget is a
  SASL supervisor report, which Elixir's default Logger drops, so what
  shows at error level for a give-up is the crashes of the children
  that led up to it. Either way the restart is scheduled; at shutdown
  the Guard is gone before it is due.

  `opts` (tests): `:name`, `:watch` (the subtree's name), `:supervisor`,
  `:child_spec`, `:enabled`, `:min_backoff_ms`, `:max_backoff_ms`,
  `:stable_ms`.
  """

  use GenServer

  require Logger

  alias UniversalProxy.LedStream

  @doc false
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl GenServer
  def init(opts) do
    watch = Keyword.get(opts, :watch, LedStream.Supervisor)
    min = Keyword.get(opts, :min_backoff_ms, 30_000)

    state = %{
      supervisor: Keyword.get(opts, :supervisor, UniversalProxy.Supervisor),
      child_spec: Keyword.get(opts, :child_spec, LedStream.Supervisor.child_spec([])),
      min_backoff_ms: min,
      max_backoff_ms: Keyword.get(opts, :max_backoff_ms, 300_000),
      stable_ms: Keyword.get(opts, :stable_ms, 600_000),
      backoff_ms: min,
      watched: nil,
      started_at: nil
    }

    cond do
      is_pid(pid = GenServer.whereis(watch)) ->
        {:ok, watch(state, pid)}

      Keyword.get_lazy(opts, :enabled, &UniversalProxy.Bluetooth.supported?/0) ->
        Logger.warning("LedStream.Guard: the LED stream subtree isn't running; starting it")
        {:ok, retry(state, min)}

      true ->
        :ignore
    end
  end

  @impl GenServer
  def handle_info({:DOWN, mref, :process, _pid, reason}, %{watched: mref} = state) do
    lived = now() - state.started_at
    backoff = if lived >= state.stable_ms, do: state.min_backoff_ms, else: state.backoff_ms

    level =
      if match?(:shutdown, reason) or match?({:shutdown, _}, reason), do: :info, else: :error

    Logger.log(
      level,
      "LedStream.Guard: the LED stream subtree stopped (#{inspect(reason)}); " <>
        "starting it again in #{backoff} ms"
    )

    {:noreply, %{state | watched: nil} |> retry(backoff)}
  end

  def handle_info(:restart, state) do
    case start(state) do
      {:ok, pid} ->
        Logger.info("LedStream.Guard: the LED stream subtree is back")
        {:noreply, watch(state, pid)}

      :ignore ->
        Logger.info("LedStream.Guard: the LED stream subtree declined to start; not retried")
        {:noreply, state}

      {:error, reason} ->
        Logger.error(
          "LedStream.Guard: the LED stream subtree didn't start (#{inspect(reason)}); " <>
            "trying again in #{state.backoff_ms} ms"
        )

        {:noreply, retry(state, state.backoff_ms)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp start(state) do
    case Supervisor.start_child(state.supervisor, state.child_spec) do
      # The child itself answered `:ignore`.
      {:ok, :undefined} -> :ignore
      {:ok, pid} -> {:ok, pid}
      {:ok, pid, _info} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, _reason} = error -> error
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp retry(state, delay) do
    Process.send_after(self(), :restart, delay)
    %{state | backoff_ms: min(delay * 2, state.max_backoff_ms)}
  end

  defp watch(state, pid), do: %{state | watched: Process.monitor(pid), started_at: now()}

  defp now, do: System.monotonic_time(:millisecond)
end
