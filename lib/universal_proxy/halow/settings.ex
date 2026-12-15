defmodule UniversalProxy.HaLow.Settings do
  @moduledoc """
  DETS-backed persistence for the Wi-Fi HaLow configuration.

  One record under a fixed key, always read back merged over the defaults
  (so a field added later reads its default from an older file):

      %{
        version: 1,
        mode: :off | :ap | :client,
        country: "US",
        ap: %{ssid: nil, passphrase: nil, width_mhz: 8, channel: 28,
              primary_width_mhz: 2, primary_index: 0, hidden?: false,
              max_sta: 8, topology: :bridged | :routed},
        client: %{ssid: nil, passphrase: nil}
      }

  The AP channel defaults come from `UniversalProxy.HaLow.Channels.default/1`
  for the default country.

  ## Secrets

  The passphrases are stored in the clear (`hostapd_s1g` and
  `wpa_supplicant_s1g` need them verbatim). Only `get_unredacted/1`
  returns them — it exists for `UniversalProxy.HaLow.Server`, which renders
  the daemon configs. `get/1` and the `"halow:settings"` broadcast carry
  `passphrase_set?: boolean()` in their place. Never log or inspect the
  unredacted map.

  ## Updates

  `put/2` takes a partial update — `%{mode: :ap, ap: %{ssid: "x"}}` —
  merges it over the stored record and validates the result:

    * keys must be the schema's atoms; anything else (string keys
      included) is `{:error, {:unknown_field, key}}` — nothing here
      creates atoms;
    * `mode` and `country` come from closed sets, `topology` too;
    * every provided field must be individually sane (the same rules
      `UniversalProxy.HaLow.Config` applies), even in the section for the
      inactive mode;
    * the section for the resulting mode must be complete:
      `Config.validate_ap/1` for `:ap`, `Config.validate_client/1` for
      `:client`. A section for the inactive mode may stay incomplete.

  A key that is absent keeps the stored value; an explicit `nil` clears
  an optional field (ssid / passphrase), which only validates while that
  section is not the active one.

  Errors are `{:error, {field, reason}}` (`field` is `:mode`, `:country`,
  or `{:ap | :client, key}`) or `{:error, :not_persisted}` when the DETS
  write failed (the stored record is then unchanged). On success the
  redacted settings are broadcast as `{:halow_settings_changed, redacted}`
  on `"halow:settings"` — unless the update changed nothing, which is `:ok`
  without a write or a broadcast.

  SSIDs must also be valid UTF-8 (`{:error, {{section, :ssid},
  :invalid_utf8}}`): they are displayed and JSON-encoded.

  ## File

  `/data/halow_settings.dets` on Nerves, `_build/` on the host. Restricted
  to 0600 at open; a `chmod` that fails stops `init/1` with
  `{:chmod_failed, reason}` rather than serving a passphrase store other
  users can read (the `UniversalProxy.Storage.Settings` posture). Every
  write goes through the `:persist_fun` seam and is followed by
  `:dets.sync/1`.

  Test options for `start_link/1`: `:name` (`nil` for none), `:table`,
  `:dets_path`, `:pubsub`, `:persist_fun`
  (`(table, record -> :ok | {:error, term()})`) and `:chmod_fun`
  (`(path, mode -> :ok | {:error, term()})`).
  """

  use GenServer

  require Logger

  alias UniversalProxy.HaLow.{Channels, Config}

  @default_table :halow_settings
  @key :settings
  @topic "halow:settings"
  @pubsub UniversalProxy.PubSub

  @default_country "US"
  @modes [:off, :ap, :client]
  @topologies [:bridged, :routed]

  @plan_keys [:width_mhz, :channel, :primary_width_mhz, :primary_index]
  @ap_keys [:ssid, :passphrase, :hidden?, :max_sta, :topology | @plan_keys]
  @client_keys [:ssid, :passphrase]
  @top_keys [:mode, :country, :ap, :client]

  # Placeholders that satisfy `Config` so a single provided field can be
  # checked by itself with the exact rules the renderers use.
  @probe_ssid "x"
  @probe_pass "placeholder"

  @type mode :: :off | :ap | :client
  @type topology :: :bridged | :routed

  @typedoc "The stored settings, passphrases included. Never log this."
  @type t :: %{
          version: 1,
          mode: mode(),
          country: String.t(),
          ap: map(),
          client: map()
        }

  @typedoc "`t()` with each `:passphrase` replaced by `:passphrase_set?`."
  @type redacted :: map()

  @type error :: {:error, {atom() | {atom(), term()}, atom()} | :not_persisted}

  # -- Client API --

  def start_link(opts \\ []) do
    gen_opts =
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  def child_spec(opts) do
    %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "The PubSub topic settings changes are broadcast on."
  @spec topic() :: String.t()
  def topic, do: @topic

  # The defaults every stored record is merged over.
  defp defaults do
    plan = Map.take(Channels.default(@default_country), @plan_keys)

    %{
      version: 1,
      mode: :off,
      country: @default_country,
      ap:
        Map.merge(plan, %{
          ssid: nil,
          passphrase: nil,
          hidden?: false,
          max_sta: 8,
          topology: :bridged
        }),
      client: %{ssid: nil, passphrase: nil}
    }
  end

  @doc "The settings with passphrases replaced by `passphrase_set?`."
  @spec get(GenServer.server()) :: redacted()
  def get(server \\ __MODULE__), do: GenServer.call(server, :get)

  @doc """
  The settings **with** passphrases, for `UniversalProxy.HaLow.Server` to
  render daemon configs. Never log, inspect or broadcast the result.
  """
  @spec get_unredacted(GenServer.server(), timeout()) :: t()
  def get_unredacted(server \\ __MODULE__, timeout \\ 5_000),
    do: GenServer.call(server, :get_unredacted, timeout)

  @doc "Validate, persist and broadcast a partial update; see the moduledoc."
  @spec put(GenServer.server(), map()) :: :ok | error()
  def put(server \\ __MODULE__, params) when is_map(params),
    do: GenServer.call(server, {:put, params})

  # -- Server callbacks --

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    table_name = Keyword.get(opts, :table, @default_table)
    path = Keyword.get(opts, :dets_path) || dets_path()
    chmod_fun = Keyword.get(opts, :chmod_fun, &File.chmod/2)
    File.mkdir_p!(Path.dirname(path))

    case :dets.open_file(table_name, file: to_charlist(path), type: :set) do
      {:ok, table} ->
        # The record holds Wi-Fi passphrases in the clear.
        case chmod_fun.(path, 0o600) do
          :ok ->
            {:ok,
             %{
               table: table,
               pubsub: Keyword.get(opts, :pubsub, @pubsub),
               persist_fun: Keyword.get(opts, :persist_fun, &default_persist/2)
             }}

          {:error, reason} ->
            Logger.error(
              "HaLow settings store could not be restricted to 0600 (#{path}): " <>
                "#{inspect(reason)}; refusing to serve a world-readable passphrase store"
            )

            :dets.close(table)
            {:stop, {:chmod_failed, reason}}
        end

      {:error, reason} ->
        Logger.error("HaLow settings store failed to open #{path}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, %{table: table}), do: :dets.close(table)

  @impl true
  def handle_call(:get, _from, state), do: {:reply, redact(lookup(state.table)), state}

  def handle_call(:get_unredacted, _from, state), do: {:reply, lookup(state.table), state}

  def handle_call({:put, params}, _from, state) do
    current = lookup(state.table)

    with {:ok, merged} <- merge(current, params),
         :ok <- validate(merged, params) do
      persist_changed(state, current, merged)
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  # An update that changes nothing is neither written nor announced.
  defp persist_changed(state, current, current), do: {:reply, :ok, state}

  defp persist_changed(state, _current, merged) do
    previous = :dets.lookup(state.table, @key)

    case state.persist_fun.(state.table, {@key, merged}) do
      :ok ->
        broadcast(state, redact(merged))
        {:reply, :ok, state}

      {:error, reason} ->
        Logger.error("HaLow settings save failed: #{inspect(reason)}")
        restore(state.table, previous)
        {:reply, {:error, :not_persisted}, state}
    end
  end

  # A write can fail after the insert (the sync): the last committed record
  # stays authoritative, so a retry of the same update is not a no-op.
  defp restore(table, []), do: :dets.delete(table, @key)
  defp restore(table, [record]), do: :dets.insert(table, record)

  # -- Merge --

  defp merge(current, params) do
    Enum.reduce_while(params, {:ok, current}, fn
      {key, value}, {:ok, acc} when key in [:mode, :country] ->
        {:cont, {:ok, Map.put(acc, key, value)}}

      {section, value}, {:ok, acc} when section in [:ap, :client] and is_map(value) ->
        case merge_section(section, acc[section], value) do
          {:ok, merged} -> {:cont, {:ok, Map.put(acc, section, merged)}}
          error -> {:halt, error}
        end

      {section, _value}, _acc when section in [:ap, :client] ->
        {:halt, {:error, {section, :not_a_map}}}

      {key, _value}, _acc ->
        {:halt, {:error, {:unknown_field, field_name(key)}}}
    end)
  end

  defp merge_section(section, current, params) do
    allowed = if section == :ap, do: @ap_keys, else: @client_keys

    # Search pairs, not keys: a `nil` key must not read as "none found".
    case Enum.find(params, fn {key, _value} -> key not in allowed end) do
      nil -> {:ok, Map.merge(current, params)}
      {key, _value} -> {:error, {:unknown_field, {section, field_name(key)}}}
    end
  end

  # Only atoms the schema already names are ever echoed back; anything
  # else is reported generically so an error term can't carry input.
  defp field_name(key) when is_atom(key) and key in @top_keys, do: key
  defp field_name(key) when is_atom(key) and key in @ap_keys, do: key
  defp field_name(_key), do: :unknown

  # -- Validation --

  defp validate(merged, params) do
    with :ok <- check_mode(merged.mode),
         :ok <- check_country(merged.country),
         :ok <- check_ap_fields(merged, Map.get(params, :ap, %{})),
         :ok <- check_client_fields(merged, Map.get(params, :client, %{})) do
      check_active(merged)
    end
  end

  defp check_mode(mode) when mode in @modes, do: :ok
  defp check_mode(_), do: {:error, {:mode, :invalid}}

  defp check_country(country) do
    if Channels.supported_country?(country), do: :ok, else: {:error, {:country, :unsupported}}
  end

  # The channel plan is always complete (defaults fill it), so it is
  # checked as a whole even when untouched — a country change can
  # invalidate it.
  defp check_ap_fields(%{ap: ap, country: country}, provided) do
    with :ok <- check_optional(:ap, :ssid, provided, &probe_ssid/1),
         :ok <- check_optional(:ap, :passphrase, provided, &probe_pass/1),
         :ok <- check_topology(ap),
         :ok <- check_ap_scalars(ap) do
      check_plan(ap, country)
    end
  end

  defp check_client_fields(_merged, provided) do
    with :ok <- check_optional(:client, :ssid, provided, &probe_ssid/1) do
      check_optional(:client, :passphrase, provided, &probe_pass/1)
    end
  end

  defp check_optional(section, key, provided, checker) do
    case Map.fetch(provided, key) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, value} -> checker.(value) |> tag(section)
    end
  end

  # Config takes any 1-32 bytes (it renders SSIDs as hex), but the SSID is
  # also shown and JSON-encoded, so the store takes text only.
  defp probe_ssid(value) when is_binary(value) do
    if String.valid?(value),
      do:
        Config.validate_client(%{ssid: value, passphrase: @probe_pass, country: @default_country}),
      else: {:error, {:ssid, :invalid_utf8}}
  end

  defp probe_ssid(value) do
    Config.validate_client(%{ssid: value, passphrase: @probe_pass, country: @default_country})
  end

  defp probe_pass(value) do
    Config.validate_client(%{ssid: @probe_ssid, passphrase: value, country: @default_country})
  end

  defp check_topology(%{topology: topology}) when topology in @topologies, do: :ok
  defp check_topology(_), do: {:error, {{:ap, :topology}, :invalid}}

  defp check_ap_scalars(ap) do
    ap
    |> Map.take([:hidden?, :max_sta])
    |> Map.merge(%{ssid: @probe_ssid, passphrase: @probe_pass, country: @default_country})
    |> Config.validate_ap()
    |> tag(:ap)
  end

  defp check_plan(ap, country) do
    ap
    |> Map.take(@plan_keys)
    |> Map.merge(%{ssid: @probe_ssid, passphrase: @probe_pass, country: country})
    |> Config.validate_ap()
    |> tag(:ap)
  end

  defp check_active(%{mode: :ap} = merged) do
    merged.ap |> Map.delete(:topology) |> Map.put(:country, merged.country) |> active(:ap)
  end

  defp check_active(%{mode: :client} = merged) do
    merged.client |> Map.put(:country, merged.country) |> active(:client)
  end

  defp check_active(_), do: :ok

  defp active(params, :ap), do: params |> Config.validate_ap() |> tag(:ap)
  defp active(params, :client), do: params |> Config.validate_client() |> tag(:client)

  defp tag({:ok, _}, _section), do: :ok
  defp tag({:error, {:country, reason}}, _section), do: {:error, {:country, reason}}
  defp tag({:error, {field, reason}}, section), do: {:error, {{section, field}, reason}}

  # -- Storage --

  defp lookup(table) do
    defaults = defaults()

    case :dets.lookup(table, @key) do
      [{@key, stored}] when is_map(stored) ->
        %{
          defaults
          | mode: Map.get(stored, :mode, defaults.mode),
            country: Map.get(stored, :country, defaults.country),
            ap: merge_known(defaults.ap, Map.get(stored, :ap)),
            client: merge_known(defaults.client, Map.get(stored, :client))
        }

      _ ->
        defaults
    end
  end

  defp merge_known(defaults, stored) when is_map(stored),
    do: Map.merge(defaults, Map.take(stored, Map.keys(defaults)))

  defp merge_known(defaults, _), do: defaults

  defp redact(settings) do
    settings
    |> Map.update!(:ap, &redact_section/1)
    |> Map.update!(:client, &redact_section/1)
  end

  defp redact_section(section) do
    {pass, rest} = Map.pop(section, :passphrase)
    Map.put(rest, :passphrase_set?, is_binary(pass))
  end

  defp broadcast(state, redacted) do
    Phoenix.PubSub.broadcast(state.pubsub, @topic, {:halow_settings_changed, redacted})
  rescue
    ArgumentError -> :ok
  end

  defp default_persist(table, record) do
    with :ok <- :dets.insert(table, record), do: :dets.sync(table)
  end

  defp dets_path do
    if File.dir?("/data") do
      "/data/halow_settings.dets"
    else
      Path.join([File.cwd!(), "_build", "halow_settings.dets"])
    end
  end
end
