#!/usr/bin/env python3
"""ClixSell POS - machine-readable ledger of CI check results, rebuilt from RAW job logs.

Every `HH:MM:SS PASS  text` / `HH:MM:SS FAIL  text` line of a job log becomes one row with a unique check ID
(the stable `[ID]` when the line carries one, otherwise a normalized slug of the text with numbers, hashes and times
removed). Totals are recomputed from the individual rows and compared with the job's own RESULT line; duplicate IDs
inside a job are reported; with an expected-check manifest, missing and unexpected checks are reported too.

Sensitive values are REDACTED inside the text, never used to DROP a row (an earlier sanitizer dropped every line that
contained the word "password", which removed 3 passing checks per job from a report). Nothing is uploaded anywhere.

Usage:
  ci_ledger.py --log KIND:RUN:JOB:LABEL:PATH [--log ...] [--expect manifest.json] --out-dir DIR
  KIND is e.g. original-failed or retest; LABEL names the matrix entry (e.g. from-03d38cc).
Exit code 0 when every job's recomputed totals match its RESULT line and no duplicate/missing check was found.
"""
import argparse
import csv
import hashlib
import json
import pathlib
import re
import sys

LINE = re.compile(r"^(?:\S+Z )?(\d\d:\d\d:\d\d) (PASS|FAIL)  (.*?)\s*$")
RESULT = re.compile(r"RESULT: (?:ALL PASSED|(\d+) FAILURE\(S\)) \((\d+) checks passed(?:, (\d+) failed)?\)")
ID = re.compile(r"^\[([A-Za-z0-9][A-Za-z0-9_.-]{0,40})\]\s*")

REDACTIONS = [
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)", re.S), "[REDACTED-PRIVATE-KEY]"),
    (re.compile(r"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{8,}"), "Bearer [REDACTED]"),
    (re.compile(r"\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}"), "[REDACTED-JWT]"),
    (re.compile(r"\bAIza[0-9A-Za-z_-]{20,}"), "[REDACTED-API-KEY]"),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}"), "[REDACTED-GITHUB-TOKEN]"),
    (re.compile(r"(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|storepass|keypass)(\s*[=:]\s*)(\"[^\"]*\"|'[^']*'|[^\s,;)]+)"),
     r"\1\2[REDACTED]"),
]


def redact(text):
    for rx, rep in REDACTIONS:
        text = rx.sub(rep, text)
    return text


def slug(text):
    t = text.lower()
    t = re.sub(r"\b[0-9a-f]{12,}\b", "#", t)                   # hashes, commits
    t = re.sub(r"\d{4}-\d\d-\d\dt[\d:.]+z?", "#", t)           # ISO times
    t = re.sub(r"\d+", "#", t)
    t = t.replace(" : ", " - ")                                  # "after the update : all accounts..." is one label
    head, sep, _ = t.partition(": ")
    if sep and len(head.split()) >= 3:                           # "label: variable detail" -> the label only
        t = head
    t = re.sub(r"\([^)]*\)", "", t)
    t = re.sub(r"[^a-z#]+", "-", t).strip("-")
    words = [w for w in t.split("-") if w][:18]
    return "S-" + "-".join(words)


def parse(path):
    rows, result = [], None
    for raw in pathlib.Path(path).read_text(encoding="utf-8", errors="replace").splitlines():
        m = LINE.match(raw)
        if m:
            text = redact(m.group(3))
            mid = ID.match(text)
            cid = mid.group(1) if mid else slug(text)
            rows.append({"time": m.group(1), "status": m.group(2), "id": cid, "explicit": bool(mid), "reason": text})
            continue
        r = RESULT.search(raw)
        if r:
            result = {"failures": int(r.group(1) or 0), "passed": int(r.group(2)), "failedField": int(r.group(3)) if r.group(3) else None}
    return rows, result


def build(logs, expect=None):
    ledger, jobs, problems = [], [], []
    for spec in logs:
        kind, run, job, label, path = spec.split(":", 4)
        rows, result = parse(path)
        seen = {}
        for r in rows:
            n = seen.get(r["id"], 0) + 1
            seen[r["id"]] = n
            uid = r["id"] if n == 1 else f"{r['id']}#{n}"
            ledger.append({"kind": kind, "run": run, "job": job, "label": label, "checkId": uid, "status": r["status"],
                           "time": r["time"], "reason": r["reason"]})
        explicit = {r["id"] for r in rows if r["explicit"]}
        dups = sorted(k for k, v in seen.items() if v > 1 and k in explicit)          # a stable [ID] used twice: an error
        repeated = sorted(k for k, v in seen.items() if v > 1 and k not in explicit)  # same text twice (legacy lines): #2 suffix
        p = sum(1 for r in rows if r["status"] == "PASS")
        f = sum(1 for r in rows if r["status"] == "FAIL")
        ok = result is not None and result["passed"] == p and result["failures"] == f
        j = {"kind": kind, "run": run, "job": job, "label": label, "rows": len(rows), "passRecomputed": p, "failRecomputed": f,
             "resultLine": result, "totalsMatchResultLine": ok, "duplicateIds": dups, "repeatedTextSuffixed": repeated,
             "logSha256": hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()}
        if dups:
            problems.append(f"{label}/{job}: duplicate check ID(s) {dups}")
        if not ok:
            problems.append(f"{label}/{job}: recomputed {p} PASS / {f} FAIL but RESULT line says {result}")
        if expect and label in expect:
            ids = [r["id"] for r in rows]
            j["missing"] = []
            j["missing"] = sorted(set(expect[label]) - set(ids))
            j["unexpected"] = sorted(set(ids) - set(expect[label]))
            if j["missing"]:
                problems.append(f"{label}/{job}: {len(j['missing'])} expected check(s) missing: {j['missing'][:5]}")
        jobs.append(j)
    return ledger, jobs, problems


def compare(ledger, a_kind, b_kind):
    """Per label: checks whose status differs between two kinds, and checks present in only one of them."""
    out = {}
    labels = sorted({r["label"] for r in ledger})
    for lab in labels:
        a = {r["checkId"]: r["status"] for r in ledger if r["label"] == lab and r["kind"] == a_kind}
        b = {r["checkId"]: r["status"] for r in ledger if r["label"] == lab and r["kind"] == b_kind}
        if not a or not b:
            continue
        out[lab] = {"changed": sorted(f"{k}: {a[k]} -> {b[k]}" for k in a.keys() & b.keys() if a[k] != b[k]),
                    f"only{a_kind}": sorted(a.keys() - b.keys()), f"only{b_kind}": sorted(b.keys() - a.keys())}
    return out


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", action="append", required=True)
    ap.add_argument("--expect")
    ap.add_argument("--compare", help="KIND_A,KIND_B")
    ap.add_argument("--out-dir", required=True)
    a = ap.parse_args(argv)
    expect = json.loads(pathlib.Path(a.expect).read_text(encoding="utf-8")) if a.expect else None
    ledger, jobs, problems = build(a.log, expect)
    out = pathlib.Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    summary = {"jobs": jobs, "problems": problems, "rows": len(ledger),
               "pass": sum(1 for r in ledger if r["status"] == "PASS"), "fail": sum(1 for r in ledger if r["status"] == "FAIL")}
    if a.compare:
        ka, kb = a.compare.split(",")
        summary["comparison"] = compare(ledger, ka, kb)
    (out / "ci_ledger.json").write_text(json.dumps({"summary": summary, "rows": ledger}, ensure_ascii=False, indent=1), encoding="utf-8")
    with open(out / "ci_ledger.csv", "w", newline="", encoding="utf-8") as fh:
        w = csv.DictWriter(fh, fieldnames=["kind", "run", "job", "label", "checkId", "status", "time", "reason"])
        w.writeheader()
        w.writerows(ledger)
    print(json.dumps(summary, ensure_ascii=False, indent=1))
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(main())
