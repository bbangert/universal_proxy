defmodule UniversalProxy.HaLow.FakeNet do
  @moduledoc false
  # A VintageNet stand-in for `UniversalProxy.HaLow.Network`'s seams: an
  # Agent of properties plus an ordered call log. `configure`/`deconfigure`
  # update the `config`/`type` properties the way VintageNet does, and a
  # bridge configure makes the bridge `present` unless `auto_present: false`
  # and `connection: :internet` unless `auto_connect: false`.
  #
  # Persisted configs live under `{:persisted, ifname}`; nothing the fakes
  # do writes there, so a test can assert nothing was persisted.

  use Agent

  def start_link(opts) do
    init = %{
      props: Keyword.get(opts, :props, %{}),
      calls: [],
      auto_present: Keyword.get(opts, :auto_present, true),
      auto_connect: Keyword.get(opts, :auto_connect, true),
      notify: Keyword.get(opts, :notify)
    }

    Agent.start_link(fn -> init end)
  end

  @doc "An Ethernet interface with carrier, MAC and (optionally) a persisted config."
  def ethernet(ifname, mac, persisted \\ nil) do
    base = %{
      ["interface", ifname, "type"] => VintageNetEthernet,
      ["interface", ifname, "lower_up"] => true,
      ["interface", ifname, "mac_address"] => mac,
      ["interface", ifname, "config"] =>
        persisted || %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}
    }

    if persisted, do: Map.put(base, {:persisted, ifname}, persisted), else: base
  end

  def opts(agent) do
    [
      get_fn: fn path -> Agent.get(agent, &Map.get(&1.props, path)) end,
      match_fn: fn ["interface", :_, prop] ->
        Agent.get(agent, fn s ->
          for {["interface", _, ^prop] = path, value} <- s.props, do: {path, value}
        end)
      end,
      configure_fn: fn ifname, config, opts -> configure(agent, ifname, config, opts) end,
      deconfigure_fn: fn ifname, opts ->
        configure(agent, ifname, %{type: VintageNet.Technology.Null}, opts, :deconfigure)
      end,
      load_persisted_fn: fn ifname ->
        Agent.get(agent, &Map.get(&1.props, {:persisted, ifname}))
      end,
      default_config_fn: fn _ifname -> nil end,
      subscribe_fn: fn path -> record(agent, {:subscribe, path}) end
    ]
  end

  def calls(agent), do: Agent.get(agent, & &1.calls)
  def clear(agent), do: Agent.update(agent, &%{&1 | calls: []})
  def get(agent, path), do: Agent.get(agent, &Map.get(&1.props, path))
  def put(agent, path, value), do: Agent.update(agent, &put_in(&1, [:props, path], value))
  def auto_present(agent, flag), do: Agent.update(agent, &%{&1 | auto_present: flag})
  def auto_connect(agent, flag), do: Agent.update(agent, &%{&1 | auto_connect: flag})

  defp configure(agent, ifname, config, opts, kind \\ :configure) do
    call =
      if kind == :configure, do: {:configure, ifname, config, opts}, else: {kind, ifname, opts}

    record(agent, call)

    Agent.update(agent, fn s ->
      props =
        s.props
        |> Map.put(["interface", ifname, "config"], config)
        |> Map.put(["interface", ifname, "type"], config.type)

      props =
        cond do
          config.type == UniversalProxy.HaLow.BridgeTechnology and s.auto_present ->
            props
            |> Map.put(["interface", ifname, "present"], true)
            |> Map.put(
              ["interface", ifname, "connection"],
              if(s.auto_connect, do: :internet, else: :disconnected)
            )

          ifname == "br0" and config.type == VintageNet.Technology.Null ->
            props
            |> Map.put(["interface", ifname, "present"], nil)
            |> Map.put(["interface", ifname, "connection"], nil)

          true ->
            props
        end

      %{s | props: props}
    end)

    :ok
  end

  defp record(agent, call) do
    notify = Agent.get_and_update(agent, fn s -> {s.notify, %{s | calls: s.calls ++ [call]}} end)
    if notify, do: notify.(call)
    :ok
  end
end
