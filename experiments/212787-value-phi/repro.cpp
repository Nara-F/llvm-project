// Fixture for llvm-project #212787, Linux x86-64 ABI. No C++ headers required.
using Word = unsigned long long;
using Size = __SIZE_TYPE__;
using Byte = unsigned char;
extern "C" __attribute__((noinline))
void conditional_copy(Word *__restrict out, const Byte *__restrict cond,
                      const Word *__restrict in, Size n) {
  for (Size i = 0; i != n; ++i)
    out[i] = cond[i] ? in[i] : out[i];
}
extern "C" __attribute__((noinline))
void guarded_copy(Word *__restrict out, const Byte *__restrict cond,
                  const Word *__restrict in, Size n) {
  for (Size i = 0; i != n; ++i)
    if (cond[i]) out[i] = in[i];
}
