import argparse
import csv
import hashlib
import io
import json
import sqlite3
import sys
from collections import Counter
from contextlib import closing
from pathlib import Path

from proxy import CASE_ID, LABELS


def score(key_path, key_sha256, db_path):
    with key_path.open("rb") as stream:
        data = stream.read(65537)
    if len(data) > 65536 or hashlib.sha256(data).hexdigest() != key_sha256:
        raise ValueError
    reader = csv.DictReader(io.StringIO(data.decode("utf-8"), newline=""))
    if reader.fieldnames != ["case_id", "label"]:
        raise ValueError
    key = {}
    for row in reader:
        case_id, label = row["case_id"], row["label"]
        if None in row or not case_id or not CASE_ID.fullmatch(case_id) or case_id in key or label not in LABELS:
            raise ValueError
        key[case_id] = label
    if Counter(key.values()) != {label: 20 for label in LABELS}:
        raise ValueError
    with closing(sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        predictions = dict(db.execute("SELECT case_id, label FROM results"))
    if predictions.keys() != key.keys() or any(label not in LABELS for label in predictions.values()):
        raise ValueError
    cells = Counter((key[case_id], label) for case_id, label in predictions.items())
    correct = sum(cells[label, label] for label in LABELS)
    return {
        "pass_score_thresholds": correct >= 108 and all(cells[label, label] >= 16 for label in LABELS),
        "correct_out_of_120": correct,
        "recall_by_label": {label: cells[label, label] / 20 for label in LABELS},
        "confusion_expected_rows": {label: {other: cells[label, other] for other in LABELS} for label in LABELS},
    }


def main():
    parser = argparse.ArgumentParser(description="Score a completed 120-item blind checkpoint")
    parser.add_argument("--db", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--key-sha256", required=True)
    args = parser.parse_args()
    try:
        result = score(args.key, args.key_sha256, args.db)
    except (ValueError, OSError, sqlite3.Error, csv.Error):
        print("Cannot score: verify sealed key hash, balanced labels, and complete matching checkpoint.", file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2))
    return 0 if result["pass_score_thresholds"] else 1


if __name__ == "__main__":
    sys.exit(main())
