defmodule UniversalProxy.TuyaMesh.SharedPlan do
  @moduledoc """
  Which bulbs being restored can share one frame, where it may go, and
  which of their frames a shared frame confirmably landed (the
  `Commander`'s "Shared frames"). Pure: data in, data out.

  MACs are compared by `UniversalProxy.TuyaBeaconMesh.Inventory.normalize_mac/1`
  (a spelling that doesn't parse is compared as given); what comes back
  keeps the spelling the caller passed in.

    * `partition/1`: the classes of bulbs one frame may cover, each of
      two or more bulbs, each bulb at most once, as `{frames, macs,
      exact}`. Every bulb to be left off (`off?/1`), whatever its mode,
      is one class: dark is dark, so the off frames most of them owe
      (ties: the least in term order) cover them all. Bulbs to be lit
      form a class only with the bulbs owed identical frames (a frame
      never lights a bulb to stay dark, nor shows a wrong colour).
      `exact` are the bulbs owed exactly `frames`: only they may count
      a shared frame as their own; the others still send theirs after
      it, so each ends in its own mode.
    * `majority/1`: every bulb as one class under the frames most of
      them owe, for a broadcast to all of them (its own doc says why
      the others may share it).
    * `targets/4`: a broadcast for a class that is every bulb the
      Store's inventory and Lights both know (neither unknown), else the
      groups whose reach (members and possible holders: a group with
      no members but two holders counts) lies wholly inside it,
      disjoint, largest first (ties by group id), each of at least two
      bulbs; a bulb of a group not picked gets no shared frame. Nothing
      else: a shared frame never reaches a bulb outside its class.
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

  @typedoc "Bulbs one frame may cover: `{frames, macs, exact}` (see `partition/1`)."
  @type class :: {[Commands.batch()], [mac()], [mac()]}

  @typedoc "A shared frame: `{dest, macs, frames, exact}`, `exact` within `macs`."
  @type target :: {dest(), [mac()], [Commands.batch()], [mac()]}

  @doc "The classes of bulbs (`{mac, batches}`) one frame may cover."
  @spec partition([{mac(), [Commands.batch()]}]) :: [class()]
  def partition(sends) do
    {off, lit} = sends |> plannable() |> Enum.split_with(&off?(elem(&1, 1)))

    lit_classes =
      for {batches, [_, _ | _] = macs} <- Enum.group_by(lit, &elem(&1, 1), &elem(&1, 0)),
          do: {batches, macs, macs}

    Enum.sort(off_class(off) ++ lit_classes)
  end

  defp off_class([_, _ | _] = off), do: [most_owed(off)]
  defp off_class(_none_or_one), do: []

  @doc """
  Every bulb of `sends` as one class under the frames most of them owe
  (ties: the least in term order), whatever the others owe; `nil` when
  fewer than two owe exactly those frames. Only for a broadcast that
  reaches every bulb being put back (see the `Commander`'s "Shared
  frames": every one of them was showing the stream, so a minority
  bulb showing the majority's state until its own frames land is no
  worse, and it sends them right after).
  """
  @spec majority([{mac(), [Commands.batch()]}]) :: class() | nil
  def majority(sends) do
    case plannable(sends) do
      [] -> nil
      bulbs -> two_exact(most_owed(bulbs))
    end
  end

  defp two_exact({_frames, _macs, [_, _ | _]} = class), do: class
  defp two_exact(_fewer), do: nil

  defp most_owed(bulbs) do
    {frames, _count} =
      bulbs |> Enum.frequencies_by(&elem(&1, 1)) |> Enum.min_by(fn {b, n} -> {-n, b} end)

    {frames, Enum.map(bulbs, &elem(&1, 0)), for({mac, ^frames} <- bulbs, do: mac)}
  end

  # A bulb listed twice is planned with neither entry: it is not owed one
  # known set of frames. Nor is a bulb owed no frames.
  defp plannable(sends) do
    twice = sends |> Enum.frequencies_by(&key(elem(&1, 0))) |> Map.filter(&(elem(&1, 1) > 1))
    Enum.reject(sends, fn {mac, batches} -> batches == [] or Map.has_key?(twice, key(mac)) end)
  end

  @doc """
  Whether `batches` (restore frames) leave a bulb off: they set it off
  and nothing that could light it, only the mode (every off shape
  `Commands.restore_entries/1` makes: `[mode: m, on: false]`).
  """
  @spec off?([Commands.batch()]) :: boolean()
  def off?(batches) do
    entries = List.flatten(batches)

    entries != [] and Keyword.keyword?(entries) and
      Enum.all?(entries, &match?({key, _v} when key in [:mode, :on], &1)) and
      Enum.all?(Keyword.get_values(entries, :on), &(&1 == false)) and
      Keyword.has_key?(entries, :on)
  end

  @doc """
  The shared frames for `classes`. `inventory` and `known` are the bulbs
  the Store and Lights know (`nil` when unknown), `reach` each group's
  members and holders.
  """
  @spec targets([class()], [mac()] | nil, [mac()] | nil, [{term(), [mac()]}]) :: [target()]
  def targets(classes, inventory, known, reach) do
    Enum.flat_map(classes, fn {frames, macs, exact} ->
      if broadcast?(macs, inventory, known) do
        [{:broadcast, macs, frames, exact}]
      else
        for {gid, waiters} <- covering(reach, macs),
            do: {{:group, gid}, waiters, frames, Enum.filter(waiters, &(&1 in exact))}
      end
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

  @doc """
  The frames a bulb not owed a shared frame's `sent` entries (it got
  them anyway, see `majority/1`) needs first, to put back each value
  control they set that its own frames (`own`) don't: white temperature
  (DP4), brightness (DP3) and colour (DP11), from `dps`, the state its
  restore was built from. A control `dps` holds no valid value for has
  nothing to put back (it keeps what the shared frame set). Mode and
  on/off are not repaired: every restore frame list sets the mode, and
  sets on/off whenever the state knows it. Sent before its own frames,
  so those (an off frame last) leave it in its own state.
  """
  @spec repair([Commands.entry()], [Commands.batch()], map() | nil) :: [Commands.batch()]
  def repair(sent, own, dps) when is_map(dps) do
    own_keys = own |> List.flatten() |> Keyword.keys()
    sent_keys = Keyword.keys(sent)

    entries =
      for key <- [:temp, :brightness, :colour],
          key in sent_keys and key not in own_keys,
          {:ok, value} <- [saved(key, dps)],
          do: {key, value}

    Commands.split(entries)
  end

  def repair(_sent, _own, _dps), do: []

  defp saved(:temp, %{4 => t}) when is_integer(t) and t in 0..1000, do: {:ok, t}
  defp saved(:brightness, %{3 => b}) when is_integer(b), do: {:ok, b |> max(10) |> min(1000)}

  defp saved(:colour, %{11 => <<h::16, s, v>>}) when h in 0..359 and s in 0..100,
    do: {:ok, {h, s, min(v, 100)}}

  defp saved(_key, _dps), do: :none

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
