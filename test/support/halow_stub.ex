defmodule UniversalProxy.HaLowStub do
  @moduledoc """
  Stand-in for the `UniversalProxy.HaLow` façade in LiveView tests.

  `OverviewLive` resolves the façade through
  `Application.get_env(:universal_proxy, :halow_facade, …)`, so pointing
  that at this module lets a test choose the state and settings the page
  loads, observe `put_settings/1` calls and pick their replies. The host
  build never runs the HaLow subsystem, so without a stub the drawer has
  nothing to show.

  `state/0` and `settings/0` return the configured payload / redacted
  settings; a test pushes later state by broadcasting
  `{:halow_state, payload}` on the real topic, exactly as the server does.

  `put_settings/1` sends `{:halow_call, :put_settings, [params]}` to the
  owner pid and replies `Map.get(replies, :put_settings, :ok)`. On `:ok`
  the params are merged into the stub's settings (a passphrase becomes
  `passphrase_set?: true`), so the drawer reloads what a real save would
  give it.

      HaLowStub.install(self(), state: HaLowStub.payload_fixture(present?: true))
  """

  @doc """
  Point `OverviewLive` at this stub for the duration of the test.

  Options: `:state` (the payload, default `payload_fixture/1` with no overrides),
  `:settings` (redacted settings, default `settings_fixture/1`; `nil` for
  unavailable) and `:replies` (`%{put_settings: reply}`).
  """
  def install(owner, opts \\ []) do
    config = %{
      owner: owner,
      state: Keyword.get(opts, :state, payload_fixture()),
      settings: Keyword.get(opts, :settings, settings_fixture()),
      replies: Keyword.get(opts, :replies, %{})
    }

    previous = Application.get_env(:universal_proxy, :halow_facade)
    Application.put_env(:universal_proxy, :halow_stub, config)
    Application.put_env(:universal_proxy, :halow_facade, __MODULE__)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:universal_proxy, :halow_stub)

      case previous do
        nil -> Application.delete_env(:universal_proxy, :halow_facade)
        module -> Application.put_env(:universal_proxy, :halow_facade, module)
      end
    end)

    :ok
  end

  @doc "Replace the stub's configured replies mid-test."
  def put_replies(replies) do
    config = config()
    put_config(%{config | replies: Map.merge(config.replies, replies)})
  end

  @doc "A state payload (`UniversalProxy.HaLow.Server.default_payload/1` shape)."
  def payload_fixture(overrides \\ []) do
    Map.merge(
      %{
        supported?: true,
        present?: false,
        slot_sub: nil,
        ifname: nil,
        mac: nil,
        module: :unloaded,
        failsafe?: false,
        mode: :off,
        daemon: :stopped,
        regdom_flapping?: false,
        network: :none,
        ap: nil,
        client: nil,
        last_log: []
      },
      Map.new(overrides)
    )
  end

  @doc "Redacted settings (`UniversalProxy.HaLow.Settings.get/1` shape)."
  def settings_fixture(overrides \\ []) do
    overrides = Map.new(overrides)

    base = %{
      version: 1,
      mode: :off,
      country: "US",
      ap: %{
        ssid: nil,
        passphrase_set?: false,
        width_mhz: 8,
        channel: 28,
        primary_width_mhz: 2,
        primary_index: 0,
        hidden?: false,
        max_sta: 8,
        topology: :bridged
      },
      client: %{ssid: nil, passphrase_set?: false}
    }

    base
    |> Map.merge(Map.drop(overrides, [:ap, :client]))
    |> Map.update!(:ap, &Map.merge(&1, Map.get(overrides, :ap, %{})))
    |> Map.update!(:client, &Map.merge(&1, Map.get(overrides, :client, %{})))
  end

  # -- Façade surface --

  def supported?, do: config().state.supported?

  def state, do: config().state

  def topic, do: UniversalProxy.HaLow.Server.topic()

  def subscribe, do: Phoenix.PubSub.subscribe(UniversalProxy.PubSub, topic())

  def settings, do: config().settings

  def put_settings(params) when is_map(params) do
    config = config()
    send(config.owner, {:halow_call, :put_settings, [params]})
    reply = Map.get(config.replies, :put_settings, :ok)

    if reply == :ok and is_map(config.settings),
      do: put_config(%{config | settings: merge(config.settings, params)})

    reply
  end

  # -- Private --

  defp merge(settings, params) do
    Enum.reduce(params, settings, fn
      {section, fields}, acc when section in [:ap, :client] ->
        fields =
          case Map.pop(fields, :passphrase) do
            {nil, rest} -> rest
            {_pass, rest} -> Map.put(rest, :passphrase_set?, true)
          end

        Map.update!(acc, section, &Map.merge(&1, fields))

      {key, value}, acc ->
        Map.put(acc, key, value)
    end)
  end

  defp config, do: Application.fetch_env!(:universal_proxy, :halow_stub)

  defp put_config(config), do: Application.put_env(:universal_proxy, :halow_stub, config)
end
