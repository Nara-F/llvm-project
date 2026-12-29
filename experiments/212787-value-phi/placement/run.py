"""Run on Linux x86-64 with an assertions-enabled opt exporting plugin symbols."""
import argparse
import csv
import os
import re
import statistics
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("bin", type=Path, help="LLVM build/bin with opt, llc and llvm-config")
parser.add_argument("out", type=Path, help="new directory")
parser.add_argument("--pr-opt", type=Path, help="optional timing comparison only")
args = parser.parse_args()
here = Path(__file__).resolve().parent
fixture = here.parent
out = args.out.resolve()
out.mkdir()
opt = args.bin / "opt"
src = fixture / "select.ll"
plugin = out / "probe.so"
env = os.environ.copy()
env.pop("PROBE_DUP_GEP", None)


def capture(*cmd):
    return subprocess.check_output(cmd, text=True, env=env).strip()


def run(*cmd, **kw):
    subprocess.run(cmd, check=True, **kw)


flags = capture(args.bin / "llvm-config", "--cxxflags").split()
run("clang++", *flags, "-O2", "-shared", "-fPIC", here / "Probe.cpp", "-o", plugin)
pipeline = capture(opt, "-mcpu=x86-64-v3", "-passes=default<O3>",
                   "-print-pipeline-passes", "-disable-output", src)
(out / "pipeline.txt").write_text(pipeline + "\n")
lv = re.findall(r"loop-vectorize<[^>]*>", pipeline)
if len(lv) != 1:
    raise RuntimeError("Expected a single loop-vectorize pass")
versions = capture(opt, "--version") + "\n" + capture("clang", "--version")
(out / "versions.txt").write_text(versions + "\n")
objects = []
names = []


def emit(tag, cpu="x86-64-v3"):
    ll = out / f"{tag}.ll"
    asm = out / f"{tag}.s"
    obj = out / f"{tag}.o"
    # Standardize function alignment for tiny trip counts in the linked driver.
    backend = [args.bin / "llc", f"-mcpu={cpu}", "-align-all-functions=6"]
    run(*backend, ll, "-o", asm)
    data = ll.read_text().replace("@select_base(", f"@{tag}(")
    run(*backend, "-filetype=obj", "-o", obj, input=data, text=True)
    names.append(tag)
    objects.append(obj)


def build(tag, *extra, use=True, cpu="x86-64-v3", passes="default<O3>",
          source=src, tool=opt, measure=True, duplicate=False):
    e = env.copy()
    if duplicate:
        e["PROBE_DUP_GEP"] = "1"
    log = out / f"{tag}.log"
    load = [f"-load-pass-plugin={plugin}"] if use else []
    with log.open("w") as err:
        run(tool, *load, f"-mcpu={cpu}", f"-passes={passes}", "-verify-each",
            "-debug-only=loop-vectorize", "-print-before=loop-vectorize",
            "-pass-remarks=loop-vectorize", "-pass-remarks-missed=loop-vectorize",
            *extra, "-S", source, "-o", out / f"{tag}.ll", env=e, stderr=err)
    text = log.read_text()
    if use and text.count("PHI probe:") != 1:
        raise RuntimeError(f"Expected one expansion in {log}")
    if measure:
        emit(tag, cpu)
    print(tag, *re.findall(r"^(?:LV: (?:Scalar loop costs|Selecting VF|Interleave Count|Minimum required TC)|Cost for VF|remark:).*", text, re.M), sep="\n  ")


build("base", use=False)
build("ep")
build("replay", use=False, passes=pipeline, measure=False)
if (out / "replay.ll").read_bytes() != (out / "base.ll").read_bytes():
    raise RuntimeError("Printed O3 pipeline did not reproduce the original result")
build("prelv", passes=pipeline.replace(lv[0], "phi-probe," + lv[0]))
build("postlv", passes=pipeline.replace(lv[0], lv[0] + ",phi-probe"))
build("duplicate", duplicate=True)
for width in (2, 4):
    build(f"vf{width}", f"-force-vector-width={width}", "-force-vector-interleave=1")
build("ic2", "-force-vector-interleave=2")
build("noepi", "-enable-epilogue-vectorization=false")
build("highmin", "-vectorizer-min-trip-count=64", measure=False)
build("v2base", cpu="x86-64-v2", use=False)
build("v2ep", cpu="x86-64-v2")
# Limit preferred width, without requesting vectorization.
narrow = out / "prefer128.ll"
narrow.write_text(src.read_text().replace('i64 %n) {', 'i64 %n) "prefer-vector-width"="128" {'))
build("narrowbase", source=narrow, use=False)
build("narrowep", source=narrow)
if args.pr_opt:
    build("originalpr", use=False, tool=args.pr_opt)
# Sensitivity check on the already optimized IR. Only change the first
# runtime length comparison. This is not an LLVM profitability policy.
changed, count = re.subn(r"icmp ult i64 %n, 4\b", "icmp ult i64 %n, 8",
                         (out / "ep.ll").read_text())
if count != 1:
    raise RuntimeError("Expected a unique four-element vector entry check")
(out / "guard8.ll").write_text(changed)
run(opt, "-passes=verify", "-disable-output", out / "guard8.ll")
emit("guard8")
front = out / "frontend.ll"
run("clang", "-O3", "-march=x86-64-v3", "-Xclang", "-disable-llvm-passes",
    "-S", "-emit-llvm", fixture / "repro.cpp", "-o", front)
build("cppbase", use=False, source=front, measure=False)
build("cppep", source=front, measure=False)
(out / "cases.inc").write_text("".join(f"CASE({name})\n" for name in names))
run("c++", "-std=c++17", "-Wall", "-Wextra", "-O2", "-I", out,
    here / "Measure.cpp", *objects, "-o", out / "measure")
with (out / "raw.csv").open("w") as stream:
    run(out / "measure", stdout=stream)
with (out / "raw.csv").open() as stream:
    rows = list(csv.DictReader(stream))
with (out / "median.csv").open("w", newline="") as stream:
    writer = csv.writer(stream)
    writer.writerow(["n", "pct", *names])
    for n, pct in sorted({(int(r["n"]), int(r["pct"])) for r in rows}):
        group = [r for r in rows if (r["n"], r["pct"]) == (str(n), str(pct))]
        if len(group) != 21:
            raise RuntimeError(f"Incomplete samples: {n}, {pct}")
        writer.writerow([n, pct, *(statistics.median(float(r[k]) for r in group)
                                   for k in names)])
