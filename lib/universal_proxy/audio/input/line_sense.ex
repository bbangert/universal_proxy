defmodule UniversalProxy.Audio.Input.LineSense do
  @moduledoc """
  Signal-presence detector for a captured line-in.

  Decides whether an audio input carries a signal, from the peak level of
  each captured frame. It is a pure data structure: no processes, no
  clock, no logging. The caller feeds one frame (or one precomputed peak)
  at a time and gets back whether the verdict changed.

  The detector counts frames, not time, so the caller's frame length
  defines the time scale. Captures here are raw PCM S16LE, 48 kHz, stereo,
  in 20 ms frames (3,840 bytes), and the defaults assume that:

    * `:threshold_dbfs` (default `-60`) is the level below which a frame
      counts as quiet. -60 dBFS is a linear peak of 33 at 16 bits.
    * `:present_frames` (K, default `5`) is how many consecutive loud
      frames establish a signal: 100 ms.
    * `:absent_frames` (M, default `250`) is how many consecutive quiet
      frames end a signal: 5 s.

  A frame is loud when its peak is greater than or equal to the linear
  threshold (the comparison is inclusive).

  ## Behaviour

    * The detector starts `:unknown`. The first decision is made on the
      K-th frame fed, whatever the earlier frames were: `:present` if all
      K frames were loud, otherwise `:absent`. The initial decision time
      is therefore constant, and a silent input is reported absent after
      K frames rather than M.
    * The run of consecutive loud frames is counted from the first frame,
      not restarted at the first decision. If the K-th frame decides
      `:absent` but the last frames were loud, the next loud frame can
      complete a run of K and flip the signal to `:present`.
    * From `:absent`, K consecutive loud frames make it `:present`. A
      quiet frame resets that run.
    * From `:present`, M consecutive quiet frames make it `:absent`. A
      loud frame resets that run.

  `feed/2` and `feed_frame/2` return `:present` or `:absent` only on the
  frame where the signal value changes (including the first decision out
  of `:unknown`) and `:unchanged` otherwise.
  """

  import Bitwise, only: [<<<: 2]

  @default_threshold_dbfs -60
  @default_present_frames 5
  @default_absent_frames 250

  @default_bits 16

  @known_opts [:threshold_dbfs, :present_frames, :absent_frames, :bits]

  @enforce_keys [:threshold_dbfs, :threshold, :present_frames, :absent_frames]
  defstruct [
    :threshold_dbfs,
    :threshold,
    :present_frames,
    :absent_frames,
    signal: :unknown,
    bits: @default_bits,
    frames: 0,
    loud_run: 0,
    quiet_run: 0
  ]

  @opaque t :: %__MODULE__{}

  @type signal :: :unknown | :present | :absent
  @type change :: :present | :absent | :unchanged

  @doc """
  Maximum absolute sample value over an S16LE binary.

  All channels are interleaved and treated alike. `-32768` yields `32768`,
  an empty binary yields `0`, and a trailing odd byte is ignored.
  """
  @spec peak_s16le(binary()) :: 0..32_768
  def peak_s16le(binary) when is_binary(binary), do: peak(binary, 0)

  defp peak(<<sample::signed-little-16, rest::binary>>, acc),
    do: peak(rest, max(abs(sample), acc))

  defp peak(_rest, acc), do: acc

  @doc """
  Linear sample magnitude for a level in dBFS at the given bit depth.

  Computes `round(2^(bits-1) * 10^(dbfs/20))`, clamped to the range
  `1..2^(bits-1)`. `dbfs` is a number less than or equal to zero and `bits`
  an integer in `1..32`; anything else raises `FunctionClauseError`. At 16
  bits, -60 dBFS is 33.
  """
  @spec threshold_linear(number(), 1..32) :: pos_integer()
  def threshold_linear(dbfs, bits \\ 16)
      when is_number(dbfs) and dbfs <= 0 and is_integer(bits) and bits in 1..32 do
    full_scale = 1 <<< (bits - 1)
    linear = round(full_scale * :math.pow(10, dbfs / 20))
    linear |> max(1) |> min(full_scale)
  end

  @doc """
  Builds a detector.

  Options: `:threshold_dbfs` (number <= 0, default `-60`),
  `:present_frames` (positive integer K, default `5`) and
  `:absent_frames` (positive integer M, default `250`). `:bits` (integer in
  `1..32`, default `16`) is the sample bit depth the threshold is scaled
  to; `peak_s16le/1` always yields 16-bit magnitudes. Raises
  `ArgumentError` on an invalid value, an unknown key or a non-keyword
  list.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) when is_list(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "LineSense options must be a keyword list, got: #{inspect(opts)}"
    end

    unknown = Keyword.keys(opts) -- @known_opts

    if unknown != [] do
      raise ArgumentError, "unknown LineSense options: #{inspect(unknown)}"
    end

    dbfs = Keyword.get(opts, :threshold_dbfs, @default_threshold_dbfs)
    k = Keyword.get(opts, :present_frames, @default_present_frames)
    m = Keyword.get(opts, :absent_frames, @default_absent_frames)
    bits = Keyword.get(opts, :bits, @default_bits)

    validate_dbfs!(dbfs)
    validate_bits!(bits)
    validate_frames!(:present_frames, k)
    validate_frames!(:absent_frames, m)

    %__MODULE__{
      threshold_dbfs: dbfs,
      threshold: threshold_linear(dbfs, bits),
      bits: bits,
      present_frames: k,
      absent_frames: m
    }
  end

  defp validate_dbfs!(dbfs) when is_number(dbfs) and dbfs <= 0, do: :ok

  defp validate_dbfs!(dbfs),
    do: raise(ArgumentError, ":threshold_dbfs must be a number <= 0, got: #{inspect(dbfs)}")

  defp validate_bits!(bits) when is_integer(bits) and bits in 1..32, do: :ok

  defp validate_bits!(bits),
    do: raise(ArgumentError, ":bits must be an integer in 1..32, got: #{inspect(bits)}")

  defp validate_frames!(_key, n) when is_integer(n) and n > 0, do: :ok

  defp validate_frames!(key, n),
    do: raise(ArgumentError, "#{inspect(key)} must be a positive integer, got: #{inspect(n)}")

  @doc """
  Feeds one frame's peak level (a non-negative integer, see `peak_s16le/1`).

  Returns the updated detector and `:present` or `:absent` if the signal
  changed on this frame, otherwise `:unchanged`. A frame is loud when
  `peak >= threshold` (inclusive).
  """
  @spec feed(t(), non_neg_integer()) :: {t(), change()}
  def feed(%__MODULE__{} = d, peak) when is_integer(peak) and peak >= 0 do
    if peak >= d.threshold do
      step(%{d | loud_run: min(d.loud_run + 1, d.present_frames), quiet_run: 0})
    else
      step(%{d | loud_run: 0, quiet_run: min(d.quiet_run + 1, d.absent_frames)})
    end
  end

  # Applies the state transition for a frame whose runs are already updated.
  defp step(%__MODULE__{signal: :unknown} = d) do
    frames = d.frames + 1

    cond do
      frames < d.present_frames -> {%{d | frames: frames}, :unchanged}
      d.loud_run >= d.present_frames -> {%{d | frames: frames, signal: :present}, :present}
      true -> {%{d | frames: frames, signal: :absent}, :absent}
    end
  end

  defp step(%__MODULE__{signal: :absent} = d) do
    if d.loud_run >= d.present_frames,
      do: {%{d | signal: :present}, :present},
      else: {d, :unchanged}
  end

  defp step(%__MODULE__{signal: :present} = d) do
    if d.quiet_run >= d.absent_frames,
      do: {%{d | signal: :absent}, :absent},
      else: {d, :unchanged}
  end

  @doc """
  Feeds one S16LE frame: `feed(detector, peak_s16le(binary))`.
  """
  @spec feed_frame(t(), binary()) :: {t(), change()}
  def feed_frame(%__MODULE__{} = d, binary) when is_binary(binary),
    do: feed(d, peak_s16le(binary))

  @doc """
  Current verdict: `:unknown` until the first decision, then `:present` or
  `:absent`.
  """
  @spec signal(t()) :: signal()
  def signal(%__MODULE__{signal: signal}), do: signal

  @doc """
  True once the detector has made its first decision.
  """
  @spec settled?(t()) :: boolean()
  def settled?(%__MODULE__{signal: signal}), do: signal != :unknown

  @doc """
  Returns the detector to `:unknown` with all counters cleared, keeping
  its configuration.
  """
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = d),
    do: %{d | signal: :unknown, frames: 0, loud_run: 0, quiet_run: 0}

  @doc """
  Changes the threshold to `dbfs` (a number <= 0), keeping the current
  signal and counters. Raises `ArgumentError` on an invalid value.
  """
  @spec set_threshold_dbfs(t(), number()) :: t()
  def set_threshold_dbfs(%__MODULE__{} = d, dbfs) do
    validate_dbfs!(dbfs)
    %{d | threshold_dbfs: dbfs, threshold: threshold_linear(dbfs, d.bits)}
  end
end
