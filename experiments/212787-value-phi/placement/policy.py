"""Probe existing LV policy without imposing TTI, stride, trip-count or alias gates."""
import argparse
import csv
import os
import re
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("bin", type=Path)
parser.add_argument("out", type=Path)
args = parser.parse_args()
here = Path(__file__).resolve().parent
out = args.out.resolve()
out.mkdir()
tools = args.bin.resolve()
plugin = out / "probe.so"
run = subprocess.run
flags = subprocess.check_output([tools / "llvm-config", "--cxxflags"], text=True)
run(["clang++", *flags.split(), "-fPIC", "-shared", "-O2", here / "Probe.cpp",
     "-o", plugin], check=True)
targets = subprocess.check_output([tools / "llvm-config", "--targets-built"], text=True)
base = (here.parent / "select.ll").read_text()
dst = "  %dst = getelementptr inbounds i64, ptr %out, i64 %i"
store = "  store i64 %v, ptr %dst, align 8"
end = "br i1 %end, label %exit, label %loop"
src = "  %src = getelementptr inbounds i64, ptr %in, i64 %i"
extra = "  %extra = getelementptr inbounds i64, ptr %other, i64 %i"
with_extra = base.replace("i64 %n) {", "i64 %n, ptr noalias %other) {")
geps = with_extra.replace(
    "  %s = select i1 %b, ptr %in, ptr %out\n"
    "  %p = getelementptr inbounds i64, ptr %s, i64 %i",
    src + "\n  %p = select i1 %b, ptr %src, ptr %dst")
both = geps.replace(store, store + "\n  %also = load i64, ptr %src, align 8\n" +
                    "  %inc = add i64 %also, 1\n" +
                    extra + "\n  store i64 %inc, ptr %extra, align 8")
multi = with_extra.replace(store, store + "\n" + extra +
                           "\n  store i64 %v, ptr %extra, align 8")
# One-iteration flow dependence if a lane selects the prior store.
dep = base.replace(dst, "  %j = add nuw i64 %i, 1\n" + dst.replace("%i", "%j"))


def width(bits):
    return (base.replace("inbounds i64,", f"inbounds i{bits},")
            .replace("load i64,", f"load i{bits},")
            .replace("store i64 ", f"store i{bits} ")
            .replace("align 8", f"align {bits // 8}"))


def step(index):
    return base.replace("i64, ptr %out, i64 %i", "i64, ptr %out, i64 %j").replace(
        "i64, ptr %s, i64 %i", "i64, ptr %s, i64 %j").replace(
        "  %dst =", index + "\n  %dst =")


def hint(ir, name):
    return (ir.replace(end, end + ", !llvm.loop !0") +
            '\n!0 = distinct !{!0, !1}\n!1 = !{!"llvm.loop.' + name + '"}\n')


def fixed(n):
    return base.replace("  %zero = icmp eq i64 %n, 0\n"
                        "  br i1 %zero, label %exit, label %loop",
                        "  br label %loop").replace("%next, %n", f"%next, {n}")


v3 = ["-mcpu=x86-64-v3"]
v2 = ["-mcpu=x86-64-v2"]
v4 = ["-mcpu=x86-64-v4"]
stride2 = step("  %j = shl i64 %i, 1")
cases = [
    ("normal", base, v3),
    ("noalias_removed", base.replace(" noalias", ""), v3),
    ("multi_use", multi, v3),
    ("reverse", step("  %last = sub i64 %n, 1\n  %j = sub i64 %last, %i"), v3),
    ("stride2", stride2, v3),
    ("stride2_avx512", stride2, v4),
    ("both_accessed", both, v2),
    ("dependence", dep, v3),
    ("normal_sse", base, v2),
    ("i32", width(32), v3),
    ("i16", width(16), v3),
    ("i16_avx512", width(16), v4),
    ("n4", fixed(4), v3),
    ("n4_keep", hint(fixed(4), "unroll.disable"), v3),
    ("n8_keep", hint(fixed(8), "unroll.disable"), v3),
    ("disabled", hint(base, "vectorize.disable"), v3),
    ("volatile", base.replace("load i64,", "load volatile i64,"), v3),
    ("atomic", base.replace("load i64, ptr %p,", "load atomic i64, ptr %p monotonic,"), v3),
]
if "AArch64" in targets.split():
    arm = ["-mtriple=aarch64-linux-gnu", "-mcpu=generic"]
    cases.extend([("neon", base, arm), ("sve", base, [*arm, "-mattr=+sve"])])
env = dict(os.environ, PROBE_TTI="1")
env.pop("PROBE_DUP_GEP", None)
rows = []
for name, ir, target in cases:
    path = out / f"{name}.ll"
    path.write_text(ir)
    row = {"case": name}
    for tag, load in [("plain", []), ("probe", [f"-load-pass-plugin={plugin}"])]:
        prefix = out / f"{name}-{tag}"
        ll = prefix.with_suffix(".ll")
        cmd = [tools / "opt", *target, *load, "-passes=default<O3>", "-verify-each",
               "-debug-only=loop-vectorize", "-print-before=loop-vectorize",
               "-pass-remarks=loop-vectorize", "-pass-remarks-missed=loop-vectorize",
               "-S", path, "-o", ll]
        with prefix.with_suffix(".log").open("w") as log:
            run(cmd, env=env, stderr=log, check=True)
        text = prefix.with_suffix(".log").read_text()
        vf = re.search(r"vectorized loop \(vectorization width: ([^,]+), interleaved count: (\d+)", text)
        if vf:
            decision = f"{vf[1]}x{vf[2]}"
        elif "Loop hints prevent vectorization" in text:
            decision = "hints"
        elif "Cannot prove legality" in text:
            decision = "legality"
        elif "Selecting VF: 1." in text or "cost-model indicates" in text:
            decision = "cost"
        elif "Checking a loop in" not in text:
            decision = "no LV loop"
        else:
            decision = "other"
        row[tag] = decision
        if tag == "probe":
            q = re.search(r"probe masked=(\d) load-uses=(\d+) ptr-uses=(\d+)", text)
            row["masked_legal"] = q[1] if q else "-"
            row["uses"] = q[2] if q else "-"
            row["expanded"] = text.count("PHI probe:")
            result = ll.read_text()
            row["alias_check"] = int("vector.memcheck" in result or "diff.check" in result)
            row["masked_load"] = int("@llvm.masked.load." in result)
            row["gather"] = int("@llvm.masked.gather." in result)
            if row["expanded"] and name in ("volatile", "atomic"):
                raise RuntimeError(f"Unexpected expansion in {name}")
        if target in (v2, v3):
            run([tools / "llc", *target, ll, "-o", prefix.with_suffix(".s")], check=True)
    rows.append(row)
with (out / "policy.csv").open("w", newline="") as stream:
    writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
    writer.writeheader()
    writer.writerows(rows)
print((out / "policy.csv").read_text())
