#!/usr/bin/env bash
# Run with bash run.sh /path/to/build/bin [new-output-dir].
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
bin=${1:?Usage: bash run.sh /path/to/llvm-build/bin [new-output-dir]}
cpu=${CPU:-x86-64-v3}
[[ -x "$bin/opt" ]] || { echo "Missing $bin/opt" >&2; exit 1; }
if [[ -n ${2:-} ]]; then
  out=$2
  mkdir -- "$out"
else
  out=$(mktemp -d "${TMPDIR:-/tmp}/lv212787.XXXXXXXX")
fi
printf 'Output: %s\n' "$out"
trap 'echo "Failed. See logs in $out" >&2' ERR
{
  echo "target CPU: $cpu"
  git -C "$here" rev-parse HEAD 2>/dev/null || true
  "$bin/opt" --version
} > "$out/versions.txt"
remarks=(-pass-remarks=loop-vectorize -pass-remarks-missed=loop-vectorize
         -pass-remarks-analysis=loop-vectorize -print-before=loop-vectorize)
run_opt() {
  local input=$1 tag=$2 pipeline=$3
  shift 3
  "$bin/opt" -mcpu="$cpu" -verify-each -S "-passes=$pipeline" "$@" \
    "$input" -o "$out/$tag.ll" 2>"$out/$tag.log"
}
run_opt "$here/value-phi.ll" fold-1 'function(instcombine)'
run_opt "$here/value-phi.ll" fold-2 'function(instcombine,simplifycfg)'
late='function(loop-simplify,lcssa,loop-rotate,print<access-info>,loop-vectorize,instcombine,simplifycfg,instcombine)'
for shape in select value-phi; do
  run_opt "$here/$shape.ll" "$shape-late" "$late" "${remarks[@]}"
  run_opt "$here/$shape.ll" "$shape-O3" 'default<O3>' "${remarks[@]}"
done
if [[ -x "$bin/clang" ]]; then
  "$bin/clang" --version >> "$out/versions.txt"
  front=("$bin/clang" -x c++ -std=c++20 -march="$cpu" -S -emit-llvm -O3)
  "${front[@]}" -Xclang -disable-llvm-passes "$here/repro.cpp" -o "$out/frontend.ll"
  "${front[@]}" -Rpass=loop-vectorize -Rpass-analysis=loop-vectorize -Rpass-missed=loop-vectorize \
    -mllvm -print-before=loop-vectorize "$here/repro.cpp" -o "$out/clang-O3.ll" 2>"$out/clang-O3.log"
else
  echo 'clang missing. Skipping C++ frontend checks.' >&2
fi
# A future plugin should register a vectorizer-start callback in default<O3>.
if [[ -n ${PLUGIN:-} ]]; then
  run_opt "$here/select.ll" select-plugin 'default<O3>' "-load-pass-plugin=$PLUGIN" "${remarks[@]}"
  if [[ -f "$out/frontend.ll" ]]; then
    run_opt "$out/frontend.ll" frontend-opt 'default<O3>' "${remarks[@]}"
    run_opt "$out/frontend.ll" frontend-plugin 'default<O3>' "-load-pass-plugin=$PLUGIN" "${remarks[@]}"
  fi
fi
if [[ -x "$bin/llc" ]]; then
  for ir in "$out"/*-late.ll "$out"/*-O3.ll "$out"/*-plugin.ll "$out"/frontend-opt.ll; do
    [[ -f "$ir" ]] || continue
    "$bin/llc" -mcpu="$cpu" "$ir" -o "${ir%.ll}.s"
  done
fi
grep -HiE 'vectorized loop|loop not vectorized|indirectunsafe|unsafe indirect' "$out"/*.log || true
