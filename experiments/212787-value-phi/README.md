# 路线 C · 让 Loop Vectorizer 在合适的阶段看到值 PHI

目标是让 [LLVM #212787](https://github.com/llvm/llvm-project/issues/212787) 的条件自赋值在普通 `-O3` 下生成可执行、划算的向量主循环，同时保留高效的标量尾部。这个目录提供实验计划、输入和采集脚本。插件和上游补丁尚未实现。

基线为 [llvm-project 2d8fc583](https://github.com/llvm/llvm-project/commit/2d8fc583b7bb9e055b4f5d67456cf7981b1db22f)。本路线来自 [#214216](https://github.com/llvm/llvm-project/pull/214216) 的讨论，原补丁研究 LAA 分叉依赖，这里独立验证变换时机。实验目录留在 fork，提交上游时单独挑选实现和 lit 测试。

## 1. 本地先跑基线

在 Linux x86-64 仓库根目录运行。已有构建时直接把 bin 的实际路径传给脚本。只需 opt 即可检查 IR。同目录下有 llc 时另存汇编，有 clang 时再编译 [repro.cpp](repro.cpp) 中的三目运算和条件写对照。首次构建可用以下命令，链接并发按本机内存调整。

```bash
cmake -S llvm -B ../build-lv -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=ON \
  -DLLVM_ENABLE_PROJECTS=clang -DLLVM_TARGETS_TO_BUILD=X86 \
  -DLLVM_PARALLEL_LINK_JOBS=1
cmake --build ../build-lv --target opt llc clang
bash experiments/212787-value-phi/run.sh ../build-lv/bin
```

默认目标为 `x86-64-v3`，不强制 VF。输出写入新临时目录，路径在第一行。也可以把尚不存在的目录作为第二个参数，保留多轮结果。先看 `versions.txt`、`clang-O3.log` 中进入 LV 前的两个函数及其 remarks。若当前主线已生成合理 SIMD，先查明改善来自哪个改动，再决定是否仍需插件。

| 输出前缀 | 要回答的问题 |
|---|---|
| `select-O3` | 普通流水线是否仍报 `IndirectUnsafe`？ |
| `fold-1`、`fold-2` | InstCombine 是否合并两条 load，SimplifyCFG 是否随后得到指针 select？ |
| `value-phi-O3` | 过早展开的值 PHI 到 LV 时是否还存在？ |
| `select-late`、`value-phi-late` | 在相同短流水线中，两种输入的 LAA、掩码访存、标量尾部有何差别？ |
| `clang-O3` | 真实 C++ 与手写 IR 是否一致？特别检查 select 在 GEP 内还是外。 |

先前用 LLVM 19.1.7 的共享库实测，完整 O3 对两种 IR 均报间接依赖。短流水线对值 PHI 生成了掩码加载，标量尾部可折回指针选择。主线结果有待复测。短流水线直接提供预期的 LV 输入，只验证时机假设，不能代替完整插件实验。

## 2. 最小改动

[select.ll](select.ll) 和 [value-phi.ll](value-phi.ll) 使用动态条件、三个 noalias 参数和运行时长度。手写 IR 参数顺序是 out、in、cond、n，C++ 复现使用 out、cond、in、n。不要混用调用约定。

输入为 `load(gep(select(c, in, out), i))`，随后写入 `out[i]`。把 load 展开为两条互斥路径，先按条件访问对应的数组，再合并读出的 i64。保留原来的无条件 store。删除自写回属于另一项优化。

```llvm
  %safe = freeze i1 %b
  br i1 %safe, label %yes, label %no
yes:
  %src = getelementptr inbounds i64, ptr %in, i64 %i
  %u = load i64, ptr %src, align 8
  br label %join
no:
  %w = load i64, ptr %dst, align 8
  br label %join
join:
  %v = phi i64 [ %u, %yes ], [ %w, %no ]
  store i64 %v, ptr %dst, align 8
```

### 原型步骤

1. 先写一个独立的新 Pass Manager 函数插件。通过 [registerVectorizerStartEPCallback](../../llvm/include/llvm/Passes/PassBuilder.h#L505) 注册，用 [默认流水线](../../llvm/lib/Passes/PassBuilderPipelines.cpp#L1521-L1556) 运行。这个扩展点与 LV 之间还有 LoopRotate、LoopDeletion 和 LoopDistribute 等工作。检查实际到达 LV 的 IR。
2. 从 StoreInst 反向匹配同块相邻、普通、同宽 i64 的单用 LoadInst。首版仅处理最内层循环中的标量 i1 条件、循环不变基址和共同的单一单位步长索引。先支持 GEP(select)，随后补 select(GEP, GEP)。检查源元素类型、地址空间、索引和自写回地址一致。识别选择臂交换及条件取反。
3. 先收集再操作，分块后避免继续使用过期的迭代器或分析。参考 [SROA 的 rewriteMemOpOfSelect](../../llvm/lib/Transforms/Scalar/SROA.cpp#L1975-L2035)，用 SplitBlockAndInsertIfThenElse 在原 load 位置分流。在各自路径重建地址和 load，在汇合块的 PHI 区合并值，替换原 load，删除死指令。保持原访问顺序、合法对齐和调试位置，不凭空加强 GEP flags 或别名元数据。
4. 未证明条件 well-defined 时先处理 undef/poison，验证 freeze 的语义。不要无条件读取未选中的地址，noalias 无法保证可解引用。首版跳过 volatile、atomic、多使用者、存在 clobber、不同地址空间和复杂偏移。修改 CFG 后更新所用分析或使其失效，原型可每个函数只改一个候选并返回 PreservedAnalyses::none()，未改变时返回 all()。
5. 保持 LAA 和 LV 的正常合法性、成本检查。记录命中和回退原因，确认晚展开本身的 CFG 成本。关注 [foldPHIArgLoadIntoPHI](../../llvm/lib/Transforms/InstCombine/InstCombinePHI.cpp#L696-L774) 的反向合并和 [LV 对掩码读取的处理](../../llvm/lib/Transforms/Vectorize/LoopVectorizationLegality.cpp#L1454-L1473)。与 [#234558](https://github.com/llvm/llvm-project/pull/234558) 的 VPlan 访存优化分开评估。

插件完成后，使用与 opt 匹配的构建。手写短管线不会自动调用 vectorizer-start 回调，脚本用 default<O3> 验证注册。

```bash
PLUGIN=/absolute/path/to/ExpandConditionalLoad.so \
  bash experiments/212787-value-phi/run.sh ../build-lv/bin
```

比较 `select-O3` 与 `select-plugin`。有 clang 时再对比同一前端 IR 的 `frontend-opt` 与 `frontend-plugin`。用插件自己的计数或 debug-pass-manager 确认执行过，不能仅凭加载成功判断。

## 3. 判断是否值得提交

- **正确性**。加入全假且 input 为空、全真、随机掩码、n 为 0/1/15/16/17、反向选择、错位一个元素、重叠数组和中间写入等用例。重叠输入仅用于移除 noalias 的版本。先用小型无循环函数做 Alive2 验证，再做差分执行。验证 volatile、atomic、多用户及未支持形态保持原状。
- **可达性**。不强制 VF，查看运行时范围比较和跳转目标。大于最小迭代阈值的合法输入应能进向量循环，尤其排除原 PR 中输出区间与自身比较导致的恒定标量回退。检查实际 load、blend、store 及标量尾部，不能只搜 vector.body。
- **收益**。同一编译器、CPU 和输入比较启用与关闭插件。覆盖短循环、缓存内和大工作集，条件密度取 0%、5%、50%、95%、100%。单独记录未向量化路径和编译耗时。若只有强制 VF 有效或标量回退显著变慢，先收紧匹配和成本条件。
- **上游范围**。先提最小 IR 回归用例和评测数据，讨论适合的落点。若沿用原补丁代码，保留作者信息。遵循 [LLVM AI 使用政策](https://llvm.org/docs/AIToolPolicy.html)，自行撰写上游 PR 说明。

本实验说明、输入和脚本由 Codex 辅助生成。
