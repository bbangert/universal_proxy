defmodule UniversalProxy.LedStream.ReceiversStub do
  @moduledoc """
  Stands in for `UniversalProxy.LedStream.Receivers.Manager` and its DDP
  receiver at once, for `UniversalProxy.LedStream.Receivers.status/2`:
  it answers the manager's `:receivers` call with itself as the `:ddp`
  receiver, and the receiver's `:status` call with the port set
  (`set_port/2`; `nil` = not bound, the default `4048`). `set_port(stub,
  :none)` runs no DDP receiver at all.
  """

  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, Keyword.get(opts, :port, 4048))
  def set_port(stub, port), do: GenServer.call(stub, {:set_port, port})

  @impl true
  def init(port), do: {:ok, port}

  @impl true
  def handle_call(:receivers, _from, port) do
    receivers = if port == :none, do: %{}, else: %{ddp: self()}

    {:reply, %{enabled?: true, protocols: [:ddp], settings_error: nil, receivers: receivers},
     port}
  end

  def handle_call(:status, _from, port), do: {:reply, %{protocol: :ddp, port: port}, port}
  def handle_call({:set_port, port}, _from, _port), do: {:reply, :ok, port}
end
