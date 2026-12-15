# Reviewed argus findings: each is a validated false positive or deliberate
# design, with its reason. Checked by scripts/argus_baseline.exs (see its
# header for the workflow); prefer fixing a finding over adding it here.
[
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/application.ex",
    title: "Coupled children under one_for_one",
    at_label: "supervision tree defined here",
    detail:
      "UniversalProxy.ESPHome.Supervisor registers with UniversalProxy.ESPHome.ConfigStore when it starts, and UniversalProxy.ESPHome.ConfigStore hands it to code outside the program, which may keep it. Both are children of the one_for_one supervisor UniversalProxy.Application, which restarts either alone. When UniversalProxy.ESPHome.ConfigStore restarts, its init/1 starts it afresh without what UniversalProxy.ESPHome.Supervisor put there, and UniversalProxy.ESPHome.Supervisor, which is not restarted with it, never registers again. When UniversalProxy.ESPHome.Supervisor restarts, it registers a second time beside what its old process left.",
    reason:
      "False positive: ESPHome.ConfigStore.current/0 and device_config_opts/0 are reads of DETS-persisted config; ConfigStore keeps nothing about the caller and the 'handed on' call is Espex.DeviceConfig.detect_mac_address/0, a pure lookup. A ConfigStore restart loses no caller state."
  },
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/application.ex",
    title: "Coupled children under one_for_one",
    at_label: "supervision tree defined here",
    detail:
      "UniversalProxy.Storage.Server registers with UniversalProxy.Storage.Settings when it starts, and UniversalProxy.Storage.Settings keeps it in its state. Both are children of the one_for_one supervisor UniversalProxy.Application, which restarts either alone. When UniversalProxy.Storage.Settings restarts, its init/1 starts it afresh without what UniversalProxy.Storage.Server put there, and UniversalProxy.Storage.Server, which is not restarted with it, never registers again. When UniversalProxy.Storage.Server restarts, it registers a second time beside what its old process left.",
    reason:
      "False positive: Storage.Server only calls Storage.Settings' get/put API; Settings keeps no per-caller state (its data is the DETS table, which survives a Settings restart), so nothing needs re-registering."
  },
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/application.ex",
    title: "Coupled children under one_for_one",
    at_label: "supervision tree defined here",
    detail:
      "UniversalProxy.UART.History registers with UniversalProxy.ESPHome.ZWaveProxy when it starts, and UniversalProxy.ESPHome.ZWaveProxy keeps a monitor or link for it. Both are children of the one_for_one supervisor UniversalProxy.Application, which restarts either alone. When UniversalProxy.ESPHome.ZWaveProxy restarts, its init/1 starts it afresh without what UniversalProxy.UART.History put there, and UniversalProxy.UART.History, which is not restarted with it, never registers again. When UniversalProxy.UART.History restarts, it registers a second time beside what its old process left.",
    reason:
      "False positive: UART.History only queries ZWaveProxy.claimed_port/0 (a read; nothing is registered or monitored for History). The proxy's monitor at the flagged line is for its Espex subscriber, not History; after a proxy restart History learns the claim again from the uart:port_opened broadcast."
  },
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/application.ex",
    title: "Coupled children under one_for_one",
    at_label: "supervision tree defined here",
    detail:
      "UniversalProxy.UART.History registers with UniversalProxy.ESPHome.ZigbeeProxy when it starts, and UniversalProxy.ESPHome.ZigbeeProxy keeps a monitor or link for it. Both are children of the one_for_one supervisor UniversalProxy.Application, which restarts either alone. When UniversalProxy.ESPHome.ZigbeeProxy restarts, its init/1 starts it afresh without what UniversalProxy.UART.History put there, and UniversalProxy.UART.History, which is not restarted with it, never registers again. When UniversalProxy.UART.History restarts, it registers a second time beside what its old process left.",
    reason:
      "False positive: UART.History only queries ZigbeeProxy.claimed_port/0 (a read; nothing is registered or monitored for History). The proxy's monitor at the flagged line is for its Espex subscriber, not History; after a proxy restart History learns the claim again from the uart:port_opened broadcast."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/audio/input/capture.ex",
    title: "terminate/2 does unbounded work inside the shutdown timeout",
    at_label: "unbounded work inside the shutdown timeout",
    detail:
      "UniversalProxy.Audio.Input.Capture.force_kill/1 calls :os.cmd/1 — a port or OS operation — from UniversalProxy.Audio.Input.Capture's terminate/2. The module traps exits, so the callback is reached, but a GenServer child gets only its shutdown timeout (5000ms unless the child spec says otherwise) before the supervisor brutal-kills it. A call with no bound of its own can exceed that, and the cleanup is truncated at whatever point it had reached — often worse than not starting.",
    reason:
      "Deliberate and bounded: terminate/2 closes the arecord port and, only if it is still open, sends `kill -9` to the integer OS pid via :os.cmd; both return promptly, well inside the 5s shutdown."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/audio/input/server.ex",
    title: "Server terminates a process it still monitors",
    at_label: "the monitored process is terminated here",
    detail:
      "UniversalProxy.Audio.Input.Server monitors processes from its callbacks and also terminates them on purpose, without demonitoring first. The {:DOWN, ...} for a death this server caused is delivered like any other — into the clause written for crashes, which may restart, reconnect or log what was a deliberate stop.",
    reason:
      "False positive: the processes terminated here are orphans swept in init/1 from a previous incarnation; this incarnation never monitored them (it monitors only children it starts later)."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/audio/input/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.Audio.Input.Server.init/1 reaches DynamicSupervisor.terminate_child on a supervisor chosen at runtime. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.Audio.Input.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 sweeps orphans left by a previous incarnation under an earlier sibling DynamicSupervisor (already running under rest_for_one); terminating them before serving is the point, and they never call back into this server."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/audio/input/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.Audio.Input.Server.init/1 reaches DynamicSupervisor.which_children on a supervisor chosen at runtime. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.Audio.Input.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 sweeps orphans left by a previous incarnation under an earlier sibling DynamicSupervisor (already running under rest_for_one); terminating them before serving is the point, and they never call back into this server."
  },
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/audio/input/server.ex",
    title: "rest_for_one restarts the owner but not the processes it started",
    at_label: "processes started here outlive their owner's restart",
    detail:
      "UniversalProxy.Audio.Input.Server (position 2) starts processes under DynamicSupervisor (position 0) of UniversalProxy.Audio.Input.Supervisor, a rest_for_one supervisor (inferred: the call's target is a runtime value and DynamicSupervisor is the only earlier DynamicSupervisor under UniversalProxy.Audio.Input.Supervisor). When UniversalProxy.Audio.Input.Server crashes, the supervisor restarts it and every later child, but DynamicSupervisor started earlier and survives — with the processes the old UniversalProxy.Audio.Input.Server started still running inside it. The new UniversalProxy.Audio.Input.Server knows nothing of them and starts its own: duplicated work, or a stale process holding a resource the replacement expects to own.",
    reason:
      "Deliberate: the server's init/1 sweeps every child a previous incarnation left under the earlier DynamicSupervisor (which_children + terminate_child) before starting its own, so no orphan survives a server restart."
  },
  %{
    analysis: "mailbox",
    file: "lib/universal_proxy/audio/input/source.ex",
    title: "A message the server is sent reaches only its catch-all handle_info/2",
    at_label: "the message is sent here",
    detail:
      "UniversalProxy.Audio.Input.Source.notify/2 sends {:source_event, …} to UniversalProxy.Audio.Input.Source, whose handle_info/2 is where it lands: no clause names it, and the catch-all that takes it does nothing with it but log it or ignore it.",
    reason:
      "False positive: notify/2 sends {:source_event, key, event} to state.owner (Audio.Input.Server, which handles it), not to the Source itself."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/audio/input/source.ex",
    title: "Children started under another tree outlive their owner",
    at_label: "start_child onto a supervisor in another tree",
    detail:
      "UniversalProxy.Audio.Input.Source.stop_capture/1 starts children under UniversalProxy.TaskSupervisor, a supervisor UniversalProxy.Audio.Input.Source does not sit under. Their lifetime follows UniversalProxy.TaskSupervisor's tree, not UniversalProxy.Audio.Input.Source's: when UniversalProxy.Audio.Input.Source's tree shuts down they keep running — reconnecting, logging, calling into applications that have already stopped — and UniversalProxy.Audio.Input.Source's terminate/2 does not stop them.",
    reason:
      "Deliberate (CLAUDE.md idiom): fire-and-forget work goes through UniversalProxy.TaskSupervisor for crash visibility. The task is short and meant to complete even if the caller goes away: the task only stops the old arecord Capture via stop_capture_process/2 (GenServer.stop bounded at 2s; already-gone exits tolerated, a timeout logged and the Capture killed). Outliving the Source is intended: the Source has already handed the Capture off and moved on. On a tree shutdown the task is still safe: UniversalProxy.TaskSupervisor starts before Audio.Input.Supervisor in the application's child list, so it outlives the audio-input subtree while that stops. The Capture itself does not depend on the task then: the Source started it with start_link from its own callbacks, so the Source is the Capture's gen_server parent, and gen_server handles a parent {:EXIT, source, :shutdown} by running Capture.terminate/2 (port close + kill -9) even though Capture traps exits; that message never reaches Capture's catch-all handle_info/2."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/audio/input/source.ex",
    title: "Server terminates a process it still monitors",
    at_label: "the monitored process is terminated here",
    detail:
      "UniversalProxy.Audio.Input.Source monitors processes from its callbacks and also terminates them on purpose, without demonitoring first. The {:DOWN, ...} for a death this server caused is delivered like any other — into the clause written for crashes, which may restart, reconnect or log what was a deliberate stop.",
    reason:
      "False positive: the monitor at the flagged line is on the websocket (socket_monitor), demonitored with :flush in teardown_connection/2; the process terminated here is the linked Capture, which is not monitored."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/audio/player.ex",
    title: "terminate/2 does unbounded work inside the shutdown timeout",
    at_label: "unbounded work inside the shutdown timeout",
    detail:
      "UniversalProxy.Audio.Player.send_raw/2 calls :erlang.port_command/2 — a port or OS operation — from UniversalProxy.Audio.Player's terminate/2. The module traps exits, so the callback is reached, but a GenServer child gets only its shutdown timeout (5000ms unless the child spec says otherwise) before the supervisor brutal-kills it. A call with no bound of its own can exceed that, and the cleanup is truncated at whatever point it had reached — often worse than not starting.",
    reason:
      "Deliberate and bounded: terminate/2 sends one JSON shutdown line, waits at most @shutdown_grace_ms (500ms) for exit_status, then Port.close and a `kill -9` backstop via :os.cmd; all well inside the 5s shutdown."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/audio/server.ex",
    title: "Server terminates a process it still monitors",
    at_label: "the monitored process is terminated here",
    detail:
      "UniversalProxy.Audio.Server monitors processes from its callbacks and also terminates them on purpose, without demonitoring first. The {:DOWN, ...} for a death this server caused is delivered like any other — into the clause written for crashes, which may restart, reconnect or log what was a deliberate stop.",
    reason:
      "False positive: the processes terminated here are orphans swept in init/1 from a previous incarnation; this incarnation never monitored them (it monitors only children it starts later)."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/audio/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.Audio.Server.init/1 reaches DynamicSupervisor.terminate_child on a supervisor chosen at runtime. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.Audio.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 sweeps orphans left by a previous incarnation under an earlier sibling DynamicSupervisor (already running under rest_for_one); terminating them before serving is the point, and they never call back into this server."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/audio/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.Audio.Server.init/1 reaches DynamicSupervisor.which_children on a supervisor chosen at runtime. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.Audio.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 sweeps orphans left by a previous incarnation under an earlier sibling DynamicSupervisor (already running under rest_for_one); terminating them before serving is the point, and they never call back into this server."
  },
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/audio/server.ex",
    title: "rest_for_one restarts the owner but not the processes it started",
    at_label: "processes started here outlive their owner's restart",
    detail:
      "UniversalProxy.Audio.Server (position 3) starts processes under DynamicSupervisor (position 0) of UniversalProxy.Audio.Supervisor, a rest_for_one supervisor (inferred: the call's target is a runtime value and DynamicSupervisor is the only earlier DynamicSupervisor under UniversalProxy.Audio.Supervisor). When UniversalProxy.Audio.Server crashes, the supervisor restarts it and every later child, but DynamicSupervisor started earlier and survives — with the processes the old UniversalProxy.Audio.Server started still running inside it. The new UniversalProxy.Audio.Server knows nothing of them and starts its own: duplicated work, or a stale process holding a resource the replacement expects to own.",
    reason:
      "Deliberate: the server's init/1 sweeps every child a previous incarnation left under the earlier DynamicSupervisor (which_children + terminate_child) before starting its own, so no orphan survives a server restart."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/bluetooth/manager.ex",
    title: "Children started under another tree outlive their owner",
    at_label: "start_child onto a supervisor in another tree",
    detail:
      "UniversalProxy.Bluetooth.Manager.restart_esphome/0 starts children under UniversalProxy.TaskSupervisor, a supervisor UniversalProxy.Bluetooth.Manager does not sit under. Their lifetime follows UniversalProxy.TaskSupervisor's tree, not UniversalProxy.Bluetooth.Manager's: when UniversalProxy.Bluetooth.Manager's tree shuts down they keep running — reconnecting, logging, calling into applications that have already stopped — and UniversalProxy.Bluetooth.Manager's terminate/2 does not stop them.",
    reason:
      "Deliberate (CLAUDE.md idiom): fire-and-forget work goes through UniversalProxy.TaskSupervisor for crash visibility. The task is short and meant to complete even if the caller goes away: restarting the ESPHome supervisor after a settings change must still happen if the caller (a LiveView or the Bluetooth manager) exits."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/btd700/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.BTD700.Server.init/1 reaches DynamicSupervisor.start_child on a supervisor chosen at runtime. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.BTD700.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 starts a worker per device already present under the WorkerSupervisor, an earlier sibling that is already running. BTD700.DeviceWorker.init/1 only builds state and returns {:continue, :initialize}, deferring all device I/O to handle_continue/2, and never calls back into this server, so the synchronous start_child cannot deadlock or stall the boot."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/esphome/infrared/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.ESPHome.Infrared.Server.init/1 reaches DynamicSupervisor.start_child on UniversalProxy.ESPHome.Infrared.WorkerSupervisor. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.ESPHome.Infrared.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 starts a worker per device already present under the WorkerSupervisor, an earlier sibling that is already running. The IRDroid DeviceWorker.init/1 only builds state and returns {:continue, :initialize}, deferring all device I/O to handle_continue/2, and never calls back into this server, so the synchronous start_child cannot deadlock or stall the boot."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/fma120/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.FMA120.Server.init/1 reaches DynamicSupervisor.start_child on a supervisor chosen at runtime. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.FMA120.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 starts a worker per device already present under the WorkerSupervisor, an earlier sibling that is already running. FMA120.DeviceWorker.init/1 only builds state and returns {:continue, :initialize}, deferring all device I/O to handle_continue/2, and never calls back into this server, so the synchronous start_child cannot deadlock or stall the boot."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/storage/server.ex",
    title: "Server terminates a process it still monitors",
    at_label: "the monitored process is terminated here",
    detail:
      "UniversalProxy.Storage.Server monitors processes from its callbacks and also terminates them on purpose, without demonitoring first. The {:DOWN, ...} for a death this server caused is delivered like any other — into the clause written for crashes, which may restart, reconnect or log what was a deliberate stop.",
    reason:
      "False positive: stop_share/1 calls demonitor_share/1 (Process.demonitor(ref, [:flush])) before terminate_share_child/1 and the sweep; argus does not follow the helper."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/storage/server.ex",
    title: "Server terminates a process it still monitors",
    at_label: "the monitored process is terminated here",
    detail:
      "UniversalProxy.Storage.Server monitors processes from its callbacks and also terminates them on purpose, without demonitoring first. The {:DOWN, ...} for a death this server caused is delivered like any other — into the clause written for crashes, which may restart, reconnect or log what was a deliberate stop.",
    reason:
      "False positive: stop_share/1 calls demonitor_share/1 (Process.demonitor(ref, [:flush])) before terminate_share_child/1 and the sweep; argus does not follow the helper."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/uart/history.ex",
    title: "handle_continue races a later sibling",
    at_label: "the racing call originates here",
    detail:
      "UniversalProxy.UART.History sync-calls UniversalProxy.ESPHome.ZWaveProxy, a later sibling, from handle_continue under UniversalProxy.Application. The continue runs concurrently with the supervisor's start sequence, so whether UniversalProxy.ESPHome.ZWaveProxy is alive when the call lands is a boot-time race — it works on the fast machine and fails in CI.",
    reason:
      "Deliberate: History's boot-time ZWaveProxy.claimed_port/0 call is wrapped in catch :exit (returns nil when the proxy is not up yet); the proxy's uart:port_opened lifecycle broadcast (owner: :zwave_proxy) adds the claim when it opens the port."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/uart/history.ex",
    title: "handle_continue races a later sibling",
    at_label: "the racing call originates here",
    detail:
      "UniversalProxy.UART.History sync-calls UniversalProxy.ESPHome.ZigbeeProxy, a later sibling, from handle_continue under UniversalProxy.Application. The continue runs concurrently with the supervisor's start sequence, so whether UniversalProxy.ESPHome.ZigbeeProxy is alive when the call lands is a boot-time race — it works on the fast machine and fails in CI.",
    reason:
      "Deliberate: History's boot-time ZigbeeProxy.claimed_port/0 call is wrapped in catch :exit (returns nil when the proxy is not up yet); the proxy's uart:port_opened lifecycle broadcast (owner: :zigbee_proxy) adds the claim when it opens the port."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/uart/server.ex",
    title: "Server terminates a process it still monitors",
    at_label: "the monitored process is terminated here",
    detail:
      "UniversalProxy.UART.Server monitors processes from its callbacks and also terminates them on purpose, without demonitoring first. The {:DOWN, ...} for a death this server caused is delivered like any other — into the clause written for crashes, which may restart, reconnect or log what was a deliberate stop.",
    reason:
      "False positive: the processes terminated here are orphans swept in init/1 from a previous incarnation; this incarnation never monitored them (it monitors only children it starts later)."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/uart/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.UART.Server.init/1 reaches DynamicSupervisor.terminate_child on UniversalProxy.UART.PortSupervisor. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.UART.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 sweeps orphans left by a previous incarnation under an earlier sibling DynamicSupervisor (already running under rest_for_one); terminating them before serving is the point, and they never call back into this server."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/uart/server.ex",
    title: "init/1 makes a synchronous supervisor call",
    at_label: "this call blocks init until the supervisor answers",
    detail:
      "UniversalProxy.UART.Server.init/1 reaches DynamicSupervisor.which_children on UniversalProxy.UART.PortSupervisor. Every supervisor management call is a GenServer.call into the supervisor; start_child in particular does not return until the new child's init/1 has, so those inits now run inside this one, on the tree's startup path. A child that calls back into UniversalProxy.UART.Server, or into anything not yet started, deadlocks the boot; terminate_child waits for the whole shutdown of the child.",
    reason:
      "Deliberate: init/1 sweeps orphans left by a previous incarnation under an earlier sibling DynamicSupervisor (already running under rest_for_one); terminating them before serving is the point, and they never call back into this server."
  },
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/uart/server.ex",
    title: "rest_for_one restarts the owner but not the processes it started",
    at_label: "processes started here outlive their owner's restart",
    detail:
      "UniversalProxy.UART.Server (position 2) starts processes under DynamicSupervisor (position 0) of UniversalProxy.UART.Supervisor, a rest_for_one supervisor. When UniversalProxy.UART.Server crashes, the supervisor restarts it and every later child, but DynamicSupervisor started earlier and survives — with the processes the old UniversalProxy.UART.Server started still running inside it. The new UniversalProxy.UART.Server knows nothing of them and starts its own: duplicated work, or a stale process holding a resource the replacement expects to own.",
    reason:
      "Deliberate: the server's init/1 sweeps every child a previous incarnation left under the earlier DynamicSupervisor (which_children + terminate_child) before starting its own, so no orphan survives a server restart."
  },
  %{
    analysis: "mailbox",
    file: "lib/universal_proxy/tuya_mesh/resolver.ex",
    title: "Subscription made again each time a callback runs",
    at_label: "subscribes again on every run",
    detail:
      "UniversalProxy.TuyaMesh.Resolver.handle_info/2 runs again and again, and each run reaches an anonymous function in UniversalProxy.TuyaMesh.Resolver.subscribe_topics/1's subscription. A second subscription to a topic the process already holds is not a no-op: every later broadcast arrives once more, and nothing UniversalProxy.TuyaMesh.Resolver runs ever unsubscribes, so the copies accumulate for the life of the process.",
    reason:
      "False positive: subscribe_topics/1 subscribes only to topics missing from Registry.keys(pubsub, self()) (the comprehension filter), so a held topic is never subscribed twice; it re-subscribes only after a PubSub/Registry restart dropped the subscription. Covered by the supervisor test asserting exactly one Store.topic() key after a PubSub restart."
  },
  %{
    analysis: "mailbox",
    file: "lib/universal_proxy/esphome/entity_provider/mesh_sync.ex",
    title: "Subscription made again each time a callback runs",
    at_label: "subscribes again on every run",
    detail:
      "UniversalProxy.ESPHome.EntityProvider.handle_info/2 runs again and again, and each run reaches an anonymous function in UniversalProxy.ESPHome.EntityProvider.MeshSync.subscribe_topics/2's subscription. A second subscription to a topic the process already holds is not a no-op: every later broadcast arrives once more, and nothing UniversalProxy.ESPHome.EntityProvider runs ever unsubscribes, so the copies accumulate for the life of the process.",
    reason:
      "False positive (same pattern as the Resolver entry above): subscribe_topics/2 subscribes only to topics missing from Registry.keys(pubsub, self()) (the comprehension filter), so a held topic is never subscribed twice; it re-subscribes only after a PubSub/Registry restart dropped the subscription. Covered by entity_provider_mesh_test asserting each topic is held exactly once after a PubSub restart and repeated checks."
  },
  %{
    analysis: "mailbox",
    file: "lib/universal_proxy/tuya_mesh/commander.ex",
    title: "Subscription made again each time a callback runs",
    at_label: "subscribes again on every run",
    detail:
      "UniversalProxy.TuyaMesh.Commander.handle_info/2 runs again and again, and each run reaches an anonymous function in UniversalProxy.TuyaMesh.Commander.subscribe/1's subscription. A second subscription to a topic the process already holds is not a no-op: every later broadcast arrives once more, and nothing UniversalProxy.TuyaMesh.Commander runs ever unsubscribes, so the copies accumulate for the life of the process.",
    reason:
      "False positive (same pattern as the Resolver and MeshSync entries above): subscribe/1 subscribes only to topics missing from Registry.keys(pubsub, self()) (the comprehension filter), and :resubscribe is only scheduled after a failed attempt (PubSub down), so a held topic is never subscribed twice. Covered by commander_test asserting each topic is held exactly once after a late PubSub start and further retries."
  },
  %{
    analysis: "coupling",
    file: "lib/universal_proxy/milk_drop/supervisor.ex",
    title: "Coupled children under one_for_one",
    at_label: "supervision tree defined here",
    detail:
      "UniversalProxy.MilkDrop.Index registers with UniversalProxy.MilkDrop.Store when it starts, and UniversalProxy.MilkDrop.Store keeps a monitor or link for it. Both are children of the one_for_one supervisor UniversalProxy.MilkDrop.Supervisor, which restarts either alone. When UniversalProxy.MilkDrop.Store restarts, its init/1 starts it afresh without what UniversalProxy.MilkDrop.Index put there, and UniversalProxy.MilkDrop.Index, which is not restarted with it, never registers again. When UniversalProxy.MilkDrop.Index restarts, it registers a second time beside what its old process left.",
    reason:
      "False positive: Index only reads the Store (settings/1, selection/1, skipped/2) and subscribes to its PubSub topics; the Store's monitor is for the in-flight record's owner (mark_in_flight/5's caller, Display.MilkDrop), never Index. A Store restart loses nothing of Index's: every successful table open (start or retry) broadcasts {:milkdrop_store, :opened}, on which Index re-reads all Store state (index_test 're-reads the Store when its table opens'); a restarted Index subscribes and reads afresh, holding nothing in the Store."
  },
  %{
    analysis: "mailbox",
    file: "lib/universal_proxy/led_stream/backend/tuya_mesh.ex",
    title: "Entry dropped while its process stays monitored",
    at_label: "monitored here; the entry is dropped elsewhere",
    detail:
      "UniversalProxy.LedStream.Backend.TuyaMesh.restore/3 runs again and again: each run monitors a process and records it in UniversalProxy.LedStream.Backend.TuyaMesh. Another of UniversalProxy.LedStream.Backend.TuyaMesh's callbacks drops that record while the process may still be alive (a delete, an unsubscribe, a reset) and does not demonitor it. The monitor outlives the entry it stood for: when the same process registers again it is monitored again, and the old monitors pile up until it exits.",
    reason:
      "False positive: the back end is a stateless callback module run in the Hub's process; restore/3 returns its monitor on the Commander to the Hub, which keeps it in its restores map and demonitors it (with :flush) wherever that entry is dropped: on the answer, a cancel, a timeout, a rebuild, or the monitor's own DOWN. The record cancel_restore/2 drops is the Commander's reply_to, which never held the monitor. Restore ids are fresh per session (Session.take_id/1), so no entry is overwritten. hub_test 'no restore leaves its monitor behind' checks the Hub's monitors through answer, timeout and cancel."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/led_stream/receivers/manager.ex",
    title: "terminate/2 does work a supervisor shutdown will skip",
    at_label: "a supervisor shutdown skips this",
    detail:
      "UniversalProxy.LedStream.Receivers.Manager does not trap exits, so a GenServer shutdown from its supervisor kills it outright and terminate/2 never runs. UniversalProxy.LedStream.Receivers.Manager.note_crash/2 calls :atomics.add_get/3, which the effect model cannot classify — so this cannot say WHAT is skipped, only that terminate/2 does more than log and none of it will happen on the normal stop path. If that call releases a lease, closes a session or flushes a buffer, it is silently not happening in production.",
    reason:
      "False positive: terminate/2 only records a crash (crash?/1 is false for :normal, :shutdown and {:shutdown, _}) in the restart-budget ring the Receivers supervisor owns, to log the crash that spends that budget. On the shutdown path the finding says is skipped there is nothing to record; no lease, session or buffer is involved (the receivers end their own streams in their terminate/2, and they trap exits). Not trapping exits is deliberate: a PubSub registry restart must take the manager down through its subscription link (see the Manager moduledoc)."
  },
  %{
    analysis: "startup",
    file: "lib/universal_proxy/application.ex",
    title: "Child starts before its dependency",
    at_label: "supervision tree defined here",
    detail:
      "UniversalProxy.ESPHome.EntityProvider starts before UniversalProxy.LedStream.Store under UniversalProxy.Application, yet depends on it. During startup, UniversalProxy.ESPHome.EntityProvider can run while UniversalProxy.LedStream.Store is not yet alive — calls into it fail until the tree finishes booting.",
    reason:
      "Deliberate order: the LedStream subtree must start after ESPHome.Supervisor (its Hub needs the Commander up). The provider only reads and writes the LED stream receiver switch through LedStream.Store's catch :exit API inside its safe/2 wrapper, so a Store not yet alive (or down) reads as missing_state (HA: unavailable) and a write is refused and logged, never a crash; the provider reads it again on a backoff (1 s doubling to 30 s) until the Store answers. Covered by entity_provider_switch_test (Store not up yet at boot, Store down and back)."
  },
  %{
    analysis: "unread_parameter",
    file: "lib/universal_proxy/tuya_mesh/led_override.ex",
    title: "Parameter nothing reads",
    detail:
      "UniversalProxy.TuyaMesh.LedOverride.job_outcome/6 only hands its parameter 2 on, and nothing it reaches reads it: what its callers give it does nothing.",
    reason:
      "False positive: parameter 2 is `fx`, the effects accumulator threaded through every event/4 handler. job_outcome/6 returns it as `{t, fx}` and restore_done/5 -> maybe_answer/3 prepend `{:answer, reply_to, result}` to it; handle/3 reverses the returned list and returns it as the effects its caller executes (see the `{t, fx} = event(t, event, now, [])` pipeline). It is the function's output, not dead input."
  },
  %{
    analysis: "private_candidate",
    file: "lib/universal_proxy_web/router.ex",
    title: "Export only its module calls",
    detail:
      "Only templates or a macro's code in its module call UniversalProxyWeb.Router.put_content_security_policy/2.",
    reason:
      "Deliberately public: it is a function plug in the :browser pipeline, invoked from the code Phoenix.Router's pipeline macro generates (Plug.Builder). Made private, dialyzer reports it as an unused function (unused_fun) and fails the CI gate, so it stays a documented def."
  },
  %{
    analysis: "shutdown",
    file: "lib/universal_proxy/halow/server.ex",
    title: "Server terminates a process it still monitors",
    at_label: "the monitored process is terminated here",
    detail:
      "UniversalProxy.HaLow.Server monitors processes from its callbacks and also terminates them on purpose, without demonitoring first. The {:DOWN, ...} for a death this server caused is delivered like any other — into the clause written for crashes, which may restart, reconnect or log what was a deliberate stop.",
    reason:
      "False positive: the flagged terminate_child is sweep_daemons/1, which stops children this server lost track of (left by a previous incarnation or a half-failed start); none of them is monitored. The one monitored daemon is stopped in stop_daemon/1, which calls Process.demonitor(daemon_ref, [:flush]) before its terminate_child and before the sweep runs."
  },
  %{
    analysis: "mailbox",
    file: "lib/universal_proxy/halow/network.ex",
    title: "Task.yield on a linked task cannot see it crash",
    at_label: "linked task started here",
    detail:
      "UniversalProxy.HaLow.Network.wait_configured/3 starts a task with Task.async (or Task.Supervisor.async), which links it to the caller, and collects it with Task.yield. yield's {:exit, reason} result is documented for a crashed task, but the link delivers the crash to this process first: unless it traps exits, the branch handling a failed task never runs — the caller is already down.",
    reason:
      "Deliberate: the only caller is HaLow.Server's network job, a Task.Supervisor.async_nolink child under HaLow.TaskSupervisor that does not trap exits. The link is the point: when the Server kills a wedged job at :job_timeout_ms, the wait_until_configured task dies with it instead of lingering. The task body catches the :exit a dead VintageNet.Interface raises, and a timeout is handled by Task.yield || Task.shutdown(:brutal_kill); a crash beyond that takes the job down, which the Server already reports as {:error, {:crashed, reason}}."
  },
  %{
    analysis: "mailbox",
    file: "lib/universal_proxy/halow/network.ex",
    title: "Task.async in library code links to an unknown caller",
    at_label: "linked task started in library code",
    detail:
      "UniversalProxy.HaLow.Network.wait_configured/3 is a plain function, not a process callback, so the task it starts with Task.async is linked to whichever process called it. A caller that traps exits then receives the task's exit as an {:EXIT, pid, :normal} message that collecting the task (Task.await, Task.yield) never consumes, and a crashing task takes the caller down with it.",
    reason:
      "Deliberate: the only caller is HaLow.Server's network job, a Task.Supervisor.async_nolink child under HaLow.TaskSupervisor that does not trap exits. The link is the point: when the Server kills a wedged job at :job_timeout_ms, the wait_until_configured task dies with it instead of lingering. The task body catches the :exit a dead VintageNet.Interface raises, and a timeout is handled by Task.yield || Task.shutdown(:brutal_kill); a crash beyond that takes the job down, which the Server already reports as {:error, {:crashed, reason}}."
  }
]
