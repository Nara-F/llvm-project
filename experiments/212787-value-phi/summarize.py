"""Combine bench.cpp runs and print median ns/element and speedup ratios."""

import csv
import math
import statistics
import sys
from collections import defaultdict

if len(sys.argv) < 2:
    sys.exit("Usage: python3 summarize.py timings.csv [repeat.csv ...]")

groups = defaultdict(list)
kernels = ["select_O3", "phi_O3", "select_late", "phi_late", "ternary", "guarded"]
baselines = ["select_O3", "select_late", "ternary", "guarded"]
sizes = (1, 2, 3, 4, 5, 6, 7, 8, 15, 16, 17, 31, 32, 64, 1024, 32768, 8388608)
cases = {(n, pct, r) for n in sizes for pct in (0, 5, 50, 95, 100)
         for r in range(1, 16)}
for index, path in enumerate(sys.argv[1:]):
    with open(path, newline="") as stream:
        reader = csv.DictReader(stream)
        if index == 0 and "pr_O3" in (reader.fieldnames or []):
            kernels.append("pr_O3")
            baselines.append("pr_O3")
        if reader.fieldnames != ["n", "pct", "round", *kernels]:
            sys.exit(f"{path}: inconsistent benchmark columns")
        missing = cases.copy()
        for row in reader:
            key = int(row["n"]), int(row["pct"])
            case = (*key, int(row["round"]))
            if case not in missing:
                sys.exit(f"{path}: duplicate or unexpected case {case}")
            missing.remove(case)
            times = [float(row[k]) for k in kernels]
            if not all(math.isfinite(t) and t > 0 for t in times):
                sys.exit(f"{path}: invalid timing for {case}")
            groups[key].append(times)
        if missing:
            sys.exit(f"{path}: missing {len(missing)} samples")

writer = csv.writer(sys.stdout, lineterminator="\n")
writer.writerow(["n", "pct"] + [k + "_ns" for k in kernels] +
                ["speedup_vs_" + k for k in baselines])
for (n, pct), rows in sorted(groups.items()):
    times = dict(zip(kernels, map(statistics.median, zip(*rows))))
    ratios = [times[k] / times["phi_late"] for k in baselines]
    writer.writerow([n, pct] + [f"{x:.6f}" for x in (*times.values(), *ratios)])
