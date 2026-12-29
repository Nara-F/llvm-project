#!/usr/bin/env bash
# Usage: bash regress.sh MAIN_BUILD NEW_OUTPUT_DIR
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
build=$(realpath "${1:?path to the unmodified main build}")
out=${2:?new output directory}
bin=$build/bin
rev=$(tr -d '\r\n' < "$here/baseline-revision.txt")
src=$(sed -n 's/^CMAKE_HOME_DIRECTORY:INTERNAL=//p' "$build/CMakeCache.txt")
export CPU=x86-64-v3
unset PLUGIN
late=$(tr -d '\r\n' < "$here/late-pipeline.txt")
# git archive builds have no .git metadata. Check the key source blobs against
# the pinned revision, including both files modified by the original PR.
for file in include/llvm/Analysis/LoopAccessAnalysis.h lib/Analysis/LoopAccessAnalysis.cpp \
            lib/Transforms/Vectorize/{LoopVectorize,LoopVectorizationLegality}.cpp; do
  expected=$(git -C "$here" rev-parse "$rev:llvm/$file")
  actual=$(git hash-object --no-filters "$src/$file")
  if [[ "$actual" != "$expected" ]]; then
    echo "Not the pinned main ($rev): $file differs" >&2
    exit 1
  fi
done

bash "$here/bench.sh" "$bin" "$out" --check-only
echo "main reference: $rev" >> "$out/versions.txt"
check() {
  "$bin/FileCheck" "$here/baseline.check" --check-prefix="$1" \
    --input-file="$out/$2" "${@:3}"
}
for variant in select-O3 select-late value-phi-O3; do
  check INDIRECT "$variant.log"
  check SCALAR "$variant.ll"
done
check SAFE value-phi-late.log
check PHI value-phi-late.ll --implicit-check-not=vector.memcheck \
  --implicit-check-not='icmp ult ptr' --implicit-check-not=llvm.masked.gather
check ASM value-phi-late.s

# Keep the pre-change checks independent of the updated LV regression.
fixture="$here/conditional-self-copy.ll"
"$bin/opt" -verify-each -passes=loop-vectorize -mtriple=x86_64-linux-gnu \
  -mcpu="$CPU" -S "$fixture" -o "$out/conditional-self-copy.ll"
"$bin/FileCheck" "$fixture" < "$out/conditional-self-copy.ll"

# Instrument a separate copy *after* optimization. Never time this copy.
sed -e '/^  br i1 .*label %vector\.body,/i\  store volatile i8 1, ptr @entered, align 1' \
    -e '$a\@entered = global i8 0, align 1' \
    "$out/value-phi-late.ll" > "$out/probe.ll"
"$bin/opt" -passes=verify -disable-output "$out/probe.ll"
"$bin/llc" -mcpu="$CPU" -relocation-model=pic -filetype=obj "$out/probe.ll" -o "$out/probe.o"

# Only these copies permit overlap. The main reference is the original
# pointer select at O3, not the original PR or the conditional-store form.
for variant in select value-phi; do
  sed -e 's/ noalias//g' -e 's/@select_base(/@ref_overlap(/' \
      -e 's/@value_phi(/@phi_overlap(/' "$here/$variant.ll" > "$out/$variant-overlap.ll"
done
"$bin/opt" -mcpu="$CPU" -verify-each '-passes=default<O3>' -S \
  "$out/select-overlap.ll" -o "$out/ref.ll"
"$bin/opt" -mcpu="$CPU" -verify-each "-passes=$late" -S \
  "$out/value-phi-overlap.ll" -o "$out/overlap.ll" 2>"$out/overlap.log"
for name in ref overlap; do
  "$bin/llc" -mcpu="$CPU" -filetype=obj "$out/$name.ll" -o "$out/$name.o"
done
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra "$here/regress.cpp" \
  "$out"/{probe,ref,overlap,select_O3}.o -o "$out/regress"
"$out/regress"

"$bin/llvm-lit" -sv -j "${JOBS:-8}" "$src/test/Analysis/LoopAccessAnalysis" \
  "$src/test/Transforms/LoopVectorize" 2>&1 | tee "$out/lit.log"
