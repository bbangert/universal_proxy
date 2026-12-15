defmodule UniversalProxyWeb.HaLowForm do
  @moduledoc """
  Draft state for the Wi-Fi HaLow drawer on the Overview tab. Pure.

  A draft is built from the redacted settings (`UniversalProxy.HaLow.settings/0`)
  and edited by form events; `changes/2` turns it into the partial update
  `UniversalProxy.HaLow.put_settings/1` takes — only the changed top-level
  keys and only the section for the draft's mode.

  Field validation reuses `UniversalProxy.HaLow.Config` (the rules the
  daemon config renderers apply), probing one field at a time with
  placeholder values the way `UniversalProxy.HaLow.Settings` does, so the
  drawer and the store cannot disagree on what is valid.

  Passphrases: the draft holds only what the user typed in this session
  (`""` when nothing). A stored passphrase never enters the draft — the
  redacted settings carry `passphrase_set?` only.

  Field keys are `:mode`, `:country`, `:general` and `{:ap | :client, field}`.
  """

  alias UniversalProxy.HaLow.{Channels, Config}

  @probe_ssid "x"
  @probe_pass "placeholder"
  @fallback_country "US"

  @type section :: :ap | :client
  @type field_key :: :mode | :country | :general | {section(), atom()}
  @type draft :: %{
          mode: :off | :ap | :client,
          country: String.t(),
          ap: map(),
          client: map()
        }

  # ── Building ──────────────────────────────────────────────────────────

  @doc "A draft mirroring the redacted `settings` (no passphrase typed)."
  @spec new(map()) :: draft()
  def new(settings) when is_map(settings) do
    country = Map.get(settings, :country) || @fallback_country
    default = Channels.default(country) || Channels.default(@fallback_country)
    ap = Map.get(settings, :ap) || %{}
    client = Map.get(settings, :client) || %{}

    %{
      mode: Map.get(settings, :mode, :off),
      country: country,
      ap: %{
        ssid: Map.get(ap, :ssid) || "",
        passphrase: "",
        width_mhz: Map.get(ap, :width_mhz) || default.width_mhz,
        channel: Map.get(ap, :channel) || default.channel,
        primary_width_mhz: Map.get(ap, :primary_width_mhz) || default.primary_width_mhz,
        primary_index: Map.get(ap, :primary_index) || default.primary_index
      },
      client: %{ssid: Map.get(client, :ssid) || "", passphrase: ""}
    }
  end

  @doc """
  Set the draft's mode. A change of mode forgets typed passphrases: the
  passphrase inputs are client-owned and come back empty when their section
  is shown again, so the draft must not keep a value the page no longer has.
  """
  @spec put_mode(draft(), :off | :ap | :client) :: draft()
  def put_mode(%{mode: mode} = draft, mode), do: draft

  def put_mode(draft, mode) when mode in [:off, :ap, :client],
    do: %{clear_passphrase(clear_passphrase(draft, :ap), :client) | mode: mode}

  @doc "The mode for a form value; `:error` for anything else."
  @spec parse_mode(term()) :: {:ok, :off | :ap | :client} | :error
  def parse_mode("off"), do: {:ok, :off}
  def parse_mode("ap"), do: {:ok, :ap}
  def parse_mode("client"), do: {:ok, :client}
  def parse_mode(_), do: :error

  @doc "The section for a form value; `:error` for anything else."
  @spec parse_section(term()) :: {:ok, section()} | :error
  def parse_section("ap"), do: {:ok, :ap}
  def parse_section("client"), do: {:ok, :client}
  def parse_section(_), do: :error

  @doc """
  Apply string-keyed form params to the draft. Unknown keys are ignored;
  a country, width or channel outside the channel tables is ignored. A
  width change moves the channel to the one nearest in frequency that the
  new width offers (and keeps the primary-channel placement legal).
  """
  @spec apply_params(draft(), map()) :: draft()
  def apply_params(draft, params) when is_map(params) do
    draft
    |> put_text(:ap, :ssid, params["ap_ssid"])
    |> put_text(:ap, :passphrase, params["ap_passphrase"])
    |> put_text(:client, :ssid, params["client_ssid"])
    |> put_text(:client, :passphrase, params["client_passphrase"])
    |> put_country(params["country"])
    |> put_channel(parse_int(params["ap_channel"]))
    |> put_width(parse_int(params["ap_width"]))
  end

  @doc "Forget a typed passphrase for `section`."
  @spec clear_passphrase(draft(), section()) :: draft()
  def clear_passphrase(draft, section), do: put_in(draft, [section, :passphrase], "")

  @doc "The field key a form input name stands for, or `nil`."
  @spec field_for_input(term()) :: field_key() | nil
  def field_for_input("ap_ssid"), do: {:ap, :ssid}
  def field_for_input("ap_passphrase"), do: {:ap, :passphrase}
  def field_for_input("ap_width"), do: {:ap, :width_mhz}
  def field_for_input("ap_channel"), do: {:ap, :channel}
  def field_for_input("client_ssid"), do: {:client, :ssid}
  def field_for_input("client_passphrase"), do: {:client, :passphrase}
  def field_for_input("country"), do: :country
  def field_for_input(_), do: nil

  defp put_text(draft, _section, _key, value) when not is_binary(value), do: draft
  defp put_text(draft, section, key, value), do: put_in(draft, [section, key], value)

  defp put_country(draft, country) do
    if Channels.supported_country?(country) and country != draft.country do
      draft = %{draft | country: country}

      if draft.ap.channel in Channels.channels(country, draft.ap.width_mhz),
        do: draft,
        else: %{draft | ap: Map.merge(draft.ap, plan(Channels.default(country)))}
    else
      draft
    end
  end

  defp put_channel(draft, channel) do
    if is_integer(channel) and channel in Channels.channels(draft.country, draft.ap.width_mhz),
      do: put_in(draft, [:ap, :channel], channel),
      else: draft
  end

  defp put_width(draft, width) do
    if width in Channels.widths(draft.country) and width != draft.ap.width_mhz do
      channels = Channels.channels(draft.country, width)
      channel = nearest(channels, draft.ap.channel)
      prim_width = if width == 1, do: 1, else: 2
      prim_index = if draft.ap.primary_index < width, do: draft.ap.primary_index, else: 0

      %{
        draft
        | ap: %{
            draft.ap
            | width_mhz: width,
              channel: channel,
              primary_width_mhz: prim_width,
              primary_index: prim_index
          }
      }
    else
      draft
    end
  end

  # Channel numbers are proportional to centre frequency, so the nearest
  # number is the nearest frequency; ties go to the lower channel.
  defp nearest(channels, current) when is_integer(current),
    do: Enum.min_by(channels, &{abs(&1 - current), &1})

  defp nearest([first | _], _current), do: first

  defp plan(selection),
    do: Map.take(selection, [:width_mhz, :channel, :primary_width_mhz, :primary_index])

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_int(_), do: nil

  # ── Diff ──────────────────────────────────────────────────────────────

  @doc """
  The partial update for `put_settings/1`: changed `:mode` / `:country`,
  plus the changed fields of the section the draft's mode uses (none for
  `:off`). A passphrase is included only when one was typed; an emptied
  SSID is sent as `nil`. `%{}` when nothing changed.
  """
  @spec changes(draft(), map()) :: map()
  def changes(draft, settings) do
    %{}
    |> put_changed(:mode, draft.mode, Map.get(settings, :mode))
    |> put_changed(:country, draft.country, Map.get(settings, :country))
    |> put_section(draft, settings)
  end

  defp put_section(params, %{mode: :ap} = draft, settings) do
    saved = Map.get(settings, :ap) || %{}

    section =
      %{}
      |> put_changed(:ssid, blank_to_nil(draft.ap.ssid), Map.get(saved, :ssid))
      |> put_passphrase(draft.ap.passphrase)
      |> put_changed(:width_mhz, draft.ap.width_mhz, Map.get(saved, :width_mhz))
      |> put_changed(:channel, draft.ap.channel, Map.get(saved, :channel))
      |> put_changed(
        :primary_width_mhz,
        draft.ap.primary_width_mhz,
        Map.get(saved, :primary_width_mhz)
      )
      |> put_changed(:primary_index, draft.ap.primary_index, Map.get(saved, :primary_index))

    put_nonempty(params, :ap, section)
  end

  defp put_section(params, %{mode: :client} = draft, settings) do
    saved = Map.get(settings, :client) || %{}

    section =
      %{}
      |> put_changed(:ssid, blank_to_nil(draft.client.ssid), Map.get(saved, :ssid))
      |> put_passphrase(draft.client.passphrase)

    put_nonempty(params, :client, section)
  end

  defp put_section(params, _draft, _settings), do: params

  defp put_changed(map, _key, same, same), do: map
  defp put_changed(map, key, value, _saved), do: Map.put(map, key, value)

  defp put_passphrase(map, ""), do: map
  defp put_passphrase(map, value), do: Map.put(map, :passphrase, value)

  defp put_nonempty(params, _key, section) when map_size(section) == 0, do: params
  defp put_nonempty(params, key, section), do: Map.put(params, key, section)

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  @doc """
  Whether saving the draft turns the bridged access point on or off —
  either moves the device's own address onto (or off) the bridge.
  """
  @spec bridge_change?(draft(), map()) :: boolean()
  def bridge_change?(draft, settings), do: draft.mode == :ap != (Map.get(settings, :mode) == :ap)

  # ── Validation ────────────────────────────────────────────────────────

  @doc """
  Validation errors for the draft's active section (and the country), as
  `%{field_key => reason}` using `Config`'s reasons. A missing SSID or
  passphrase is `:missing`; a stored passphrase satisfies the requirement.
  """
  @spec validate(draft(), map()) :: %{optional(field_key()) => atom()}
  def validate(draft, settings) do
    errors =
      if Channels.supported_country?(draft.country),
        do: %{},
        else: %{country: :unsupported}

    case draft.mode do
      :ap ->
        errors
        |> check_credentials(:ap, draft.ap, settings)
        |> check_plan(draft)

      :client ->
        check_credentials(errors, :client, draft.client, settings)

      _off ->
        errors
    end
  end

  defp check_credentials(errors, section, fields, settings) do
    stored? = get_in(settings, [section, :passphrase_set?]) == true

    errors
    |> put_error({section, :ssid}, ssid_error(fields.ssid))
    |> put_error({section, :passphrase}, passphrase_error(fields.passphrase, stored?))
  end

  defp ssid_error(""), do: :missing

  defp ssid_error(ssid) do
    %{ssid: ssid, passphrase: @probe_pass, country: @fallback_country}
    |> Config.validate_client()
    |> reason()
  end

  defp passphrase_error("", true), do: nil
  defp passphrase_error("", false), do: :missing

  defp passphrase_error(pass, _stored?) do
    %{ssid: @probe_ssid, passphrase: pass, country: @fallback_country}
    |> Config.validate_client()
    |> reason()
  end

  defp check_plan(errors, draft) do
    params =
      draft.ap
      |> Map.take([:width_mhz, :channel, :primary_width_mhz, :primary_index])
      |> Map.merge(%{ssid: @probe_ssid, passphrase: @probe_pass, country: draft.country})

    case Config.validate_ap(params) do
      {:ok, _} -> errors
      {:error, {:channel, reason}} -> Map.put(errors, {:ap, :channel}, reason)
      {:error, {:country, reason}} -> Map.put(errors, :country, reason)
      {:error, {_plan_field, reason}} -> Map.put(errors, {:ap, :width_mhz}, reason)
    end
  end

  defp reason({:ok, _}), do: nil
  defp reason({:error, {_field, reason}}), do: reason

  defp put_error(errors, _key, nil), do: errors
  defp put_error(errors, key, reason), do: Map.put(errors, key, reason)

  @doc """
  The validation errors to show: everything except `:missing`, which only
  shows once the field was touched or `show_missing?` is set (the mode was
  just switched, so the user needs to know what the new mode needs).
  Values are user-facing copy.
  """
  @spec visible_errors(map(), MapSet.t(), boolean()) :: %{optional(field_key()) => String.t()}
  def visible_errors(errors, touched, show_missing?) do
    for {key, reason} <- errors,
        reason != :missing or show_missing? or MapSet.member?(touched, key),
        into: %{},
        do: {key, field_copy(key, reason)}
  end

  # ── Copy ──────────────────────────────────────────────────────────────

  # User-facing copy for a validation reason on a field.
  defp field_copy({_section, :ssid}, :missing), do: "Enter a network name."
  defp field_copy({_section, :ssid}, :bad_length), do: "Network name must be 1–32 bytes."
  defp field_copy({_section, :ssid}, :invalid_utf8), do: "Network name must be valid text."
  defp field_copy({_section, :ssid}, _reason), do: "Enter a valid network name."
  defp field_copy({_section, :passphrase}, :missing), do: "Enter a passphrase."

  defp field_copy({_section, :passphrase}, :bad_length),
    do: "Passphrase must be 8–63 characters."

  defp field_copy({_section, :passphrase}, :invalid_character),
    do: ~s(Use printable ASCII characters only, without " or \\.)

  defp field_copy({_section, :passphrase}, :edge_space),
    do: "Passphrase can't start or end with a space."

  defp field_copy({_section, :passphrase}, :pipe), do: "Passphrase can't contain |."

  defp field_copy({_section, :passphrase}, _reason), do: "Enter a valid passphrase."
  defp field_copy({:ap, :width_mhz}, _reason), do: "Pick a supported channel width."
  defp field_copy({:ap, :channel}, _reason), do: "Pick a channel available at this width."
  defp field_copy(:country, _reason), do: "That country isn't supported."
  defp field_copy(:mode, _reason), do: "That mode isn't available."
  defp field_copy(_key, _reason), do: "Check this value."

  @doc """
  Where to show a `put_settings/1` error and what to say:
  `{field_key, copy}`. Never echoes the error term.
  """
  @spec save_error(term()) :: {field_key(), String.t()}
  def save_error(:timeout),
    do:
      {:general,
       "The device didn't answer in time. The change may still have been saved — " <>
         "close and reopen this panel to check."}

  def save_error(:unavailable),
    do: {:general, "Wi-Fi HaLow settings are unavailable right now. Try again in a moment."}

  def save_error(:not_persisted),
    do: {:general, "The settings couldn't be written to storage. Nothing was changed."}

  def save_error({:mode, reason}), do: {:mode, field_copy(:mode, reason)}
  def save_error({:country, reason}), do: {:country, field_copy(:country, reason)}

  def save_error({{section, field} = key, reason})
      when section in [:ap, :client] and field in [:ssid, :passphrase],
      do: {key, field_copy(key, reason)}

  def save_error({{:ap, field} = key, reason}) when field in [:width_mhz, :channel],
    do: {key, field_copy(key, reason)}

  def save_error({{:ap, field}, _reason}) when field in [:primary_width_mhz, :primary_index],
    do: {{:ap, :width_mhz}, "The primary channel doesn't fit this width. Pick the width again."}

  def save_error({{:ap, :topology}, _reason}),
    do: {:general, "This access point topology isn't supported."}

  def save_error(_reason),
    do: {:general, "The settings couldn't be saved. Check the values and try again."}
end
