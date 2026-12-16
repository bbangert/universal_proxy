defmodule UniversalProxy.HaLow.Probe do
  @moduledoc """
  Read-only sysfs probing for the Morse Micro HaLow adapter.

  Every function takes `sys_root:` (default `"/sys"`) so tests can point it
  at a fixture tree. Nothing here raises on missing files; absence is `nil`
  or `false`.

  The netdev name is not stable (`wlan1` on a Pi 4, possibly `wlan0`
  elsewhere), so it is identified by its driver: the basename of
  `/sys/class/net/<if>/device/driver` is `morse_usb`.
  """

  @vendor_id 0x325B
  @product_id 0x8100
  @driver "morse_usb"
  @registration_line "morse micro driver registration"

  @typedoc "A HaLow network interface."
  @type netdev :: %{ifname: String.t(), mac: String.t() | nil, phy: String.t() | nil}

  @typedoc "Summary of everything `scan/1` can see."
  @type scan :: %{
          adapter: String.t() | nil,
          netdev: netdev() | nil,
          module_loaded?: boolean(),
          country: String.t() | nil
        }

  @doc "USB vendor id of the adapter."
  @spec vendor_id() :: 0x325B
  def vendor_id, do: @vendor_id

  @doc "USB product id of the adapter."
  @spec product_id() :: 0x8100
  def product_id, do: @product_id

  @doc """
  Bus path (e.g. `"1-1.3"`, the sysfs device name — the same identifier
  `UniversalProxy.Hardware` uses for a physical receptacle) of the first
  attached adapter, or `nil`.
  """
  @spec find_adapter(keyword()) :: String.t() | nil
  def find_adapter(opts \\ []) do
    dir = Path.join(sys_root(opts), "bus/usb/devices")

    dir
    |> ls()
    |> Enum.sort()
    |> Enum.find(fn name ->
      not String.contains?(name, ":") and
        read_hex(Path.join([dir, name, "idVendor"])) == @vendor_id and
        read_hex(Path.join([dir, name, "idProduct"])) == @product_id
    end)
  end

  @doc """
  The network interface bound to the `morse_usb` driver, as
  `%{ifname:, mac:, phy:}` (`phy` is the wiphy name, e.g. `"phy2"`), or
  `nil`. Interfaces of other drivers are ignored
  whatever their name.
  """
  @spec find_netdev(keyword()) :: netdev() | nil
  def find_netdev(opts \\ []) do
    dir = Path.join(sys_root(opts), "class/net")

    dir
    |> ls()
    |> Enum.sort()
    |> Enum.find_value(fn ifname ->
      if driver(Path.join([dir, ifname, "device/driver"])) == @driver do
        %{
          ifname: ifname,
          mac: read_trimmed(Path.join([dir, ifname, "address"])),
          phy: read_trimmed(Path.join([dir, ifname, "phy80211/name"]))
        }
      end
    end)
  end

  @doc "Whether the `morse` kernel module is loaded (`/sys/module/morse` exists)."
  @spec module_loaded?(keyword()) :: boolean()
  def module_loaded?(opts \\ []), do: File.dir?(Path.join(sys_root(opts), "module/morse"))

  @doc """
  The regulatory country the module was loaded with
  (`/sys/module/morse/parameters/country`, trimmed), or `nil`.
  """
  @spec loaded_country(keyword()) :: String.t() | nil
  def loaded_country(opts \\ []) do
    case read_trimmed(Path.join(sys_root(opts), "module/morse/parameters/country")) do
      "" -> nil
      country -> country
    end
  end

  @doc "Everything above in one map."
  @spec scan(keyword()) :: scan()
  def scan(opts \\ []) do
    %{
      adapter: find_adapter(opts),
      netdev: find_netdev(opts),
      module_loaded?: module_loaded?(opts),
      country: loaded_country(opts)
    }
  end

  @doc """
  The part of kernel-log text after the last `morse micro driver
  registration` line (the module's init message, printed before the
  adapter is probed): what the latest module load printed. The kernel ring
  buffer still holds the lines of every earlier load. Without such a line
  the whole text.
  """
  @spec since_last_load(String.t()) :: String.t()
  def since_last_load(log) when is_binary(log),
    do: log |> String.split(@registration_line) |> List.last()

  @doc """
  Detects failsafe mode in kernel-log text (board config file missing).

  Only `since_last_load/1` counts, so an old failsafe boot is never
  reported for a good one.

  `{:failsafe, reason}` when a `firmware is in failsafe mode due to: <reason>`
  line is present (the last one wins), `{:failsafe, nil}` when only
  `Chip started in failsafe mode` is, otherwise `:ok`.
  """
  @spec parse_failsafe(String.t()) :: :ok | {:failsafe, String.t() | nil}
  def parse_failsafe(log) when is_binary(log) do
    log = since_last_load(log)
    reasons = Regex.scan(~r/firmware is in failsafe mode due to:[ \t]*([^\r\n]*)/, log)

    cond do
      reasons != [] ->
        [_, reason] = List.last(reasons)
        {:failsafe, blank_to_nil(String.trim(reason))}

      String.contains?(log, "Chip started in failsafe mode") ->
        {:failsafe, nil}

      true ->
        :ok
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(s), do: s

  defp sys_root(opts), do: Keyword.get(opts, :sys_root, "/sys")

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp driver(link) do
    case File.read_link(link) do
      {:ok, target} -> Path.basename(target)
      {:error, _} -> nil
    end
  end

  defp read_trimmed(path) do
    case File.read(path) do
      {:ok, content} -> String.trim(content)
      {:error, _} -> nil
    end
  end

  defp read_hex(path) do
    with value when is_binary(value) <- read_trimmed(path),
         {n, ""} <- Integer.parse(value, 16) do
      n
    else
      _ -> nil
    end
  end
end
