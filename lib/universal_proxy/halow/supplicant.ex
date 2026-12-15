defmodule UniversalProxy.HaLow.Supplicant do
  @moduledoc """
  Runtime files and the supervised daemon for `wpa_supplicant_s1g`
  (client mode).

  `prepare_runtime/2` renders `UniversalProxy.HaLow.Config.wpa_supplicant/1`
  to `<run_dir>/wpa_supplicant.conf` (0600) with the control sockets under
  `<run_dir>/wpa` (0700). `child_spec/1` runs
  `wpa_supplicant_s1g -i <ifname> -D nl80211 -c <conf>` in the foreground
  — never with `-d`/`-K`, which log key material. Binary discovery,
  `PATH` and log handling are `UniversalProxy.HaLow.Daemon`'s.
  """

  alias UniversalProxy.HaLow.{Config, Daemon}

  @binary "wpa_supplicant_s1g"
  @ifname_re ~r/\A[A-Za-z0-9_.-]{1,15}\z/

  @doc "Config file path for `opts`."
  @spec conf_path(keyword()) :: String.t()
  def conf_path(opts), do: Path.join(Daemon.run_dir(opts), "wpa_supplicant.conf")

  @doc "Control-socket directory for `opts`."
  @spec ctrl_dir(keyword()) :: String.t()
  def ctrl_dir(opts), do: Path.join(Daemon.run_dir(opts), "wpa")

  @doc "Whether `wpa_supplicant_s1g` can be found."
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []), do: Daemon.find(@binary, opts) != nil

  @doc """
  Render and write the config for `client` (`:ssid`, `:passphrase`,
  `:country`; see `Config.validate_client/1`). Returns the config path.
  """
  @spec prepare_runtime(map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def prepare_runtime(client, opts \\ []) when is_map(client) do
    config = Map.put(client, :ctrl_interface, ctrl_dir(opts))

    case Config.validate_client(config) do
      {:ok, _} ->
        conf = conf_path(opts)
        content = Config.wpa_supplicant(config)

        with :ok <- Daemon.write_runtime(Daemon.run_dir(opts), ctrl_dir(opts), conf, content) do
          {:ok, conf}
        end

      {:error, reason} ->
        {:error, {:invalid_config, reason}}
    end
  end

  @doc """
  `MuonTrap.Daemon` child spec (`restart: :temporary`) for interface
  `:ifname` (required, `[A-Za-z0-9_.-]{1,15}`; raises `ArgumentError`
  otherwise). Other options are `UniversalProxy.HaLow.Daemon`'s.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    ifname = Keyword.fetch!(opts, :ifname)

    unless is_binary(ifname) and Regex.match?(@ifname_re, ifname),
      do: raise(ArgumentError, "invalid interface name")

    binary = Daemon.find(@binary, opts) || Path.join("/usr/sbin", @binary)
    args = ["-i", ifname, "-D", "nl80211", "-c", conf_path(opts)]
    Daemon.child_spec(:halow_supplicant, binary, args, "wpa_supplicant_s1g: ", opts)
  end
end
