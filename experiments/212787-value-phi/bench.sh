#!/usr/bin/env bash
# Usage: bash bench.sh LLVM_BIN NEW_OUTPUT_DIR [--check-only | --compare PR_OPT]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
bin=${1:?directory containing opt and llc}
out=${2:?new output directory}
cpu=${CPU:-x86-64-v3}
case ${3:-} in
  --compare) [[ $# == 4 && -x "$4" ]] || exit 2 ;;
  --check-only) [[ $# == 3 ]] || exit 2 ;;
  '') [[ $# == 2 ]] || exit 2 ;;
  *) echo "Unknown option: $3" >&2; exit 2 ;;
esac
bash "$here/run.sh" "$bin" "$out"

# Keep the four opt results intact. Rename symbols in separate copies so
# the same driver can time them in alternating order without LTO.
objects=()
for tag in select-O3 value-phi-O3 select-late value-phi-late; do
  name=${tag//-/_}
  sed -E "s/@(select_base|value_phi)\\(/@$name(/" "$out/$tag.ll" > "$out/$name.ll"
  "$bin/llc" -mcpu="$cpu" -filetype=obj "$out/$name.ll" -o "$out/$name.o"
  objects+=("$out/$name.o")
done

# Only the optional timing comparison sees the PR. Use the same backend,
# dynamic mask, trip count and unforced O3 pipeline as the scalar control.
if [[ ${3:-} == --compare ]]; then
  echo "Comparison opt: $4" >> "$out/versions.txt"
  "$4" --version >> "$out/versions.txt"
  "$4" -mcpu="$cpu" -verify-each '-passes=default<O3>' -S \
    -pass-remarks=loop-vectorize -pass-remarks-missed=loop-vectorize \
    -pass-remarks-analysis=loop-vectorize -print-before=loop-vectorize \
    "$here/select.ll" -o "$out/pr-O3.ll" 2>"$out/pr-O3.log"
  "$bin/llc" -mcpu="$cpu" "$out/pr-O3.ll" -o "$out/pr-O3.s"
  sed 's/@select_base(/@pr_O3(/' "$out/pr-O3.ll" > "$out/pr_O3.ll"
  "$bin/llc" -mcpu="$cpu" -filetype=obj "$out/pr_O3.ll" -o "$out/pr_O3.o"
  objects+=(-DCOMPARE_PR "$out/pr_O3.o")
fi

# Use the tested LLVM for optimization and codegen even if only an older
# Clang is available to emit unoptimized frontend IR.
if [[ ! -f "$out/frontend.ll" ]]; then
  "${CLANG:-clang}" --version >> "$out/versions.txt"
  "${CLANG:-clang}" -march="$cpu" -O3 -S -emit-llvm -Xclang -disable-llvm-passes \
    "$here/repro.cpp" -o "$out/frontend.ll"
fi
"$bin/opt" -mcpu="$cpu" -verify-each '-passes=default<O3>' -S \
  -pass-remarks=loop-vectorize -pass-remarks-missed=loop-vectorize \
  "$out/frontend.ll" -o "$out/cpp.ll" 2>"$out/cpp.log"
"$bin/llc" -mcpu="$cpu" "$out/cpp.ll" -o "$out/cpp.s"
"$bin/llc" -mcpu="$cpu" -filetype=obj "$out/cpp.ll" -o "$out/cpp.o"
"${CXX:-c++}" -std=c++17 -O2 -Wall -Wextra "$here/bench.cpp" \
  "${objects[@]}" "$out/cpp.o" -o "$out/bench"
if [[ ${3:-} == --check-only ]]; then
  "$out/bench" --check-only
else
  "$out/bench" | tee "$out/timings.csv"
fi
