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

  describe "probe_failure/2" do
    @registration "[   40.100000] morse micro driver registration. Version 0-rel\n"

    # What a Pi 3 printed for a fresh load the chip never answered.
    @probe_failed [
      "morse_usb 1-1.1.3:1.0: morse_usb_cmd: timed out waiting for urb",
      "morse_usb 1-1.1.3:1.0: morse_chip_cfg_set_and_validate: Failed to access HW (errno:-110)",
      "morse_usb 1-1.1.3:1.0: probe with driver morse_usb failed with error -110"
    ]

    defp after_load(lines),
      do: @registration <> Enum.map_join(lines, "", &"[   40.200000] #{&1}\n")

    test "each line of a probe the chip did not answer is the signature" do
      for line <-
            @probe_failed ++
              [
                # The driver core may name the unbound interface by its bus.
                "usb 1-1.1.3:1.0: probe with driver morse_usb failed with error -110",
                # Unattributed lines count.
                "morse_usb_cmd: timed out waiting for urb"
              ] do
        assert Stall.probe_failure(after_load([line]), @slot) == {:probe_failed, line}, line
      end
    end

    test "the first such line is the sample, timestamp stripped" do
      assert Stall.probe_failure(after_load(@probe_failed), @slot) ==
               {:probe_failed, hd(@probe_failed)}
    end

    test "not the signature" do
      cases = [
        clean: ["morse_usb 1-1.1.3:1.0: Loaded BCF from morse/bcf_boardtype_0a02.bin"],
        failsafe: [
          "morse_usb 1-1.1.3:1.0: ERROR: MM8108 firmware is in failsafe mode due to: BCF not found",
          "morse_usb 1-1.1.3:1.0: Chip started in failsafe mode",
          "morse_usb 1-1.1.3:1.0: probe with driver morse_usb failed with error -2"
        ],
        benign: @benign,
        teardown: [
          "morse_usb 1-1.1.3:1.0: morse_skbq_tx fail: -19",
          "Command morse_cmd_get_channel failed with rc -19 (0x13)",
          "morse_mac_ops_start: failed (ret:-19)",
          "usb 1-1.1.3:1.0: probe with driver morse_usb failed with error -19"
        ],
        other_adapter: [
          "morse_usb 1-1.2:1.0: morse_usb_cmd: timed out waiting for urb",
          "usb 1-1.2:1.0: probe with driver morse_usb failed with error -110"
        ],
        near_miss: [
          "morse_usb 1-1.1.3:1.0: probe with driver morse_usb failed with error -1100",
          "morse_usb 1-1.1.3:1.0: morse_chip_cfg_set_and_validate: Failed to access HW (errno:-11)"
        ]
      ]

      for {name, lines} <- cases do
        assert Stall.probe_failure(after_load(lines), @slot) == :ok, inspect(name)
      end
    end

    test "only the latest module load counts" do
      old = after_load(@probe_failed)
      good = after_load(["morse_usb 1-1.1.3:1.0: Loaded BCF from morse/bcf_boardtype_0a02.bin"])

      assert Stall.probe_failure(old <> good, @slot) == :ok
      assert {:probe_failed, _} = Stall.probe_failure(good <> old, @slot)
    end

    test "without a registration line the whole text counts; empty text is clean" do
      text = Enum.map_join(@probe_failed, "", &"[ 5.0] #{&1}\n")
      assert {:probe_failed, _} = Stall.probe_failure(text, @slot)
      assert Stall.probe_failure("", @slot) == :ok
    end

    test "without a slot every device counts" do
      line = "morse_usb 1-1.2:1.0: morse_usb_cmd: timed out waiting for urb"
      assert Stall.probe_failure(after_load([line]), nil) == {:probe_failed, line}
    end
  end
end
