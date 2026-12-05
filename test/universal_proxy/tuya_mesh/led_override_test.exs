defmodule UniversalProxy.TuyaMesh.LedOverrideTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Espex.Proto.LightCommandRequest, as: Req
  alias UniversalProxy.TuyaBeaconMesh.{Control, Dp}
  alias UniversalProxy.TuyaMesh.{Commands, LedOverride}

  @settings %{min_mireds: 154, max_mireds: 370, invert: false}
  @a "A"
  @b "B"
  @c "C"
  @white %{1 => true, 2 => 0, 3 => 500, 4 => 200}
  @colour %{1 => true, 2 => 1, 11 => <<120::16, 100, 100>>}
  # Time starts below zero: nothing may take 0 for "none".
  @t0 -10_000

  defp new, do: LedOverride.new(release_timeout_ms: 100, retry_ms: 50, max_retry_ms: 400)

  defp ev(t, event, now \\ @t0), do: LedOverride.handle(t, event, now)

  defp overlay(t, held, streaming \\ [], views \\ %{}, owner \\ :hub),
    do: ev(t, {:overlay, %{held: held, streaming: streaming, owner: owner}, views})

  defp cmd(t, macs, req, now \\ @t0, views \\ %{}, origin \\ :ha),
    do: ev(t, {:command, origin, macs, req, @settings, views}, now)

  defp bri(v), do: %Req{has_state: true, state: true, has_brightness: true, brightness: v}
  defp off, do: %Req{has_state: true, state: false}
  defp cb(v), do: %Req{has_color_brightness: true, color_brightness: v}

  defp sends(fx),
    do: for({:send, mac, a, seq, dps, _batches, _kind} <- fx, do: {mac, a, seq, dps})

  defp kinds(fx), do: for({:send, mac, _a, _seq, _dps, _batches, kind} <- fx, do: {mac, kind})

  defp frames_to(fx, mac),
    do:
      Enum.find_value(fx, fn
        {:send, ^mac, _, _, _, b, _kind} -> b
        _ -> nil
      end)

  defp send_to(fx, mac), do: Enum.find(sends(fx), &(elem(&1, 0) == mac))

  defp release_id(fx),
    do:
      Enum.find_value(fx, fn
        {:release, id, _} -> id
        _ -> nil
      end)

  # Every frame of the job accepted, then aired.
  defp ok(t, {mac, attempt, _seq, _dps} = sent, now \\ @t0) do
    {t, fx} = landed(t, sent, now)
    {t, aired} = ev(t, {:aired, mac, attempt}, now)
    {t, fx ++ aired}
  end

  # Every frame of the job accepted, none aired yet.
  defp landed(t, {mac, attempt, _seq, _dps}, now \\ @t0),
    do: ev(t, {:job, mac, attempt, :ok}, now)

  defp fail(t, {mac, attempt, _seq, _dps}, now \\ @t0),
    do: ev(t, {:job, mac, attempt, :failed}, now)

  describe "basics" do
    test "every send says what it carries: a restore, the base, a let-go or a command" do
      {t, _} = overlay(new(), [@a, @b, @c], [@a, @b, @c], %{@a => @white, @b => @white})
      {_t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      assert kinds(fx) == [{@a, :restore}]

      # The owner dies: its bulbs get their base here.
      {_t, fx} = ev(t, {:owner_down, :hub})
      assert Enum.sort(kinds(fx)) == [{@a, :own}, {@b, :own}, {@c, :own}]

      # A command that sets nothing (the effect "None") lets the bulb go;
      # one that sets something is a command.
      {t2, [{:release, id, [@a]}]} = cmd(t, [@a], %Req{})
      {_t, fx} = ev(t2, {:released, id, %{@a => @white}})
      assert kinds(fx) == [{@a, :let_go}]

      {t3, [{:release, id, [@b]}]} = cmd(t, [@b], off())
      {_t, fx} = ev(t3, {:released, id, %{@b => @white}})
      assert kinds(fx) == [{@b, :command}]
    end

    test "not let go: held or being asked, until the owner answers; streaming until then" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      assert LedOverride.not_let_go?(t, @a)
      refute LedOverride.not_let_go?(t, @b)

      {t, [{:release, id, [@a]}]} = cmd(t, [@a], bri(1.0))
      assert LedOverride.not_let_go?(t, @a)
      assert LedOverride.streaming?(t, @a)

      # Answered: let go (still owed its state), and no longer streamed.
      {t, _fx} = ev(t, {:released, id, %{@a => @white}})
      refute LedOverride.not_let_go?(t, @a)
      assert LedOverride.obligation?(t, @a)
      refute LedOverride.streaming?(t, @a)
    end

    test "a command for a bulb nobody streamed passes through" do
      {t, fx} = cmd(new(), [@a], bri(0.5))
      assert fx == [:pass]
      assert LedOverride.idle?(t)
    end

    test "a held bulb's command asks the owner, then goes out in full over its answer" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      assert LedOverride.owner_holds?(t, @a)
      {t, fx} = cmd(t, [@a], bri(1.0))
      assert [{:release, id, [@a]}] = fx
      refute LedOverride.owner_holds?(t, @a)
      assert LedOverride.obligation?(t, @a)

      {t, fx} = ev(t, {:released, id, %{@a => @white}})
      assert {@a, _, _, %{1 => true, 2 => 0, 3 => 1000, 4 => 200}} = s = send_to(fx, @a)

      # The owner reports it let go; the frames land: nothing more owed.
      {t, _} = overlay(t, [])
      {t, []} = ok(t, s)
      assert LedOverride.idle?(t)
      assert LedOverride.quiet?(t, @a, @t0 + 50)
      refute LedOverride.quiet?(t, @a, @t0 + 100)
    end

    test "the owner's restore answers once landed; a later report lets the bulb go" do
      {t, _} = overlay(new(), [@a, @b], [@a, @b])
      {t, _} = overlay(t, [@a, @b], [])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white, @b => nil}})
      [sa, sb] = sends(fx)
      assert {@b, _, _, %{}} = sb
      {t, []} = ok(t, sa)
      {t, fx} = ok(t, sb)
      assert fx == [{:answer, :r, :ok}]
      {t, []} = overlay(t, [])
      assert LedOverride.idle?(t)
    end

    test "a failed restore frame is reported to the owner, who still holds the bulb" do
      {t, _} = overlay(new(), [@a], [])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      {t, fx} = fail(t, send_to(fx, @a))
      assert fx == [{:answer, :r, {:error, {:failed, [@a]}}}]
      assert LedOverride.owner_holds?(t, @a)
    end

    test "a restore landed is restored? to that state only, until a frame of it is lost" do
      {t, _} = overlay(new(), [@a], [@a])
      refute LedOverride.restored?(t, @a, @white)
      {t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      {_mac, attempt, _, _} = sent = send_to(fx, @a)
      {t, _fx} = landed(t, sent)
      assert LedOverride.restored?(t, @a, @white)
      refute LedOverride.restored?(t, @a, @colour)

      # Another attempt's frame, or another bulb's: nothing.
      {t, []} = ev(t, {:lost, @a, attempt - 1})
      {t, []} = ev(t, {:lost, @b, attempt})
      assert LedOverride.restored?(t, @a, @white)

      # A held bulb: only its asker restores it again.
      {t, []} = ev(t, {:lost, @a, attempt})
      refute LedOverride.restored?(t, @a, @white)
      {_t, []} = ev(t, {:lost, @a, attempt})
    end

    test "a restore of a clean held bulb losing a frame while sending is not restored?" do
      {t, _} = overlay(new(), [@a], [@a])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      {t, _fx} = ok(t, send_to(fx, @a))
      assert LedOverride.restored?(t, @a, @white)

      {t, fx} = ev(t, {:restore, :r2, %{@a => @colour}})
      {_mac, attempt, _, _} = sent = send_to(fx, @a)
      {t, []} = ev(t, {:lost, @a, attempt})
      {t, [{:answer, :r2, {:error, {:failed, [@a]}}}]} = landed(t, sent)
      refute LedOverride.restored?(t, @a, @colour)
      refute LedOverride.restored?(t, @a, @white)
    end

    test "a restore of a clean held bulb that failed, or was cancelled, is not restored?" do
      {t, _} = overlay(new(), [@a], [@a])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      {t, _fx} = ok(t, send_to(fx, @a))

      # Refused before every frame went: nothing of it is known to have landed.
      {t, fx} = ev(t, {:restore, :r2, %{@a => @colour}})
      {_mac, attempt, _, _} = send_to(fx, @a)
      {t, [{:answer, :r2, {:error, {:failed, [@a]}}}]} = ev(t, {:job, @a, attempt, :failed})
      refute LedOverride.restored?(t, @a, @colour)
      refute LedOverride.restored?(t, @a, @white)

      {t, fx} = ev(t, {:restore, :r3, %{@a => @colour}})
      {t, _fx} = ok(t, send_to(fx, @a))
      assert LedOverride.restored?(t, @a, @colour)

      # Cancelled while it sends: the same.
      {t, fx} = ev(t, {:restore, :r4, %{@a => @white}})
      {_mac, attempt, _, _} = send_to(fx, @a)
      {t, [{:cancel, @a, ^attempt}]} = ev(t, {:cancel_restore, :r4})
      refute LedOverride.restored?(t, @a, @white)
      refute LedOverride.restored?(t, @a, @colour)
    end

    test "a restore landed and aired stays restored?; a later loss of it changes nothing" do
      {t, _} = overlay(new(), [@a], [@a])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      {_mac, attempt, _, _} = sent = send_to(fx, @a)
      {t, _fx} = landed(t, sent)
      {t, []} = ev(t, {:aired, @a, attempt})
      {t, []} = ev(t, {:lost, @a, attempt})
      assert LedOverride.restored?(t, @a, @white)
    end

    test "a frame lost while its job still sends fails the job, landed or not" do
      {t, _} = overlay(new(), [@a], [@a])
      {t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      {_mac, attempt, _, _} = sent = send_to(fx, @a)
      {t, []} = ev(t, {:lost, @a, attempt})
      {t, fx} = landed(t, sent)
      assert fx == [{:answer, :r, {:error, {:failed, [@a]}}}]
      refute LedOverride.restored?(t, @a, @white)

      # A free bulb's job with no asker is retried, not lost for good.
      {t, _} = overlay(t, [])
      {t, fx} = ev(t, {:restore, :r2, %{@a => @white}})
      {_mac, attempt, _, _} = sent = send_to(fx, @a)
      {t, []} = ev(t, {:lost, @a, attempt})
      {_t, fx} = landed(t, sent)
      assert {:answer, :r2, {:error, {:failed, [@a]}}} in fx
      assert [{@a, :own}] = kinds(fx)
    end

    test "a free bulb whose landed frames are lost gets them again, record and all" do
      {t, _} = overlay(new(), [@a], [@a])
      {t, fx} = overlay(t, [])
      assert [{@a, :own}] = kinds(fx)
      {_mac, attempt, _, dps} = sent = send_to(fx, @a)
      # Landed: the record stays until the frames aired.
      {t, []} = landed(t, sent)
      assert LedOverride.macs(t) == [@a]

      {t, fx} = ev(t, {:lost, @a, attempt})
      assert [{@a, :own}] = kinds(fx)
      assert {@a, again, _, ^dps} = send_to(fx, @a)
      assert again != attempt

      {t, []} = landed(t, send_to(fx, @a))
      {t, []} = ev(t, {:aired, @a, attempt})
      assert LedOverride.macs(t) == [@a]
      {t, []} = ev(t, {:aired, @a, again})
      assert LedOverride.idle?(t)
    end

    test "a landed frame lost under a newer command: the command carries the full state" do
      {t, _} = overlay(new(), [@a], [@a])
      {t, fx} = overlay(t, [])
      {_mac, attempt, _, _} = sent = send_to(fx, @a)
      {t, []} = landed(t, sent)
      {t, fx} = cmd(t, [@a], bri(0.5))
      assert [{@a, :command}] = kinds(fx)
      {t, []} = ev(t, {:lost, @a, attempt})
      {t, []} = landed(t, send_to(fx, @a))
      assert LedOverride.macs(t) == [@a]
    end

    test "an empty restore answers at once; a cancelled one never does" do
      {_t, fx} = ev(new(), {:restore, :r, %{}})
      assert fx == [{:answer, :r, :ok}]

      {t, fx} = ev(new(), {:restore, :r, %{@a => @white}})
      {_mac, attempt, _, _} = send_to(fx, @a)
      {t, fx} = ev(t, {:cancel_restore, :r})
      assert fx == [{:cancel, @a, attempt}]
      assert LedOverride.idle?(t)
    end

    test "the owner's death: held bulbs get their pre-stream state here" do
      {t, _} = overlay(new(), [@a, @b], [@a], %{@a => @white})
      {t, fx} = ev(t, {:owner_down, :hub})
      assert {@a, _, _, @white} = send_to(fx, @a)
      assert {@b, _, _, %{}} = send_to(fx, @b)
      refute LedOverride.streaming?(t, @a)
      assert LedOverride.obligation?(t, @a)

      # Another owner's death is not this one's.
      {_t2, []} = ev(new() |> overlay([@a]) |> elem(0), {:owner_down, :other})
    end

    test "a bulb leaving the mesh owes nothing; its restore counts as done" do
      {t, fx} = ev(new(), {:restore, :r, %{@a => @white}})
      {_mac, attempt, _, _} = send_to(fx, @a)
      {t, fx} = ev(t, {:left_mesh, @a})
      assert fx == [{:cancel, @a, attempt}, {:answer, :r, :ok}]
      assert LedOverride.idle?(t)
    end

    test "a snapshot returns what is owed and lifts the stale-restore barrier" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], bri(1.0))
      {t, fx} = ev(t, {:released, release_id(fx), %{}})
      {t, owed} = LedOverride.snapshot(t, [@a, @b])
      assert %{@a => %{3 => 1000}, @b => nil} = owed
      # The new stream took A after that command: its restore isn't stale.
      {t, _} = ok(t, send_to(fx, @a))
      {_t, fx} = ev(t, {:restore, :r, %{@a => @white}})
      assert send_to(fx, @a)
    end
  end

  # Copilot's review of the edge-triggered bookkeeping this replaced.
  describe "regressions" do
    test "1. order is by receipt: a group command behind one release never overrides a newer one" do
      {t, _} = overlay(new(), [@a, @b], [@a, @b], %{@a => @white, @b => @white})
      {t, fx} = cmd(t, [@a], bri(0.2))
      ra = release_id(fx)
      {t, fx} = cmd(t, [@a, @b], bri(0.9))
      rb = release_id(fx)
      assert [{:release, ^rb, [@b]}] = fx
      {t, []} = cmd(t, [@b], off())

      # B's release answers first, then A's.
      {t, fx} = ev(t, {:released, rb, %{@b => @white}})
      assert {@b, _, b_seq, %{1 => false}} = send_to(fx, @b)
      {_t, fx} = ev(t, {:released, ra, %{@a => @white}})
      assert [{@a, _, a_seq, %{1 => true, 3 => 900}}] = sends(fx)
      assert a_seq < b_seq
    end

    test "2. a late release answer never replaces a pending override with the older view" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], bri(1.0))
      id = release_id(fx)
      {t, fx} = ev(t, :tick, @t0 + 100)
      assert {@a, _, seq, %{3 => 1000} = dps} = first = send_to(fx, @a)
      {t, []} = fail(t, first, @t0 + 110)

      {t, fx} = ev(t, {:released, id, %{@a => @white}}, @t0 + 120)
      assert [{@a, _, ^seq, ^dps} = again] = sends(fx)
      assert LedOverride.obligation?(t, @a)
      {t, _} = ok(t, again, @t0 + 130)
      assert LedOverride.idle?(t)
    end

    test "3. a restore is stale after any HA command since the stream took the bulb" do
      take = fn t -> t |> LedOverride.snapshot([@a]) |> elem(0) end

      # Superseded before it completed: replaying it later is still stale.
      {t, _} = new() |> take.() |> overlay([@a], [@a], %{@a => @white})
      {t, fx} = ev(t, {:restore, :r1, %{@a => @white}})
      assert send_to(fx, @a)
      {t, fx} = cmd(t, [@a], off())
      assert {:answer, :r1, :ok} in fx
      {t, fx} = ev(t, {:released, release_id(fx), %{}})
      {t, _} = overlay(t, [])
      {t, _} = ok(t, send_to(fx, @a))
      assert LedOverride.idle?(t)
      assert {_t, [{:answer, :r2, :ok}]} = ev(t, {:restore, :r2, %{@a => @white}})

      # No restore at all before the command.
      {t, _} = new() |> take.() |> overlay([@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], off())
      {t, fx} = ev(t, {:released, release_id(fx), %{@a => @white}})
      {t, _} = ok(t, send_to(fx, @a))
      {t, _} = overlay(t, [])
      assert {_t, [{:answer, :r, :ok}]} = ev(t, {:restore, :r, %{@a => @white}})
    end

    # A snapshot left by a stream before this state began (boot recovery,
    # a restarted Commander): every command since is newer than it.
    test "a restore of a bulb no stream took here is stale after any command here" do
      {t, [:pass]} = cmd(new(), [@a], off())
      assert {_t, [{:answer, :r, :ok}]} = ev(t, {:restore, :r, %{@a => @white}})

      # Held again by the recovering owner: taken back for HA.
      {t, [:pass]} = cmd(new(), [@a], off())
      assert {_t, [{:release, _id, [@a]}]} = overlay(t, [@a], [], %{@a => @white})

      # Never commanded: restored.
      {_t, fx} = ev(new(), {:restore, :r, %{@a => @white}})
      assert send_to(fx, @a)
    end

    test "4. a timed-out release whose send failed stays owed while the owner still reports it" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, _} = cmd(t, [@a], off())
      {t, fx} = ev(t, :tick, @t0 + 100)
      {t, _} = fail(t, send_to(fx, @a), @t0 + 100)
      {t, _} = overlay(t, [@a], [@a])
      assert LedOverride.obligation?(t, @a)
      {_t, fx} = ev(t, :tick, @t0 + 150)
      assert {@a, _, _, %{1 => false}} = send_to(fx, @a)
    end

    test "5. sent before the owner stopped: re-sent when it stops, even before its late answer" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], off())
      id = release_id(fx)
      {t, fx} = ev(t, :tick, @t0 + 100)
      landed = send_to(fx, @a)
      # Accepted while music frames may still have landed after it.
      {t, []} = ok(t, landed, @t0 + 110)
      assert LedOverride.obligation?(t, @a)

      {t, fx} = overlay(t, [])
      assert [{@a, _, seq, dps} = again] = sends(fx)
      assert {_, _, ^seq, ^dps} = landed
      {t, _} = ok(t, again)
      assert LedOverride.idle?(t)
      assert {_t, []} = ev(t, {:released, id, %{@a => @white}})
    end

    test "6. a retried colour-brightness override keeps its components" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @colour})
      {t, fx} = cmd(t, [@a], cb(0.5))
      {t, fx} = ev(t, {:released, release_id(fx), %{@a => @colour}})

      assert {@a, _, seq,
              %{11 => <<120::16, 100, 50>>, color_brightness: 0.5, brightness: 1.0} = dps} =
               first = send_to(fx, @a)

      {t, []} = fail(t, first, @t0 + 10)
      {t, fx} = ev(t, :tick, @t0 + 60)
      assert [{@a, _, ^seq, ^dps}] = sends(fx)

      # The same command again doesn't dim it further.
      {_t, fx} = cmd(t, [@a], cb(0.5), @t0 + 70)
      assert {@a, _, _, %{11 => <<120::16, 100, 50>>}} = send_to(fx, @a)
    end

    test "7. a group whose release timed out, or whose owner died, owes every member" do
      {t, _} = overlay(new(), [@a, @b], [@a, @b], %{@a => @white, @b => @colour})
      {t, _} = cmd(t, [@a, @b, @c], off(), @t0, %{@c => @white})
      {t, fx} = ev(t, :tick, @t0 + 100)
      assert Enum.map(sends(fx), &elem(&1, 0)) == [@a, @b]
      t = Enum.reduce(sends(fx), t, &(fail(&2, &1, @t0 + 100) |> elem(0)))
      assert Enum.all?([@a, @b, @c], &LedOverride.obligation?(t, &1))

      {t, _} = overlay(new(), [@a, @b], [@a, @b])
      {t, _} = ev(t, {:owner_down, :hub})
      {t, fx} = cmd(t, [@a, @b], off())
      assert Enum.map(sends(fx), &elem(&1, 0)) == [@a, @b]
      t = Enum.reduce(sends(fx), t, &(fail(&2, &1) |> elem(0)))
      assert LedOverride.obligation?(t, @a) and LedOverride.obligation?(t, @b)
    end

    test "8. a member whose frames didn't all go out (cut, failed, expired) stays owed" do
      # Every override is a bulb job: a member's outcome is its own.
      {t, _} = overlay(new(), [@a, @b], [@a, @b])
      {t, fx} = cmd(t, [@a, @b], off())
      {t, fx} = ev(t, {:released, release_id(fx), %{}})
      {t, _} = overlay(t, [])
      {t, _} = ok(t, send_to(fx, @a))
      {t, _} = fail(t, send_to(fx, @b), @t0 + 5)
      refute LedOverride.obligation?(t, @a)
      assert LedOverride.obligation?(t, @b)
      assert LedOverride.next_deadline(t) == @t0 + 55
    end
  end

  # Copilot's second review.
  describe "regressions (second review)" do
    test "1. what HA asked for goes out even when the full state can't carry it" do
      dim = %Req{has_brightness: true, brightness: 0.5}

      # Nothing known of A, and the owner's answer knows nothing either.
      {t, _} = overlay(new(), [@a], [@a])
      {t, fx} = cmd(t, [@a], dim)
      {t0, fx} = ev(t, {:released, release_id(fx), %{}})
      assert frames_to(fx, @a) == [[mode: :white, brightness: 500]]

      # Accepted, then a frame of it never aired: it all goes again.
      {_mac, attempt, _, _} = sent = send_to(fx, @a)
      {t, []} = landed(t0, sent)
      {_t, fx} = ev(t, {:lost, @a, attempt})
      assert frames_to(fx, @a) == [[mode: :white, brightness: 500]]

      # Lost under a newer command: the newer one carries it too.
      {t, []} = landed(t0, sent)
      temp = %Req{has_color_temperature: true, color_temperature: 300.0}
      {t, tfx} = cmd(t, [@a], temp)
      [[mode: :white, temp: t_dp]] = frames_to(tfx, @a)
      {_t, fx} = ev(t, {:lost, @a, attempt})
      assert frames_to(fx, @a) == [[mode: :white, brightness: 500, temp: t_dp]]

      # Lost after a newer command landed too: both go again.
      {t, []} = landed(t, send_to(tfx, @a))
      {_t, fx} = ev(t, {:lost, @a, attempt})
      assert frames_to(fx, @a) == [[mode: :white, brightness: 500, temp: t_dp]]

      # Each landed state is let go only once all of them aired.
      {t, []} = ev(t, {:aired, @a, attempt})
      assert LedOverride.macs(t) == [@a]
      {t, []} = ev(t, {:aired, @a, elem(send_to(tfx, @a), 1)})
      assert LedOverride.idle?(t)

      # A colour one in colour mode with the on/off unknown.
      {t, _} = overlay(new(), [@a], [@a], %{@a => %{2 => 1, 11 => <<120::16, 100, 100>>}})
      {t, fx} = cmd(t, [@a], cb(0.5))
      {_t, fx} = ev(t, {:released, release_id(fx), %{}})
      assert frames_to(fx, @a) == [[mode: :colour, colour: {120, 100, 50}]]

      # An off since drops what came before it; a state known in full
      # carries everything itself.
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = cmd(t, [@a], dim)
      {t, []} = cmd(t, [@a], off())
      {_t, fx} = ev(t, {:released, release_id(fx), %{}})
      assert frames_to(fx, @a) == [[mode: :white, on: false]]
    end

    test "2. a queued command revoked with its light is never sent; the bulb is restored" do
      group = {{:group, 1}, 7}
      {t, _} = overlay(new(), [@a, @b], [@a, @b], %{@a => @white, @b => @white})
      {t, fx} = cmd(t, [@a, @b], off(), @t0, %{}, group)
      id = release_id(fx)
      {t, []} = cmd(t, [@b], bri(0.2))
      assert LedOverride.origins(t) == [group, :ha]

      # A left the group; then the group is deleted.
      {t, []} = ev(t, {:revoke, group, [@a]})
      assert LedOverride.origins(t) == [group, :ha]
      {t, []} = ev(t, {:revoke, group, :all})
      assert LedOverride.origins(t) == [:ha]

      {_t, fx} = ev(t, {:released, id, %{}})
      # A: its pre-stream state; B: only the command left.
      assert {@a, _, _, @white} = send_to(fx, @a)
      assert {@b, _, _, %{1 => true, 3 => 200}} = send_to(fx, @b)
    end

    test "4. asked again and again under one id: the outstanding releases stay bounded" do
      {t, _} = overlay(new(), [@a, @b], [@a, @b])
      {t, fx} = cmd(t, [@a, @b], off())
      id = release_id(fx)

      t =
        Enum.reduce(1..50, t, fn i, t ->
          {t, fx} = ev(t, :tick, @t0 + i * 1_000)
          for {:release, again, _macs} <- fx, do: assert(again == id)
          t
        end)

      assert map_size(t.releases) == 1
      # The late answer to it still counts.
      {t, fx} = ev(t, {:released, id, %{}}, @t0 + 60_000)
      refute LedOverride.owner_holds?(t, @a)
      assert send_to(fx, @a) && send_to(fx, @b)
      assert t.releases == %{}
    end
  end

  # Copilot's third review.
  describe "regressions (third review)" do
    test "3. holding a bulb again cancels its automatic restore's job" do
      {t, _} = overlay(new(), [@a], [@a], %{@a => @white})
      {t, fx} = overlay(t, [])
      assert {@a, attempt, _, @white} = send_to(fx, @a)
      {_t, fx} = overlay(t, [@a], [@a])
      assert {:cancel, @a, attempt} in fx
    end
  end

  # ── Model-based property ─────────────────────────────────────────────
  #
  # A simulated Hub (its messages to the Commander in one FIFO, delivered
  # whenever the sequence says), a radio (each bulb's latest job lands or
  # fails when the sequence says; music frames overwrite a bulb while the
  # Hub streams it) and Home Assistant commands, against these
  # invariants after every step:
  #
  #   I1 a bulb the stream touched since its last landed non-music state is
  #      held by the owner or has an obligation;
  #   I2 a restore never lands after an HA command received since its
  #      stream took the bulb; the final state is the latest command's;
  #   I3 a bulb's sends never go back to an older state, and a retry of a
  #      state sends the same DPs;
  #   I4 with every send succeeding and only time passing, everything
  #      completes and the state empties;
  #   I5 every frame of every send encodes within 16 bytes;
  #   I6 a command's job carries what it explicitly set, whatever the
  #      base state knows (bases start unknown, partial or full);
  #   I7 nothing grows with the events or time: every map in the state
  #      is bounded by the bulbs (queued commands only wait out the
  #      first release timeout);
  #   I8 the driver's job table never diverges from the state: the jobs
  #      it holds (they can wait any time to air) are exactly the
  #      bulbs' attempts, so a job forgotten here can't air later;
  #   I9 a status report made while the bulb shows music mode never
  #      reaches its view, however late a status repeats it (Lights
  #      keeps each DP's latest value and time) and whatever the view
  #      knows (it may be dropped and built again);
  #  I10 every send says what it carries (`:restore`, `:own`, `:let_go`
  #      or `:command`), so only restores are ever shared.
  #
  # The bulbs' physical DPs (`phys`) are what the frames that landed set;
  # what this module is told of them (`view`) may know less. Lifecycle
  # events: group 1 deleted (and re-created under a new id), a member
  # leaving or joining it, a bulb leaving the inventory for good, the
  # Store down (sends fail: nothing is dropped) and back.

  @macs [@a, @b, @c]
  @group [@a, @b]
  @default %{1 => true, 2 => 0, 3 => 300, 4 => 500}

  def run_model(events, impl \\ LedOverride, bases \\ %{}) do
    view = Map.new(@macs, &{&1, Map.get(bases, &1, @default)})

    world = %{
      impl: impl,
      t: impl.new(release_timeout_ms: 100, retry_ms: 50, max_retry_ms: 400),
      now: @t0,
      hub: %{
        id: 1,
        alive: true,
        held: MapSet.new(),
        streams: MapSet.new(),
        starting: MapSet.new(),
        snap: %{},
        takes: %{},
        persisted: {%{}, %{}},
        asks: [],
        restoring: false,
        gen: 0
      },
      queue: [],
      jobs: %{},
      view: view,
      # What the bulbs show: consistent with what is known of them.
      phys: Map.new(@macs, &{&1, Map.merge(@default, view[&1] || %{})}),
      group: @group,
      group_id: 1,
      revoked: MapSet.new(),
      removed: MapSet.new(),
      store_up: true,
      lights: %{},
      stamp: 0,
      music_stamps: MapSet.new(),
      mviews: %{},
      display: Map.new(@macs, &{&1, {:state, @default}}),
      touched: Map.new(@macs, &{&1, false}),
      cmds: Map.new(@macs, &{&1, []}),
      take: %{},
      restore_of: %{},
      sent: %{}
    }

    world =
      Enum.reduce(
        events,
        world,
        &(&2 |> step(&1) |> check_responsibility(&1) |> check_bounded() |> check_jobs(&1))
      )

    world = settle(world, 400)
    check_final(world)
  end

  defp step(w, {:cmd, target, op}) do
    macs = if target == :group, do: w.group, else: [target]
    macs = Enum.reject(macs, &MapSet.member?(w.removed, &1))
    if macs == [], do: w, else: command(w, target, macs, op)
  end

  defp step(w, :group_gone), do: revoke(%{w | group_id: w.group_id + 1}, w.group, :all)

  defp step(w, {:group_leave, mac}) do
    if mac in w.group, do: revoke(%{w | group: w.group -- [mac]}, [mac], [mac]), else: w
  end

  defp step(w, {:group_join, mac}),
    do: if(mac in w.group, do: w, else: %{w | group: w.group ++ [mac]})

  defp step(w, {:remove, mac}) do
    # Its job stays with the driver until cancelled (its id is kept).
    w = %{w | removed: MapSet.put(w.removed, mac)}
    w |> feed({:left_mesh, mac}) |> elem(0)
  end

  defp step(w, {:store, up?}), do: %{w | store_up: up?}

  # A bulb reports what it shows; the status carries every bulb's
  # retained DPs.
  defp step(w, {:report, mac}) do
    if MapSet.member?(w.removed, mac) do
      w
    else
      at = w.stamp + 1
      reported = Map.new(Map.take(w.phys[mac], [1, 2, 3]), fn {dp, v} -> {dp, {v, at}} end)
      lights = Map.update(w.lights, mac, reported, &Map.merge(&1, reported))

      music =
        if w.display[mac] == :music,
          do: MapSet.put(w.music_stamps, {mac, at}),
          else: w.music_stamps

      status(%{w | stamp: at, lights: lights, music_stamps: music})
    end
  end

  # An unrelated update: the same retained DPs, times and all.
  defp step(w, :replay), do: status(w)

  # The view dropped and built again (an identity blip, a seed): no cursor.
  defp step(w, {:view_reset, mac}), do: %{w | mviews: Map.delete(w.mviews, mac)}

  defp step(w, step), do: hub_step(w, step)

  # The Commander's view of each bulb: its DPs taken after the screen, by
  # report time (`real_report/3`'s cursor).
  defp status(w) do
    Enum.reduce(w.lights, w, fn {mac, reported}, w ->
      if MapSet.member?(w.removed, mac) do
        w
      else
        dp_at = Map.new(reported, fn {dp, {_v, at}} -> {dp, at} end)
        {t, allowed} = w.impl.screen(w.t, mac, dp_at, w.now)
        view = Map.get(w.mviews, mac, %{})

        view =
          Enum.reduce(allowed, view, fn {dp, at}, view ->
            if at > Map.get(view, dp, -1) do
              refute MapSet.member?(w.music_stamps, {mac, at}),
                     "I9: #{mac}'s music report (#{at}) entered its view: DP#{dp}"

              Map.put(view, dp, at)
            else
              view
            end
          end)

        %{w | t: t, mviews: Map.put(w.mviews, mac, view)}
      end
    end)
  end

  defp origin(w, :group), do: {{:group, 1}, w.group_id}
  defp origin(_w, mac), do: {{:bulb, mac}, 0}

  # The queued commands from group 1 for `macs` are revoked (what the
  # model checks: none of them is ever sent, and none counts as the
  # bulb's latest command).
  defp revoke(w, macs, which) do
    origin = {{:group, 1}, w.group_id - if(which == :all, do: 1, else: 0)}

    revoked =
      for mac <- macs,
          %{queued: queued} <- [w.t.bulbs[mac]],
          {seq, _req, _settings, ^origin} <- queued,
          into: w.revoked,
          do: {mac, seq}

    %{w | revoked: revoked} |> feed({:revoke, origin, which}) |> elem(0)
  end

  defp command(w, target, macs, op) do
    seq = w.t.seq + 1
    views = Map.take(w.view, macs)
    # Recorded first: a send the command itself starts carries its seq.
    w = %{w | cmds: Enum.reduce(macs, w.cmds, &Map.update!(&2, &1, fn l -> l ++ [{seq, op}] end))}
    {w, fx} = feed(w, {:command, origin(w, target), macs, request(op), @settings, views})

    # Nobody's: an ordinary command, applied straight away.
    if :pass in fx do
      Enum.reduce(macs, w, fn mac, w ->
        current = w.view[mac] || %{}
        dps = apply_op(current, op)
        sent = expected(Commands.entries(request(op), @settings, current))

        %{
          w
          | view: Map.put(w.view, mac, dps),
            display: Map.put(w.display, mac, {:state, dps}),
            phys: Map.update!(w.phys, mac, &Map.merge(&1, sent))
        }
      end)
    else
      w
    end
  end

  # A session starts (or takes more bulbs) only while it isn't restoring.
  # Its snapshot call (`led_snapshot/3`) comes after every message the
  # Hub sent before it (one node: they are in the mailbox already).
  defp hub_step(%{hub: %{alive: true, restoring: false}} = w, {:hub_start, macs}) do
    w =
      Enum.reduce(w.queue, %{w | queue: []}, &(deliver(&2, &1) |> check_responsibility(:deliver)))

    hub = w.hub
    macs = Enum.reject(Enum.uniq(macs), &MapSet.member?(hub.held, &1))

    if macs == [] do
      w
    else
      {t, owed} = w.impl.snapshot(w.t, macs)
      snap = Map.new(macs, &{&1, owed[&1] || w.view[&1]})
      takes = Map.new(macs, &{&1, t.seq})

      hub = %{
        hub
        | held: MapSet.union(hub.held, MapSet.new(macs)),
          starting: MapSet.union(hub.starting, MapSet.new(macs)),
          snap: Map.merge(hub.snap, snap),
          takes: Map.merge(hub.takes, takes)
      }

      hub = %{hub | persisted: {hub.snap, hub.takes}}
      w = %{w | t: t, hub: hub, take: Map.merge(w.take, takes)}
      # The overlay goes before the first music frame.
      enqueue(w, overlay_msg(w, macs))
    end
  end

  defp hub_step(%{hub: %{alive: true}} = w, :hub_report), do: enqueue(w, overlay_msg(w, []))

  defp hub_step(%{hub: %{alive: true, restoring: false} = hub} = w, :hub_end) do
    if MapSet.size(hub.held) == 0 do
      w
    else
      hub = %{
        hub
        | streams: MapSet.new(),
          starting: MapSet.new(),
          restoring: true,
          gen: hub.gen + 1
      }

      w = %{w | hub: hub}
      w = restore_msg(w, {hub.id, hub.gen}, Map.take(hub.snap, MapSet.to_list(hub.held)))
      enqueue(w, overlay_msg(w, []))
    end
  end

  # The Hub stops streaming the bulbs, forgets them (the persisted
  # snapshot may still hold them: a lost write) and answers.
  defp hub_step(%{hub: %{alive: true, asks: [{id, macs} | rest]} = hub} = w, :hub_answer) do
    gone = MapSet.new(macs)

    hub = %{
      hub
      | asks: rest,
        held: MapSet.difference(hub.held, gone),
        streams: MapSet.difference(hub.streams, gone),
        starting: MapSet.difference(hub.starting, gone),
        snap: Map.drop(hub.snap, macs)
    }

    w = enqueue(%{w | hub: hub}, {:released, id, Map.take(w.hub.snap, macs)})
    enqueue(w, overlay_msg(w, []))
  end

  defp hub_step(%{hub: %{alive: true} = hub} = w, :hub_die) do
    hub = %{
      hub
      | alive: false,
        streams: MapSet.new(),
        starting: MapSet.new(),
        asks: [],
        restoring: false
    }

    enqueue(%{w | hub: hub}, {:down, hub.id})
  end

  # A restarted Hub recovers its persisted snapshot and restores it.
  defp hub_step(%{hub: %{alive: false} = hub} = w, :hub_restart) do
    {snap, takes} = hub.persisted

    hub = %{
      hub
      | alive: true,
        id: hub.id + 1,
        held: MapSet.new(Map.keys(snap)),
        snap: snap,
        takes: takes,
        restoring: snap != %{},
        gen: hub.gen + 1
    }

    w = enqueue(%{w | hub: hub}, overlay_msg(%{w | hub: hub}, []))
    if snap == %{}, do: w, else: restore_msg(w, {hub.id, hub.gen}, snap)
  end

  defp hub_step(%{queue: [msg | rest]} = w, :deliver), do: deliver(%{w | queue: rest}, msg)

  defp hub_step(w, {:job, mac, ok?}) do
    case Map.pop(w.jobs, mac) do
      {nil, _jobs} ->
        w

      {job, jobs} ->
        w = %{w | jobs: jobs}

        if ok? do
          # Its frames air as they land.
          w = land(w, mac, job)

          w
          |> feed({:job, mac, job.attempt, :ok})
          |> elem(0)
          |> feed({:aired, mac, job.attempt})
          |> elem(0)
        else
          w |> feed({:job, mac, job.attempt, :failed}) |> elem(0)
        end
    end
  end

  defp hub_step(w, {:advance, ms}), do: %{w | now: w.now + ms} |> feed(:tick) |> elem(0)

  defp hub_step(w, _inapplicable), do: w

  defp overlay_msg(w, starting) do
    hub = w.hub

    {:overlay,
     %{
       held: MapSet.to_list(hub.held),
       streaming: MapSet.to_list(hub.streams) ++ starting,
       owner: hub.id
     }, starting}
  end

  defp restore_msg(w, reply_to, states) do
    takes = Map.new(states, fn {mac, _} -> {mac, w.hub.takes[mac]} end)
    enqueue(w, {:restore, reply_to, states, takes})
  end

  defp enqueue(w, msg), do: %{w | queue: w.queue ++ [msg]}

  defp deliver(w, {:overlay, report, starting}) do
    {w, _fx} = feed(w, {:overlay, report, Map.take(w.view, report.held ++ report.streaming)})
    # Music frames follow the overlay, while the Hub still holds the bulb.
    live = if w.hub.alive and w.hub.id == report.owner, do: starting, else: []
    live = MapSet.intersection(MapSet.new(live), w.hub.starting)

    %{
      w
      | hub: %{
          w.hub
          | streams: MapSet.union(w.hub.streams, live),
            starting: MapSet.difference(w.hub.starting, live)
        }
    }
  end

  # Its sends carry the next seq.
  defp deliver(w, {:restore, reply_to, states, takes}) do
    states = Map.reject(states, fn {mac, _} -> MapSet.member?(w.removed, mac) end)
    w = %{w | restore_of: Map.put(w.restore_of, w.t.seq + 1, takes)}
    w |> feed({:restore, reply_to, states}) |> elem(0)
  end

  defp deliver(w, {:released, id, states}), do: w |> feed({:released, id, states}) |> elem(0)
  defp deliver(w, {:down, id}), do: w |> feed({:owner_down, id}) |> elem(0)

  # A job's frames landed: music frames overwrite them while the Hub
  # still streams the bulb.
  defp land(w, mac, job) do
    case w.restore_of[job.seq] do
      %{^mac => take} -> assert_restore_fresh(w, mac, take)
      _other -> :ok
    end

    sent = expected(List.flatten(job.batches))
    assert_carries(w, mac, job.seq, sent)

    if MapSet.member?(w.hub.streams, mac) do
      music(w, mac)
    else
      %{
        w
        | display: Map.put(w.display, mac, {:state, job.dps}),
          phys: Map.update!(w.phys, mac, &Map.merge(&1, sent)),
          view: Map.put(w.view, mac, Commands.snapshot_dps(job.dps) || %{}),
          touched: Map.put(w.touched, mac, false)
      }
    end
  end

  # I2: a restore lands only when no command was received since its
  # stream took the bulb.
  defp assert_restore_fresh(w, mac, take) do
    late = for {seq, op} <- w.cmds[mac], seq > take, do: {seq, op}

    assert late == [],
           "I2: a stale restore of #{mac} (taken at #{take}) landed after #{inspect(late)}"
  end

  defp feed(w, event) do
    {t, fx} = w.impl.handle(w.t, event, w.now)
    w = %{w | t: t}
    w = Enum.reduce(fx, w, &effect(&2, &1))
    # Music frames keep landing on what the Hub streams.
    {Enum.reduce(w.hub.streams, w, &music(&2, &1)), fx}
  end

  defp music(w, mac) do
    %{
      w
      | display: Map.put(w.display, mac, :music),
        phys: Map.update!(w.phys, mac, &Map.put(&1, 2, 3)),
        touched: Map.put(w.touched, mac, true)
    }
  end

  # I10: a send says what it carries: an HA command's (its latest folded
  # command's seq) is `:command`, or `:let_go` only when what was folded
  # set nothing (a colour brightness in white mode); an owner's restore
  # is `:restore`; anything else is the base restored here, `:own`.
  defp assert_kind(w, mac, seq, kind) do
    expected =
      case {List.keyfind(w.cmds[mac], seq, 0), w.restore_of} do
        {{^seq, {:cb, _n}}, _restores} -> [:command, :let_go]
        {{^seq, _op}, _restores} -> [:command]
        {nil, %{^seq => _takes}} -> [:restore]
        {nil, _restores} -> [:own]
      end

    assert kind in expected, "I10: #{mac}'s send #{seq} is #{kind}, not #{inspect(expected)}"
  end

  # I6: a job sent for a command carries what that command set (the
  # latest command folded into it has its seq).
  defp assert_carries(w, mac, seq, sent) do
    # A colour is never sent into white mode.
    if Map.has_key?(sent, 11) and Map.has_key?(sent, 2),
      do: assert(sent[2] == 1, "I6: #{mac}'s colour sent with mode #{sent[2]}")

    case List.keyfind(w.cmds[mac], seq, 0) do
      {^seq, op} ->
        for {dp, v} <- carried(op) do
          assert Map.get(sent, dp) == v or colour_brightness?(op, sent),
                 "I6: #{mac}'s job for #{inspect(op)} doesn't set DP#{dp} (#{inspect(sent)})"
        end

      nil ->
        :ok
    end
  end

  defp carried(:off), do: %{1 => false}
  defp carried({:bri, n}), do: %{1 => true, 3 => Commands.brightness_dp(n / 100)}
  defp carried({:dim, n}), do: %{3 => Commands.brightness_dp(n / 100)}
  defp carried({:cb, _n}), do: %{}

  # In colour mode a brightness is the colour's v.
  defp colour_brightness?(op, sent), do: op != :off and Map.has_key?(sent, 11)

  defp expected([]), do: %{}
  defp expected(entries), do: Commands.expected(entries)

  defp effect(w, {:send, mac, attempt, seq, dps, batches, kind}) do
    # I5
    for batch <- batches, do: assert(encoded_size(batch) <= 16)

    assert_kind(w, mac, seq, kind)

    # I3
    case w.sent[mac] do
      {prev, prev_dps} ->
        assert seq >= prev, "I3: #{mac} sent an older state (#{seq} after #{prev})"
        if seq == prev, do: assert(dps == prev_dps, "I3: #{mac} retried #{seq} with other DPs")

      nil ->
        :ok
    end

    refute MapSet.member?(w.revoked, {mac, seq}), "I2: #{mac} sent revoked command #{seq}"
    w = %{w | sent: Map.put(w.sent, mac, {seq, dps})}

    # The Commander tells a bulb that left the inventory it's owed nothing,
    # and fails a send while the Store can't say which bulbs there are;
    # either way the send replaces the bulb's job.
    cond do
      MapSet.member?(w.removed, mac) ->
        %{w | jobs: Map.delete(w.jobs, mac)} |> feed({:left_mesh, mac}) |> elem(0)

      not w.store_up ->
        %{w | jobs: Map.delete(w.jobs, mac)} |> feed({:job, mac, attempt, :failed}) |> elem(0)

      true ->
        %{
          w
          | jobs: Map.put(w.jobs, mac, %{attempt: attempt, seq: seq, dps: dps, batches: batches})
        }
    end
  end

  defp effect(w, {:cancel, mac, attempt}) do
    case w.jobs[mac] do
      %{attempt: ^attempt} -> %{w | jobs: Map.delete(w.jobs, mac)}
      _other -> w
    end
  end

  defp effect(%{hub: %{alive: true} = hub} = w, {:release, id, macs}),
    do: %{w | hub: %{hub | asks: hub.asks ++ [{id, macs}]}}

  defp effect(w, {:release, _id, _macs}), do: w

  # The Hub clears its snapshot once its restore is confirmed.
  defp effect(%{hub: %{alive: true, id: id, gen: gen} = hub} = w, {:answer, {id, gen}, result}) do
    if result == :ok do
      hub = %{
        hub
        | held: MapSet.new(),
          snap: %{},
          takes: %{},
          persisted: {%{}, %{}},
          restoring: false
      }

      enqueue(%{w | hub: hub}, overlay_msg(%{w | hub: hub}, []))
    else
      %{w | hub: %{hub | restoring: false}}
    end
  end

  defp effect(w, _other), do: w

  # I1
  defp check_responsibility(w, event) do
    for {mac, true} <- w.touched, not MapSet.member?(w.removed, mac) do
      assert w.impl.owner_holds?(w.t, mac) or w.impl.obligation?(w.t, mac),
             "I1: nobody is responsible for #{mac} (music) after #{inspect(event)}: #{inspect(w.t.bulbs[mac])}"
    end

    w
  end

  # I7
  defp check_bounded(w) do
    t = w.t
    bulbs = Map.values(t.bulbs)
    asked = for {mac, %{phase: :asked, release: id}} <- t.bulbs, do: {mac, id}
    restoring = Enum.count(bulbs, &match?(%{desired: %{reply_to: r}} when r != nil, &1))

    assert map_size(t.bulbs) <= length(@macs) and map_size(t.taken) <= length(@macs) and
             map_size(t.quiet) <= length(@macs) and map_size(t.floors) <= length(@macs) and
             Enum.all?(t.floors, fn {_mac, floor} -> map_size(floor) <= 3 end),
           "I7: per-bulb maps outgrew the bulbs: #{inspect(t, limit: :infinity)}"

    assert map_size(t.releases) <= length(asked) and
             Enum.all?(t.releases, fn {id, macs} -> Enum.all?(macs, &({&1, id} in asked)) end),
           "I7: releases #{inspect(t.releases)} for asked #{inspect(asked)}"

    assert map_size(t.restores) <= restoring,
           "I7: #{map_size(t.restores)} restores, #{restoring} bulbs restoring"

    for {mac, rec} <- t.bulbs do
      assert rec.queued == [] or (rec.phase == :asked and not rec.waited),
             "I7: #{mac} queues commands past the first release timeout: #{inspect(rec)}"

      assert rec.ask_every <= t.max_retry_ms and rec.backoff <= t.max_retry_ms
    end

    w
  end

  # I8
  defp check_jobs(w, event) do
    held = Map.new(w.jobs, fn {mac, job} -> {mac, job.attempt} end)
    owed = for {mac, %{attempt: a}} <- w.t.bulbs, a != nil, into: %{}, do: {mac, a}

    assert held == owed,
           "I8: after #{inspect(event)} the driver holds jobs #{inspect(held)}, the state #{inspect(owed)}"

    w
  end

  # I4: every send succeeds, the Hub answers and ends, time passes.
  defp settle(w, 0), do: flunk("I4: never settled: #{inspect(w.t, limit: :infinity)}")

  defp settle(w, n) do
    if w.impl.idle?(w.t) and w.queue == [] and w.jobs == %{} and
         (not w.hub.alive or (MapSet.size(w.hub.held) == 0 and w.hub.asks == [])) do
      w
    else
      w =
        Enum.reduce(
          w.queue,
          %{w | queue: []},
          &(deliver(&2, &1) |> check_responsibility(:deliver))
        )

      w = %{w | store_up: true}
      w = Enum.reduce(w.hub.asks, w, fn _ask, w -> step(w, :hub_answer) end)
      w = if w.hub.alive and w.queue == [], do: step(w, :hub_end), else: w
      w = Enum.reduce(Map.keys(w.jobs), w, &step(&2, {:job, &1, true}))
      w = step(w, {:advance, 500})
      settle(w |> check_responsibility(:settle) |> check_bounded() |> check_jobs(:settle), n - 1)
    end
  end

  # I2: the latest command since the stream last took a bulb is what it
  # shows (and a bulb with none shows some non-music state).
  defp check_final(w) do
    for mac <- @macs, not MapSet.member?(w.removed, mac) do
      assert {:state, dps} = w.display[mac], "I4: #{mac} left in music mode"
      phys = w.phys[mac]
      assert phys[2] != 3, "I4: #{mac} left in music mode: #{inspect(phys)}"

      ops =
        for {seq, op} <- w.cmds[mac],
            seq > Map.get(w.take, mac, @t0 - 1),
            not MapSet.member?(w.revoked, {mac, seq}),
            do: op

      if ops != [], do: assert_shows(mac, dps, phys, List.last(ops))
    end

    w
  end

  defp assert_shows(mac, _dps, phys, :off),
    do: assert(phys[1] == false, "I2: #{mac} #{inspect(phys)} isn't off")

  defp assert_shows(mac, dps, phys, {:bri, n}) do
    assert phys[1] == true and dps[:brightness] == n / 100,
           "I2: #{mac} #{inspect(dps)} / #{inspect(phys)} isn't at brightness #{n}"

    assert_level(mac, phys, n)
  end

  defp assert_shows(mac, dps, phys, {:dim, n}) do
    assert dps[:brightness] == n / 100, "I2: #{mac} #{inspect(dps)} isn't at brightness #{n}"
    assert_level(mac, phys, n)
  end

  defp assert_shows(mac, dps, _phys, {:cb, n}) do
    assert dps[:color_brightness] == n / 100,
           "I2: #{mac} #{inspect(dps)} isn't at colour brightness #{n}"
  end

  defp assert_level(mac, phys, n) do
    assert phys[2] == 1 or phys[3] == Commands.brightness_dp(n / 100),
           "I2: #{mac} #{inspect(phys)} isn't lit at brightness #{n}"
  end

  defp request(:off), do: off()
  defp request({:dim, n}), do: %Req{has_brightness: true, brightness: n / 100}
  defp request({:bri, n}), do: bri(n / 100)
  defp request({:cb, n}), do: cb(n / 100)

  defp apply_op(current, op) do
    req = request(op)

    set =
      case Commands.entries(req, @settings, current) do
        [] -> %{}
        entries -> Commands.expected(entries)
      end

    current |> Map.merge(set) |> Map.merge(Commands.components(req, current))
  end

  defp encoded_size(batch) do
    {:ok, dps} = Control.friendly_dps(batch)
    {:ok, bin} = Dp.encode(dps)
    byte_size(bin)
  end

  defp event_gen do
    mac = member_of(@macs)

    op =
      one_of([
        constant(:off),
        map(integer(1..100), &{:bri, &1}),
        map(integer(1..100), &{:dim, &1}),
        map(integer(1..100), &{:cb, &1})
      ])

    frequency([
      {5, tuple({constant(:cmd), one_of([mac, constant(:group)]), op})},
      {3, tuple({constant(:hub_start), list_of(mac, min_length: 1, max_length: 3)})},
      {2, constant(:hub_report)},
      {2, constant(:hub_end)},
      {4, constant(:hub_answer)},
      {1, constant(:hub_die)},
      {1, constant(:hub_restart)},
      {9, constant(:deliver)},
      {7, tuple({constant(:job), mac, frequency([{3, constant(true)}, {2, constant(false)}])})},
      {4, tuple({constant(:advance), integer(5..300)})},
      {1, constant(:group_gone)},
      {1, tuple({constant(:group_leave), mac})},
      {1, tuple({constant(:group_join), mac})},
      {1, tuple({constant(:remove), mac})},
      {1, tuple({constant(:store), boolean()})},
      {3, tuple({constant(:report), mac})},
      {2, constant(:replay)},
      {1, tuple({constant(:view_reset), mac})}
    ])
  end

  # What this module is told of each bulb before anything happens:
  # nothing, part of its state, or all of it (white or colour).
  defp bases_gen do
    base =
      one_of([
        constant(@default),
        constant(nil),
        constant(%{}),
        constant(%{2 => 0}),
        constant(%{2 => 1, 11 => <<200::16, 80, 60>>}),
        constant(%{1 => true, 2 => 1, 11 => <<200::16, 80, 60>>})
      ])

    fixed_map(Map.new(@macs, &{&1, base}))
  end

  @runs String.to_integer(System.get_env("LED_OVERRIDE_RUNS", "300"))

  property "every touched bulb has someone responsible, in receipt order, and it all settles" do
    check all(
            bases <- bases_gen(),
            events <- list_of(event_gen(), max_length: 80),
            max_runs: @runs
          ) do
      run_model(events, LedOverride, bases)
    end
  end
end
