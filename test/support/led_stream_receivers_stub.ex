defmodule UniversalProxy.LedStream.ReceiversStub do
  @moduledoc """
  Stands in for `UniversalProxy.LedStream.Receivers.Manager` and its DDP
  receiver at once, for `UniversalProxy.LedStream.Receivers.status/2`
  and `ready?/3`: it answers the manager's calls with itself as the
  `:ddp` receiver, and the receiver's `:status` call with the port set
  (`set_port/2`; `nil` = not bound, the default `4048`). `set_port(stub,
  :none)` runs no DDP receiver at all. `:others` (`%{protocol => pid}`)
  lists further receivers beside it (an E1.31 one, say).
  """

  use GenServer

  def start_link(opts \\ []) do
    GenServer.start_link(
      __MODULE__,
      %{port: Keyword.get(opts, :port, 4048), others: Keyword.get(opts, :others, %{})}
    )
  end

  def set_port(stub, port), do: GenServer.call(stub, {:set_port, port})

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(:receivers, _from, state) do
    reply = %{
      enabled?: true,
      protocols: [:ddp | Map.keys(state.others)],
      settings_error: nil,
      receivers: receivers(state)
    }

    {:reply, reply, state}
  end

  def handle_call({:receiver, protocol}, _from, state),
    do: {:reply, Map.get(receivers(state), protocol), state}

  def handle_call(:status, _from, state),
    do: {:reply, %{protocol: :ddp, port: state.port}, state}

  def handle_call({:set_port, port}, _from, state), do: {:reply, :ok, %{state | port: port}}

  defp receivers(%{port: :none, others: others}), do: others
  defp receivers(%{others: others}), do: Map.put(others, :ddp, self())
end
