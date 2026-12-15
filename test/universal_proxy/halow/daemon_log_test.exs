defmodule UniversalProxy.HaLow.DaemonLogTest do
  # async: false + a GLOBAL Logger level change, as in IdentifyTest: the
  # daemon output is logged at :info, below the test env's :warning primary
  # level, which only `Logger.configure/1` can open up.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias UniversalProxy.HaLow.Hostapd

  @moduletag :tmp_dir
  @pass "correct horse battery"

  setup %{tmp_dir: tmp_dir} do
    prev = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: prev) end)

    {:ok, opts: [run_dir: Path.join(tmp_dir, "run"), bin_dirs: [tmp_dir], search_path?: false]}
  end

  describe "daemon output" do
    test "lines are scrubbed of secrets before logging and the tee", %{opts: opts} do
      test = self()

      spec =
        Hostapd.child_spec([redact: [@pass, nil, ""], log_fun: &send(test, {:line, &1})] ++ opts)

      {MuonTrap.Daemon, :start_link, [_, _, daemon_opts]} = spec.start
      logger_fun = daemon_opts[:logger_fun]

      log =
        capture_log([level: :info], fn ->
          logger_fun.("sae_password=#{@pass} rejected")
        end)

      assert_received {:line, "sae_password=*** rejected"}
      assert log =~ "hostapd_s1g: sae_password=*** rejected"
      refute log =~ @pass
    end
  end
end
