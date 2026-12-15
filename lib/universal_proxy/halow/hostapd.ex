defmodule UniversalProxy.HaLow.Hostapd do
  @moduledoc """
  Runtime files and the supervised daemon for `hostapd_s1g` (access-point
  mode).

  `prepare_runtime/2` renders `UniversalProxy.HaLow.Config.hostapd/1` to
  `<run_dir>/hostapd.conf` (0600) with the control sockets under
  `<run_dir>/hostapd` (0700); `run_dir` defaults to
  `#{UniversalProxy.HaLow.Daemon.default_run_dir()}`. `child_spec/1` runs
  `hostapd_s1g <conf>` in the foreground — never with `-d`/`-dd`, whose
  debug dumps include the key material. Binary discovery, `PATH` and log
  handling are `UniversalProxy.HaLow.Daemon`'s.
  """

  alias UniversalProxy.HaLow.{Config, Daemon}

  @binary "hostapd_s1g"

  @doc "Config file path for `opts`."
  @spec conf_path(keyword()) :: String.t()
  def conf_path(opts), do: Path.join(Daemon.run_dir(opts), "hostapd.conf")

  @doc "Control-socket directory for `opts`."
  @spec ctrl_dir(keyword()) :: String.t()
  def ctrl_dir(opts), do: Path.join(Daemon.run_dir(opts), "hostapd")

  @doc "Whether `hostapd_s1g` can be found."
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []), do: Daemon.find(@binary, opts) != nil

  @doc """
  Render and write the config for `ap` (AP settings with `:country` and
  `:interface`; see `Config.validate_ap/1`). Returns the config path.
  An invalid `ap` is `{:error, {:invalid_config, reason}}`.
  """
  @spec prepare_runtime(map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def prepare_runtime(ap, opts \\ []) when is_map(ap) do
    config = Map.put(ap, :ctrl_interface, ctrl_dir(opts))

    case Config.validate_ap(config) do
      {:ok, _} ->
        conf = conf_path(opts)

        with :ok <-
               Daemon.write_runtime(
                 Daemon.run_dir(opts),
                 ctrl_dir(opts),
                 conf,
                 Config.hostapd(config)
               ) do
          {:ok, conf}
        end

      {:error, reason} ->
        {:error, {:invalid_config, reason}}
    end
  end

  @doc """
  `MuonTrap.Daemon` child spec (`restart: :temporary`). Options are
  `UniversalProxy.HaLow.Daemon`'s (`:run_dir`, `:bin_dirs`,
  `:hostapd_path`, `:redact`, `:log_fun`).
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    binary = Daemon.find(@binary, opts) || Path.join("/usr/sbin", @binary)
    Daemon.child_spec(:halow_hostapd, binary, [conf_path(opts)], "hostapd_s1g: ", opts)
  end
end
