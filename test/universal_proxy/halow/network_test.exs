defmodule UniversalProxy.HaLow.NetworkTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.{BridgeTechnology, FakeNet, Network}

  @mac "b8:27:eb:01:02:03"
  @dhcp %{method: :dhcp}
  @static %{
    type: VintageNetEthernet,
    ipv4: %{
      method: :static,
      address: {192, 168, 2, 50},
      prefix_length: 24,
      gateway: {192, 168, 2, 1}
    }
  }

  defp fake(props, opts \\ []) do
    agent = start_supervised!({FakeNet, Keyword.put(opts, :props, props)})
    {agent, FakeNet.opts(agent)}
  end

  defp persisted_keys(agent) do
    Agent.get(agent, fn s -> for {{:persisted, _} = k, _} <- s.props, do: k end)
  end

  describe "enable_bridge/1" do
    test "uplink disabled, then br0 with the uplink's ipv4 and MAC; nothing persisted" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      assert :ok = Network.enable_bridge(opts)

      assert FakeNet.calls(agent) == [
               {:configure, "eth0", %{type: VintageNetEthernet, ipv4: %{method: :disabled}},
                [persist: false]},
               {:configure, "br0",
                %{
                  type: BridgeTechnology,
                  ipv4: %{method: :dhcp},
                  halow_bridge: %{interfaces: ["eth0"], mac_address: @mac}
                }, [persist: false]}
             ]

      assert persisted_keys(agent) == []
    end

    test "a static persisted ipv4 carries over to br0" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac, @static))
      assert :ok = Network.enable_bridge(opts)

      assert [_, {:configure, "br0", %{ipv4: ipv4}, [persist: false]}] = FakeNet.calls(agent)
      assert ipv4 == @static.ipv4
      assert persisted_keys(agent) == [{:persisted, "eth0"}]
      assert FakeNet.get(agent, {:persisted, "eth0"}) == @static
    end

    test "a configured uplink mac_address is kept on the disabled uplink" do
      saved = Map.put(@static, :mac_address, "02:00:00:00:00:01")
      {agent, opts} = fake(FakeNet.ethernet("eth0", "02:00:00:00:00:01", saved))
      assert :ok = Network.enable_bridge(opts)

      assert [{:configure, "eth0", uplink, _}, _] = FakeNet.calls(agent)

      assert uplink == %{
               type: VintageNetEthernet,
               ipv4: %{method: :disabled},
               mac_address: "02:00:00:00:00:01"
             }
    end

    test "the uplink is chosen by type and carrier, not by name" do
      props =
        FakeNet.ethernet("end0", "aa:00:00:00:00:01")
        |> Map.put(["interface", "end0", "lower_up"], false)
        |> Map.merge(FakeNet.ethernet("eth1", "aa:00:00:00:00:02"))
        |> Map.merge(%{
          ["interface", "wlan0", "type"] => VintageNetWiFi,
          ["interface", "wlan0", "lower_up"] => true
        })

      {agent, opts} = fake(props)
      assert :ok = Network.enable_bridge(opts)

      assert [{:configure, "eth1", _, _}, {:configure, "br0", br, _}] = FakeNet.calls(agent)
      assert br.halow_bridge == %{interfaces: ["eth1"], mac_address: "aa:00:00:00:00:02"}
    end

    test "no Ethernet interface: {:error, :no_uplink}, no calls" do
      {agent, opts} = fake(%{["interface", "wlan0", "type"] => VintageNetWiFi})
      assert {:error, :no_uplink} = Network.enable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end

    test "unknown uplink MAC: {:error, :no_uplink_mac}" do
      {_agent, opts} = fake(FakeNet.ethernet("eth0", nil))
      assert {:error, :no_uplink_mac} = Network.enable_bridge(opts)
    end

    test "already bridged: no calls (idempotent)" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)

      # The uplink lost its carrier meanwhile: the bridge's own record wins.
      FakeNet.put(agent, ["interface", "eth0", "lower_up"], false)
      assert :ok = Network.enable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end

    test "a configure error stops the sequence" do
      {_agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      opts = Keyword.put(opts, :configure_fn, fn _, _, _ -> {:error, :nope} end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :nope} = Network.enable_bridge(opts)
      end)
    end

    test "br0 failing after the uplink was disabled restores the uplink" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      base = opts[:configure_fn]

      opts =
        Keyword.put(opts, :configure_fn, fn
          "br0", _config, _opts -> {:error, :addbr_failed}
          ifname, config, o -> base.(ifname, config, o)
        end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :addbr_failed} = Network.enable_bridge(opts)
      end)

      assert [
               {:configure, "eth0", %{ipv4: %{method: :disabled}}, _},
               {:configure, "eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}, _}
             ] = FakeNet.calls(agent)

      assert FakeNet.get(agent, ["interface", "eth0", "config"]).ipv4 == %{method: :dhcp}
    end

    test "br0 raising after the uplink was disabled restores the uplink too" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      base = opts[:configure_fn]

      opts =
        Keyword.put(opts, :configure_fn, fn
          "br0", _config, _opts -> raise ArgumentError, "bad"
          ifname, config, o -> base.(ifname, config, o)
        end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable} = Network.enable_bridge(opts)
      end)

      assert FakeNet.get(agent, ["interface", "eth0", "config"]).ipv4 == %{method: :dhcp}
    end

    test "an invalid bridge config is refused before the uplink is touched" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      opts = Keyword.put(opts, :valid_fn, fn "br0", %{type: BridgeTechnology} -> false end)
      assert {:error, :invalid_bridge_config} = Network.enable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end

    test "the uplink's DHCP hostname carries over to br0" do
      saved = %{type: VintageNetEthernet, ipv4: %{method: :dhcp}, hostname: "up-lab"}
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac, saved))
      assert :ok = Network.enable_bridge(opts)

      assert [{:configure, "eth0", uplink, _}, {:configure, "br0", br0, _}] =
               FakeNet.calls(agent)

      assert br0.hostname == "up-lab"
      refute Map.has_key?(uplink, :hostname)
    end
  end

  describe "settling" do
    # VintageNet's interface statem crashes on a configure while it is
    # :reconfiguring; the stored config is applied when it restarts.
    defp exits_once(agent, opts, ifname) do
      base = opts[:configure_fn]
      {:ok, count} = Agent.start_link(fn -> 0 end)

      Keyword.put(opts, :configure_fn, fn i, config, o ->
        if i == ifname and Agent.get_and_update(count, &{&1, &1 + 1}) == 0 do
          FakeNet.put(agent, ["interface", i, "config"], config)
          exit({:function_clause, :reconfiguring})
        else
          base.(i, config, o)
        end
      end)
    end

    defp fast(opts),
      do: Keyword.merge(opts, sleep_fn: &send(self(), {:slept, &1}), retry_delay_ms: 1)

    test "an uplink restore whose first configure exits is retried and succeeds" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)
      opts = agent |> exits_once(opts, "eth0") |> fast()

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = Network.disable_bridge(opts) end)

      assert [
               {:deconfigure, "br0", _},
               {:configure, "eth0", %{ipv4: %{method: :dhcp}}, _}
             ] = FakeNet.calls(agent)

      assert FakeNet.get(agent, ["interface", "eth0", "config"]).ipv4 == %{method: :dhcp}
      assert_received {:slept, 1}
    end

    test "an enable whose uplink configure exits is retried and succeeds" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      opts = agent |> exits_once(opts, "eth0") |> fast()

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = Network.enable_bridge(opts) end)
      assert FakeNet.get(agent, ["interface", "br0", "config"]).type == BridgeTechnology
    end

    test "a call waits for the interface to leave :reconfiguring" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      FakeNet.put(agent, ["interface", "eth0", "state"], :reconfiguring)
      test = self()

      opts =
        Keyword.merge(opts,
          settle_poll_ms: 10,
          sleep_fn: fn ms ->
            send(test, {:slept, ms})
            FakeNet.put(agent, ["interface", "eth0", "state"], :configured)
          end
        )

      assert :ok = Network.enable_bridge(opts)
      assert_received {:slept, 10}
    end

    test "the wait is bounded" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      FakeNet.put(agent, ["interface", "eth0", "state"], :reconfiguring)
      test = self()

      opts =
        Keyword.merge(opts,
          settle_poll_ms: 10,
          settle_timeout_ms: 30,
          sleep_fn: &send(test, {:slept, &1})
        )

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :uplink_busy} = Network.enable_bridge(opts)
      end)

      assert_received {:slept, 10}
    end

    test "a call that keeps exiting is :unavailable after the attempts" do
      {_agent, opts} = fake(FakeNet.ethernet("eth0", @mac))

      opts =
        opts
        |> Keyword.put(:configure_fn, fn _, _, _ -> exit(:down) end)
        |> fast()

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable} = Network.enable_bridge(opts)
      end)
    end
  end

  describe "sequencing against the modelled VintageNet state machine" do
    # FakeNet `model: true`: a configure during :reconfiguring exits like
    # VintageNet 0.13.14, and removing br0 re-runs each port's config
    # (present nil -> true) as early as possible.
    defp model(props \\ FakeNet.ethernet("eth0", @mac), extra \\ []) do
      agent = start_supervised!({FakeNet, [model: true, props: props] ++ extra})
      {agent, FakeNet.opts(agent)}
    end

    # Records, at each configure/deconfigure, the state the target and the
    # uplink were in when the call was made.
    defp observe(opts, agent) do
      test = self()
      configure = opts[:configure_fn]
      deconfigure = opts[:deconfigure_fn]

      seen = fn ifname ->
        send(
          test,
          {:call_at, ifname, FakeNet.get(agent, ["interface", ifname, "state"]),
           FakeNet.get(agent, ["interface", "eth0", "state"]),
           FakeNet.get(agent, {:master, "eth0"})}
        )
      end

      Keyword.merge(opts,
        configure_fn: fn i, c, o ->
          seen.(i)
          configure.(i, c, o)
        end,
        deconfigure_fn: fn i, o ->
          seen.(i)
          deconfigure.(i, o)
        end
      )
    end

    test "the model has the hazard: configuring a port right after removing br0 crashes it" do
      {agent, opts} = model()
      :ok = Network.enable_bridge(opts)
      FakeNet.settle(agent)

      assert :ok = opts[:deconfigure_fn].("br0", persist: false)

      assert {{:function_clause, _}, _} =
               catch_exit(
                 opts[:configure_fn].("eth0", %{type: VintageNetEthernet, ipv4: @dhcp}, [])
               )

      assert FakeNet.crashes(agent) == ["eth0"]
    end

    test "enable: br0 is created only once the uplink finished going IPv4-disabled" do
      {agent, opts} = model()
      assert :ok = Network.enable_bridge(observe(opts, agent))

      assert_received {:call_at, "eth0", :configured, :configured, nil}
      assert_received {:call_at, "br0", nil, :configured, nil}
      assert FakeNet.crashes(agent) == []
    end

    test "enable: an uplink still running its up commands is let finish first" do
      {agent, opts} = model(FakeNet.ethernet("eth0", @mac, @static))
      FakeNet.start_configuring(agent, "eth0")

      assert :ok = Network.enable_bridge(observe(opts, agent))
      assert_received {:call_at, "eth0", :configured, :configured, nil}
      assert FakeNet.crashes(agent) == []
    end

    test "enable: an uplink still restoring is let finish its up commands too" do
      {agent, opts} = model(FakeNet.ethernet("eth0", @mac, @static))
      FakeNet.start_reconfiguring(agent, "eth0")

      assert :ok = Network.enable_bridge(observe(opts, agent))
      assert_received {:call_at, "eth0", :configured, :configured, nil}
      assert FakeNet.crashes(agent) == []
    end

    test "enable: an uplink stuck configuring is an error, nothing touched" do
      {agent, opts} = model(FakeNet.ethernet("eth0", @mac, @static))
      FakeNet.put(agent, ["interface", "eth0", "state"], :configuring)
      opts = Keyword.put(opts, :settle_timeout_ms, 500)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :uplink_busy} = Network.enable_bridge(observe(opts, agent))
      end)

      refute_received {:call_at, _, _, _, _}
      assert FakeNet.get(agent, ["interface", "eth0", "config"]) == @static
    end

    test "disable: the uplink is touched only after it left br0 and re-settled" do
      {agent, opts} = model(FakeNet.ethernet("eth0", @mac, @static))
      :ok = Network.enable_bridge(opts)
      FakeNet.settle(agent)

      assert :ok = Network.disable_bridge(observe(opts, agent))

      assert_received {:call_at, "br0", :configured, :configured, "br0"}
      # Released (no master) and done re-running its config.
      assert_received {:call_at, "eth0", :configured, :configured, nil}
      assert FakeNet.crashes(agent) == []
      assert FakeNet.get(agent, ["interface", "eth0", "config"]) == @static

      # Unsubscribed, nothing left in the mailbox.
      refute_received {VintageNet, _, _, _, _}
      assert Agent.get(agent, & &1.subs) |> Map.values() |> List.flatten() == []
    end

    test "disable straight after enable waits for br0 to finish coming up first" do
      {agent, opts} = model()
      :ok = Network.enable_bridge(opts)

      assert :ok = Network.disable_bridge(observe(opts, agent))
      assert_received {:call_at, "br0", :configured, _, "br0"}
      assert FakeNet.crashes(agent) == []
    end

    test "disable during br0's up commands waits for its ports to join before finding them" do
      {agent, opts} = model(FakeNet.ethernet("eth0", @mac), late_ports: true)
      :ok = Network.enable_bridge(opts)
      assert FakeNet.get(agent, {:master, "eth0"}) == nil

      assert :ok = Network.disable_bridge(observe(opts, agent))
      assert_received {:call_at, "br0", :configured, _, "br0"}
      assert_received {:call_at, "eth0", :configured, :configured, nil}
      assert FakeNet.crashes(agent) == []
      assert FakeNet.get(agent, ["interface", "eth0", "config"]).ipv4 == @dhcp
    end

    test "a failed enable rolls back through the same release wait" do
      {agent, opts} = model()
      base = opts[:configure_fn]

      # br0's config is stored and the bridge comes up, but the call fails.
      opts =
        Keyword.put(opts, :configure_fn, fn
          "br0", config, o ->
            :ok = base.("br0", config, o)
            {:error, :boom}

          ifname, config, o ->
            base.(ifname, config, o)
        end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :boom} = Network.enable_bridge(observe(opts, agent))
      end)

      assert_received {:call_at, "br0", _, _, nil}
      assert_received {:call_at, "br0", :configured, :configured, "br0"}
      assert_received {:call_at, "eth0", :configured, :configured, nil}
      assert FakeNet.crashes(agent) == []
      assert FakeNet.get(agent, ["interface", "eth0", "config"]).ipv4 == @dhcp
      assert FakeNet.get(agent, ["interface", "br0", "type"]) == VintageNet.Technology.Null
    end

    test "repeated bridge on/off cycles never crash an interface" do
      {agent, opts} = model()

      for n <- 1..10 do
        assert :ok = Network.enable_bridge(opts)
        # Half the time the bridge is fully up before it goes.
        if rem(n, 2) == 0, do: FakeNet.settle(agent)
        assert :ok = Network.disable_bridge(opts)
      end

      FakeNet.settle(agent)
      assert FakeNet.crashes(agent) == []
      assert FakeNet.get(agent, ["interface", "eth0", "config"]).ipv4 == @dhcp
      assert FakeNet.get(agent, ["interface", "eth0", "state"]) == :configured
    end

    test "an uplink whose netdev vanished is configured only once it acted on that" do
      {agent, opts} = model()
      :ok = Network.enable_bridge(opts)
      FakeNet.settle(agent)
      :ok = Network.disable_bridge(opts)
      FakeNet.settle(agent)
      FakeNet.put(agent, ["interface", "eth0", "config"], Network.uplink_disabled(%{}))
      FakeNet.remove_netdev(agent, "eth0")

      assert :ok = Network.disable_bridge(observe(opts, agent))
      assert_received {:call_at, "eth0", :retrying, :retrying, nil}
      assert FakeNet.crashes(agent) == []
    end

    test "a port that never reports leaving the bridge is given up on, bounded" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)

      opts =
        Keyword.merge(opts,
          bridge_master_fn: fn "eth0" -> "br0" end,
          sleep_fn: fn _ -> :ok end,
          settle_poll_ms: 10,
          release_timeout_ms: 50
        )

      log =
        ExUnit.CaptureLog.capture_log(fn -> assert :ok = Network.disable_bridge(opts) end)

      assert log =~ "eth0 did not settle after leaving br0"

      assert [
               {:subscribe, ["interface", "eth0", "present"]},
               {:deconfigure, "br0", _},
               {:configure, "eth0", _, _}
             ] = FakeNet.calls(agent)
    end
  end

  describe "bridge_connected?/1" do
    test "dhcp: connection :lan or :internet with a leased IPv4 address" do
      {agent, opts} = fake(%{["interface", "br0", "config"] => %{ipv4: %{method: :dhcp}}})
      lease = [FakeNet.inet({192, 168, 2, 77})]
      refute Network.bridge_connected?(opts)
      FakeNet.put(agent, ["interface", "br0", "addresses"], lease)
      FakeNet.put(agent, ["interface", "br0", "connection"], :disconnected)
      refute Network.bridge_connected?(opts)
      FakeNet.put(agent, ["interface", "br0", "connection"], :lan)
      assert Network.bridge_connected?(opts)
      FakeNet.put(agent, ["interface", "br0", "connection"], :internet)
      assert Network.bridge_connected?(opts)
    end

    test "dhcp: carrier-only :lan without a lease is not connected" do
      {agent, opts} = fake(%{["interface", "br0", "config"] => %{ipv4: %{method: :dhcp}}})
      FakeNet.put(agent, ["interface", "br0", "connection"], :lan)
      refute Network.bridge_connected?(opts)

      FakeNet.put(agent, ["interface", "br0", "addresses"], [
        %{family: :inet6, address: {0xFE80, 0, 0, 0, 0, 0, 0, 1}, prefix_length: 64},
        FakeNet.inet({169, 254, 7, 7})
      ])

      refute Network.bridge_connected?(opts)
    end

    test "static: holding the configured address is enough" do
      {agent, opts} = fake(%{["interface", "br0", "config"] => @static})
      refute Network.bridge_connected?(opts)
      FakeNet.put(agent, ["interface", "br0", "connection"], :lan)
      refute Network.bridge_connected?(opts)

      FakeNet.put(agent, ["interface", "br0", "addresses"], [
        %{family: :inet, address: {192, 168, 2, 50}, prefix_length: 24}
      ])

      assert Network.bridge_connected?(opts)
    end

    test "IPv4 disabled has nothing to wait for" do
      {_agent, opts} = fake(%{["interface", "br0", "config"] => %{ipv4: %{method: :disabled}}})
      assert Network.bridge_connected?(opts)
    end
  end

  describe "disable_bridge/1" do
    test "deconfigures br0 then restores the uplink from its saved config" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac, @static))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)

      assert :ok = Network.disable_bridge(opts)

      assert FakeNet.calls(agent) == [
               {:deconfigure, "br0", [persist: false]},
               {:configure, "eth0", @static, [persist: false]}
             ]

      assert FakeNet.get(agent, ["interface", "eth0", "config"]) == @static
    end

    test "with no persisted config the uplink is restored to the app default, else DHCP" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)

      assert :ok = Network.disable_bridge(opts)

      assert [
               {:deconfigure, "br0", _},
               {:configure, "eth0", %{type: VintageNetEthernet, ipv4: %{method: :dhcp}}, _}
             ] = FakeNet.calls(agent)

      default = %{type: VintageNetEthernet, ipv4: %{method: :dhcp}, hostname: "x"}
      :ok = Network.enable_bridge(opts)
      FakeNet.clear(agent)
      opts = Keyword.put(opts, :default_config_fn, fn "eth0" -> default end)
      assert :ok = Network.disable_bridge(opts)
      assert [_, {:configure, "eth0", ^default, _}] = FakeNet.calls(agent)
    end

    test "nothing to undo: no calls" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      assert :ok = Network.disable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end

    test "an uplink stranded with ipv4 disabled (bridge already gone) is restored" do
      props =
        FakeNet.ethernet("eth0", @mac, @static)
        |> Map.put(["interface", "eth0", "config"], Network.uplink_disabled(@static))

      {agent, opts} = fake(props)
      assert :ok = Network.disable_bridge(opts)
      assert FakeNet.calls(agent) == [{:configure, "eth0", @static, [persist: false]}]
    end

    test "an uplink whose saved config is itself disabled is left alone" do
      disabled = %{type: VintageNetEthernet, ipv4: %{method: :disabled}}
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac, disabled))
      assert :ok = Network.disable_bridge(opts)
      assert FakeNet.calls(agent) == []
    end
  end

  test "bridge_present?/1 and subscribe_bridge/1" do
    {agent, opts} = fake(%{["interface", "br0", "present"] => true})
    assert Network.bridge_present?(opts)
    FakeNet.put(agent, ["interface", "br0", "present"], nil)
    refute Network.bridge_present?(opts)

    assert :ok = Network.subscribe_bridge(opts)

    assert FakeNet.calls(agent) == [
             {:subscribe, ["interface", "br0", "present"]},
             {:subscribe, ["interface", "br0", "connection"]},
             {:subscribe, ["interface", "br0", "addresses"]}
           ]
  end

  test "without VintageNet (host) everything is a harmless no-op" do
    assert {:error, :no_uplink} = Network.enable_bridge()
    assert :ok = Network.disable_bridge()
    refute Network.bridge_present?()
    assert :ok = Network.subscribe_bridge()
  end

  test "a raising seam degrades instead of crashing" do
    opts = [get_fn: fn _ -> raise "boom" end, match_fn: fn _ -> exit(:down) end]

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :no_uplink} = Network.enable_bridge(opts)
      assert :ok = Network.disable_bridge(opts)
    end)
  end

  describe "station" do
    alias UniversalProxy.HaLow.StationTechnology

    test "configure_station/3: typed as a station, IPv4 only, not persisted" do
      {agent, opts} = fake(%{})
      assert :ok = Network.configure_station("wlan1", :dhcp, opts)
      assert :ok = Network.configure_station("wlan1", :disabled, opts)

      assert FakeNet.calls(agent) == [
               {:configure, "wlan1", %{type: StationTechnology, ipv4: %{method: :dhcp}},
                [persist: false]},
               {:configure, "wlan1", %{type: StationTechnology, ipv4: %{method: :disabled}},
                [persist: false]}
             ]

      assert persisted_keys(agent) == []
    end

    test "deconfigure_station/2: only a station-typed interface" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      assert :ok = Network.deconfigure_station("eth0", opts)
      assert :ok = Network.deconfigure_station("wlan1", opts)
      assert FakeNet.calls(agent) == []

      :ok = Network.configure_station("wlan1", :dhcp, opts)
      FakeNet.clear(agent)
      assert :ok = Network.deconfigure_station("wlan1", opts)
      assert FakeNet.calls(agent) == [{:deconfigure, "wlan1", [persist: false]}]
    end

    test "deconfigure_station(:all) sweeps every station-typed interface" do
      {agent, opts} = fake(FakeNet.ethernet("eth0", @mac))
      :ok = Network.configure_station("wlan1", :dhcp, opts)
      :ok = Network.configure_station("wlan2", :disabled, opts)
      FakeNet.clear(agent)

      assert :ok = Network.deconfigure_station(:all, opts)

      assert Enum.sort(FakeNet.calls(agent)) == [
               {:deconfigure, "wlan1", [persist: false]},
               {:deconfigure, "wlan2", [persist: false]}
             ]

      FakeNet.clear(agent)
      assert :ok = Network.deconfigure_station(:all, opts)
      assert FakeNet.calls(agent) == []
    end

    test "a station is recognised by its stored config, even while typed Null" do
      {agent, opts} =
        fake(%{
          ["interface", "wlan1", "type"] => VintageNet.Technology.Null,
          ["interface", "wlan1", "config"] => %{type: StationTechnology, ipv4: %{method: :dhcp}}
        })

      assert :ok = Network.deconfigure_station("wlan1", opts)
      assert FakeNet.calls(agent) == [{:deconfigure, "wlan1", [persist: false]}]

      FakeNet.put(agent, ["interface", "wlan1", "config"], %{type: StationTechnology})
      FakeNet.clear(agent)
      assert :ok = Network.deconfigure_station(:all, opts)
      assert FakeNet.calls(agent) == [{:deconfigure, "wlan1", [persist: false]}]
    end

    test "deconfigure_station({:all_except, ifname}) keeps that one" do
      {agent, opts} = fake(%{})
      :ok = Network.configure_station("wlan1", :dhcp, opts)
      :ok = Network.configure_station("wlan2", :disabled, opts)
      FakeNet.clear(agent)

      assert :ok = Network.deconfigure_station({:all_except, "wlan1"}, opts)
      assert FakeNet.calls(agent) == [{:deconfigure, "wlan2", [persist: false]}]
    end

    test "a deconfigure returns only once the station finished its down commands" do
      agent = start_supervised!({FakeNet, model: true})
      opts = FakeNet.opts(agent)
      FakeNet.put(agent, ["interface", "wlan1", "present"], true)
      :ok = Network.configure_station("wlan1", :dhcp, opts)
      FakeNet.settle(agent)

      assert :ok = Network.deconfigure_station("wlan1", opts)
      assert FakeNet.get(agent, ["interface", "wlan1", "state"]) == :configured

      # A wait that fails is the deconfigure's error.
      :ok = Network.configure_station("wlan1", :dhcp, opts)
      FakeNet.settle(agent)
      opts = Keyword.put(opts, :wait_fn, fn "wlan1", _ -> {:error, :timeout} end)
      assert {:error, :timeout} = Network.deconfigure_station("wlan1", opts)
    end

    test "a method change waits for the previous configure's teardown" do
      agent = start_supervised!({FakeNet, model: true})
      opts = FakeNet.opts(agent)
      FakeNet.put(agent, ["interface", "wlan1", "present"], true)

      assert :ok = Network.configure_station("wlan1", :dhcp, opts)
      assert FakeNet.get(agent, ["interface", "wlan1", "state"]) == :reconfiguring
      assert :ok = Network.configure_station("wlan1", :disabled, opts)
      assert :ok = Network.deconfigure_station("wlan1", opts)

      assert FakeNet.crashes(agent) == []
    end

    test "a deconfigure after the netdev vanished waits for the station to act on it" do
      agent = start_supervised!({FakeNet, model: true})
      opts = FakeNet.opts(agent)
      FakeNet.put(agent, ["interface", "wlan1", "present"], true)
      :ok = Network.configure_station("wlan1", :dhcp, opts)
      FakeNet.settle(agent)
      assert FakeNet.get(agent, ["interface", "wlan1", "state"]) == :configured

      # Unplugged: the property is gone before the state machine reacts.
      FakeNet.remove_netdev(agent, "wlan1")
      test = self()
      deconfigure = opts[:deconfigure_fn]

      opts =
        Keyword.put(opts, :deconfigure_fn, fn i, o ->
          send(test, {:call_at, FakeNet.get(agent, ["interface", i, "state"])})
          deconfigure.(i, o)
        end)

      assert :ok = Network.deconfigure_station("wlan1", opts)
      assert_received {:call_at, :retrying}
      assert FakeNet.crashes(agent) == []
    end

    test "ipv4_address/2 and subscribe_addresses/1" do
      {agent, opts} =
        fake(%{["interface", "wlan1", "addresses"] => [%{family: :inet, address: {10, 1, 2, 3}}]})

      assert Network.ipv4_address("wlan1", opts) == "10.1.2.3"
      assert Network.ipv4_address("wlan9", opts) == nil
      assert :ok = Network.subscribe_addresses(opts)
      assert FakeNet.calls(agent) == [{:subscribe, ["interface", :_, "addresses"]}]
    end
  end
end
