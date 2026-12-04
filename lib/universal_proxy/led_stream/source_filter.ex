defmodule UniversalProxy.LedStream.SourceFilter do
  @moduledoc """
  The optional source allowlist of the LED stream receivers: IPv4
  addresses (`"192.168.1.20"`) and CIDR prefixes (`"192.168.1.0/24"`),
  as stored in the `allowed_sources` setting of
  `UniversalProxy.LedStream.Store`. An empty list allows every source.

  `new/1` validates and compiles the list once; `allowed?/2` is then a
  few integer operations per packet, so a receiver can drop packets from
  other hosts before parsing them. It filters on the packet's source
  address, which an attacker on the LAN can spoof: it keeps out other
  devices that stream by mistake and hosts that don't spoof, not a
  determined attacker. Pure data: no process.
  """

  import Bitwise

  @max_entries 32

  @opaque t :: [{non_neg_integer(), non_neg_integer()}]

  @doc """
  Compiles `entries` (a list of address or `address/prefix` strings, at
  most #{@max_entries}); `{:error, {:bad_source, entry}}` for one that
  isn't IPv4 dotted-quad notation with an optional prefix of 0..32.
  """
  @spec new(term()) :: {:ok, t()} | {:error, {:bad_source, term()} | :too_many}
  def new(entries) when is_list(entries) and length(entries) <= @max_entries do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case entry(entry) do
        {:ok, net} -> {:cont, {:ok, [net | acc]}}
        :error -> {:halt, {:error, {:bad_source, entry}}}
      end
    end)
    |> case do
      {:ok, nets} -> {:ok, Enum.reverse(nets)}
      error -> error
    end
  end

  def new(entries) when is_list(entries), do: {:error, :too_many}
  def new(other), do: {:error, {:bad_source, other}}

  @doc "Whether `ip` may send: always for an empty list."
  @spec allowed?(t(), :inet.ip_address()) :: boolean()
  def allowed?([], _ip), do: true

  def allowed?(nets, {a, b, c, d}) do
    ip = a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
    Enum.any?(nets, fn {net, mask} -> (ip &&& mask) == net end)
  end

  def allowed?(_nets, _ipv6), do: false

  @doc "The most entries `new/1` accepts."
  @spec max_entries() :: pos_integer()
  def max_entries, do: @max_entries

  defp entry(string) when is_binary(string) and byte_size(string) <= 18 do
    {address, prefix} =
      case String.split(string, "/") do
        [address] -> {address, "32"}
        [address, prefix] -> {address, prefix}
        _ -> {nil, nil}
      end

    with true <- is_binary(address),
         {:ok, {a, b, c, d}} <- :inet.parse_strict_address(:binary.bin_to_list(address)),
         true <- String.match?(prefix, ~r/\A[0-9]{1,2}\z/),
         {bits, ""} when bits in 0..32 <- Integer.parse(prefix) do
      mask = bnot(0xFFFFFFFF >>> bits) &&& 0xFFFFFFFF
      {:ok, {(a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d) &&& mask, mask}}
    else
      _ -> :error
    end
  end

  defp entry(_other), do: :error
end
