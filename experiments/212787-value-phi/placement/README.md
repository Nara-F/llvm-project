# #212787 · Value PHI 的插入位置与成本模型

后续的 [TTI 与前置条件实验](POLICY.md) 进一步检查了哪些决策可以交给现有 LV，以及为什么应在接受循环提示后再尝试展开。

**建议先在 LoopVectorize 之前、内存合法性检查之前做候选展开。** 插件实验用 `registerVectorizerStartEPCallback` 即可。若要进入 LLVM，优先考虑让 LV 在确认收益后才保留改写，避免拒绝向量化后污染标量循环。实验不含这项回滚机制。

## 为什么不能等到构造成本模型

工作树 `2d8fc583` 的调用顺序如下。固定基线 `25d130fc` 顺序相同，行号不同。

1. [VectorizerStart](../../../llvm/lib/Passes/PassBuilderPipelines.cpp#L1521) 后还有 LoopRotate、LoopDeletion、可选的 LoopInterchange、LoopDistribute 和 InjectTLIMappings。
2. [processLoop](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L7438) 先调用 [canVectorize](../../../llvm/lib/Transforms/Vectorize/LoopVectorizationLegality.cpp#L2104)。未改写的指针选择在这里因间接内存依赖退出。此时还没有可供比较的向量成本。
3. 合法性通过后才构造成本模型，调用 [plan 和 computeBestVF](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L7597)。[标量成本](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L5396) 取自模型看到的循环，已经包含展开产生的控制流。它没有保存原始指针选择的标量成本。
4. 动态长度下，[VF 选择](../../../llvm/lib/Transforms/Vectorize/LoopVectorizationPlanner.cpp#L771) 比较每 lane 成本。随后再选 IC。[运行时盈利阈值](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L6997) 的一项估算将尾部成本设为零。已知常量长度的处理另有分支。

若在 LV 内部直接修改 CFG，需要重建或正确更新 LI、DT、SE、LAA 等分析并重新执行合法性检查。单独在 `LVP.plan()` 前插入改写既到不了原例，也会使之前的分析失效。只在 VPlan 中改写也需要先解决原始 LAA 拒绝的问题。

## 两个版本的实验

| 位置或对照 | 结果 |
|---|---|
| 直接把手写 PHI 交给完整 O3 | 到 LV 前折回指针选择，见[基线](../BASELINE.md) |
| 原始 select 走普通 O3 | 无法证明内存合法性，保持标量 |
| VectorizerStart 插件，完整 O3 | VF=4、IC=4，Clang 前端的 conditional_copy 也成功 |
| 紧贴 loop-vectorize 之前 | 在两个版本内分别与 VectorizerStart 的优化后 IR、汇编逐字节相同 |
| 紧贴 loop-vectorize 之后 | 错过本轮 LV，保持标量 |

固定 main 的模型日志如下。成本为 LLVM 的估算单位，和纳秒没有直接换算关系。

| 方案 | 标量 | VF=2 每元素 | VF=4 每元素 | 自动选择 |
|---|---:|---:|---:|---|
| 原 PR 的指针方案，仅供对照 | 7 | 14/2 = 7 | 25/4 = 6.25 | VF=4、IC=1 |
| PHI，重复计算 out 的 GEP | 6 | 13/2 = 6.5 | 12/4 = 3 | VF=4、IC=4 |
| PHI，复用 store 的地址 | 6 | 12/2 = 6 | 11/4 = 2.75 | VF=4、IC=4 |
| PHI，偏好 128 位向量 | 6 | 12/2 = 6 | 未考虑 | 拒绝向量化 |

原 PR 已经过成本模型，但仍选中了逐 lane 分支和标量读取。PHI 消除了这种访存形式。复用 store 的地址还能让 LV 识别 out 的读取安全，每组只需要一次掩码加载。该优化保留原始无条件 store，未引入条件写。

## 实测收益和边界

固定主机 i5-14600KF、WSL2 逻辑 CPU 2、x86-64-v3。使用动态长度、固定随机掩码、同一可执行文件内随机交替测试。预热一轮，21 轮中位数，单位 ns/元素。函数统一 64 字节对齐。短循环包含调用和分派开销，命中数四舍五入。两次构建分别有 15、14 个计时函数通过 n=0…257 的差分检查，含全假且输入为空。C++ 前端仅检查优化日志与 IR，计时输入为 select.ll。

| 固定 main，50% 命中 | 原标量 | 自动 PHI | 强制 VF=2、IC=1 | 强制 VF=4、IC=1 | 原 PR 对照 |
|---:|---:|---:|---:|---:|---:|
| 4 | 0.420 | 0.423 | 0.594 | 0.381 | 0.885 |
| 1,024 | 0.243 | 0.135 | 0.275 | 0.152 | 0.323 |
| 32,768 | 0.241 | 0.173 | 0.272 | 0.188 | 1.928 |
| 8,388,608 | 0.694 | 0.579 | 0.655 | 0.612 | 2.365 |

- 1,024 元素时，自动 PHI 对原标量约 1.80×，强制 VF=2 慢约 13%。较新工作树自动 PHI 为 0.123 对 0.223 ns/元素，约 1.81×。强制宽度只用于诊断。
- 同一固定 main 下，偏好 128 位时 LV 拒绝向量化。此时 n=1,024 为 0.245 对 0.243，n=2 为 1.080 对 0.659。初测中长循环约 9% 的损失对布局敏感，统一对齐后未稳定复现。标量汇编仍有差别，拒绝向量化并不撤销已经执行的改写。
- 对运行时未知的 n，`-vectorizer-min-trip-count=64` 与默认值生成的 IR 相同。仅将优化后入口比较从 4 改成 8，n=4 从 0.423 变成 0.562。此时走的是向量循环配套的标量尾部，不能等同于原始 O3 标量循环。
- 8,388,608 元素、全假时，自动 PHI 仍慢约 13%（0.637 对 0.563）。不能从一次 VF 选择推断所有数据分布都获益。

## 复现与限制

[Probe.cpp](Probe.cpp) 只针对本目录的两个命名样例。它不具备通用模式检查、完整元数据保留和失败回滚。使用同一构建的头文件、llvm-config、导出插件符号的 opt 和 llc，开启断言。使用 Clang 18.1.3 生成无优化前端 IR。实验只放在 fork。

```bash
cd experiments/212787-value-phi/placement
taskset -c 2 python3 run.py /path/to/build/bin /tmp/phi-placement
# 可选的历史 PR 对照，仅与固定 main 同时测量
taskset -c 2 python3 run.py /path/to/main/bin /tmp/phi-comparison --pr-opt /path/to/pr/bin/opt
```

[固定 main 数据](main-25d130fc7eff.csv) 和 [工作树数据](current-2d8fc583.csv) 中，base 是原版，ep 是 VectorizerStart，prelv、postlv 是 LV 前后，duplicate 重建 out GEP，vf2、vf4 固定 IC=1，ic2 只强制交错数，noepi 关闭向量尾循环，v2 和 narrow 分别比较 x86-64-v2 和偏好 128 位的基线及改写版本，guard8 只改入口阈值。原 PR 数据只在 originalpr 列。脚本还验证从打印的默认流水线重放能复现原始输出。
