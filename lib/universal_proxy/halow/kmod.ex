defmodule UniversalProxy.HaLow.Kmod do
  @moduledoc """
  Loads and unloads the `morse` kernel module through
  `UniversalProxy.HaLow.Runner`.

  Deliberately dumb: it does not check whether the module is already
  loaded (callers use `UniversalProxy.HaLow.Probe` for that). Unloading
  uses `rmmod morse`, never `modprobe -r`, which would also try to remove
  the shared `cfg80211`/`mac80211`.

  Options for every function: `:runner` (see `Runner.resolve/1`),
  `:timeout` (ms, default 30 000), `:modprobe` / `:rmmod` (binary names).
  `reload/2` also honours `:sys_root`.
  """

  alias UniversalProxy.HaLow.{Channels, Probe, Runner}

  @module "morse"
  @bcf_re ~r/\A[A-Za-z0-9_.-]{1,64}\z/

  @typedoc "Failure: the command's status and output, or a rejected argument."
  @type error ::
          {:error,
           {Runner.status(), String.t()}
           | {:invalid_country, term()}
           | {:invalid_param, atom()}}

  @doc """
  Runs `modprobe morse country=<CC>`. `country` must be supported by
  `UniversalProxy.HaLow.Channels`; nothing is run otherwise. Extra module
  parameters via `:params`, whitelisted to `:bcf` (a board-config file
  name, `[A-Za-z0-9_.-]`).
  """
  @spec load(String.t(), keyword()) :: :ok | error()
  def load(country, opts \\ []) do
    with :ok <- check_country(country),
         {:ok, extra} <- extra_params(Keyword.get(opts, :params, [])) do
      run(Keyword.get(opts, :modprobe, "modprobe"), [@module, "country=#{country}" | extra], opts)
    end
  end

  @doc "Runs `rmmod morse`."
  @spec unload(keyword()) :: :ok | error()
  def unload(opts \\ []), do: run(Keyword.get(opts, :rmmod, "rmmod"), [@module], opts)

  @doc """
  `unload/1` (skipped when `Probe.module_loaded?/1` says it is not loaded)
  then `load/2`. The country and `:params` are validated before anything
  is unloaded, so a rejected request leaves a loaded module in place.
  """
  @spec reload(String.t(), keyword()) :: :ok | error()
  def reload(country, opts \\ []) do
    with :ok <- check_country(country),
         {:ok, _extra} <- extra_params(Keyword.get(opts, :params, [])),
         :ok <- maybe_unload(opts) do
      load(country, opts)
    end
  end

  defp maybe_unload(opts) do
    if Probe.module_loaded?(Keyword.take(opts, [:sys_root])), do: unload(opts), else: :ok
  end

  defp check_country(country) do
    if Channels.supported_country?(country), do: :ok, else: {:error, {:invalid_country, country}}
  end

  defp extra_params(params) do
    Enum.reduce_while(params, {:ok, []}, fn
      {:bcf, value}, {:ok, acc} when is_binary(value) ->
        if Regex.match?(@bcf_re, value),
          do: {:cont, {:ok, acc ++ ["bcf=#{value}"]}},
          else: {:halt, {:error, {:invalid_param, :bcf}}}

      {key, _}, _ ->
        {:halt, {:error, {:invalid_param, if(is_atom(key), do: key, else: :unknown)}}}

      _, _ ->
        {:halt, {:error, {:invalid_param, :unknown}}}
    end)
  end

  defp run(binary, args, opts) do
    runner = Runner.resolve(opts)

    case runner.cmd(binary, args, timeout: Keyword.get(opts, :timeout, 30_000)) do
      {_out, 0} -> :ok
      {out, status} -> {:error, {status, String.trim(out)}}
    end
  end
end
