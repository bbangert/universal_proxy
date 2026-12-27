import csv
import unittest

from presentation_summary import ROSTER, summarize


class PresentationSummaryTest(unittest.TestCase):
    def setUp(self):
        self.roster = [{"group": "reference", "preset": "a"}, {"group": "blur", "preset": "b"}]
        self.windows = [
            dict(preset=preset, variant=variant, window=str(window), settled=str(int(window > 1)),
                 run=preset + variant, rung="960x540", mesh="48x36", interval="1", mesh_changes="0",
                 pcm_silent="0", frames="240", late="0", fps="120", mesh_ms="3.0", gpu_ms="7.0")
            for preset in ("a", "b") for variant in ("old", "new") for window in range(1, 5)
        ]

    def test_reference_is_additive(self):
        with ROSTER.open(newline="") as f:
            roster = list(csv.DictReader(f))
        with ROSTER.with_name("11_milkdrop_pi4_broad.csv").open(newline="") as f:
            broad = {row["preset"] for row in csv.DictReader(f)}
        names = {row["preset"] for row in roster}
        self.assertEqual(len(roster), len(names))
        self.assertTrue(broad <= names)
        self.assertIn("flexi - gone wrong [visitation 39].milk", names)

    def test_settling_and_cadence(self):
        self.windows[0]["fps"] = "12"
        self.windows[-1]["late"] = "15"
        a, b = summarize(self.roster, self.windows, "old", "new")
        self.assertEqual(a["before_fps"], 120)
        self.assertEqual(b["before_held"], 1)
        self.assertEqual(b["after_held"], 0)

    def test_reject_missing_variant_or_unstable_samples(self):
        for rows in (self.windows[:-4], self.windows[:-1], self.windows + [self.windows[-1]]):
            with self.assertRaises(ValueError):
                summarize(self.roster, rows, "old", "new")
        for change in (dict(pcm_silent="1"), dict(mesh="32x24"), dict(rung="768x432")):
            rows = self.windows[:-1] + [dict(self.windows[-1], **change)]
            with self.assertRaises(ValueError):
                summarize(self.roster, rows, "old", "new")
