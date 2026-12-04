defmodule UniversalProxy.LedStream.GuardTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias UniversalProxy.LedStream.Guard

  setup do
    name = :"led_guard_subtree_#{System.unique_integer([:positive])}"

    root =
      start_supervised!(%{
        id: :root,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
        type: :supervisor
      })

    spec = %{
      id: name,
      start: {Agent, :start_link, [fn -> :ok end, [name: name]]},
      restart: :temporary
    }

    {:ok, _pid} = Supervisor.start_child(root, spec)
    %{name: name, root: root, spec: spec}
  end

  defp start_guard(ctx, opts) do
    defaults = [
      name: nil,
      watch: ctx.name,
      supervisor: ctx.root,
      child_spec: ctx.spec,
      min_backoff_ms: 20,
      max_backoff_ms: 80
    ]

    {:ok, guard} = Guard.start_link(Keyword.merge(defaults, opts))
    on_exit(fn -> if Process.alive?(guard), do: Process.exit(guard, :kill) end)
    guard
  end

  defp until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(5) && until(fun, tries - 1)
    end
  end

  defp kill(name) do
    pid = Process.whereis(name)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
    pid
  end

  test "nothing to watch where the subtree is off: ignored" do
    assert Guard.start_link(name: nil, watch: :no_such_subtree, enabled: false) == :ignore
  end

  # A Guard that crashed while the subtree waited out its backoff.
  test "a Guard started while the subtree is down starts it", ctx do
    kill(ctx.name)
    guard = start_guard(ctx, enabled: true)
    until(fn -> is_pid(Process.whereis(ctx.name)) end)

    # And watches it.
    kill(ctx.name)
    until(fn -> is_pid(Process.whereis(ctx.name)) end)
    assert Process.alive?(guard)
  end

  test "a subtree stopped with :shutdown is logged at info, and still restarted", ctx do
    start_guard(ctx, [])

    log =
      capture_log([level: :debug], fn ->
        old = Process.whereis(ctx.name)
        :ok = Supervisor.terminate_child(ctx.root, ctx.name)
        until(fn -> Process.whereis(ctx.name) not in [nil, old] end)
      end)

    # (Info is below the test log level: only its absence at error shows.)
    refute log =~ "[error] LedStream.Guard: the LED stream subtree stopped (:shutdown)"

    # Any other reason is an error.
    log =
      capture_log(fn ->
        old = kill(ctx.name)
        until(fn -> Process.whereis(ctx.name) not in [nil, old] end)
      end)

    assert log =~ "[error] LedStream.Guard: the LED stream subtree stopped (:killed)"
  end

  test "a subtree that gave up is started again under the supervisor, after a backoff", ctx do
    start_guard(ctx, min_backoff_ms: 1_000, max_backoff_ms: 2_000)
    old = kill(ctx.name)

    # Not at once: the backoff comes first.
    assert Process.whereis(ctx.name) == nil
    until(fn -> is_pid(Process.whereis(ctx.name)) end, 1_000)
    assert Process.whereis(ctx.name) != old
    assert [{_, pid, _, _}] = Supervisor.which_children(ctx.root)
    assert pid == Process.whereis(ctx.name)
  end

  test "the backoff doubles while restarts keep failing, up to the cap", ctx do
    guard = start_guard(ctx, stable_ms: 60_000)
    kill(ctx.name)
    until(fn -> is_pid(Process.whereis(ctx.name)) end)
    assert %{backoff_ms: 40} = :sys.get_state(guard)

    kill(ctx.name)
    until(fn -> is_pid(Process.whereis(ctx.name)) end)
    assert %{backoff_ms: 80} = :sys.get_state(guard)

    kill(ctx.name)
    until(fn -> is_pid(Process.whereis(ctx.name)) end)
    assert %{backoff_ms: 80} = :sys.get_state(guard)
  end

  test "a subtree that lived long enough starts again at the shortest backoff", ctx do
    guard = start_guard(ctx, stable_ms: 0)
    :sys.replace_state(guard, &%{&1 | backoff_ms: 80})
    kill(ctx.name)
    until(fn -> is_pid(Process.whereis(ctx.name)) end)
    assert %{backoff_ms: 40} = :sys.get_state(guard)
  end

  test "a start that fails is tried again", ctx do
    tries = :counters.new(1, [])
    flaky = %{ctx.spec | start: {__MODULE__, :flaky_start, [tries, ctx.spec.start, self()]}}

    guard = start_guard(ctx, child_spec: flaky)
    kill(ctx.name)
    assert_receive {:start_tried, 1}, 1_000
    assert_receive {:start_tried, 2}, 1_000
    until(fn -> is_pid(Process.whereis(ctx.name)) end)
    assert Process.alive?(guard)
  end

  # The child's start: fails once, then runs the real one (the
  # supervisor's child, like any other).
  @doc false
  def flaky_start(tries, {m, f, a}, test) do
    :counters.add(tries, 1, 1)
    n = :counters.get(tries, 1)
    send(test, {:start_tried, n})
    if n == 1, do: {:error, :not_yet}, else: apply(m, f, a)
  end

  test "a subtree someone else started meanwhile is watched, not started twice", ctx do
    guard = start_guard(ctx, min_backoff_ms: 200)
    kill(ctx.name)
    {:ok, pid} = Supervisor.start_child(ctx.root, ctx.spec)

    until(fn -> match?(%{watched: ref} when is_reference(ref), :sys.get_state(guard)) end)
    assert Process.whereis(ctx.name) == pid
    assert [{_, ^pid, _, _}] = Supervisor.which_children(ctx.root)

    kill(ctx.name)
    until(fn -> Process.whereis(ctx.name) not in [nil, pid] end)
  end

  test "a subtree that declines to start (:ignore) is not tried again", ctx do
    ignoring = %{ctx.spec | start: {__MODULE__, :ignore_start, [self()]}}
    guard = start_guard(ctx, child_spec: ignoring)
    kill(ctx.name)
    assert_receive :start_tried, 1_000
    # Past the longest backoff: no second try.
    refute_receive :start_tried, 200
    assert %{watched: nil} = :sys.get_state(guard)
  end

  test "a supervisor that isn't there yet is tried again until it is", ctx do
    root = :"led_guard_root_#{System.unique_integer([:positive])}"
    guard = start_guard(ctx, supervisor: root)
    kill(ctx.name)
    # Each failed start doubles the backoff, up to the cap.
    until(fn -> :sys.get_state(guard).backoff_ms == 80 end)

    start_supervised!(%{
      id: root,
      start: {Supervisor, :start_link, [[], [strategy: :one_for_one, name: root]]},
      type: :supervisor
    })

    until(fn -> is_pid(Process.whereis(ctx.name)) end)
    assert [{_, pid, _, _}] = Supervisor.which_children(root)
    assert pid == Process.whereis(ctx.name)
  end

  @doc false
  def ignore_start(test) do
    send(test, :start_tried)
    :ignore
  end
end
