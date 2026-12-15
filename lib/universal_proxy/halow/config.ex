defmodule UniversalProxy.HaLow.Config do
  @moduledoc """
  Validation and rendering of `hostapd_s1g` / `wpa_supplicant_s1g` config
  files for the Morse Micro HaLow adapter. Pure; WPA3-SAE only (no open or
  OWE mode).

  Inputs are atom-keyed maps; unknown keys are dropped and string keys are
  not accepted (callers convert form params to known atoms themselves —
  nothing here creates atoms). Validation returns `{:ok, normalized}` or
  `{:error, {field, reason}}`, and is idempotent on its own output.

  ## Injection safety

    * SSIDs are 1-32 bytes and are always rendered as lower-case hex
      (`ssid2=` for hostapd, unquoted `ssid=` for wpa_supplicant), so no
      byte of the SSID reaches the file raw.
    * Passphrases are printable ASCII (0x20-0x7E), 8-63 chars, with no
      leading or trailing space, no `"` and no `\\` (the wpa_supplicant
      value is quoted, and the same rule applies to hostapd so one
      passphrase works in either role), and no `|mac=`, `|vlanid=` or
      `|id=` (hostapd parses those as `sae_password` options).
    * `interface` and `bridge` match `[A-Za-z0-9_.-]{1,15}`;
      `ctrl_interface` is an absolute path without control characters,
      whitespace or `#`.
    * Everything else (country, channel plan, counts) is checked against
      closed sets or integer ranges.
  """

  alias UniversalProxy.HaLow.Channels

  @typedoc "Validated access-point settings."
  @type ap :: %{
          required(:ssid) => String.t(),
          required(:passphrase) => String.t(),
          required(:country) => String.t(),
          required(:width_mhz) => Channels.width_mhz(),
          required(:channel) => pos_integer(),
          required(:op_class) => pos_integer(),
          required(:primary_width_mhz) => 1 | 2,
          required(:primary_index) => non_neg_integer(),
          required(:hidden?) => boolean(),
          required(:max_sta) => pos_integer(),
          optional(:interface) => String.t(),
          optional(:ctrl_interface) => String.t(),
          optional(:bridge) => String.t()
        }

  @typedoc "Validated station (client) settings."
  @type client :: %{
          required(:ssid) => String.t(),
          required(:passphrase) => String.t(),
          required(:country) => String.t(),
          optional(:ctrl_interface) => String.t()
        }

  @typedoc "Validation failure: the offending field and why."
  @type error :: {:error, {atom(), atom()}}

  @default_max_sta 8
  @max_sta_limit 32
  @name_re ~r/\A[A-Za-z0-9_.-]{1,15}\z/
  @path_re ~r/\A\/[A-Za-z0-9_.\/-]*\z/
  @pass_options ["|mac=", "|vlanid=", "|id="]

  # -- Validation --

  @doc """
  Validates access-point settings.

  Required: `:ssid`, `:passphrase`, `:country`. The channel plan comes from
  `:width_mhz`, `:channel`, `:primary_width_mhz`, `:primary_index`, each
  defaulting to `Channels.default/1`. Optional: `:hidden?` (false),
  `:max_sta` (#{@default_max_sta}, 1..#{@max_sta_limit}), and the runtime
  names `:interface`, `:ctrl_interface`, `:bridge` (validated only when
  present; `hostapd/1` requires the first two).
  """
  @spec validate_ap(map()) :: {:ok, ap()} | error()
  def validate_ap(params) when is_map(params) do
    with {:ok, ssid} <- ssid(params),
         {:ok, pass} <- passphrase(params),
         {:ok, country} <- country(params),
         {:ok, plan} <- channel_plan(country, params),
         {:ok, hidden?} <- boolean(params, :hidden?, false),
         {:ok, max_sta} <- max_sta(params),
         {:ok, runtime} <- runtime_names(params, [:interface, :ctrl_interface, :bridge]) do
      {:ok,
       Map.merge(runtime, %{
         ssid: ssid,
         passphrase: pass,
         country: country,
         width_mhz: plan.width_mhz,
         channel: plan.channel,
         op_class: plan.op_class,
         primary_width_mhz: plan.primary_width_mhz,
         primary_index: plan.primary_index,
         hidden?: hidden?,
         max_sta: max_sta
       })}
    end
  end

  def validate_ap(_), do: {:error, {:params, :not_a_map}}

  @doc """
  Validates station settings: `:ssid`, `:passphrase`, `:country`, and an
  optional `:ctrl_interface` (required by `wpa_supplicant/1`).
  """
  @spec validate_client(map()) :: {:ok, client()} | error()
  def validate_client(params) when is_map(params) do
    with {:ok, ssid} <- ssid(params),
         {:ok, pass} <- passphrase(params),
         {:ok, country} <- country(params),
         {:ok, runtime} <- runtime_names(params, [:ctrl_interface]) do
      {:ok, Map.merge(runtime, %{ssid: ssid, passphrase: pass, country: country})}
    end
  end

  def validate_client(_), do: {:error, {:params, :not_a_map}}

  # -- Rendering --

  @doc """
  Renders a `hostapd_s1g` config. Validates `config` first (so a raw
  params map is fine) and raises `ArgumentError` when it is invalid or
  lacks `:interface` / `:ctrl_interface`. `:bridge` is emitted only when
  given.
  """
  @spec hostapd(map()) :: iodata()
  def hostapd(config) do
    ap = validated!(&validate_ap/1, config)
    interface = required!(ap, :interface)
    ctrl = required!(ap, :ctrl_interface)

    lines =
      [
        {"interface", interface},
        {"driver", "nl80211"},
        {"ctrl_interface", ctrl},
        {"ssid2", hex(ap.ssid)},
        {"country_code", ap.country},
        {"hw_mode", "a"},
        {"channel", ap.channel},
        {"op_class", ap.op_class},
        {"ieee80211ah", 1},
        {"s1g_prim_chwidth", if(ap.primary_width_mhz == 2, do: 1, else: 0)},
        {"s1g_prim_1mhz_chan_index", ap.primary_index},
        {"s1g_capab", "[SHORT-GI-ALL]"},
        {"beacon_int", 100},
        {"dtim_period", 2},
        {"wmm_enabled", 1},
        {"max_num_sta", ap.max_sta},
        {"ignore_broadcast_ssid", if(ap.hidden?, do: 1, else: 0)}
      ] ++
        bridge_line(ap) ++
        [
          {"auth_algs", 1},
          {"wpa", 2},
          {"wpa_key_mgmt", "SAE"},
          {"sae_password", ap.passphrase},
          {"ieee80211w", 2},
          {"rsn_pairwise", "CCMP"}
        ]

    Enum.map(lines, fn {k, v} -> [k, "=", to_string(v), "\n"] end)
  end

  @doc """
  Renders a `wpa_supplicant_s1g` config with one SAE network. Validates
  first; raises `ArgumentError` when invalid or `:ctrl_interface` is
  missing.
  """
  @spec wpa_supplicant(map()) :: iodata()
  def wpa_supplicant(config) do
    client = validated!(&validate_client/1, config)
    ctrl = required!(client, :ctrl_interface)

    [
      "ctrl_interface=#{ctrl}\n",
      "country=#{client.country}\n",
      "update_config=0\n",
      "network={\n",
      "\tssid=#{hex(client.ssid)}\n",
      "\tkey_mgmt=SAE\n",
      "\tsae_password=\"#{client.passphrase}\"\n",
      "\tieee80211w=2\n",
      "\tproto=RSN\n",
      "\tpairwise=CCMP\n",
      "\tscan_ssid=1\n",
      "}\n"
    ]
  end

  # -- Helpers --

  defp bridge_line(%{bridge: bridge}), do: [{"bridge", bridge}]
  defp bridge_line(_), do: []

  defp hex(binary), do: Base.encode16(binary, case: :lower)

  defp validated!(validator, config) do
    case validator.(config) do
      {:ok, valid} -> valid
      {:error, reason} -> raise ArgumentError, "invalid HaLow config: #{inspect(reason)}"
    end
  end

  defp required!(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "invalid HaLow config: #{inspect({key, :missing})}"
    end
  end

  defp ssid(params) do
    case Map.get(params, :ssid) do
      nil -> {:error, {:ssid, :missing}}
      ssid when is_binary(ssid) and byte_size(ssid) in 1..32 -> {:ok, ssid}
      ssid when is_binary(ssid) -> {:error, {:ssid, :bad_length}}
      _ -> {:error, {:ssid, :not_a_string}}
    end
  end

  defp passphrase(params) do
    case Map.get(params, :passphrase) do
      nil -> {:error, {:passphrase, :missing}}
      pass when is_binary(pass) -> check_passphrase(pass)
      _ -> {:error, {:passphrase, :not_a_string}}
    end
  end

  defp check_passphrase(pass) do
    cond do
      byte_size(pass) not in 8..63 ->
        {:error, {:passphrase, :bad_length}}

      not printable_ascii?(pass) ->
        {:error, {:passphrase, :invalid_character}}

      String.contains?(pass, ["\"", "\\"]) ->
        {:error, {:passphrase, :invalid_character}}

      String.starts_with?(pass, " ") or String.ends_with?(pass, " ") ->
        {:error, {:passphrase, :edge_space}}

      String.contains?(pass, @pass_options) ->
        {:error, {:passphrase, :reserved_sequence}}

      true ->
        {:ok, pass}
    end
  end

  defp printable_ascii?(<<>>), do: true
  defp printable_ascii?(<<c, rest::binary>>) when c in 0x20..0x7E, do: printable_ascii?(rest)
  defp printable_ascii?(_), do: false

  defp country(params) do
    case Map.get(params, :country) do
      nil ->
        {:error, {:country, :missing}}

      country ->
        if Channels.supported_country?(country),
          do: {:ok, country},
          else: {:error, {:country, :unsupported}}
    end
  end

  defp channel_plan(country, params) do
    default = Channels.default(country) || %{}

    plan =
      Map.new([:width_mhz, :channel, :primary_width_mhz, :primary_index], fn key ->
        {key, Map.get(params, key, Map.get(default, key))}
      end)

    selection = Map.put(plan, :country, country)

    case first_bad_field(selection) do
      nil -> {:ok, Map.put(plan, :op_class, Channels.op_class(country, plan.width_mhz))}
      field -> {:error, {field, :invalid}}
    end
  end

  # Pin the failure on the most specific field so the UI can point at it.
  defp first_bad_field(sel) do
    cond do
      Channels.valid?(sel) ->
        nil

      Channels.op_class(sel.country, sel.width_mhz) == nil ->
        :width_mhz

      sel.channel not in Channels.channels(sel.country, sel.width_mhz) ->
        :channel

      sel.primary_width_mhz not in [1, 2] or (sel.primary_width_mhz == 2 and sel.width_mhz == 1) ->
        :primary_width_mhz

      true ->
        :primary_index
    end
  end

  defp boolean(params, key, default) do
    case Map.get(params, key, default) do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, {key, :not_a_boolean}}
    end
  end

  defp max_sta(params) do
    case Map.get(params, :max_sta, @default_max_sta) do
      n when is_integer(n) and n in 1..@max_sta_limit -> {:ok, n}
      _ -> {:error, {:max_sta, :out_of_range}}
    end
  end

  defp runtime_names(params, keys) do
    Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, acc} ->
      case Map.fetch(params, key) do
        :error -> {:cont, {:ok, acc}}
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, value} -> check_runtime(key, value, acc)
      end
    end)
  end

  defp check_runtime(key, value, acc) do
    regex = if key == :ctrl_interface, do: @path_re, else: @name_re

    if is_binary(value) and Regex.match?(regex, value) and not String.contains?(value, ".."),
      do: {:cont, {:ok, Map.put(acc, key, value)}},
      else: {:halt, {:error, {key, :invalid}}}
  end
end
