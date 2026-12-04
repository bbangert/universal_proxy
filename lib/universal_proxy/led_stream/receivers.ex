defmodule UniversalProxy.LedStream.Receivers do
  @moduledoc """
  Supervisor for the LED stream's UDP receivers (DDP, E1.31), last in
  `UniversalProxy.LedStream.Supervisor`. It holds no children yet: the
  receivers arrive with the next phase and will cast frames to
  `UniversalProxy.LedStream.Hub` (`Hub.frame/2`, `Hub.terminated/1`).
  """

  use Supervisor

  @doc "Starts the (empty) receivers supervisor; `name: nil` leaves it unregistered."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl Supervisor
  def init(_opts), do: Supervisor.init([], strategy: :one_for_one)
end
