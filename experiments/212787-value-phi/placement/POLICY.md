# PHI 展开的最小前置条件

**建议在 LV 已接受循环提示之后、创建 PSE 和合法性分析之前匹配候选。** 复用现有 LV 决策，不新增 TTI 接口或 PassBuilder 回调。这里验证的是样例改写进入 LV 后的行为。实际实验仍通过已有的 VectorizerStart 插件运行，尚未把变换移入 LV。

## 哪些判断可复用

- [LoopVectorizePass::processLoop](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L7417) 已通过 `Hints.allowVectorization` 检查是否允许尝试。改写应位于这个检查之后、[创建 PSE](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L7423) 之前。这样还可避开已在更早阶段完全展开的循环。
- [blockCanBePredicated](../../../llvm/lib/Transforms/Vectorize/LoopVectorizationLegality.cpp#L1454) 检查指针、对齐和访问宽度，判定是否需要掩码。复用无条件 store 的目标指针有利于识别安全读取。[LAA](../../../llvm/lib/Transforms/Vectorize/LoopVectorizationLegality.cpp#L1318) 负责处理循环内存依赖和运行时检查。
- [VFSelectionContext](../../../llvm/lib/Transforms/Vectorize/LoopVectorizationPlanner.cpp#L100) 已调用 `TTI.isLegalMaskedLoad`、`isLegalMaskedGather` 等接口。[成本模型](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L1943) 结合连续性和目标支持判断是否需要标量模拟，并对[模拟的掩码加载](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L3608) 施加高成本。无需额外查询固定 VF 或预先强制单位步长。
- [小循环策略](../../../llvm/lib/Transforms/Vectorize/LoopVectorize.cpp#L7502) 已考虑可知的迭代次数。没有固定的最小长度能保证所有动态输入获益。

## 两个反例

1. **不支持掩码加载也能向量化。** `both_accessed` 在同一个循环中额外执行 `other[i] = in[i] + 1`。SSE 目标对 i64 的 `isLegalMaskedLoad` 返回 false，但两个地址均有无条件访问。LV 使用两次普通向量加载、向量 select 和完整写回，VF=2、IC=1。固定 main 上 n=1024 时加速 1.80×。
2. **支持掩码加载也不保证向量化。** 同样的 i64 步长 2，AVX2 和 AVX-512 的查询都返回 true。AVX2 的成本模型选择标量，AVX-512 选择 VF=4 并生成 gather/scatter。将写入改为 `out[i+1]` 引入真实跨迭代依赖后，LAA 在成本比较之前拒绝向量化。

## 实验结果

[决策矩阵](policy.csv) 的 plain 和 probe 分别表示未改写与改写后的普通 O3，数字为 VF × IC。masked_legal 是诊断用 TTI 查询，未参与过滤。使用固定 main `25d130fc7eff` 的 20 个输入，以及工作树 `2d8fc583` 的 18 个 x86 输入。18 个共同输入的记录一致。AVX-512、NEON、SVE 只检查 IR，没有在这些 CPU 上执行。

| 输入 | 观察 | 处理建议 |
|---|---|---|
| 无 noalias | 运行时范围检查，VF=4、IC=4 | 不要求 noalias |
| 一个 load 供两处 store 使用 | VF=4、IC=2 | 同一个 PHI 替换全部使用，不重复访存 |
| 倒序 | VF=4、IC=4 | 不硬编码正向单位步长 |
| i32、i16 | AVX2 分别选 VF=8、标量，AVX-512 的 i16 选 VF=16 | 不固定 i64 或 VF |
| 固定 n=4 | 早期已完全展开。禁止展开后 LV 选 VF=4 | 不给变换另设 n 下限 |
| 显式禁用向量化 | 插件仍改写，LV 遵守提示拒绝。n=1024 时标量耗时从 0.219 升到 0.243 ns/元素 | 复用现有 hint 检查 |
| volatile、atomic | 原型跳过 | 普通加载重写保留 isSimple 检查 |

[固定 main 计时](timing-main-25d130fc7eff.csv)和[工作树计时](timing-current-2d8fc583.csv)仅供本地实验。i5-14600KF、WSL2、逻辑 CPU 2、固定 50% 随机条件，预热后交替调用取 21 轮中位数。无 noalias 计时采用不重叠缓冲区。每版另验证 16 个可执行输入，共 7146 次调用，覆盖部分重叠、空输入、0…65 的动态长度和两个版本的输出。计时受代码布局影响，尤其不能从 VF 或某个样例推断所有输入均有收益。

## 仍须由改写负责

LV 检查的是改写完成后的循环。改写本身必须保持原访问点和执行条件、对齐、地址空间及有定义行为，不能把未选地址改成无条件访问。分支条件要处理 undef/poison。首版只处理普通 load/store；多用户只在合并值支配全部使用时替换，留住仍有使用者的指针计算。样例中解除 load 单用户限制不代表任意共享指针或任意内存操作都可展开。

若内联到 LV，拆块应维护 LoopInfo、DT、LCSSA，处理 SE 和已缓存的 LAA 等分析，并正确报告 CFG 变化，包括后续未向量化的退出路径。当前插件用函数级失效处理，不能直接把它的代码移入 processLoop。标量回退仍可能变慢，成本模型不会撤销改写。

## 复现

在本目录运行。使用与插件匹配且开启断言的 LLVM，运行时验证及计时要求支持 AVX2 的 Linux x86-64 主机。

```bash
bin=/path/to/build/bin
out=$(mktemp -d)/policy
python3 policy.py "$bin" "$out"
python3 check-policy.py "$bin" "$out"
c++ -std=c++17 -O2 time-policy.cpp "$out/policy.so" -o "$out/time-policy"
taskset -c 2 "$out/time-policy" > "$out/timing.csv"
```

测试只用于研究。没有将计时或 TTI 日志加入上游候选测试。
