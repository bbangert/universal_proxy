defmodule UniversalProxy.HaLow do
  @moduledoc """
  Public API boundary for the Wi-Fi HaLow (802.11ah) subsystem: a USB
  Morse Micro MM8108 adapter run as an access point or as a client.
  **LiveView and espex must call only this module.**

  ## Architecture

      HaLow                     # this module — public boundary
      HaLow.Settings            # DETS: mode, country, AP/client settings
                                # (top-level in application.ex)
      HaLow.Supervisor          # :one_for_all, :ignore unless enabled
        HaLow.DaemonSupervisor  # DynamicSupervisor, holds the daemon
        HaLow.TaskSupervisor    # the Server's modprobe/rmmod/iw jobs
        HaLow.Server            # convergence: module, netdev, daemon
      HaLow.{Probe,Kmod,Config,Channels,Hostapd,Supplicant,Daemon}
                                # pure/seamed helpers

  ## The `catch :exit` idiom (CLAUDE.md)

  Every function here that reaches a GenServer wraps the call in
  `catch :exit` and returns a default. That collapses two situations into
  one value: the subsystem is not running (not enabled on this target,
  crashed and not yet restarted), and the subsystem is running but wedged
  (a call timeout). A caller cannot tell them apart from `state/0` or
  `settings/0`. This is the deliberate tradeoff accepted for optional
  subsystems (benign UI degradation over crash cascades). The exception
  is `put_settings/1`, which follows `UniversalProxy.FMA120`'s
  `call_worker/2`: a timeout is `{:error, :timeout}` (the write may still
  land), anything else `{:error, :unavailable}`.
  """

  alias UniversalProxy.HaLow.{Server, Settings}

  @pubsub UniversalProxy.PubSub

  @doc """
  Whether this build runs the HaLow subsystem at all (config flag, no
  process call). Says nothing about whether an adapter is attached.
  """
  @spec supported?() :: boolean()
  def supported?, do: UniversalProxy.HaLow.Supervisor.enabled?()

  @doc """
  The subsystem state — the payload broadcast on `topic/0`. While the
  server is down or wedged: `present?: false`, `daemon: :stopped`, mode
  `:off`.
  """
  @spec state() :: Server.payload()
  def state do
    Server.get_state()
  catch
    :exit, _ -> Server.default_payload(supported?())
  end

  @doc "The PubSub topic state changes are broadcast on (`{:halow_state, payload}`)."
  @spec topic() :: String.t()
  def topic, do: Server.topic()

  @doc "Subscribe the caller to `topic/0`."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(@pubsub, topic())

  @doc """
  The settings with passphrases replaced by `passphrase_set?`; `nil`
  while the settings store is down or wedged.
  """
  @spec settings() :: Settings.redacted() | nil
  def settings do
    Settings.get()
  catch
    :exit, _ -> nil
  end

  @doc """
  Validate and persist a partial settings update (see
  `UniversalProxy.HaLow.Settings`). The server picks the change up and
  converges asynchronously; watch `topic/0`.

  `{:error, :timeout}` when the store did not answer in time (the write
  may still have happened), `{:error, :unavailable}` when it is not
  running.
  """
  @spec put_settings(map()) :: :ok | {:error, term()}
  def put_settings(params) when is_map(params) do
    Settings.put(params)
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end
end
