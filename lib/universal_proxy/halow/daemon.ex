defmodule UniversalProxy.HaLow.Daemon do
  @moduledoc """
  What `UniversalProxy.HaLow.Hostapd` and `UniversalProxy.HaLow.Supplicant`
  share: binary discovery, the runtime directory, and the
  `MuonTrap.Daemon` child spec.

  ## Binaries

  The install directory of the Morse Micro tools is not fixed by the
  system image, so each binary is looked up among `#{inspect(["/usr/sbin", "/usr/bin", "/sbin", "/bin"])}`
  (override with `:bin_dirs`), then `System.find_executable/1`. An
  explicit `:<name>_path` option (e.g. `hostapd_path:`) wins.

  `hostapd_s1g` shells out to `morse_cli`, so the daemon's `PATH` starts
  with the directory `morse_cli` was found in, followed by the standard
  directories.

  ## Logging

  Output goes to the Logger at `:info` with a per-daemon prefix. Every
  line first has each `:redact` string replaced by `***` (the Server
  passes the passphrase, as a guard against a daemon ever echoing a
  config line), and is then also handed to the optional `:log_fun`
  (arity 1) — the Server's tee for the "last error" lines it reports.
  Lines are capped at #{300} characters.
  """

  require Logger

  @default_bin_dirs ["/usr/sbin", "/usr/bin", "/sbin", "/bin"]
  @default_run_dir "/run/halow"
  @max_line 300

  @doc "Default runtime directory for configs and control sockets."
  @spec default_run_dir() :: String.t()
  def default_run_dir, do: @default_run_dir

  @doc "The runtime directory for `opts` (`:run_dir`)."
  @spec run_dir(keyword()) :: String.t()
  def run_dir(opts), do: Keyword.get(opts, :run_dir, @default_run_dir)

  @doc """
  Path of `name` (e.g. `"hostapd_s1g"`), or `nil` when it is nowhere to
  be found. `opts[:"<name>_path"]` overrides discovery when set.
  """
  @spec find(String.t(), keyword()) :: String.t() | nil
  def find(name, opts) do
    case Keyword.get(opts, path_key(name)) do
      path when is_binary(path) ->
        if File.exists?(path), do: path

      _ ->
        opts
        |> Keyword.get(:bin_dirs, @default_bin_dirs)
        |> Enum.map(&Path.join(&1, name))
        |> Enum.find(&File.exists?/1) ||
          if(Keyword.get(opts, :search_path?, true), do: System.find_executable(name))
    end
  end

  @doc """
  The `PATH` value for a daemon: the directory holding `morse_cli` (when
  found) first, then the standard directories, without duplicates.
  """
  @spec path_env(keyword()) :: String.t()
  def path_env(opts) do
    morse_dir =
      case find("morse_cli", opts) do
        nil -> []
        path -> [Path.dirname(path)]
      end

    (morse_dir ++ Keyword.get(opts, :bin_dirs, @default_bin_dirs))
    |> Enum.uniq()
    |> Enum.join(":")
  end

  @doc """
  Create `run_dir` and `ctrl_dir` (0700) and write `content` to `conf`
  (0600). The file is restricted before the secret is written into it.
  """
  @spec write_runtime(String.t(), String.t(), String.t(), iodata()) :: :ok | {:error, term()}
  def write_runtime(run_dir, ctrl_dir, conf, content) do
    with :ok <- mkdir(run_dir),
         :ok <- chmod(run_dir, 0o700),
         :ok <- mkdir(ctrl_dir),
         :ok <- chmod(ctrl_dir, 0o700),
         :ok <- touch(conf),
         :ok <- chmod(conf, 0o600) do
      write(conf, content)
    end
  end

  @doc """
  A `MuonTrap.Daemon` child spec with `restart: :temporary` —
  `UniversalProxy.HaLow.Server` owns restarts (with backoff), so the
  supervisor must never resurrect the daemon behind its back.
  """
  @spec child_spec(atom(), String.t(), [String.t()], String.t(), keyword()) ::
          Supervisor.child_spec()
  def child_spec(id, binary, args, prefix, opts) do
    redact = opts |> Keyword.get(:redact, []) |> Enum.filter(&(is_binary(&1) and &1 != ""))
    tee = Keyword.get(opts, :log_fun)

    daemon_opts = [
      stderr_to_stdout: true,
      log_output: :info,
      log_prefix: prefix,
      env: [{"PATH", path_env(opts)}],
      logger_fun: logger_fun(prefix, redact, tee)
    ]

    Supervisor.child_spec({MuonTrap.Daemon, [binary, args, daemon_opts]},
      id: id,
      restart: :temporary
    )
  end

  # MuonTrap ignores `:log_output`/`:log_prefix` once `:logger_fun` is set,
  # so this function does the logging itself.
  defp logger_fun(prefix, redact, tee) do
    fn line ->
      clean = line |> scrub(redact) |> cap()
      Logger.info([prefix, clean])
      if is_function(tee, 1), do: tee.(clean)
      :ok
    end
  end

  @doc false
  @spec scrub(String.t(), [String.t()]) :: String.t()
  def scrub(line, redact) do
    line = if String.valid?(line), do: line, else: String.replace_invalid(line)
    Enum.reduce(redact, line, &String.replace(&2, &1, "***"))
  end

  defp cap(line) when byte_size(line) <= @max_line, do: line
  defp cap(line), do: String.slice(line, 0, @max_line)

  defp path_key("hostapd_s1g"), do: :hostapd_path
  defp path_key("wpa_supplicant_s1g"), do: :wpa_supplicant_path
  defp path_key("morse_cli"), do: :morse_cli_path
  defp path_key(_), do: :binary_path

  defp mkdir(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mkdir_failed, path, reason}}
    end
  end

  defp chmod(path, mode) do
    case File.chmod(path, mode) do
      :ok -> :ok
      {:error, reason} -> {:error, {:chmod_failed, path, reason}}
    end
  end

  defp touch(path) do
    case File.touch(path) do
      :ok -> :ok
      {:error, reason} -> {:error, {:write_failed, path, reason}}
    end
  end

  defp write(path, content) do
    case File.write(path, content) do
      :ok -> :ok
      {:error, reason} -> {:error, {:write_failed, path, reason}}
    end
  end
end
