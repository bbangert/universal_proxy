defmodule UniversalProxy.ESPHome.SendspinTest do
  # async: false — the stand-in reads its scripted answers from app env.
  use ExUnit.Case, async: false

  alias UniversalProxy.ESPHome.Sendspin

  @key {"bcm2835 Headphones", nil, nil}
  @token "SP:" <> String.duplicate("A", 104)

  defmodule AudioStub do
    @moduledoc false
    def get_output(_key) do
      case Application.get_env(:universal_proxy, :sendspin_test_output) do
        :exit -> exit(:noproc)
        result -> result
      end
    end

    def pairing_token(_key), do: Application.get_env(:universal_proxy, :sendspin_test_token)
  end

  defmodule InputStub do
    @moduledoc false
    # `Audio.Input.pairing_token/1` answers `{:error, :unavailable}` for an
    # absent input or a down subsystem.
    def pairing_token(_key) do
      case Application.get_env(:universal_proxy, :sendspin_test_token) do
        :exit -> exit(:noproc)
        result -> result
      end
    end
  end

  setup do
    on_exit(fn ->
      Application.delete_env(:universal_proxy, :sendspin_test_output)
      Application.delete_env(:universal_proxy, :sendspin_test_token)
    end)
  end

  defp token_for(output, token) do
    Application.put_env(:universal_proxy, :sendspin_test_output, output)
    Application.put_env(:universal_proxy, :sendspin_test_token, token)
    Sendspin.pairing_token(@key, AudioStub)
  end

  describe "pairing_token/2" do
    test "the token of an enabled output whose player wrote one" do
      assert {:ok, @token} = token_for({:ok, %{enabled: true}}, {:ok, @token})
    end

    test ":not_ready before the player has written a token, or when it is unreadable" do
      assert :not_ready = token_for({:ok, %{enabled: true}}, {:error, :not_ready})
      assert :not_ready = token_for({:ok, %{enabled: true}}, {:error, :unavailable})
    end

    test ":not_ready while the output is unplugged or the audio subsystem is down" do
      assert :not_ready = token_for(:error, {:ok, @token})
      assert :not_ready = token_for(:exit, {:ok, @token})
    end

    test ":disabled while the output is turned off, whatever its token" do
      assert :disabled = token_for({:ok, %{enabled: false}}, {:ok, @token})
    end

    test ":failed while the player can't persist its identity" do
      assert :failed = token_for({:ok, %{enabled: true, identity_error: true}}, {:ok, @token})
    end
  end

  describe "input_pairing_token/2" do
    defp input_token_for(token) do
      Application.put_env(:universal_proxy, :sendspin_test_token, token)
      Sendspin.input_pairing_token(@key, InputStub)
    end

    test "the token of a present input" do
      assert {:ok, @token} = input_token_for({:ok, @token})
    end

    test ":not_ready while it is unplugged or the input subsystem is down, never :disabled" do
      assert :not_ready = input_token_for({:error, :unavailable})
      assert :not_ready = input_token_for(:exit)
    end
  end

  describe "the callbacks with the selection process down" do
    setup do
      sup = UniversalProxy.Audio.Supervisor
      pairing = UniversalProxy.Audio.HomeAssistantPairing
      :ok = Supervisor.terminate_child(sup, pairing)
      on_exit(fn -> Supervisor.restart_child(sup, pairing) end)
    end

    test "answer :not_ready and no client id, not :disabled" do
      assert Sendspin.pairing_token() == :not_ready
      assert Sendspin.client_id() == nil
    end
  end

  describe "the callbacks with a selection" do
    @output_token "SP:" <> String.duplicate("O", 104)
    @input_token "SP:" <> String.duplicate("I", 104)

    defmodule SelectionStub do
      @moduledoc false
      # Answers `HomeAssistantPairing.selection/1` under its name.
      use GenServer

      def start_link(selection),
        do:
          GenServer.start_link(__MODULE__, selection,
            name: UniversalProxy.Audio.HomeAssistantPairing
          )

      @impl true
      def init(selection), do: {:ok, selection}

      @impl true
      def handle_call(:selection, _from, selection), do: {:reply, {:ok, selection}, selection}
    end

    defmodule OutputFacade do
      @moduledoc false
      def get_output(_key), do: {:ok, %{enabled: true}}
      def pairing_token(_key), do: {:ok, "SP:" <> String.duplicate("O", 104)}
    end

    defmodule InputFacade do
      @moduledoc false
      def pairing_token(_key), do: Application.get_env(:universal_proxy, :sendspin_test_token)
    end

    setup do
      sup = UniversalProxy.Audio.Supervisor
      pairing = UniversalProxy.Audio.HomeAssistantPairing
      :ok = Supervisor.terminate_child(sup, pairing)
      Application.put_env(:universal_proxy, :sendspin_audio_facade, OutputFacade)
      Application.put_env(:universal_proxy, :sendspin_input_facade, InputFacade)
      Application.put_env(:universal_proxy, :sendspin_test_token, {:ok, @input_token})

      on_exit(fn ->
        Application.delete_env(:universal_proxy, :sendspin_audio_facade)
        Application.delete_env(:universal_proxy, :sendspin_input_facade)
        Supervisor.restart_child(sup, pairing)
      end)
    end

    defp select(selection), do: start_supervised!({SelectionStub, selection})

    test "an input's token and client id come from the input side" do
      select(%{kind: :input, key: @key, client_id: "in-id", name: "Line in"})

      assert Sendspin.pairing_token() == {:ok, @input_token}
      assert Sendspin.client_id() == "in-id"
    end

    test "an output's token and client id come from the output side" do
      select(%{kind: :output, key: @key, client_id: "out-id", name: nil})

      assert Sendspin.pairing_token() == {:ok, @output_token}
      assert Sendspin.client_id() == "out-id"
    end

    test "an input that isn't present is :not_ready, never :disabled" do
      select(%{kind: :input, key: @key, client_id: "in-id", name: nil})
      Application.put_env(:universal_proxy, :sendspin_test_token, {:error, :unavailable})

      assert Sendspin.pairing_token() == :not_ready
    end

    test "nothing selected is :disabled with no client id" do
      select(nil)

      assert Sendspin.pairing_token() == :disabled
      assert Sendspin.client_id() == nil
    end

    test "no token reaches the log, whatever the answer" do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          select(%{kind: :input, key: @key, client_id: "in-id", name: nil})
          assert {:ok, _} = Sendspin.pairing_token()

          Application.put_env(
            :universal_proxy,
            :sendspin_test_token,
            {:error, {:bad, @input_token}}
          )

          assert :not_ready = Sendspin.pairing_token()
          :ok = stop_supervised(SelectionStub)
          select(%{kind: :output, key: @key, client_id: "out-id", name: nil})
          assert {:ok, _} = Sendspin.pairing_token()
        end)

      refute log =~ @input_token
      refute log =~ @output_token
    end
  end

  describe "the real input facade" do
    test "answers :not_ready for an input that isn't present" do
      assert Sendspin.input_pairing_token({"No such input", nil, nil}, UniversalProxy.Audio.Input) ==
               :not_ready
    end
  end

  describe "client_id/1" do
    test "the selection's cached client id, nil without one" do
      assert Sendspin.client_id(%{kind: :output, key: @key, client_id: "abc"}) == "abc"
      assert Sendspin.client_id(%{kind: :input, key: @key, client_id: "in"}) == "in"
      assert Sendspin.client_id(%{key: @key, client_id: nil}) == nil
      assert Sendspin.client_id(nil) == nil
    end
  end
end
