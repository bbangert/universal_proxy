defmodule UniversalProxy.HaLow.Supervisor do
  @moduledoc """
  Groups the HaLow `DaemonSupervisor` and `Server` under `:one_for_all`
  (the `UniversalProxy.Storage.Supervisor` precedent).

  If `HaLow.Server` crashes, the `DaemonSupervisor` — and with it a
  running `hostapd_s1g` / `wpa_supplicant_s1g` — is torn down too. An
  orphaned daemon would keep beaconing (or associating) with a config the
  restarted Server knows nothing about and never monitors. A fresh
  `Server` re-derives everything from `Probe` + `Settings` and starts its
  own daemon.

  `HaLow.Settings` is deliberately **not** a child here: it sits at the
  top level of `application.ex` so a crash in this subtree never closes
  its DETS file.

  Returns `:ignore` unless the `UniversalProxy.HaLow` env has
  `enabled: true` (config/target.exs) or `start_link/1` is given
  `enabled: true`. Other options go to `HaLow.Server`.
  """

  use Supervisor

  alias UniversalProxy.HaLow

  @daemon_supervisor HaLow.DaemonSupervisor

  @spec start_link(keyword()) :: Supervisor.on_start() | :ignore
  def start_link(opts \\ []) do
    {enabled?, opts} = Keyword.pop_lazy(opts, :enabled, &enabled?/0)

    if enabled? do
      Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @doc "Whether the subsystem is enabled for this build."
  @spec enabled?() :: boolean()
  def enabled? do
    :universal_proxy
    |> Application.get_env(UniversalProxy.HaLow, [])
    |> Keyword.get(:enabled, false)
  end

  @impl true
  def init(opts) do
    daemon_supervisor = Keyword.get(opts, :daemon_supervisor, @daemon_supervisor)

    server_opts =
      opts
      |> Keyword.delete(:name)
      |> Keyword.put(:daemon_supervisor, daemon_supervisor)

    children = [
      {DynamicSupervisor, name: daemon_supervisor, strategy: :one_for_one},
      {HaLow.Server, server_opts}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
