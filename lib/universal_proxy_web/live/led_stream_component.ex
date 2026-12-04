defmodule UniversalProxyWeb.LedStreamComponent do
  @moduledoc """
  LED stream card on the Bluetooth tab, below the Tuya mesh card
  (`UniversalProxyWeb.TuyaMeshComponent` renders it with the mesh's
  `bulbs` and `groups`): the settings of `UniversalProxy.LedStream.Store`
  and the live state of `LedStream.Hub` and `LedStream.Receivers`.

  Every Store, Hub and receiver call runs in `start_async/3`, never in
  the LiveView process (which the whole Bluetooth tab shares), each
  bounded by a short timeout, and only once connected. Until the
  settings are read, or while they can't be, the card says so and shows
  no settings controls: the defaults are never shown as if stored.

    * **Receive LED streams** (`enabled?`) and **Protocols** are written
      as soon as they change. The toggle carries the value it showed the
      user choosing. A refused or failed write re-renders the protocol
      checkboxes under a new form id, since the browser has already
      flipped the box the user clicked.
    * **Pixel map**: a draft (mirror or map, and an ordered list of
      lights: every bulb, a group or one bulb) that is saved or
      discarded, checked with `PixelMap.new/1` first so its errors name
      the light. A draft another writer saved as it is stops being a
      draft; one over a map changed elsewhere since it opened says so,
      and Save (replace it) or Discard (keep it) decides.
    * **Timing and sources**: Save sends only the fields that differ from
      what is stored, each checked first with `Store.validate/2`. A field
      the user is editing keeps its text when the stored settings change.

  One write runs at a time and the switch, checkboxes and Save buttons
  wait for it; edits made meanwhile are kept. A successful write is
  applied to what is shown at once and everything is read again, as it
  is on each Store change notice (another writer's newer value wins
  over this write's ack). The parent subscribes to
  `Store.topic/0` (a LiveComponent can't) and forwards each notice as
  `send_update(__MODULE__, id: id, settings_changed: true)`.

  Status is sampled one sample at a time, the next one an interval after
  the last came back. Rates come from two samples of the same Hub
  process; the radio budget is the share of the most sends the Hub can
  make (one per `send_interval_ms`).

  Tunable through the `:led_stream_ui` app env (for tests):
  `read_timeout_ms` (1 000), `write_timeout_ms` (2 000),
  `status_timeout_ms` (1 000), `status_interval_ms` (2 000) and `clock`
  (a 0-arity fun returning monotonic milliseconds).
  """

  use UniversalProxyWeb, :live_component

  require Logger

  import UniversalProxyWeb.Components.UI
  import UniversalProxyWeb.Components.Icons

  alias UniversalProxy.LedStream.{
    Hub,
    PixelMap,
    Playout,
    Receiver,
    Receivers,
    SourceFilter,
    Store
  }

  alias UniversalProxy.LedStream.Receivers.Manager
  alias UniversalProxy.TuyaBeaconMesh.Inventory

  @protocols [ddp: "DDP", e131: "E1.31"]
  @timing_fields ~w(delay_ms silence_ms window_ms allowed_sources)

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(bulbs: [], groups: [], started: false)
     # `nil` until read; `load_error` is `:loading` or why it failed.
     |> assign(settings: nil, load_error: :loading)
     # `nil` until a sample is in (see `sample/2`).
     |> assign(sample: nil, rates: nil, status_busy: false)
     # The write in flight: `nil` or `%{kind:, changes:}`.
     |> assign(writing: nil, rev: 0)
     |> assign(settings_msg: nil, settings_error: nil)
     # `map_base` is the stored map the draft was opened over.
     |> assign(map_draft: nil, map_base: nil, map_conflict: false, map_error: nil)
     |> assign(timing_params: %{}, timing_change: :unchanged, timing_form: nil)
     |> assign(timing_msg: nil, timing_error: nil)}
  end

  @impl true
  def update(%{settings_changed: true}, %{assigns: %{started: true}} = socket),
    do: {:ok, load_settings(socket)}

  def update(%{settings_changed: true}, socket), do: {:ok, socket}

  def update(%{refresh_status: true}, socket), do: {:ok, start_status(socket)}

  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if connected?(socket) and not socket.assigns.started,
      do: {:ok, socket |> assign(:started, true) |> load_settings() |> start_status()},
      else: {:ok, socket}
  end

  # ── Events ──────────────────────────────────────────────────────────────

  @impl true
  def handle_event("retry", _params, %{assigns: %{settings: nil}} = socket),
    do: {:noreply, socket |> assign(:load_error, :loading) |> load_settings()}

  def handle_event("toggle_enabled", %{"on" => on}, %{assigns: %{settings: %{}}} = socket)
      when on in ["true", "false"],
      do: {:noreply, write(socket, :enabled, %{enabled?: on == "true"})}

  def handle_event("set_protocols", params, %{assigns: %{settings: %{} = stored}} = socket) do
    case parse_protocols(Map.get(params, "protocols")) do
      [] ->
        {:noreply,
         socket
         |> assign(settings_msg: nil, settings_error: "Keep at least one protocol on.")
         |> bump()}

      protocols when protocols == stored.protocols ->
        {:noreply, bump(socket)}

      protocols ->
        {:noreply, write(socket, :protocols, %{protocols: protocols})}
    end
  end

  def handle_event("map_mode", %{"mode" => "mirror"}, %{assigns: %{settings: %{}}} = socket),
    do: {:noreply, edit_map(socket, &%{&1 | mode: :mirror})}

  def handle_event("map_mode", %{"mode" => "map"}, %{assigns: %{settings: %{}}} = socket),
    do: {:noreply, edit_map(socket, &%{&1 | mode: :map})}

  def handle_event("map_add", %{"dest" => key}, %{assigns: %{settings: %{}}} = socket)
      when is_binary(key) do
    case Enum.find(choices(socket.assigns, current_map(socket.assigns)), &(dest_key(&1) == key)) do
      nil -> {:noreply, socket}
      dest -> {:noreply, edit_map(socket, &%{&1 | pixels: &1.pixels ++ [dest]})}
    end
  end

  def handle_event("map_remove", %{"dest" => key}, %{assigns: %{settings: %{}}} = socket)
      when is_binary(key) do
    with_row(socket, key, fn i ->
      edit_map(socket, &%{&1 | pixels: List.delete_at(&1.pixels, i)})
    end)
  end

  def handle_event(
        "map_move",
        %{"dest" => key, "dir" => dir},
        %{assigns: %{settings: %{}}} = socket
      )
      when is_binary(key) and dir in ["up", "down"] do
    with_row(socket, key, fn i ->
      j = if dir == "up", do: i - 1, else: i + 1
      edit_map(socket, &%{&1 | pixels: swap(&1.pixels, i, j)})
    end)
  end

  def handle_event("map_discard", _params, socket),
    do: {:noreply, drop_draft(socket)}

  def handle_event(
        "map_save",
        _params,
        %{assigns: %{settings: %{}, map_draft: %{} = draft}} = socket
      ) do
    case PixelMap.new(draft) do
      {:ok, _map} -> {:noreply, write(socket, :map, %{pixel_map: draft})}
      {:error, reason} -> {:noreply, assign(socket, :map_error, pixel_map_error(reason))}
    end
  end

  def handle_event("timing_change", %{"timing" => params}, %{assigns: %{settings: %{}}} = socket)
      when is_map(params),
      do: {:noreply, edit_timing(socket, params)}

  def handle_event("timing_save", %{"timing" => params}, %{assigns: %{settings: %{}}} = socket)
      when is_map(params) do
    socket = edit_timing(socket, params)

    case socket.assigns.timing_change do
      {:ok, changes} -> {:noreply, write(socket, :timing, changes)}
      _ -> {:noreply, socket}
    end
  end

  # Before the settings are read, or a crafted event: nothing to do.
  def handle_event(event, _params, socket) do
    Logger.debug("LedStreamComponent: ignored event #{inspect(String.slice(event, 0, 40))}")
    {:noreply, socket}
  end

  # ── Async results ───────────────────────────────────────────────────────

  @impl true
  def handle_async(:settings, {:ok, {:ok, fresh}}, socket),
    do: {:noreply, apply_settings(socket, fresh)}

  # A failed re-read keeps what is shown.
  def handle_async(:settings, result, %{assigns: %{settings: nil}} = socket) do
    reason =
      case result do
        {:ok, {:error, reason}} -> reason
        {:exit, _reason} -> :unavailable
      end

    {:noreply, assign(socket, :load_error, reason)}
  end

  def handle_async(:settings, _failed, socket), do: {:noreply, socket}

  def handle_async(
        :write,
        result,
        %{assigns: %{writing: %{kind: kind, changes: changes}}} = socket
      ) do
    socket = assign(socket, :writing, nil)

    case result do
      {:ok, :ok} -> {:noreply, written(socket, kind, changes)}
      {:ok, {:error, reason}} -> {:noreply, write_failed(socket, kind, reason, changes)}
      {:exit, _reason} -> {:noreply, write_failed(socket, kind, :unavailable, changes)}
    end
  end

  def handle_async(:status, result, socket) do
    sample =
      case result do
        {:ok, sample} -> sample
        {:exit, _reason} -> %{hub_pid: nil, hub: nil, at: nil, receivers: nil, failed?: true}
      end

    send_update_after(socket.assigns.myself, %{refresh_status: true}, env(:status_interval_ms))

    {:noreply,
     assign(socket,
       sample: sample,
       rates: rates(socket.assigns.sample, sample),
       status_busy: false
     )}
  end

  # ── Settings ────────────────────────────────────────────────────────────

  # A newer read replaces one still out (`start_async/3`: the later wins).
  defp load_settings(socket) do
    timeout = env(:read_timeout_ms)
    start_async(socket, :settings, fn -> Store.fetch_settings(Store, timeout) end)
  end

  defp apply_settings(%{assigns: %{settings: nil}} = socket, fresh) do
    socket
    |> assign(settings: fresh, load_error: nil)
    |> put_timing_form(timing_params_for(fresh))
  end

  # A field whose text means the old stored value, however written,
  # follows the new one; an open map draft is kept, unless it is what was
  # stored, and flagged when the map under it changed.
  defp apply_settings(socket, fresh) do
    %{settings: old, timing_params: params} = socket.assigns
    shown_new = timing_params_for(fresh)

    rebased =
      Map.new(params, fn {field, text} ->
        if field_value(field, text) == {:ok, Map.fetch!(old, timing_key(field))},
          do: {field, Map.fetch!(shown_new, field)},
          else: {field, text}
      end)

    socket
    |> assign(:settings, fresh)
    |> put_timing_form(rebased)
    |> rebase_draft(fresh.pixel_map)
    |> bump()
  end

  defp rebase_draft(%{assigns: %{map_draft: nil}} = socket, _stored), do: socket

  # While a map is being saved the draft is measured against that map:
  # read before its ack it is no conflict, and any other map read
  # meanwhile is settled by the read that follows the ack.
  defp rebase_draft(%{assigns: %{writing: %{kind: :map, changes: changes}}} = socket, stored) do
    if stored == changes.pixel_map, do: saved_under_draft(socket, stored), else: socket
  end

  defp rebase_draft(%{assigns: %{map_draft: stored}} = socket, stored), do: drop_draft(socket)

  defp rebase_draft(%{assigns: %{map_base: base}} = socket, stored) when base != stored,
    do: assign(socket, :map_conflict, true)

  defp rebase_draft(socket, _stored), do: socket

  # One write at a time. The same change again (a second click sent from
  # the same render) is that write; another one meanwhile is refused (its
  # control re-rendered).
  defp write(%{assigns: %{writing: %{kind: kind, changes: changes}}} = socket, kind, changes),
    do: socket

  defp write(%{assigns: %{writing: %{}}} = socket, kind, _changes),
    do: show_write_error(socket, kind, "Another change is still being saved. Try again.")

  defp write(socket, kind, changes) do
    timeout = env(:write_timeout_ms)

    socket
    |> assign(writing: %{kind: kind, changes: changes})
    |> start_async(:write, fn -> Store.put_settings(changes, Store, timeout) end)
  end

  # The form and any map draft are what the user has now, which may
  # already be past what was saved: they are checked against the saved
  # values, not replaced by them. Another writer may have stored a newer
  # value since this write was read back, so everything is read again.
  defp written(socket, kind, changes) do
    settings = Map.merge(socket.assigns.settings, changes)

    socket =
      socket
      |> assign(settings: settings, settings_error: nil)
      |> put_timing_form(socket.assigns.timing_params)
      |> bump()
      |> load_settings()

    case kind do
      :timing ->
        assign(socket, timing_msg: "Saved.", timing_error: nil)

      :map ->
        socket
        |> saved_under_draft(changes.pixel_map)
        |> assign(
          :settings_msg,
          "Pixel map saved. A stream in progress switches to it after its bulbs are restored."
        )

      _toggle ->
        assign(socket, :settings_msg, nil)
    end
  end

  # A draft that is the saved map is done; one edited further stays a
  # draft over it.
  defp saved_under_draft(%{assigns: %{map_draft: nil}} = socket, _saved), do: socket
  defp saved_under_draft(%{assigns: %{map_draft: saved}} = socket, saved), do: drop_draft(socket)

  defp saved_under_draft(socket, saved),
    do: assign(socket, map_base: saved, map_conflict: false)

  # The Store holds something the form's own check didn't foresee: the
  # field it names shows its rule.
  defp write_failed(socket, :timing, {:bad_setting, key} = reason, changes) do
    field_errors = [{key, {setting_error(key, Map.get(changes, key)), []}}]

    socket
    |> assign(
      timing_form: timing_form(socket, socket.assigns.timing_params, field_errors),
      timing_error: write_error(reason)
    )
    |> bump()
  end

  defp write_failed(socket, kind, reason, _changes),
    do: show_write_error(socket, kind, write_error(reason))

  defp show_write_error(socket, :timing, text),
    do: socket |> assign(timing_msg: nil, timing_error: text) |> bump()

  defp show_write_error(socket, :map, text), do: socket |> assign(:map_error, text) |> bump()

  defp show_write_error(socket, _kind, text),
    do: socket |> assign(settings_msg: nil, settings_error: text) |> bump()

  # A new form id for the protocol checkboxes: the browser replaces the
  # form, so a box it flipped shows the stored state again.
  defp bump(socket), do: update(socket, :rev, &(&1 + 1))

  defp parse_protocols(values) when is_list(values) do
    for {protocol, _label} <- @protocols, Atom.to_string(protocol) in values, do: protocol
  end

  defp parse_protocols(_values), do: []

  # ── Pixel map ───────────────────────────────────────────────────────────

  defp current_map(%{map_draft: %{} = draft}), do: draft
  defp current_map(%{settings: %{pixel_map: map}}), do: map

  # A draft equal to the stored map is no draft. While a map is being
  # saved the draft is kept whatever it holds: the save will replace the
  # stored map, and the ack clears the draft only if it is what was saved.
  defp edit_map(socket, fun) do
    stored = socket.assigns.settings.pixel_map
    draft = fun.(current_map(socket.assigns))
    base = socket.assigns.map_base || stored

    if draft == stored and saving_map(socket.assigns) == nil,
      do: drop_draft(socket),
      else: assign(socket, map_draft: draft, map_base: base, map_error: nil)
  end

  defp saving_map(%{writing: %{kind: :map, changes: %{pixel_map: map}}}), do: map
  defp saving_map(_assigns), do: nil

  defp drop_draft(socket),
    do: assign(socket, map_draft: nil, map_base: nil, map_conflict: false, map_error: nil)

  # Rows are named by their light, not their place: a click sent from a
  # render the list has since moved past still acts on that light, and
  # one on a light no longer listed does nothing.
  defp with_row(socket, key, fun) do
    case Enum.find_index(current_map(socket.assigns).pixels, &(dest_key(&1) == key)) do
      nil -> {:noreply, socket}
      i -> {:noreply, fun.(i)}
    end
  end

  defp swap(list, i, j) when j >= 0 and j < length(list) do
    a = Enum.at(list, i)
    b = Enum.at(list, j)
    list |> List.replace_at(i, b) |> List.replace_at(j, a)
  end

  defp swap(list, _i, _j), do: list

  # Lights not yet in the map (however it names them): every bulb, then
  # the groups, then each bulb.
  defp choices(assigns, map) do
    taken = MapSet.new(map.pixels, &canonical(&1, assigns))
    groups = for g <- assigns.groups, do: {:group, g.local_id}
    bulbs = for b <- assigns.bulbs, do: {:node, b.mac}
    Enum.reject([:broadcast | groups ++ bulbs], &MapSet.member?(taken, &1))
  end

  # A bulb by MAC, a group by local id, when the mesh knows them.
  defp canonical({:node, who} = dest, assigns) do
    case {find_bulb(who, assigns.bulbs), Inventory.normalize_mac(who)} do
      {%{mac: mac}, _} -> {:node, mac}
      {nil, {:ok, mac}} -> {:node, mac}
      {nil, :error} -> dest
    end
  end

  defp canonical({:group, name} = dest, assigns) when is_binary(name) do
    case Enum.find(assigns.groups, &(&1.name == name)) do
      %{local_id: id} -> {:group, id}
      nil -> dest
    end
  end

  defp canonical(dest, _assigns), do: dest

  # As the backend resolves a bulb: by MAC however written, else by label.
  defp find_bulb(who, bulbs) do
    by_mac =
      case Inventory.normalize_mac(who) do
        {:ok, mac} -> Enum.find(bulbs, &(&1.mac == mac))
        :error -> nil
      end

    by_mac || Enum.find(bulbs, &(&1.label == who))
  end

  defp dest_key(:broadcast), do: "all"
  defp dest_key({:node, who}), do: "bulb:" <> who
  defp dest_key({:group, id}) when is_integer(id), do: "group:#{id}"
  defp dest_key({:group, name}), do: "group-name:" <> name

  # Stable across moves (a dest is listed once), and a valid id whatever
  # the name holds.
  defp dest_dom_id(id, dest), do: "#{id}-pixel-#{:erlang.phash2(dest_key(dest))}"

  defp dest_label(:broadcast, _assigns), do: "Every bulb"

  defp dest_label({:node, who}, assigns) do
    case find_bulb(who, assigns.bulbs) do
      %{label: label} when is_binary(label) -> label
      %{mac: mac} -> mac
      nil -> "#{who} (not in the mesh)"
    end
  end

  defp dest_label({:group, id}, assigns) when is_integer(id) do
    case Enum.find(assigns.groups, &(&1.local_id == id)) do
      %{name: name} when is_binary(name) -> name
      %{} -> "Group #{id}"
      nil -> "Group #{id} (not in the mesh)"
    end
  end

  defp dest_label({:group, name}, _assigns), do: "Group “#{name}”"

  defp dest_kind(:broadcast), do: "All"
  defp dest_kind({:node, _}), do: "Bulb"
  defp dest_kind({:group, _}), do: "Group"

  # ── Timing and sources ──────────────────────────────────────────────────

  defp timing_params_for(settings) do
    %{
      "delay_ms" => Integer.to_string(settings.delay_ms),
      "silence_ms" => Integer.to_string(settings.silence_ms),
      "window_ms" => if(settings.window_ms, do: Integer.to_string(settings.window_ms), else: ""),
      "allowed_sources" => Enum.join(settings.allowed_sources, "\n")
    }
  end

  # Only text fields are taken: anything else is ignored.
  defp edit_timing(socket, params) do
    typed =
      for {key, value} <- params,
          key in @timing_fields,
          is_binary(value),
          into: %{},
          do: {key, value}

    params = Map.merge(socket.assigns.timing_params, typed)
    socket |> assign(timing_msg: nil, timing_error: nil) |> put_timing_form(params)
  end

  # `timing_change`: `{:ok, changes}` for a valid entry that differs from
  # what is stored, `:unchanged`, or `{:error, errors}`.
  defp put_timing_form(socket, params) do
    change = timing_change(params, socket.assigns.settings)

    errors =
      case change do
        {:error, errors} -> for {field, msg} <- errors, do: {field, {msg, []}}
        _ -> []
      end

    assign(socket,
      timing_params: params,
      timing_change: change,
      timing_form: timing_form(socket, params, errors)
    )
  end

  defp timing_form(socket, params, errors),
    do: to_form(params, as: :timing, id: "#{socket.assigns.id}-timing", errors: errors)

  defp timing_change(params, stored) do
    parsed =
      for field <- @timing_fields, do: {timing_key(field), field_value(field, params[field])}

    errors =
      Enum.flat_map(parsed, fn
        {key, {:ok, value}} ->
          case Store.validate(%{key => value}, stored) do
            {:ok, _} -> []
            {:error, {:bad_setting, ^key}} -> [{key, setting_error(key, value)}]
          end

        {key, :error} ->
          [{key, "Enter a whole number of milliseconds."}]
      end)

    changes =
      for {key, {:ok, value}} <- parsed,
          Map.fetch!(stored, key) != value,
          into: %{},
          do: {key, value}

    cond do
      errors != [] -> {:error, errors}
      changes == %{} -> :unchanged
      true -> {:ok, changes}
    end
  end

  defp timing_key("delay_ms"), do: :delay_ms
  defp timing_key("silence_ms"), do: :silence_ms
  defp timing_key("window_ms"), do: :window_ms
  defp timing_key("allowed_sources"), do: :allowed_sources

  # What a field's text means, as stored: `{:ok, value}` or `:error`.
  defp field_value("window_ms", text), do: parse_window(text)
  defp field_value("allowed_sources", text), do: {:ok, parse_sources(text)}
  defp field_value(_ms_field, text), do: parse_int(text)

  defp parse_int(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_int(_text), do: :error

  defp parse_window(text) when is_binary(text) do
    if String.trim(text) == "", do: {:ok, nil}, else: parse_int(text)
  end

  defp parse_window(_text), do: :error

  defp parse_sources(text) when is_binary(text), do: String.split(text, ~r/[\s,]+/, trim: true)
  defp parse_sources(_text), do: []

  # ── Status ──────────────────────────────────────────────────────────────

  # One sample at a time: a refresh that finds one out is dropped (that
  # one schedules the next).
  defp start_status(%{assigns: %{status_busy: true}} = socket), do: socket

  defp start_status(socket) do
    timeout = env(:status_timeout_ms)
    clock = env(:clock)

    socket
    |> assign(:status_busy, true)
    |> start_async(:status, fn -> sample(timeout, clock) end)
  end

  # Only compared with the next sample's, never called: `nil` when no
  # Hub is registered.
  defp hub_identity do
    case GenServer.whereis(Hub) do
      pid when is_pid(pid) -> pid
      _not_running -> nil
    end
  end

  # `at` is read once the Hub answered, so it goes with its counters;
  # `hub_pid` tells a restarted Hub (counters from zero) from the last.
  defp sample(timeout, clock) do
    hub_pid = hub_identity()
    hub = Hub.status(Hub, timeout)
    at = clock.()

    %{hub_pid: hub_pid, hub: hub, at: at, receivers: Receivers.status(Manager, timeout)}
  end

  # Per-second rates from two samples of the same Hub process over some
  # time; `nil` otherwise, or when a counter went back.
  defp rates(%{hub: %{stats: old}, hub_pid: pid, at: t0}, %{
         hub: %{stats: new},
         hub_pid: pid,
         at: t1
       })
       when is_pid(pid) and t1 > t0 do
    deltas =
      Map.new([:frames_in, :aired, :sent], &{&1, Map.get(new, &1, 0) - Map.get(old, &1, 0)})

    if Enum.all?(Map.values(deltas), &(&1 >= 0)) do
      per_s = fn key -> deltas[key] * 1_000 / (t1 - t0) end
      %{in: per_s.(:frames_in), out: per_s.(:aired), sent: per_s.(:sent)}
    end
  end

  defp rates(_old, _new), do: nil

  @defaults [
    read_timeout_ms: 1_000,
    write_timeout_ms: 2_000,
    status_timeout_ms: 1_000,
    status_interval_ms: 2_000
  ]

  defp env(:clock) do
    Keyword.get(ui_env(), :clock, fn -> System.monotonic_time(:millisecond) end)
  end

  defp env(key), do: Keyword.get(ui_env(), key, Keyword.fetch!(@defaults, key))

  defp ui_env, do: Application.get_env(:universal_proxy, :led_stream_ui, [])

  # ── Render ──────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:view, status_view(assigns))
      |> assign(:map, assigns.settings && current_map(assigns))
      |> assign(
        :choices,
        if(assigns.settings, do: choices(assigns, current_map(assigns)), else: [])
      )
      |> assign(:protocols, @protocols)
      |> assign(:busy, assigns.writing != nil)

    ~H"""
    <section id={@id} aria-label="LED stream" class="mt-7">
      <div class="flex items-center gap-3 mb-2.5">
        <.eyebrow class="whitespace-nowrap">LED stream</.eyebrow>
      </div>

      <.card padding={:none} class="overflow-hidden">
        <div class="flex items-start gap-4 p-[20px_22px]">
          <div class={[
            "flex-none w-11 h-11 rounded-[10px] flex items-center justify-center",
            if(@view.variant == :success, do: "bg-success-soft text-success", else: "bg-sunken text-fg-4")
          ]}>
            <.icon name={:zap} size={24} stroke={1.7} />
          </div>

          <div class="flex-1 min-w-0">
            <div class="flex items-center gap-2.5 flex-wrap">
              <span class="text-md font-semibold">Music-mode streaming</span>
              <span id={"#{@id}-state"} aria-live="polite">
                <.badge variant={@view.variant} dot>{@view.label}</.badge>
              </span>
            </div>
            <div class="text-xs text-fg-3 mt-1">
              Drives the mesh bulbs from LedFx, xLights, Hyperion or HyperHDR over DDP or E1.31.
              When the stream stops, each bulb goes back to what it showed before.
            </div>
            <div id={"#{@id}-lines"}>
              <div :for={line <- @view.lines} class="text-xs text-fg-3 mt-1">{line}</div>
            </div>
          </div>

          <.toggle
            :if={@settings}
            id={"#{@id}-enabled"}
            checked={@settings.enabled?}
            phx-click="toggle_enabled"
            phx-value-on={to_string(not @settings.enabled?)}
            phx-target={@myself}
            disabled={@busy}
            aria-label="Receive LED streams"
          />
        </div>

        <div
          :if={@settings == nil and @load_error == :loading}
          id={"#{@id}-loading"}
          class="mx-[22px] mb-[18px] text-xs text-fg-3"
        >
          Loading the LED stream settings…
        </div>

        <div
          :if={@settings == nil and @load_error != :loading}
          id={"#{@id}-unavailable"}
          role="alert"
          class="mx-[22px] mb-[18px] p-[10px_12px] rounded-md bg-warning-soft text-warning text-xs font-medium flex items-start gap-2"
        >
          <.icon name={:alert} size={14} stroke={2.0} class="mt-px flex-none" />
          <span class="flex-1">{load_error(@load_error)}</span>
          <.button
            id={"#{@id}-retry"}
            size={:sm}
            variant={:secondary}
            phx-click="retry"
            phx-target={@myself}
          >
            Retry
          </.button>
        </div>

        <.message :if={@settings_msg} id={"#{@id}-msg"} kind={:ok} text={@settings_msg} />
        <.message :if={@settings_error} id={"#{@id}-error"} kind={:error} text={@settings_error} />

        <div
          :if={@view.stats}
          id={"#{@id}-stats"}
          class="grid grid-cols-2 sm:grid-cols-5 gap-4 border-t border-border-2 p-[14px_22px]"
        >
          <div id={"#{@id}-stat-source"}><.stat_line label="Source" value={@view.stats.source} /></div>
          <div id={"#{@id}-stat-in"}><.stat_line label="Frames in" value={@view.stats.fps_in} /></div>
          <div id={"#{@id}-stat-out"}><.stat_line label="Frames out" value={@view.stats.fps_out} /></div>
          <div id={"#{@id}-stat-dropped"}><.stat_line label="Dropped" value={@view.stats.dropped} /></div>
          <div id={"#{@id}-stat-budget"}><.stat_line label="Radio budget" value={@view.stats.budget} /></div>
        </div>

        <%= if @settings do %>
          <div id={"#{@id}-protocols"} class="border-t border-border-2 p-[14px_22px]">
            <form id={"#{@id}-protocols-#{@rev}"} phx-change="set_protocols" phx-target={@myself}>
              <fieldset disabled={@busy}>
                <legend class="text-[11px] text-fg-3 font-semibold mb-1.5">Protocols</legend>
                <input type="hidden" name="protocols[]" value="" />
                <div class="flex items-center gap-5 flex-wrap">
                  <label
                    :for={{protocol, label} <- @protocols}
                    class="flex items-center gap-2 text-sm cursor-pointer"
                  >
                    <input
                      type="checkbox"
                      name="protocols[]"
                      value={protocol}
                      checked={protocol in @settings.protocols}
                      class="rounded-sm"
                    />
                    <span>{label}</span>
                    <span class="text-[11px] text-fg-3 font-mono">
                      UDP {Receiver.default_port(protocol)}
                    </span>
                  </label>
                </div>
              </fieldset>
            </form>
          </div>

          <.pixel_map_section
            id={"#{@id}-map"}
            map={@map}
            dirty={@map_draft != nil}
            conflict={@map_conflict}
            error={@map_error}
            choices={@choices}
            bulbs={@bulbs}
            groups={@groups}
            busy={@busy}
            myself={@myself}
          />

          <.timing_section
            id={"#{@id}-timing"}
            form={@timing_form}
            can_save={match?({:ok, _}, @timing_change)}
            busy={@busy}
            message={@timing_msg}
            error={@timing_error}
            myself={@myself}
          />
        <% end %>
      </.card>
    </section>
    """
  end

  attr(:id, :string, required: true)
  attr(:kind, :atom, values: [:ok, :error], required: true)
  attr(:text, :string, required: true)
  attr(:class, :string, default: "mx-[22px] mb-[18px]")

  defp message(%{kind: :ok} = assigns) do
    ~H"""
    <div
      id={@id}
      role="status"
      class={[
        "p-[10px_12px] rounded-md bg-success-soft text-success text-xs font-medium flex items-start gap-2",
        @class
      ]}
    >
      <.icon name={:check} size={14} stroke={2.0} class="mt-px flex-none" />
      <span class="flex-1">{@text}</span>
    </div>
    """
  end

  defp message(assigns) do
    ~H"""
    <div
      id={@id}
      role="alert"
      class={[
        "p-[10px_12px] rounded-md bg-warning-soft text-warning text-xs font-medium flex items-start gap-2",
        @class
      ]}
    >
      <.icon name={:alert} size={14} stroke={2.0} class="mt-px flex-none" />
      <span class="flex-1">{@text}</span>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:map, :map, required: true)
  attr(:dirty, :boolean, required: true)
  attr(:conflict, :boolean, required: true)
  attr(:error, :string, default: nil)
  attr(:choices, :list, required: true)
  attr(:bulbs, :list, required: true)
  attr(:groups, :list, required: true)
  attr(:busy, :boolean, required: true)
  attr(:myself, :any, required: true)

  defp pixel_map_section(assigns) do
    assigns =
      assign(assigns,
        names: %{bulbs: assigns.bulbs, groups: assigns.groups},
        count: length(assigns.map.pixels)
      )

    ~H"""
    <div id={@id} class="border-t border-border-2 p-[14px_22px]">
      <div class="text-[11px] text-fg-3 font-semibold mb-1.5" id={"#{@id}-title"}>Pixel map</div>
      <div class="flex items-center gap-5 flex-wrap" role="radiogroup" aria-labelledby={"#{@id}-title"}>
        <label
          :for={{mode, label} <- [mirror: "Mirror", map: "Map"]}
          class="flex items-center gap-2 text-sm cursor-pointer"
        >
          <input
            type="radio"
            name="pixel_map_mode"
            value={mode}
            checked={@map.mode == mode}
            phx-click="map_mode"
            phx-value-mode={mode}
            phx-target={@myself}
          />
          <span>{label}</span>
        </label>
      </div>
      <div id={"#{@id}-hint"} class="text-xs text-fg-3 mt-1.5">
        <%= if @map.mode == :mirror do %>
          Every light listed shows the stream's first pixel. With none listed, every bulb follows it, the fastest option. The sender sees one pixel.
        <% else %>
          Pixel 1 drives the first light, pixel 2 the second, and so on. The sender sees {@count} {if @count == 1, do: "pixel", else: "pixels"}.
        <% end %>
      </div>

      <ol class="mt-2.5 flex flex-col rounded-md border border-border-2 overflow-hidden">
        <li
          :for={{dest, i} <- Enum.with_index(@map.pixels)}
          id={dest_dom_id(@id, dest)}
          data-dest={dest_key(dest)}
          class="flex items-center gap-2.5 p-[8px_12px] border-b border-border-2 last:border-b-0"
        >
          <span class="text-[11px] text-fg-3 font-mono tabular-nums w-6">{i + 1}</span>
          <span class="flex-1 min-w-0 truncate text-sm">{dest_label(dest, @names)}</span>
          <span class="text-[11px] text-fg-3">{dest_kind(dest)}</span>
          <button
            type="button"
            phx-click="map_move"
            phx-value-dest={dest_key(dest)}
            phx-value-dir="up"
            phx-target={@myself}
            disabled={i == 0}
            aria-label={"Move #{dest_label(dest, @names)} up"}
            class="p-1 text-fg-3 hover:text-fg-1 disabled:opacity-30 bg-transparent border-none cursor-pointer"
          >
            <.icon name={:chevron} size={14} class="rotate-180" />
          </button>
          <button
            type="button"
            phx-click="map_move"
            phx-value-dest={dest_key(dest)}
            phx-value-dir="down"
            phx-target={@myself}
            disabled={i == @count - 1}
            aria-label={"Move #{dest_label(dest, @names)} down"}
            class="p-1 text-fg-3 hover:text-fg-1 disabled:opacity-30 bg-transparent border-none cursor-pointer"
          >
            <.icon name={:chevron} size={14} />
          </button>
          <button
            type="button"
            phx-click="map_remove"
            phx-value-dest={dest_key(dest)}
            phx-target={@myself}
            aria-label={"Remove #{dest_label(dest, @names)}"}
            class="p-1 text-fg-3 hover:text-danger bg-transparent border-none cursor-pointer"
          >
            <.icon name={:x} size={14} />
          </button>
        </li>
        <li :if={@map.pixels == []} class="p-[8px_12px] text-xs text-fg-3">
          {if @map.mode == :mirror,
            do: "No lights listed: every bulb follows the stream.",
            else: "No lights listed yet."}
        </li>
      </ol>

      <form
        :if={@choices != []}
        id={"#{@id}-add"}
        phx-submit="map_add"
        phx-target={@myself}
        class="flex items-center gap-2 mt-2.5"
      >
        <label for={"#{@id}-add-dest"} class="sr-only">Light to add</label>
        <select
          id={"#{@id}-add-dest"}
          name="dest"
          class="h-7 px-2 flex-1 min-w-0 rounded-md text-sm border border-border-strong bg-surface text-fg-1 outline-none focus:border-accent focus:shadow-focus"
        >
          <option :for={dest <- @choices} value={dest_key(dest)}>
            {dest_kind(dest)}: {dest_label(dest, @names)}
          </option>
        </select>
        <.button type="submit" size={:sm}>
          <.icon name={:plus} size={14} /> Add
        </.button>
      </form>

      <.message
        :if={@conflict}
        id={"#{@id}-conflict"}
        kind={:error}
        class="mt-2.5"
        text="The stored map was changed elsewhere (another tab or Home Assistant) since you started editing. Save map replaces it with this draft; Discard keeps the stored one."
      />
      <.message :if={@error} id={"#{@id}-error"} kind={:error} class="mt-2.5" text={@error} />

      <div :if={@dirty} class="flex items-center gap-2 mt-2.5">
        <.button
          id={"#{@id}-save"}
          variant={:primary}
          size={:sm}
          phx-click="map_save"
          phx-target={@myself}
          disabled={@busy}
        >
          Save map
        </.button>
        <.button
          id={"#{@id}-discard"}
          variant={:ghost}
          size={:sm}
          phx-click="map_discard"
          phx-target={@myself}
        >
          Discard
        </.button>
        <span class="text-xs text-fg-3">Unsaved changes.</span>
      </div>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:form, Phoenix.HTML.Form, required: true)
  attr(:can_save, :boolean, required: true)
  attr(:busy, :boolean, required: true)
  attr(:message, :string, default: nil)
  attr(:error, :string, default: nil)
  attr(:myself, :any, required: true)

  defp timing_section(assigns) do
    assigns = assign(assigns, :max_delay, Playout.max_delay_ms())

    ~H"""
    <.form
      for={@form}
      id={@id}
      phx-change="timing_change"
      phx-submit="timing_save"
      phx-target={@myself}
      class="border-t border-border-2 p-[14px_22px]"
    >
      <div class="text-[11px] text-fg-3 font-semibold mb-1.5">Timing and sources</div>
      <div class="grid grid-cols-1 sm:grid-cols-3 gap-3">
        <.field
          id={"#{@id}-delay_ms-field"}
          label="Delay (ms)"
          for={@form[:delay_ms].id}
          error={field_error(@form[:delay_ms])}
          help={"0 to #{@max_delay}. A fixed delay, so the sender can compensate."}
        >
          <.text_input
            name={@form[:delay_ms].name}
            id={@form[:delay_ms].id}
            value={@form[:delay_ms].value}
            inputmode="numeric"
            autocomplete="off"
            maxlength="5"
            phx-debounce="300"
          />
        </.field>
        <.field
          id={"#{@id}-silence_ms-field"}
          label="End after silence (ms)"
          for={@form[:silence_ms].id}
          error={field_error(@form[:silence_ms])}
          help="500 to 60000. Bulbs are restored after this long without a frame."
        >
          <.text_input
            name={@form[:silence_ms].name}
            id={@form[:silence_ms].id}
            value={@form[:silence_ms].value}
            inputmode="numeric"
            autocomplete="off"
            maxlength="5"
            phx-debounce="300"
          />
        </.field>
        <.field
          id={"#{@id}-window_ms-field"}
          label="Frame window (ms)"
          for={@form[:window_ms].id}
          error={field_error(@form[:window_ms])}
          help="20 to 3000, or blank for automatic."
        >
          <.text_input
            name={@form[:window_ms].name}
            id={@form[:window_ms].id}
            value={@form[:window_ms].value}
            placeholder="Automatic"
            inputmode="numeric"
            autocomplete="off"
            maxlength="4"
            phx-debounce="300"
          />
        </.field>
      </div>
      <.field
        id={"#{@id}-allowed_sources-field"}
        label="Allowed sources"
        for={@form[:allowed_sources].id}
        error={field_error(@form[:allowed_sources])}
        help="IPv4 addresses or ranges such as 192.168.1.0/24, one per line (at most 32). Blank accepts any host on the network."
        class="mt-3"
      >
        <textarea
          name={@form[:allowed_sources].name}
          id={@form[:allowed_sources].id}
          rows="2"
          autocomplete="off"
          spellcheck="false"
          phx-debounce="300"
          class="px-3 py-2 w-full rounded-md text-base font-mono outline-none border border-border-strong bg-surface text-fg-1 focus:border-accent focus:shadow-focus placeholder:text-fg-4"
        >{@form[:allowed_sources].value}</textarea>
      </.field>
      <.message :if={@message} id={"#{@id}-msg"} kind={:ok} class="mt-2.5" text={@message} />
      <.message :if={@error} id={"#{@id}-error"} kind={:error} class="mt-2.5" text={@error} />
      <div :if={@can_save} class="mt-2.5">
        <.button
          type="submit"
          variant={:primary}
          size={:sm}
          disabled={@busy}
          phx-disable-with="Saving…"
        >
          Save
        </.button>
      </div>
    </.form>
    """
  end

  defp field_error(field) do
    case field.errors do
      [{msg, _opts} | _] -> msg
      [] -> nil
    end
  end

  # ── Status view ─────────────────────────────────────────────────────────

  defp status_view(%{settings: nil, load_error: :loading}),
    do: %{variant: :neutral, label: "Loading…", lines: [], stats: nil}

  # Settings unreadable: the alert below the header says why.
  defp status_view(%{settings: nil}),
    do: %{variant: :neutral, label: "Unavailable", lines: [], stats: nil}

  defp status_view(%{sample: nil, settings: %{enabled?: enabled?}}),
    do: %{
      variant: :neutral,
      label: if(enabled?, do: "Checking…", else: "Off"),
      lines: [],
      stats: nil
    }

  defp status_view(%{sample: %{failed?: true}, settings: settings}),
    do: unavailable_view(settings, ["The status couldn't be read."])

  defp status_view(%{sample: %{hub: nil, hub_pid: nil} = sample, settings: settings}),
    do:
      unavailable_view(settings, [
        "The LED stream service isn't running." | receiver_lines(sample.receivers)
      ])

  defp status_view(%{sample: %{hub: nil} = sample, settings: settings}),
    do:
      unavailable_view(settings, [
        "The LED stream service isn't answering." | receiver_lines(sample.receivers)
      ])

  defp status_view(%{sample: %{hub: hub} = sample, rates: rates, settings: settings}) do
    {variant, label} = phase_badge(hub.phase, settings, sample.receivers)

    %{
      variant: variant,
      label: label,
      lines: hub_lines(hub) ++ receiver_lines(sample.receivers),
      stats: if(settings.enabled? or hub.phase != :idle, do: stats_view(sample, hub, rates))
    }
  end

  defp unavailable_view(%{enabled?: true}, lines),
    do: %{variant: :warning, label: "Unavailable", lines: lines, stats: nil}

  defp unavailable_view(_settings, lines),
    do: %{variant: :neutral, label: "Off", lines: lines, stats: nil}

  defp phase_badge(:streaming, _settings, _receivers), do: {:success, "Streaming"}
  defp phase_badge(:entering, _settings, _receivers), do: {:accent, "Starting"}
  defp phase_badge(:restoring, _settings, _receivers), do: {:accent, "Restoring bulbs"}

  defp phase_badge(_idle, %{enabled?: true}, receivers) do
    if listening?(receivers),
      do: {:accent, "Listening"},
      else: {:warning, "Not listening"}
  end

  defp phase_badge(_idle, _settings, _receivers), do: {:neutral, "Off"}

  # Some configured receiver has its UDP port bound.
  defp listening?({:ok, %{protocols: configured, receivers: receivers}}) do
    Enum.any?(configured, fn protocol ->
      match?({:ok, %{port: port}} when is_integer(port), Map.get(receivers, protocol))
    end)
  end

  defp listening?(_unreadable), do: false

  defp hub_lines(hub) do
    recovering =
      if hub.recovered?,
        do: [],
        else: ["Restoring bulbs a stream left in music mode before a restart first."]

    mesh =
      if hub.mesh_up?,
        do: [],
        else: ["The mesh isn't running: frames are dropped until it is back."]

    streaming =
      case hub do
        %{phase: :streaming, active_dests: dests} ->
          ["Streaming to #{length(dests)} #{pluralize(length(dests), "light", "lights")}."]

        _ ->
          []
      end

    recovering ++ mesh ++ streaming
  end

  defp receiver_lines({:ok, %{enabled?: false}}), do: []

  # The manager lists only running receivers: a configured one missing is
  # between restarts (or not started yet).
  defp receiver_lines(
         {:ok,
          %{enabled?: true, settings_error: error, protocols: configured, receivers: receivers}}
       ) do
    settings_line =
      if error, do: ["The receivers couldn't read the settings; retrying."], else: []

    settings_line ++
      for {protocol, label} <- @protocols, protocol in configured do
        receiver_line(label, Map.get(receivers, protocol, {:error, :not_running}))
      end
  end

  defp receiver_lines({:error, :timeout}), do: ["The receivers aren't answering."]
  defp receiver_lines(_not_running), do: ["The receivers aren't running."]

  defp receiver_line(label, {:ok, %{port: port}}) when is_integer(port),
    do: "#{label}: listening on UDP #{port}."

  defp receiver_line(label, {:ok, _unbound}), do: "#{label}: waiting for its UDP port."
  defp receiver_line(label, {:error, :timeout}), do: "#{label}: not answering."
  defp receiver_line(label, {:error, _}), do: "#{label}: restarting."

  # Dropped: frames the radio dropped or failed to send, plus those the
  # playout delay discarded (a newer colour replacing an older one is the
  # normal path, not a drop).
  defp stats_view(sample, hub, rates) do
    %{
      source: active_source(sample.receivers),
      fps_in: rate_text(rates && rates.in),
      fps_out: rate_text(rates && rates.out),
      dropped: Integer.to_string(hub.stats.dropped + hub.stats.failed + hub.playout_dropped),
      budget: budget_text(rates && rates.sent, Map.get(hub, :send_interval_ms))
    }
  end

  defp rate_text(nil), do: "–"
  defp rate_text(rate), do: "#{:erlang.float_to_binary(rate / 1, decimals: 1)}/s"

  defp budget_text(sent_per_s, interval_ms)
       when is_number(sent_per_s) and is_integer(interval_ms) and interval_ms > 0,
       do: "#{min(round(sent_per_s * interval_ms / 10), 100)}%"

  defp budget_text(_sent, _interval), do: "–"

  defp active_source({:ok, %{receivers: receivers}}) do
    Enum.find_value(receivers, "None", fn
      # A receiver that lost the claim keeps its last sender.
      {_protocol, {:ok, %{claim?: true, active_source: {ip, protocol}}}} ->
        "#{:inet.ntoa(ip)} (#{Keyword.fetch!(@protocols, protocol)})"

      _ ->
        nil
    end)
  end

  defp active_source(_receivers), do: "None"

  defp pluralize(1, singular, _plural), do: singular
  defp pluralize(_n, _singular, plural), do: plural

  # ── Error text ──────────────────────────────────────────────────────────

  defp load_error(:timeout),
    do: "The LED stream settings didn't load in time: the service is busy or stuck."

  defp load_error(_unavailable),
    do:
      "The LED stream service isn't available on this device right now, so its settings can't be shown."

  defp write_error({:bad_setting, key}), do: "That wasn't saved: " <> setting_error(key, nil)

  defp write_error(:unavailable),
    do: "The LED stream service isn't available right now. Nothing was saved."

  defp write_error(:timeout),
    do:
      "The LED stream service didn't answer in time. The change may still have been applied: check before retrying."

  defp write_error(_reason), do: "That didn't work. Try again."

  defp setting_error(:delay_ms, _value), do: "Must be from 0 to #{Playout.max_delay_ms()} ms."
  defp setting_error(:silence_ms, _value), do: "Must be from 500 to 60000 ms."
  defp setting_error(:window_ms, _value), do: "Must be from 20 to 3000 ms, or blank."

  defp setting_error(:allowed_sources, value) when is_list(value) do
    case SourceFilter.new(value) do
      {:error, :too_many} ->
        "List at most 32 sources."

      {:error, {:bad_source, entry}} when is_binary(entry) ->
        "“#{entry}” isn't an IPv4 address or range."

      _ ->
        "Enter IPv4 addresses or ranges such as 192.168.1.0/24."
    end
  end

  defp setting_error(:allowed_sources, _value),
    do: "Enter IPv4 addresses or ranges such as 192.168.1.0/24."

  defp setting_error(:pixel_map, _value), do: "the pixel map isn't valid."
  defp setting_error(:protocols, _value), do: "keep at least one protocol on."
  defp setting_error(_key, _value), do: "a value isn't valid."

  defp pixel_map_error(:no_pixels), do: "Map mode needs at least one light."
  defp pixel_map_error(:too_many_pixels), do: "A map holds at most 255 lights."
  defp pixel_map_error({:duplicate_dest, i}), do: "Light #{i + 1} is listed twice."
  defp pixel_map_error({:bad_dest, i}), do: "Light #{i + 1} isn't a valid light."
  defp pixel_map_error(_reason), do: "The pixel map isn't valid."
end
