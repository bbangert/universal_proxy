defmodule UniversalProxy.LedStream.Receivers do
  @moduledoc """
  Supervisor for the LED stream's UDP receivers (DDP, E1.31), last in
  `UniversalProxy.LedStream.Supervisor`. `:one_for_all`:

    1. a `DynamicSupervisor` (id `:dynamic`) holding the running
       `UniversalProxy.LedStream.Receiver`s (`:temporary` children);
    2. `UniversalProxy.LedStream.Receivers.Manager`, which starts and
       stops them as the Store settings say (`enabled?`, `protocols`;
       off by default) and owns their shared `Receiver.Claim`.

  One fails, both restart: the receivers stop (each telling the Hub if
  it was feeding it) and the new Manager starts them afresh with a new
  claim. Settings changes never restart this supervisor or the Hub.

  **Containment.** The receivers themselves are `:temporary` (the
  Manager restarts them with a backoff), so only a Manager crash loop
  counts here: past 5 restarts in 60 s this supervisor gives up and
  exits `:shutdown`. It is a `:transient` child, so its parent
  (`LedStream.Supervisor`, `:rest_for_one`, receivers last) neither
  restarts it nor counts that exit against its own budget: the Store and
  the Hub keep running (a stream in progress ends by the Hub's silence
  timeout), and the receivers come back with the next restart of the
  Store or the Hub, or of the whole subtree. The manager logs the crash
  that spends the budget at error level (OTP's own report of the give-up
  is a SASL report, which the default logger drops).

  `opts`: `:name` (default `#{inspect(__MODULE__)}`; `nil` leaves it and
  the Manager unregistered), everything else goes to the Manager (see
  its moduledoc).
  """

  use Supervisor

  alias UniversalProxy.LedStream.Receivers.Manager

  # The restart budget (see "Containment").
  @max_restarts 5
  @max_seconds 60

  @doc "A `:transient` supervisor child (see \"Containment\")."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :transient
    }
  end

  @doc "Starts the receivers supervisor; `name: nil` leaves it unregistered."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "The receivers' state (`Receivers.Manager.status/2`)."
  @spec status(GenServer.server(), timeout()) ::
          {:ok, Manager.status()} | {:error, :not_running | :timeout}
  def status(manager \\ Manager, timeout \\ 2_000), do: Manager.status(manager, timeout)

  @doc """
  Whether `protocol`'s receiver is listening (`Receivers.Manager.ready?/3`):
  only that receiver is asked, within `timeout` in all.
  """
  @spec ready?(UniversalProxy.LedStream.Receiver.protocol(), GenServer.server(), timeout()) ::
          boolean()
  def ready?(protocol, manager \\ Manager, timeout \\ 1_000),
    do: Manager.ready?(manager, protocol, timeout)

  @impl Supervisor
  def init(opts) do
    manager_name = if Keyword.get(opts, :name, __MODULE__) == nil, do: nil, else: Manager

    # Outlives the manager's restarts: the times of its last crashes,
    # first all older than the budget's period (see Manager's "Crash loop").
    period_ms = @max_seconds * 1_000
    crashes = :atomics.new(@max_restarts + 1, signed: true)
    long_ago = System.monotonic_time(:millisecond) - period_ms - 1
    for slot <- 1..@max_restarts, do: :atomics.put(crashes, slot, long_ago)

    manager_opts =
      opts
      |> Keyword.drop([:name])
      |> Keyword.merge(
        supervisor: self(),
        name: manager_name,
        crashes: {crashes, @max_restarts, period_ms}
      )

    children = [
      %{
        id: :dynamic,
        start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one]]},
        type: :supervisor
      },
      {Manager, manager_opts}
    ]

    Supervisor.init(children,
      strategy: :one_for_all,
      max_restarts: @max_restarts,
      max_seconds: @max_seconds
    )
  end
end
