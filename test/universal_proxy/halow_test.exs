defmodule UniversalProxy.HaLowTest do
  # async: false — stops and restarts the application's HaLow.Settings.
  use ExUnit.Case, async: false

  alias UniversalProxy.HaLow
  alias UniversalProxy.HaLow.Server

  test "the subsystem is gated off on host: not supported, default state" do
    refute HaLow.supported?()
    assert Process.whereis(UniversalProxy.HaLow.Supervisor) == nil
    assert Process.whereis(Server) == nil
    assert HaLow.state() == Server.default_payload(false)
    assert HaLow.topic() == "halow:state"
    assert :ok = HaLow.subscribe()
  end

  test "the server's jobs run under the subtree's own task supervisor" do
    {:ok, {flags, children}} = UniversalProxy.HaLow.Supervisor.init([])
    assert flags.strategy == :one_for_all

    ids = Enum.map(children, & &1.id)
    assert ids == [HaLow.DaemonSupervisor, HaLow.TaskSupervisor, Server]

    %{start: {Server, :start_link, [server_opts]}} = List.last(children)
    assert server_opts[:task_supervisor] == UniversalProxy.HaLow.TaskSupervisor
  end

  test "settings work through the top-level store, redacted" do
    settings = HaLow.settings()
    assert settings.mode in [:off, :ap, :client]
    refute Map.has_key?(settings.ap, :passphrase)
    assert is_boolean(settings.ap.passphrase_set?)
    assert {:error, {:mode, :invalid}} = HaLow.put_settings(%{mode: :bogus})
  end

  test "defaults while the settings store is not running" do
    :ok = Supervisor.terminate_child(UniversalProxy.Supervisor, HaLow.Settings)
    on_exit(fn -> Supervisor.restart_child(UniversalProxy.Supervisor, HaLow.Settings) end)

    assert HaLow.settings() == nil
    assert HaLow.put_settings(%{mode: :off}) == {:error, :unavailable}
  end
end
