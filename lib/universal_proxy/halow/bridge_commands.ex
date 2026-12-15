defmodule UniversalProxy.HaLow.BridgeCommands do
  @moduledoc """
  The busybox `brctl` / `ip` command lists that create and remove the
  Ethernet bridge a bridged HaLow AP joins. Pure; the commands are
  VintageNet `RawConfig` command tuples, run by
  `UniversalProxy.HaLow.BridgeTechnology`.

  Up, in order:

    1. `ip link set <br> down` and `brctl delbr <br>`, errors ignored —
       clears a bridge left over from an earlier run (`delbr` refuses a
       bridge that is up, hence the link-down first);
    2. `brctl addbr <br>`;
    3. `ip link set <br> address <uplink MAC>` — before any port is
       added. A bridge whose address was set explicitly keeps it; one
       that was not takes the lowest port MAC, so it would change when
       hostapd adds the HaLow netdev and the DHCP lease (keyed on the MAC)
       would move with it;
    4. `brctl stp <br> off` and `brctl setfd <br> 0` — a two-port edge
       bridge needs no spanning tree, and a forward delay would hold the
       uplink in listening/learning for 15 s after every (re)add;
    5. `brctl addif <br> <uplink>`, errors ignored — the uplink may be
       absent (a USB adapter); it is re-added when it reappears.

  The link itself is brought up by `VintageNet.IP.IPv4Config`, which
  appends `ip link set <br> up` (and the address commands) after these.

  Down (appended after IPv4Config's own down commands): `ip link set <br>
  down` (errors ignored: IPv4Config already did it) then `brctl delbr
  <br>`.

  Interface names must match `[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}` (no
  leading `-` or `.`, so a name can't read as an option) and the MAC
  `xx:xx:xx:xx:xx:xx` (hex); anything else raises `ArgumentError` — these
  strings become argv for root-run tools.
  """

  @name_re ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}\z/
  @mac_re ~r/\A[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}\z/

  @type command :: {:run | :run_ignore_errors, String.t(), [String.t()]}

  @doc "Commands that create `bridge` with `uplink` as its only port."
  @spec up(String.t(), String.t(), String.t()) :: [command()]
  def up(bridge, uplink, mac) do
    validate!(bridge, uplink, mac)
    mac = String.downcase(mac)

    [
      {:run_ignore_errors, "ip", ["link", "set", bridge, "down"]},
      {:run_ignore_errors, "brctl", ["delbr", bridge]},
      {:run, "brctl", ["addbr", bridge]},
      {:run, "ip", ["link", "set", bridge, "address", mac]},
      {:run, "brctl", ["stp", bridge, "off"]},
      {:run, "brctl", ["setfd", bridge, "0"]},
      addif(bridge, uplink)
    ]
  end

  @doc "Commands that remove `bridge`."
  @spec down(String.t()) :: [command()]
  def down(bridge) do
    name!(bridge, :bridge)

    [
      {:run_ignore_errors, "ip", ["link", "set", bridge, "down"]},
      {:run, "brctl", ["delbr", bridge]}
    ]
  end

  @doc "The command that (re)adds `port` to `bridge`, errors ignored."
  @spec addif(String.t(), String.t()) :: command()
  def addif(bridge, port) do
    name!(bridge, :bridge)
    name!(port, :port)
    {:run_ignore_errors, "brctl", ["addif", bridge, port]}
  end

  @doc """
  Whether `port` is already a port of `bridge`: its `master` link under
  `sys_net` (`/sys/class/net`) points at the bridge.
  """
  @spec member?(String.t(), String.t(), String.t()) :: boolean()
  def member?(bridge, port, sys_net \\ "/sys/class/net") do
    case File.read_link(Path.join([sys_net, port, "master"])) do
      {:ok, target} -> Path.basename(target) == bridge
      {:error, _} -> false
    end
  end

  @doc """
  Validates the `:halow_bridge` section of a bridge config:
  `%{interfaces: [uplink], mac_address: mac}` with exactly one uplink.
  Returns it with the MAC lower-cased; raises `ArgumentError` otherwise
  (VintageNet's contract for `normalize/1`).
  """
  @spec normalize!(term()) :: %{interfaces: [String.t()], mac_address: String.t()}
  def normalize!(%{interfaces: [uplink], mac_address: mac}) do
    name!(uplink, :uplink)
    unless valid_mac?(mac), do: raise(ArgumentError, "invalid MAC address #{inspect(mac)}")
    %{interfaces: [uplink], mac_address: String.downcase(mac)}
  end

  def normalize!(other) do
    raise ArgumentError,
          "halow_bridge needs %{interfaces: [uplink], mac_address: mac}, got #{inspect(other)}"
  end

  @doc "Whether `name` is an acceptable interface name."
  @spec valid_ifname?(term()) :: boolean()
  def valid_ifname?(name), do: is_binary(name) and Regex.match?(@name_re, name)

  @doc "Whether `mac` is a colon-separated 6-byte hex MAC address."
  @spec valid_mac?(term()) :: boolean()
  def valid_mac?(mac), do: is_binary(mac) and Regex.match?(@mac_re, mac)

  defp validate!(bridge, uplink, mac) do
    name!(bridge, :bridge)
    name!(uplink, :uplink)

    if bridge == uplink,
      do: raise(ArgumentError, "the bridge cannot be its own port (#{inspect(bridge)})")

    unless valid_mac?(mac), do: raise(ArgumentError, "invalid MAC address #{inspect(mac)}")
    :ok
  end

  defp name!(name, what) do
    unless valid_ifname?(name),
      do: raise(ArgumentError, "invalid #{what} interface name #{inspect(name)}")

    :ok
  end
end
