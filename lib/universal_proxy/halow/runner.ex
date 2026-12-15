defmodule UniversalProxy.HaLow.Runner do
  @moduledoc """
  Behaviour for running the external HaLow tools (`modprobe`, `rmmod`,
  `hostapd_cli_s1g`, `morse_cli`, ...), so callers can inject a fake in
  tests.

  Arguments always travel as argv elements, never a shell string. A
  runner never raises: a missing binary is `{"", :enoent}` and a command
  that outlives its `:timeout` is `{partial_output, :timeout}` (MuonTrap
  kills it).

  The implementation comes from the caller's `:runner` option, else
  `config :universal_proxy, :halow_runner`, else
  `UniversalProxy.HaLow.Runner.Default`.
  """

  @typedoc "Exit status, or `:timeout` / `:enoent` when the command never completed."
  @type status :: non_neg_integer() | :timeout | :enoent

  @doc """
  Runs `binary` with `args`. Options: `:timeout` (ms) and anything else the
  implementation understands. Stderr is merged into the returned output.
  """
  @callback cmd(binary :: String.t(), args :: [String.t()], opts :: keyword()) ::
              {output :: String.t(), status()}

  @doc "The runner module to use for `opts`."
  @spec resolve(keyword()) :: module()
  def resolve(opts) do
    Keyword.get(opts, :runner) ||
      Application.get_env(:universal_proxy, :halow_runner) ||
      __MODULE__.Default
  end
end

defmodule UniversalProxy.HaLow.Runner.Default do
  @moduledoc """
  `UniversalProxy.HaLow.Runner` backed by `MuonTrap.cmd/3`, which reaps the
  child on timeout. Default `:timeout` is 15 s.
  """

  @behaviour UniversalProxy.HaLow.Runner

  @default_timeout 15_000

  @impl true
  @spec cmd(String.t(), [String.t()], keyword()) ::
          {String.t(), UniversalProxy.HaLow.Runner.status()}
  def cmd(binary, args, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    {out, status} = MuonTrap.cmd(binary, args, stderr_to_stdout: true, timeout: timeout)
    {IO.iodata_to_binary(out), status}
  rescue
    e in ErlangError ->
      case e.original do
        :enoent -> {"", :enoent}
        _ -> reraise e, __STACKTRACE__
      end
  end
end
