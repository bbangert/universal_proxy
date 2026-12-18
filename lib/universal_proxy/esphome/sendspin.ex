defmodule UniversalProxy.ESPHome.Sendspin do
  @moduledoc """
  `Espex.Sendspin` adapter: reports the Sendspin client of the output or
  input selected in `UniversalProxy.Audio.HomeAssistantPairing`, so Home
  Assistant can read its pairing token and pair it with Music Assistant.

  Wired as `:sendspin` only while a client is selected (see
  `HomeAssistantPairing`). Both callbacks run in an Espex connection
  process, so every read is defensive: a down audio subsystem reads as no
  client id and `:not_ready`, never a crash.

  `pairing_token/0` answers, for a selected output:

    * `:not_ready` while it is unplugged, before its player has written a
      token, or while the audio subsystem is down
    * `:disabled` while it is turned off (or nothing is selected)
    * `:failed` while its player cannot persist its identity keypair
      (`Audio.Server`'s `identity_error`)
    * `{:ok, token}` otherwise

  and for a selected input:

    * `:not_ready` while it is unplugged, while the input subsystem is
      down, or while its token can't be read from `Audio.Input.Store`
      (a storage error, not an identity state: nothing marks it failed)
    * `{:ok, token}` otherwise. An input has no enabled flag (a present
      capture card always runs a source), so it is never `:disabled`.

  The token is read on every request (an output's from its player's state
  dir, `UniversalProxy.Audio.pairing_token/1`; an input's from its stored
  identity, `UniversalProxy.Audio.Input.pairing_token/1`) and never logged.
  """

  @behaviour Espex.Sendspin

  alias UniversalProxy.Audio
  alias UniversalProxy.Audio.HomeAssistantPairing
  alias UniversalProxy.Audio.Input

  @impl true
  def client_id do
    case selection() do
      {:ok, selection} -> client_id(selection)
      :error -> nil
    end
  end

  @impl true
  def pairing_token do
    case selection() do
      {:ok, %{kind: :input, key: key}} -> input_pairing_token(key, input_facade())
      {:ok, %{kind: :output, key: key}} -> pairing_token(key, audio_facade())
      {:ok, nil} -> :disabled
      :error -> :not_ready
    end
  end

  @doc false
  @spec client_id(map() | nil) :: String.t() | nil
  def client_id(%{client_id: id}) when is_binary(id), do: id
  def client_id(_selection), do: nil

  @doc false
  # `audio` is `UniversalProxy.Audio` or a test stand-in with the same
  # `get_output/1` and `pairing_token/1`.
  @spec pairing_token(Audio.key(), module()) :: Espex.Sendspin.pairing_token_result()
  def pairing_token(key, audio) do
    case get_output(audio, key) do
      {:ok, %{enabled: false}} -> :disabled
      {:ok, %{identity_error: true}} -> :failed
      {:ok, _output} -> read_token(audio, key)
      :error -> :not_ready
    end
  end

  @doc false
  # `input` is `UniversalProxy.Audio.Input` or a test stand-in with the same
  # `pairing_token/1`, which answers `{:error, _}` for an absent input.
  @spec input_pairing_token(Input.key(), module()) :: Espex.Sendspin.pairing_token_result()
  def input_pairing_token(key, input) do
    case input.pairing_token(key) do
      {:ok, token} -> {:ok, token}
      {:error, _reason} -> :not_ready
    end
  catch
    :exit, _reason -> :not_ready
  end

  # A file that can't be read or doesn't hold a token is rewritten by the
  # player's next start, so it is not a permanent failure.
  defp read_token(audio, key) do
    case audio.pairing_token(key) do
      {:ok, token} -> {:ok, token}
      {:error, _reason} -> :not_ready
    end
  end

  defp get_output(audio, key) do
    audio.get_output(key)
  catch
    :exit, _reason -> :error
  end

  # Test seams, like `UniversalProxyWeb.AudioLive`'s `:audio_facade`.
  defp audio_facade, do: Application.get_env(:universal_proxy, :sendspin_audio_facade, Audio)
  defp input_facade, do: Application.get_env(:universal_proxy, :sendspin_input_facade, Input)

  # Down, or the selection not loaded yet: unknown, not empty.
  defp selection do
    case HomeAssistantPairing.selection() do
      {:ok, selection} -> {:ok, selection}
      {:error, _reason} -> :error
    end
  catch
    :exit, _reason -> :error
  end
end
