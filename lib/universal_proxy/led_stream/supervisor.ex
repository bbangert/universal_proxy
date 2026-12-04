defmodule UniversalProxy.LedStream.Supervisor do
  @moduledoc """
  The LED stream subtree (Bluetooth targets only, like the mesh), started
  after `UniversalProxy.ESPHome.Supervisor` so the Commander is up for
  restores and overrides at boot. `:rest_for_one`:

    1. `LedStream.Store` — settings and the durable snapshot (DETS); it
       never fails to start (a bad file leaves it degraded);
    2. `LedStream.Hub` — the stream session; a Store restart restarts it,
       and a restarted Hub restores any snapshot it finds (spaced like a
       running one's restores, see `Session.recover/4`);
    3. `LedStream.Receivers` — the UDP receivers (off until the settings
       enable them); a `:transient` child that gives up quietly on a
       crash loop of its own (see its "Containment");
    4. `LedStream.Advertiser` — the `_wled._tcp` mDNS service while the
       WLED face is up. Last, because nothing depends on it: its crash
       restarts only itself, never ending a stream (a restart of anything
       before it restarts it too: a goodbye and a fresh announcement).
       Shut down first, so its goodbye goes out while the receivers still
       run. It runs under a one-child supervisor of its own (3 restarts
       per 60 s, a `:transient` child here): a crash loop of it gives up
       there (each crash logged by the advertiser) and never draws on
       this subtree's budget, so it can't stop the Hub; it comes back
       with the next restart of anything before it.

  Outside the mesh's own subtree, which restarts on hotplug, upload or a
  wedge: the session outlives it and re-asserts music mode when it comes
  back.

  **Isolation.** LED streaming is optional, so a crash loop in it must
  never take the application down. The subtree's own budget is 10
  restarts per 60 s (like the Bluetooth subtree's): a transient fault
  restarts it, and each restart's restore is bounded by that budget and
  the restore spacing. A fault that exceeds it stops the subtree
  (`restart: :temporary` under the application's supervisor, whose own
  budget it never draws on); `LedStream.Guard` starts it again after a
  backoff (30 s, doubling to 5 min), and the new Hub restores any
  snapshot the old one left.

  `opts`: `:enabled` (default `UniversalProxy.Bluetooth.supported?/0`;
  `:ignore` when false), `:store`, `:hub`, `:receivers` and `:advertiser`
  (child options), `:name`.
  """

  use Supervisor

  alias UniversalProxy.LedStream.{Advertiser, Hub, Receivers, Store}

  @doc "A `:temporary` supervisor child (see \"Isolation\")."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :temporary
    }
  end

  @doc "Starts the subtree, or `:ignore` off Bluetooth targets."
  @spec start_link(keyword()) :: Supervisor.on_start() | :ignore
  def start_link(opts \\ []) do
    if Keyword.get(opts, :enabled, UniversalProxy.Bluetooth.supported?()),
      do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__)),
      else: :ignore
  end

  @impl Supervisor
  def init(opts) do
    children = [
      {Store, Keyword.get(opts, :store, [])},
      {Hub, Keyword.get(opts, :hub, [])},
      {Receivers, Keyword.get(opts, :receivers, [])},
      advertiser_spec(Keyword.get(opts, :advertiser, []))
    ]

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 10, max_seconds: 60)
  end

  # Past its own budget the inner supervisor exits `:shutdown`, which a
  # `:transient` child isn't restarted for (see the moduledoc's item 4).
  # Unregistered: it traps exits, so one whose supervisor was killed may
  # still be withdrawing when the replacement starts, and a taken name
  # would fail that start against this subtree's budget.
  defp advertiser_spec(opts) do
    opts = Keyword.put_new(opts, :name, nil)

    %{
      id: Advertiser,
      start:
        {Supervisor, :start_link,
         [[{Advertiser, opts}], [strategy: :one_for_one, max_restarts: 3, max_seconds: 60]]},
      type: :supervisor,
      restart: :transient
    }
  end
end
