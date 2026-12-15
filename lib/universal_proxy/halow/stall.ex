defmodule UniversalProxy.HaLow.Stall do
  @moduledoc """
  Pure detection of a wedged MM8108 from kernel-log text (`dmesg`).

  A chip that stops answering over USB first times out its URBs
  (`morse_usb_cmd: timed out waiting for urb`, `morse_usb_cmd error
  -110`, `... failed (errno=-110)`), then fails every command with
  `-19` (`morse_skbq_tx fail: -19`, `Command morse_cmd_... failed with rc
  -19 (0x13)`, `morse_mac_ops_start: failed (ret:-19)`). The interface,
  the daemon and the AP's station list all look fine meanwhile.

  Not evidence: the sporadic `reg32_read/reg32_write failed -16`,
  `mem_read error -2` and `reg32_read failed -2` lines a working chip
  prints, and `connection loss ... reason: 'tsf reset'` (an AP restart).
  A `-19` burst is also what a deliberate teardown (interface removal,
  module unload) prints, so callers only feed lines logged while the
  radio is meant to be up: `scan/3` reads only past a cursor, and the
  first read after a daemon start is a baseline that sets the cursor and
  judges nothing.

  Only `morse` lines count, and a line naming a USB device
  (`morse_usb 1-1.1.3:1.0: ...`) counts only for the adapter's own path.
  Lines without a `[seconds.micros]` timestamp cannot be placed against
  the cursor and are skipped.
  """

  @stall_patterns [
    ~r/timed out waiting for urb/,
    ~r/morse_usb_cmd error -110\b/,
    ~r/failed \(errno=-110\)/,
    ~r/\bfail: -19\b/,
    ~r/failed with rc -19\b/,
    ~r/failed \(ret:-19\)/
  ]

  @ts_re ~r/\A\[\s*(\d+)\.(\d{1,9})\]\s?(.*)\z/
  @device_re ~r/\bmorse_usb (\d+-[\d.]+):/

  @typedoc "Kernel timestamp in microseconds since boot."
  @type ts :: non_neg_integer()

  @typedoc """
  A read: `cursor` is the newest timestamp seen (keep it for the next
  read), `evidence` the stall lines past the previous cursor, `sample`
  the first of them.
  """
  @type scan :: %{cursor: ts() | nil, evidence: non_neg_integer(), sample: String.t() | nil}

  @doc "Whether one kernel-log message (timestamp stripped) is stall evidence."
  @spec stall_line?(String.t(), String.t() | nil) :: boolean()
  def stall_line?(message, slot \\ nil) when is_binary(message) do
    String.contains?(message, "morse") and own_device?(message, slot) and
      Enum.any?(@stall_patterns, &Regex.match?(&1, message))
  end

  @doc """
  Scan `log` past `cursor` (`nil`: a baseline — nothing is judged) for
  the adapter at USB path `slot`.
  """
  @spec scan(String.t(), ts() | nil, String.t() | nil) :: scan()
  def scan(log, cursor, slot) when is_binary(log) do
    entries = entries(log)
    newest = entries |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> cursor end)

    stalls =
      if cursor == nil,
        do: [],
        else: for({ts, msg} <- entries, ts > cursor, stall_line?(msg, slot), do: msg)

    %{cursor: max_ts(newest, cursor), evidence: length(stalls), sample: List.first(stalls)}
  end

  @doc """
  Judge a read given the strikes so far: a stall at `threshold` evidence
  lines in one read, or evidence in two reads in a row. Returns
  `{:stall | :ok, strikes}`.
  """
  @spec judge(non_neg_integer(), non_neg_integer(), pos_integer()) ::
          {:stall | :ok, non_neg_integer()}
  def judge(evidence, strikes, threshold) do
    cond do
      evidence >= threshold -> {:stall, 0}
      evidence > 0 and strikes > 0 -> {:stall, 0}
      evidence > 0 -> {:ok, 1}
      true -> {:ok, 0}
    end
  end

  defp own_device?(_message, nil), do: true

  defp own_device?(message, slot) do
    case Regex.run(@device_re, message) do
      [_, device] -> device == slot
      nil -> true
    end
  end

  defp entries(log) do
    log
    |> String.split(["\r\n", "\n"])
    |> Enum.flat_map(fn line ->
      case Regex.run(@ts_re, line) do
        [_, secs, frac, msg] -> [{ts(secs, frac), msg}]
        nil -> []
      end
    end)
  end

  # "12.5" and "12.500000" are the same instant.
  defp ts(secs, frac) do
    micros = frac |> String.pad_trailing(6, "0") |> String.slice(0, 6) |> String.to_integer()
    String.to_integer(secs) * 1_000_000 + micros
  end

  defp max_ts(nil, other), do: other
  defp max_ts(ts, nil), do: ts
  defp max_ts(a, b), do: max(a, b)
end
