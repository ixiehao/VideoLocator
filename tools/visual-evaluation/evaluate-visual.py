"""Evaluate fixed time ranges against an isolated visual index."""

import argparse
import json
import math
import statistics
import subprocess
import sys
import time
from pathlib import Path

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("database", type=Path)
parser.add_argument("--cases", type=Path, default=root / "评测查询.json")
parser.add_argument("--backend", type=Path, default=root.parent.parent / "Index" / "video_index.py")
parser.add_argument("--model-dir", type=Path)
parser.add_argument("--repeats", type=int, default=3)
args = parser.parse_args()
db = args.database.resolve(strict=True)
base = [sys.executable, "-B", str(args.backend), "--db", str(db)]
if args.model_dir:
    base += ["--model-dir", str(args.model_dir)]
base += ["visual-search", "--"]
cases = json.loads(args.cases.read_text(encoding="utf-8"))
rows, wall, internal = [], [], []
for case in cases:
    for _ in range(max(1, args.repeats)):
        start = time.perf_counter()
        result = json.loads(subprocess.check_output([*base, case["query"]]))
        wall.append((time.perf_counter() - start) * 1000)
        if result["concepts"]:
            internal.append(result["search_ms"])
    hits = [[row["relative_path"], row["hit_time"], row.get("score")] for row in result["videos"][:5]]
    rank = next((position for position, (name, at, _) in enumerate(hits, start=1)
                 if any(name == video and lower <= at <= upper for video, lower, upper in case["expected"])), None)
    rows.append(dict(case, top5=hits, correct_rank=rank))
positives = [row for row in rows if row["expected"]]
negatives = [row for row in rows if not row["expected"]]
print(json.dumps({
    "positive_queries": len(positives),
    "top1": sum(row["correct_rank"] == 1 for row in positives),
    "top5": sum(row["correct_rank"] is not None for row in positives),
    "negative_queries": len(negatives),
    "negative_no_hits": sum(not row["top5"] for row in negatives),
    "command_p50_ms": round(statistics.median(wall), 2),
    "command_p95_ms": round(sorted(wall)[math.ceil(len(wall) * 0.95) - 1], 2),
    "rank_p50_ms": round(statistics.median(internal), 2) if internal else None,
    "cases": rows,
}, ensure_ascii=False, indent=2))
