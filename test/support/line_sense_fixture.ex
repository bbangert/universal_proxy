defmodule UniversalProxy.LineSenseFixture do
  @moduledoc """
  Runs an `Audio.Input.Source` suite under both line-sense settings.

  A suite passes `parameters/0` as its `ExUnit.Case` `:parameterize` option
  and its `start_source!` helper pipes the Source opts through
  `source_opts/2`. With `line_sense: :on` (the product default) every
  activation starts a line-sense capture, so the run also supplies a fake
  `arecord` that streams until it is stopped, unless the test brings its own,
  and a respawn timer that never fires, so a capture a test makes exit is not
  replaced behind its back (`source_line_sense_test.exs` covers respawns).

  A test that only holds without sensing (one asserting the capture is
  replaced across a stop/start, say) is tagged `@tag sensing_off_only: true`
  and runs with sensing off in both runs.

  The sensing-on run needs `python3`; without it only the sensing-off run is
  generated.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @off %{enabled: false, threshold_dbfs: -60}
  @on %{enabled: true, threshold_dbfs: -60}

  @doc "The `:parameterize` list: sensing off, then on if python3 exists."
  def parameters do
    if System.find_executable("python3"),
      do: [%{line_sense: :off}, %{line_sense: :on}],
      else: [%{line_sense: :off}]
  end

  @doc "Source `opts` with the line-sense setting (and, sensing on, its fakes) for `ctx`."
  def source_opts(opts, ctx) do
    if Map.get(ctx, :line_sense) == :on and not Map.get(ctx, :sensing_off_only, false) do
      opts
      |> Keyword.put_new(:line_sense, @on)
      |> Keyword.put_new_lazy(:capture_opts, fn -> [arecord_path: streaming_arecord!()] end)
      |> Keyword.put_new(:send_after, fn _dest, _message, _ms -> make_ref() end)
    else
      Keyword.put_new(opts, :line_sense, @off)
    end
  end

  # Silence-free 20 ms frames at real-time pace until the capture stops it.
  defp streaming_arecord! do
    path =
      Path.join(
        System.tmp_dir!(),
        "line_sense_streaming_arecord_#{System.unique_integer([:positive])}.py"
      )

    File.write!(path, """
    #!/usr/bin/env python3
    import sys, time

    FRAME = bytes(i % 256 for i in range(3840))

    while True:
        sys.stdout.buffer.write(FRAME)
        sys.stdout.buffer.flush()
        time.sleep(0.02)
    """)

    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)
    path
  end
end
