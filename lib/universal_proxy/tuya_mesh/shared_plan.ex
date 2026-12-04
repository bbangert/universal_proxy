defmodule UniversalProxy.TuyaMesh.SharedPlan do
  @moduledoc """
  Which bulbs owed the same restore frames can share one frame, where it
  may go, and which of their frames a shared frame confirmably landed
  (the `Commander`'s "Shared frames"). Pure: data in, data out.

  MACs are compared by `UniversalProxy.TuyaBeaconMesh.Inventory.normalize_mac/1`
  (a spelling that doesn't parse is compared as given); what comes back
  keeps the spelling the caller passed in.

    * `partition/1`: bulbs grouped by identical, non-empty frames; only
      groups of two or more bulbs, each bulb at most once.
    * `targets/4`: a broadcast for a partition that is every bulb the
      Store's inventory and Lights both know (neither unknown), else the
      groups whose reach (members and possible holders: a group with
      no members but two holders counts) lies wholly inside it,
      disjoint, largest first (ties by group id), each of at least two
      bulbs; a bulb of a group not picked gets no shared frame. Nothing else: a shared frame never reaches a bulb
      not owed exactly its frames.
    * `baseline/2` and `remaining/4`: what a bulb had reported before
      the shared frame, and which of its frames are still unconfirmed
      after. A batch is confirmed only when it was sent and a DP report
      after the baseline carries every DP of it with the value sent; an
      unknown baseline confirms nothing.
  """

  alias UniversalProxy.TuyaBeaconMesh.Inventory
  alias UniversalProxy.TuyaMesh.Commands

  @type mac :: String.t()
  @type dest :: :broadcast | {:group, non_neg_integer()}
  @type stamps :: %{optional(pos_integer()) => integer()}

  @doc "The key a MAC is compared by."
  @spec key(mac()) :: String.t()
  def key(mac) do
    case Inventory.normalize_mac(mac) do
      {:ok, normal} -> normal
      :error -> mac
    end
  end

  @doc "Whether `macs` and `others` (`nil`: unknown) are the same bulbs."
  @spec same?([mac()], [mac()] | nil) :: boolean()
  def same?(_macs, nil), do: false
  def same?(macs, others), do: keys(macs) == keys(others)

  @doc "Bulbs (`{mac, batches}`) partitioned by their frames: `[{batches, macs}]`."
  @spec partition([{mac(), [Commands.batch()]}]) :: [{[Commands.batch()], [mac()]}]
  def partition(sends) do
    # A bulb listed twice is planned with neither entry: it is not owed
    # one known set of frames.
    twice = sends |> Enum.frequencies_by(&key(elem(&1, 0))) |> Map.filter(&(elem(&1, 1) > 1))

    sends
    |> Enum.reject(fn {mac, batches} -> batches == [] or Map.has_key?(twice, key(mac)) end)
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.filter(&match?({_batches, [_, _ | _]}, &1))
    |> Enum.sort()
  end

  @doc """
  The shared frames for `partitions`: `[{dest, macs, batches}]`.
  `inventory` and `known` are the bulbs the Store and Lights know (`nil`
  when unknown), `reach` each group's members and holders.
  """
  @spec targets([{[Commands.batch()], [mac()]}], [mac()] | nil, [mac()] | nil, [{term(), [mac()]}]) ::
          [{dest(), [mac()], [Commands.batch()]}]
  def targets(partitions, inventory, known, reach) do
    Enum.flat_map(partitions, fn {batches, macs} ->
      if broadcast?(macs, inventory, known),
        do: [{:broadcast, macs, batches}],
        else: for({gid, waiters} <- covering(reach, macs), do: {{:group, gid}, waiters, batches})
    end)
  end

  @doc "Whether a broadcast to `macs` reaches exactly them."
  @spec broadcast?([mac()], [mac()] | nil, [mac()] | nil) :: boolean()
  def broadcast?(macs, inventory, known), do: same?(macs, inventory) and same?(macs, known)

  @doc """
  The groups covering part of `macs` (`[{gid, waiters}]`, `waiters` in
  `macs`' spelling): each reach inside `macs`, at least two bulbs,
  disjoint, largest first.
  """
  @spec covering([{term(), [mac()]}], [mac()]) :: [{term(), [mac()]}]
  def covering(reach, macs) do
    by_key = Map.new(macs, &{key(&1), &1})
    set = MapSet.new(Map.keys(by_key))

    reach
    |> Enum.map(fn {gid, members} -> {gid, keys(members)} end)
    |> Enum.filter(fn {_gid, r} -> MapSet.size(r) >= 2 and MapSet.subset?(r, set) end)
    |> Enum.sort_by(fn {gid, r} -> {-MapSet.size(r), gid} end)
    |> pick(%{}, [])
    |> Enum.map(fn {gid, r} -> {gid, r |> Enum.map(&by_key[&1]) |> Enum.sort()} end)
  end

  # `covered` is a plain map of MAC keys (a MapSet threaded through
  # recursion is opaque to Dialyzer).
  defp pick([], _covered, picked), do: Enum.reverse(picked)

  defp pick([{_gid, r} = group | rest], covered, picked) do
    if Enum.any?(r, &Map.has_key?(covered, &1)),
      do: pick(rest, covered, picked),
      else:
        pick(rest, Map.merge(covered, Map.from_keys(MapSet.to_list(r), true)), [group | picked])
  end

  @doc "Whether a group's reach (`members`) is exactly `macs`."
  @spec reaches?([mac()], [mac()]) :: boolean()
  def reaches?(macs, members), do: keys(macs) == keys(members)

  @doc """
  What each of `macs` had reported before a shared frame, from
  `Lights.all/1`'s result: its DP report times, or `:unknown` (Lights
  unreadable, or the bulb not listed).
  """
  @spec baseline({:ok, [map()]} | term(), [mac()]) :: %{mac() => stamps() | :unknown}
  def baseline({:ok, bulbs}, macs) when is_list(bulbs) do
    by_key = by_key(bulbs)

    Map.new(macs, fn mac ->
      case Map.fetch(by_key, key(mac)) do
        {:ok, bulb} -> {mac, stamps(bulb)}
        :error -> {mac, :unknown}
      end
    end)
  end

  def baseline(_unreadable, macs), do: Map.new(macs, &{&1, :unknown})

  @doc "`Lights.all/1`'s bulbs by MAC key."
  @spec by_key([map()]) :: %{String.t() => map()}
  def by_key(bulbs), do: for(%{mac: mac} = bulb <- bulbs, into: %{}, do: {key(mac), bulb})

  @doc """
  The batches of `batches` (a bulb's own frames) still unconfirmed:
  those not in `sent`, or not all reported since `before` by `bulb`.
  """
  @spec remaining([Commands.batch()], [Commands.batch()], stamps() | :unknown, map() | nil) ::
          [Commands.batch()]
  def remaining(batches, _sent, :unknown, _bulb), do: batches

  def remaining(batches, sent, before, bulb) do
    reported = reported_since(bulb, before)
    Enum.reject(batches, &(&1 in sent and Commands.unconfirmed(&1, reported) == []))
  end

  @doc """
  The DPs `bulb` (as `Lights.all/1` gives it) reported after `before`
  (DP id → report time): Lights stamps each DP a DP report carries
  (`dp_reported_at`) and a ping reply none, so a DP counts only when its
  stamp moved.
  """
  @spec reported_since(map() | nil, stamps()) :: Commands.dps()
  def reported_since(%{dps: dps, dp_reported_at: stamps}, before)
      when is_map(dps) and is_map(stamps) do
    for {dp, at} <- stamps,
        is_integer(at),
        later?(at, Map.fetch(before, dp)),
        Map.has_key?(dps, dp),
        into: %{},
        do: {dp, dps[dp]}
  end

  def reported_since(_bulb, _before), do: %{}

  defp later?(_at, :error), do: true
  defp later?(at, {:ok, before}), do: at > before

  defp stamps(bulb) do
    case Map.get(bulb, :dp_reported_at) do
      stamps when is_map(stamps) -> stamps
      _none -> %{}
    end
  end

  defp keys(macs), do: MapSet.new(macs, &key/1)
end
