defmodule UniversalProxy.HaLow.StallTest do
  use ExUnit.Case, async: true

  alias UniversalProxy.HaLow.Stall

  @slot "1-1.1.3"

  # Lines as a Pi 3 printed them (timestamps stripped).
  @stall [
    "morse_usb 1-1.1.3:1.0: morse_usb_cmd: timed out waiting for urb",
    "morse_usb 1-1.1.3:1.0: morse_usb_cmd error -110",
    "morse_usb 1-1.1.3:1.0: morse_usb_dm_read failed (errno=-110)",
    "morse_usb 1-1.1.3:1.0: morse_skbq_tx fail: -19",
    "Command morse_cmd_get_channel failed with rc -19 (0x13)",
    "morse_mac_ops_start: failed (ret:-19)"
  ]

  @benign [
    "morse_usb 1-1.1.3:1.0: morse_usb_reg32_read failed -16",
    "morse_usb 1-1.1.3:1.0: morse_usb_reg32_write failed -16",
    "morse_usb 1-1.1.3:1.0: morse_usb_mem_read error -2",
    "morse_usb 1-1.1.3:1.0: morse_usb_reg32_read failed -2",
    "morse_usb 1-1.1.3:1.0: connection loss observed for 00:3c:b7:a0:d4:68, reason: 'tsf reset'",
    "morse micro driver registration",
    # -19/-110 from something that is not the morse driver.
    "usb 1-1.2: device descriptor read/64, error -110",
    "brcmfmac: brcmf_cfg80211_get_channel: failed with rc -19",
    # Near misses on the error number.
    "morse_usb 1-1.1.3:1.0: morse_skbq_tx fail: -190",
    "Command morse_cmd_x failed with rc -1900 (0x13)"
  ]

  describe "stall_line?/2" do
    test "the wedge's lines are evidence" do
      for line <- @stall, do: assert(Stall.stall_line?(line, @slot), line)
    end

    test "the benign lines a working chip prints are not" do
      for line <- @benign, do: refute(Stall.stall_line?(line, @slot), line)
    end

    test "a line naming another USB device does not count for this adapter" do
      refute Stall.stall_line?("morse_usb 1-1.2:1.0: morse_usb_cmd error -110", @slot)
      refute Stall.stall_line?("morse_usb 1-1.1.3.4:1.0: morse_usb_cmd error -110", @slot)
      # Without a slot every device counts; a line naming none always does.
      assert Stall.stall_line?("morse_usb 1-1.2:1.0: morse_usb_cmd error -110", nil)
      assert Stall.stall_line?("morse_mac_ops_start: failed (ret:-19)", @slot)
    end
  end

  defp log(lines), do: Enum.map_join(lines, "", fn {ts, msg} -> "[#{ts}] #{msg}\n" end)

  describe "scan/3" do
    test "the first read is a baseline: it sets the cursor and judges nothing" do
      text = log(for {line, i} <- Enum.with_index(@stall), do: {"  #{10 + i}.000001", line})
      assert Stall.scan(text, nil, @slot) == %{cursor: 15_000_001, evidence: 0, sample: nil}
    end

    test "only lines past the cursor are judged" do
      text =
        log([
          {"   99.999999", "morse_usb 1-1.1.3:1.0: morse_usb_cmd error -110"},
          {"  100.000000", "morse_usb 1-1.1.3:1.0: morse_usb_cmd error -110"},
          {"  100.5", "morse_usb 1-1.1.3:1.0: morse_usb_reg32_read failed -16"},
          {"  101.250000", "morse_mac_ops_start: failed (ret:-19)"},
          {"  101.300000", "morse_usb 1-1.1.3:1.0: morse_skbq_tx fail: -19"}
        ])

      assert Stall.scan(text, 100_000_000, @slot) == %{
               cursor: 101_300_000,
               evidence: 2,
               sample: "morse_mac_ops_start: failed (ret:-19)"
             }
    end

    test "nothing new keeps the cursor; lines without a timestamp are skipped" do
      text = "morse_usb_cmd error -110\n[   5.000000] morse_usb_cmd error -110\n"
      assert Stall.scan(text, 9_000_000, nil) == %{cursor: 9_000_000, evidence: 0, sample: nil}
      assert Stall.scan("", nil, nil) == %{cursor: nil, evidence: 0, sample: nil}
    end

    test "garbage never raises" do
      assert %{evidence: 0} = Stall.scan(<<0xFF, 0xFE, ?\n, ?[>>, 0, @slot)
    end
  end

  describe "judge/3" do
    test "threshold lines in one read, or evidence in two reads in a row" do
      assert Stall.judge(0, 0, 3) == {:ok, 0}
      assert Stall.judge(1, 0, 3) == {:ok, 1}
      assert Stall.judge(1, 1, 3) == {:stall, 0}
      assert Stall.judge(0, 1, 3) == {:ok, 0}
      assert Stall.judge(3, 0, 3) == {:stall, 0}
    end
  end
end
