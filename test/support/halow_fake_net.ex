defmodule UniversalProxy.HaLow.FakeNet do
  @moduledoc false
  # A VintageNet stand-in for `UniversalProxy.HaLow.Network`'s seams: an
  # Agent of properties plus an ordered call log. `configure`/`deconfigure`
  # update the `config`/`type` properties the way VintageNet does, and a
  # bridge configure makes the bridge `present` unless `auto_present: false`
  # and `connection: :internet` (with an IPv4 address: the static one, or
  # `lease_address/0`) unless `auto_connect: false`.
  #
  # Persisted configs live under `{:persisted, ifname}`; nothing the fakes
  # do writes there, so a test can assert nothing was persisted.
  #
  # `model: true` adds VintageNet 0.13.14's interface state machine, played
  # adversarially:
  #
  #   * every interface with a `type` has a `state` (`:configured` at start)
  #     and, if Ethernet, `present: true`;
  #   * an accepted configure moves `:configured` → `:reconfiguring` →
  #     `:configuring` → `:configured`, one step per `sleep_fn`/`wait_fn`
  #     tick; `:reconfiguring` ends in `:retrying` instead for a
  #     presence-bound interface whose netdev is gone;
  #   * a configure arriving while `:reconfiguring` exits like the real
  #     `FunctionClauseError` (recorded in `crashes/1`; the config is stored
  #     first, as `VintageNet.configure/3` does);
  #   * removing the bridge (its teardown step) releases every port
  #     (`{:master, port}`): `present` goes `nil` (a `:configured` port
  #     starts `:reconfiguring`) then `true`, sent to subscribers. That
  #     teardown is assumed to finish as early as possible — before any
  #     later call is handled — so a call that only read a state can lose
  #     the race, as on hardware;
  #   * `remove_netdev/2` drops `present` at once but lets the interface
  #     react only at the next call or tick (an event still on its way);
  #   * `late_ports: true` adds a bridge's ports (`{:master, port}`) only
  #     when its up commands finish (`:configured`), as `brctl addif` in
  #     them does, instead of as soon as the config is accepted.

  use Agent

  @presence_bound [VintageNetEthernet, UniversalProxy.HaLow.StationTechnology]
  @bridge_tech UniversalProxy.HaLow.BridgeTechnology
  @null VintageNet.Technology.Null

  def start_link(opts) do
    model? = Keyword.get(opts, :model, false)
    props = Keyword.get(opts, :props, %{})

    init = %{
      props: if(model?, do: model_props(props), else: props),
      calls: [],
      auto_present: Keyword.get(opts, :auto_present, true),
      auto_connect: Keyword.get(opts, :auto_connect, true),
      notify: Keyword.get(opts, :notify),
      model?: model?,
      late_ports?: Keyword.get(opts, :late_ports, false),
      pending_ports: %{},
      steps: %{},
      teardown: MapSet.new(),
      events: [],
      subs: %{},
      crashes: []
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
    base = [
      get_fn: fn path -> Agent.get(agent, &Map.get(&1.props, path)) end,
      match_fn: fn ["interface", :_, prop] ->
        Agent.get(agent, fn s ->
          for {["interface", _, ^prop] = path, value} <- s.props, do: {path, value}
        end)
      end,
      configure_fn: fn ifname, config, opts -> configure(agent, ifname, config, opts) end,
      deconfigure_fn: fn ifname, opts ->
        configure(agent, ifname, %{type: @null}, opts, :deconfigure)
      end,
      load_persisted_fn: fn ifname ->
        Agent.get(agent, &Map.get(&1.props, {:persisted, ifname}))
      end,
      default_config_fn: fn _ifname -> nil end,
      subscribe_fn: fn path -> record(agent, {:subscribe, path}) end
    ]

    if Agent.get(agent, & &1.model?) do
      Keyword.merge(base,
        subscribe_fn: fn path -> subscribe(agent, path, self()) end,
        unsubscribe_fn: fn path -> unsubscribe(agent, path, self()) end,
        bridge_master_fn: fn ifname -> get(agent, {:master, ifname}) end,
        sleep_fn: fn _ms -> tick(agent) end,
        wait_fn: fn ifname, _timeout -> wait(agent, ifname) end
      )
    else
      base
    end
  end

  def calls(agent), do: Agent.get(agent, & &1.calls)
  def crashes(agent), do: Agent.get(agent, &Enum.reverse(&1.crashes))
  def clear(agent), do: Agent.update(agent, &%{&1 | calls: []})
  def get(agent, path), do: Agent.get(agent, &Map.get(&1.props, path))
  def put(agent, path, value), do: Agent.update(agent, &put_in(&1, [:props, path], value))
  def auto_present(agent, flag), do: Agent.update(agent, &%{&1 | auto_present: flag})
  def auto_connect(agent, flag), do: Agent.update(agent, &%{&1 | auto_connect: flag})

  @doc "Model: `ifname` is part-way through its up commands (`:configuring`)."
  def start_configuring(agent, ifname),
    do: Agent.update(agent, &put_steps(&1, ifname, :configuring, [:configured]))

  @doc "Model: `ifname` is running its down commands (`:reconfiguring`), its up commands next."
  def start_reconfiguring(agent, ifname),
    do: Agent.update(agent, &put_steps(&1, ifname, :reconfiguring, [:configuring, :configured]))

  @doc "Model: one unit of time — every in-flight interface steps, then queued events fire."
  def tick(agent) do
    Agent.get_and_update(agent, fn s ->
      s = Enum.reduce(Map.keys(s.steps), s, &step/2)
      fire(s)
    end)
    |> deliver()
  end

  @doc "Model: tick until `ifname` is `:configured` or `:retrying` (the `wait_until_configured` fence)."
  def wait(agent, ifname, ticks \\ 50) do
    cond do
      get(agent, ["interface", ifname, "state"]) in [:configured, :retrying] ->
        :ok

      ticks == 0 ->
        {:error, :timeout}

      true ->
        tick(agent)
        wait(agent, ifname, ticks - 1)
    end
  end

  @doc "Model: tick until nothing is in flight."
  def settle(agent, ticks \\ 50) do
    if ticks > 0 and Agent.get(agent, &(map_size(&1.steps) > 0 or &1.events != [])) do
      tick(agent)
      settle(agent, ticks - 1)
    else
      :ok
    end
  end

  @doc "Model: the netdev vanishes; the interface hears of it at the next call or tick."
  def remove_netdev(agent, ifname) do
    Agent.update(agent, fn s ->
      s = %{s | props: Map.delete(s.props, ["interface", ifname, "present"])}
      %{s | events: s.events ++ [{:react, ifname, nil}]}
    end)
  end

  defp configure(agent, ifname, config, opts, kind \\ :configure) do
    call =
      if kind == :configure, do: {:configure, ifname, config, opts}, else: {kind, ifname, opts}

    if Agent.get(agent, & &1.model?) do
      record(agent, call)
      model_configure(agent, ifname, config)
    else
      # Stored before it is recorded, so a test that saw the call reads
      # its properties.
      Agent.update(agent, &store(&1, ifname, config))
      record(agent, call)
    end
  end

  @doc "The IPv4 address a DHCP bridge gets when it auto-connects."
  def lease_address, do: {192, 168, 2, 77}

  @doc "A VintageNet `addresses` entry for an IPv4 address."
  def inet(address), do: %{family: :inet, address: address, prefix_length: 24}

  defp config_address(%{ipv4: %{method: :static, address: address}}) when is_tuple(address),
    do: address

  defp config_address(%{ipv4: %{method: :static, address: address}}) when is_binary(address) do
    {:ok, ip} = :inet.parse_address(String.to_charlist(address))
    ip
  end

  defp config_address(_config), do: lease_address()

  defp store(s, ifname, config) do
    props =
      s.props
      |> Map.put(["interface", ifname, "config"], config)
      |> Map.put(["interface", ifname, "type"], config.type)

    props =
      cond do
        config.type == @bridge_tech and s.auto_present ->
          props
          |> Map.put(["interface", ifname, "present"], true)
          |> Map.put(
            ["interface", ifname, "connection"],
            if(s.auto_connect, do: :internet, else: :disconnected)
          )
          |> Map.put(
            ["interface", ifname, "addresses"],
            if(s.auto_connect, do: [inet(config_address(config))], else: [])
          )

        ifname == "br0" and config.type == @null ->
          props
          |> Map.put(["interface", ifname, "present"], nil)
          |> Map.put(["interface", ifname, "connection"], nil)
          |> Map.put(["interface", ifname, "addresses"], nil)

        true ->
          props
      end

    %{s | props: props}
  end

  # -- Model --

  defp model_props(props) do
    for {["interface", ifname, "type"], type} <- props, reduce: props do
      acc ->
        acc = Map.put_new(acc, ["interface", ifname, "state"], :configured)

        if type in @presence_bound,
          do: Map.put_new(acc, ["interface", ifname, "present"], true),
          else: acc
    end
  end

  defp model_configure(agent, ifname, config) do
    result =
      Agent.get_and_update(agent, fn s ->
        # A teardown in flight is assumed to win the race against this call.
        s = Enum.reduce(MapSet.to_list(s.teardown), s, &step/2)
        {msgs, s} = fire(s)
        {result, s} = accept(s, ifname, config)
        {{msgs, result}, s}
      end)

    {msgs, result} = result
    deliver(msgs)

    case result do
      :ok ->
        :ok

      :crash ->
        exit(
          {{:function_clause, [{VintageNet.Interface, :handle_event, 4, []}]},
           {:gen_statem, :call, [ifname]}}
        )
    end
  end

  # VintageNet.configure/3 answers an unchanged config without a call.
  defp accept(s, ifname, config) do
    old = Map.get(s.props, ["interface", ifname, "config"])

    cond do
      old == config ->
        {:ok, s}

      Map.get(s.props, ["interface", ifname, "state"]) == :reconfiguring ->
        # Stored, then the call crashes the state machine; its restart
        # applies the stored config.
        s = store(s, ifname, config)
        s = %{s | crashes: [ifname | s.crashes]}
        {:crash, put_steps(s, ifname, :reconfiguring, [:configuring, :configured])}

      true ->
        s = store(s, ifname, config)
        state = Map.get(s.props, ["interface", ifname, "state"])

        s =
          if match?(%{type: @bridge_tech}, old) and state in [nil, :configured],
            do: %{s | teardown: MapSet.put(s.teardown, ifname)},
            else: s

        s =
          case config do
            %{type: @bridge_tech, halow_bridge: %{interfaces: ports}} when s.late_ports? ->
              %{s | pending_ports: Map.put(s.pending_ports, ifname, ports)}

            %{type: @bridge_tech, halow_bridge: %{interfaces: ports}} ->
              add_ports(s, ifname, ports)

            _ ->
              s
          end

        {:ok, start_config(s, ifname, state)}
    end
  end

  defp add_ports(s, ifname, ports),
    do: Enum.reduce(ports, s, &put_in(&2, [:props, {:master, &1}], ifname))

  defp start_config(s, ifname, state) when state in [nil, :configured],
    do: put_steps(s, ifname, :reconfiguring, [:configuring, :configured])

  defp start_config(s, ifname, _configuring_or_retrying),
    do: put_steps(s, ifname, :configuring, [:configured])

  defp put_steps(s, ifname, state, steps) do
    s = put_in(s, [:props, ["interface", ifname, "state"]], state)
    %{s | steps: Map.put(s.steps, ifname, steps)}
  end

  defp step(ifname, s) do
    case Map.get(s.steps, ifname) do
      nil ->
        s

      [next | rest] ->
        from = Map.get(s.props, ["interface", ifname, "state"])
        s = if from == :reconfiguring, do: teardown_done(s, ifname), else: s

        if from == :reconfiguring and absent?(s, ifname) do
          put_steps(s, ifname, :retrying, []) |> done(ifname)
        else
          s = put_in(s, [:props, ["interface", ifname, "state"]], next)
          s = if next == :configured, do: join_pending(s, ifname), else: s
          if rest == [], do: done(s, ifname), else: %{s | steps: Map.put(s.steps, ifname, rest)}
        end
    end
  end

  defp done(s, ifname), do: %{s | steps: Map.delete(s.steps, ifname)}

  defp join_pending(s, ifname) do
    {ports, pending} = Map.pop(s.pending_ports, ifname, [])
    add_ports(%{s | pending_ports: pending}, ifname, ports)
  end

  defp absent?(s, ifname) do
    Map.get(s.props, ["interface", ifname, "type"]) in @presence_bound and
      Map.get(s.props, ["interface", ifname, "present"]) != true
  end

  # The bridge's down commands ran `brctl delbr`: each port is released.
  defp teardown_done(s, ifname) do
    if MapSet.member?(s.teardown, ifname) do
      ports = for {{:master, port}, ^ifname} <- s.props, do: port
      props = Enum.reduce(ports, s.props, &Map.delete(&2, {:master, &1}))
      events = Enum.flat_map(ports, &[{:react, &1, nil}, {:react, &1, true}])
      %{s | props: props, teardown: MapSet.delete(s.teardown, ifname), events: s.events ++ events}
    else
      s
    end
  end

  # Applies queued presence events; returns the messages for subscribers.
  defp fire(s) do
    {msgs, s} =
      Enum.reduce(s.events, {[], %{s | events: []}}, fn {:react, ifname, present}, {msgs, s} ->
        path = ["interface", ifname, "present"]
        old = Map.get(s.props, path)
        props = if present, do: Map.put(s.props, path, present), else: Map.delete(s.props, path)
        s = react(%{s | props: props}, ifname, present)

        sent =
          for pid <- Map.get(s.subs, path, []), do: {pid, {VintageNet, path, old, present, %{}}}

        {msgs ++ sent, s}
      end)

    {msgs, s}
  end

  # VintageNet.Interface's handling of its own `present` going nil / true.
  defp react(s, ifname, nil) do
    case Map.get(s.props, ["interface", ifname, "state"]) do
      :configured -> put_steps(s, ifname, :reconfiguring, [:configuring, :configured])
      :configuring -> put_steps(s, ifname, :retrying, [])
      _ -> s
    end
  end

  defp react(s, ifname, true) do
    case Map.get(s.props, ["interface", ifname, "state"]) do
      :retrying -> put_steps(s, ifname, :configuring, [:configured])
      _ -> s
    end
  end

  defp deliver(msgs) do
    Enum.each(msgs, fn {pid, msg} -> send(pid, msg) end)
    :ok
  end

  defp subscribe(agent, path, pid) do
    Agent.update(agent, fn s ->
      %{s | subs: Map.update(s.subs, path, [pid], &[pid | &1])}
    end)
  end

  defp unsubscribe(agent, path, pid) do
    Agent.update(agent, fn s ->
      %{s | subs: Map.update(s.subs, path, [], &List.delete(&1, pid))}
    end)
  end

  defp record(agent, call) do
    notify = Agent.get_and_update(agent, fn s -> {s.notify, %{s | calls: s.calls ++ [call]}} end)
    if notify, do: notify.(call)
    :ok
  end
end
