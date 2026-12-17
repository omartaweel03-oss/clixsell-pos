"""Tests for ci_ledger.py with SYNTHETIC logs and FAKE secrets only (no real credential anywhere)."""
import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import ci_ledger  # noqa: E402

FAKE_JWT = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.ZmFrZS1zaWduYXR1cmU"
FAKE_GEMINI = "AIza" + "F" * 35
FAKE_GH = "ghp_" + "x" * 36


def log(lines, result):
    body = "\n".join(f"2026-12-17T05:00:00.0000000Z 05:00:{i:02d} {l}" for i, l in enumerate(lines))
    return body + f"\n2026-12-17T05:01:00.0000000Z {result}\n"


class LedgerTest(unittest.TestCase):
    def setUp(self):
        self.d = pathlib.Path(tempfile.mkdtemp())

    def write(self, name, text):
        p = self.d / name
        p.write_text(text, encoding="utf-8")
        return str(p)

    def test_redacts_but_never_drops_a_row(self):
        lines = ["PASS  toolkit contains no key material, API key or embedded password",
                 "PASS  before the update : all 7 accounts log in with their existing passwords",
                 f"PASS  login worked with Authorization: Bearer {FAKE_JWT}",
                 "PASS  config password=Sup3r-Fake-Value-1 was not printed",
                 f"FAIL  gemini key {FAKE_GEMINI} leaked into a log",
                 f"PASS  token: {FAKE_GH}",
                 "PASS  -----BEGIN PRIVATE KEY-----MIIFAKE-----END PRIVATE KEY----- removed"]
        p = self.write("a.log", log(lines, "RESULT: 1 FAILURE(S) (6 checks passed)"))
        ledger, jobs, problems = ci_ledger.build([f"retest:1:2:x:{p}"])
        self.assertEqual(len(ledger), 7, "every PASS/FAIL line is one row, words like 'password' do not drop it")
        self.assertEqual(problems, [])
        text = json.dumps(ledger)
        for secret in (FAKE_JWT, FAKE_GEMINI, FAKE_GH, "Sup3r-Fake-Value-1", "MIIFAKE"):
            self.assertNotIn(secret, text)
        self.assertIn("embedded password", text, "the plain word is kept: only values are redacted")
        self.assertTrue(jobs[0]["totalsMatchResultLine"])

    def test_totals_are_recomputed_from_rows_and_a_wrong_result_line_is_caught(self):
        p = self.write("b.log", log(["PASS  [IM-001] a", "PASS  [IM-002] b", "FAIL  [IM-003] c"], "RESULT: ALL PASSED (3 checks passed)"))
        _, jobs, problems = ci_ledger.build([f"retest:1:2:x:{p}"])
        self.assertEqual((jobs[0]["passRecomputed"], jobs[0]["failRecomputed"]), (2, 1))
        self.assertFalse(jobs[0]["totalsMatchResultLine"])
        self.assertTrue(any("RESULT line" in x for x in problems))

    def test_duplicate_stable_id_is_an_error_and_missing_checks_are_reported(self):
        p = self.write("c.log", log(["PASS  [IM-001] a", "PASS  [IM-001] again", "PASS  [IM-004] d"], "RESULT: ALL PASSED (3 checks passed)"))
        ledger, jobs, problems = ci_ledger.build([f"retest:1:2:x:{p}"], {"x": ["IM-001", "IM-002", "IM-004"]})
        self.assertEqual(jobs[0]["duplicateIds"], ["IM-001"])
        self.assertEqual(jobs[0]["missing"], ["IM-002"])
        self.assertIn("IM-001#2", [r["checkId"] for r in ledger], "each row keeps a unique ID")
        self.assertEqual(len(problems), 2)

    def test_failed_run_and_retest_stay_distinguishable(self):
        a = self.write("orig.log", log(["PASS  [IM-001] a", "FAIL  [IM-002] b: DEFERRED"], "RESULT: 1 FAILURE(S) (1 checks passed)"))
        b = self.write("re.log", log(["PASS  [IM-001] a", "PASS  [IM-002] b: ROLLED_BACK"], "RESULT: ALL PASSED (2 checks passed)"))
        ledger, _, problems = ci_ledger.build([f"original-failed:10:11:x:{a}", f"retest:20:21:x:{b}"])
        self.assertEqual(problems, [])
        self.assertEqual({(r["kind"], r["run"], r["job"]) for r in ledger}, {("original-failed", "10", "11"), ("retest", "20", "21")})
        cmp = ci_ledger.compare(ledger, "original-failed", "retest")
        self.assertEqual(cmp["x"]["changed"], ["IM-002: FAIL -> PASS"])

    def test_slug_ignores_numbers_hashes_and_variable_detail(self):
        a = ci_ledger.slug("broken release ROLLED BACK automatically: 2026-12-17T04:55:46.2Z DEFERRED: not safe now")
        b = ci_ledger.slug("broken release ROLLED BACK automatically: 2026-12-17T05:59:01.9Z ROLLED_BACK: back on 1.0.1")
        self.assertEqual(a, b)
        self.assertNotEqual(ci_ledger.slug("before the update : all 7 accounts log in"), ci_ledger.slug("after the update : all 7 accounts log in"))


if __name__ == "__main__":
    unittest.main()
