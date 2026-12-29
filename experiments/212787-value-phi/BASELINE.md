# LLVM #212787 回归基线

[原 PR #214216](https://github.com/llvm/llvm-project/pull/214216) 的第一笔提交 [c2cfb148](https://github.com/llvm/llvm-project/commit/c2cfb14811db45f081389e557f916e55a2ac5086) 的父提交为 [25d130fc7eff](https://github.com/llvm/llvm-project/commit/25d130fc7efffd4d6b87ad9ab5193ce10cf37edb)。[baseline-revision.txt](baseline-revision.txt) 固定该版上游 main。回归基准是它用普通 O3 编译的 [select.ll](select.ll)。[手工 PHI](value-phi.ll) 走[固定短流水线](late-pipeline.txt)，用来验证向量器可以利用这种 IR。

## 进入上游的范围

[历史用例](conditional-self-copy.ll) 保留旧 main 对 `GEP(select)` 和 `select(GEP, GEP)` 的漏优化检查，以及手写 PHI 的向量化结果。[上游测试候选](../../llvm/test/Transforms/LoopVectorize/X86/conditional-self-copy.ll) 单独检查实现后的行为。

整个 `experiments/` 目录只留在 fork。计时、对照补丁、汇编、实验驱动和本文都不进上游。回归结果不取决于原 PR、耗时阈值或与条件写的差距。

在固定版本上，两个 lit 目录的 1,447 个已有用例和 1 个新增用例全部通过，无跳过。差分、保护页、向量入口及重叠检查均通过。这是实现变换之前的结果。

## 从原 main 复现

在 Linux x86-64 的仓库根目录执行。需要 Git 历史包含固定提交、支持 AVX2 的主机、CMake 3.31 或以上、Ninja、Clang、C++17 编译器及 Python 3。单独导出源码，不修改工作树。

```bash
set -euo pipefail
exp="$PWD/experiments/212787-value-phi"
base=$(tr -d '\r\n' < "$exp/baseline-revision.txt")
work=$(mktemp -d)
mkdir "$work/src"
git archive "$base" llvm cmake third-party libc | tar xf - -C "$work/src"
targets='X86;AArch64;RISCV;ARM;PowerPC;SystemZ;AMDGPU;WebAssembly;LoongArch;Hexagon;XCore;VE;Sparc'
cmake -S "$work/src/llvm" -B "$work/build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
  -DCMAKE_CXX_FLAGS_RELEASE='-O1 -DNDEBUG' -DLLVM_ENABLE_ASSERTIONS=ON \
  -DLLVM_TARGETS_TO_BUILD="$targets" -DLLVM_PARALLEL_LINK_JOBS=1 \
  -DLLVM_INCLUDE_TESTS=ON -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF \
  -DLLVM_ENABLE_BINDINGS=OFF -DLLVM_ENABLE_ZSTD=OFF
ninja -C "$work/build" opt llc llvm-config llvm-readobj llvm-symbolizer \
  FileCheck not count llvm-as llvm-dis split-file
cp "$exp/conditional-self-copy.ll" \
   "$work/src/llvm/test/Transforms/LoopVectorize/X86/"
bash "$exp/regress.sh" "$work/build" "$work/checks"
```

[regress.sh](regress.sh) 比较构建源码中 LAA 头文件、实现、LoopVectorize 和 LoopVectorizationLegality 的 Git blob，防止误用原 PR 或较新版本。它会关闭插件，固定 x86-64-v3，不强制向量宽度。输出目录必须尚不存在。只编 X86 也能做局部验证，其他架构的用例会显示 Unsupported。

- [FileCheck 规则](baseline.check) 验证原始 select 和过早提供的 PHI 在 O3 下均因间接依赖保持标量。短流水线中的 PHI 应通过 LAA，无运行时别名检查，生成带旧值的掩码加载、完整写回与标量尾部。
- [差分检查](bench.cpp) 覆盖 0 到 257 个元素、五种命中率、两个起始偏移，以及全假时空输入指针。仅运行正确性检查，不进行计时。
- [边界与执行路径](regress.cpp) 在优化后的副本中插入标记，验证 n ≥ 16 时实际进入向量主循环。对 n=0…65 的所有有效前缀长度，将不可读页放在输入有效区之后。另对去掉 noalias 的副本检查偏移 −8、−1、0、1、8 时的顺序读写语义。
- 运行历史 main 的 `Analysis/LoopAccessAnalysis` 与 `Transforms/LoopVectorize` 两组 lit 测试。单独导出的历史树若未复制用例，脚本仍直接调用 opt 和 FileCheck 检查历史用例。

## 仅供实验的性能对照

[85 组本地计时汇总](experiment.csv) 使用 i5-14600KF、WSL2、x86-64-v3、固定逻辑 CPU 2，两次运行各取 15 轮，合并计算中位数。工具来自上述历史 main 的 X86 构建，前端对照使用 Clang 18.1.3 输出未优化 IR。单位为 ns/元素。

| n | 命中率 | 原 main O3 | 手改 PHI 短流水线 | 原 PR O3（参考） | PHI 相对 main |
|---:|---:|---:|---:|---:|---:|
| 16 | 50% | 0.244 | 0.157 | 0.257 | 1.56× |
| 1,024 | 50% | 0.218 | 0.136 | 0.313 | 1.60× |
| 32,768 | 50% | 0.218 | 0.172 | 1.718 | 1.27× |
| 8,388,608 | 50% | 0.885 | 0.794 | 2.639 | 1.11× |
| 8,388,608 | 0% | 0.747 | 0.816 | 0.717 | 0.91× |

动态条件下，原 PR 在 O3 选用 VF=4、IC=1，按输入与输出的地址差做检查，向量体中仍有逐 lane 分支和四次标量读取。手改 PHI 的短流水线选用 VF=4、IC=4。普通 O3 直接处理手改 PHI 仍会折回标量。不同长度与命中率下的差距不能外推为完整编译器补丁的收益。

可另行在独立源码树构建 [原 PR 40529aa9](https://github.com/llvm/llvm-project/commit/40529aa9154f323cbec858a305aed5d43abfbe91) 的 opt。传入 `--compare` 时才会增加这一列。统一使用历史 main 的 llc 生成对象。下面两轮计时在同一个逻辑 CPU 上完成，先结束并行编译任务。

```bash
taskset -c 2 bash "$exp/bench.sh" "$work/build/bin" "$work/timing" \
  --compare /path/to/pr-build/bin/opt
taskset -c 2 "$work/timing/bench" > "$work/timing/repeat.csv"
python3 "$exp/summarize.py" "$work/timing/timings.csv" \
  "$work/timing/repeat.csv" > "$work/timing/summary.csv"
```

`speedup_vs_select_O3` 是历史 main 的 select O3 中位耗时除以手改 PHI 短流水线中位耗时。大于 1 表示手改 PHI 更快。`speedup_vs_pr_O3` 只用于解释原 PR 的代码生成差异。不要用它替代 main 基准。
