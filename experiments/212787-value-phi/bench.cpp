// Linux x86-64. Link each kernel separately so the driver cannot inline it.
#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <numeric>
#include <random>
#include <string_view>
#include <type_traits>
#include <vector>

using Word = unsigned long long;
using Byte = unsigned char;
using std::size_t;

extern "C" {
using IR = void(Word *, const Word *, const Byte *, size_t);
using Cpp = void(Word *, const Byte *, const Word *, size_t);
IR select_O3, value_phi_O3, select_late, value_phi_late;
#ifdef COMPARE_PR
IR pr_O3;
#endif
Cpp conditional_copy, guarded_copy;
}

using Clock = std::chrono::steady_clock;
template <auto Kernel>
static double run(Word *Out, const Word *In, const Byte *Cond, size_t N,
                  size_t Calls) {
  auto Start = Clock::now();
  for (size_t I = 0; I < Calls; ++I) {
    if constexpr (std::is_same_v<decltype(Kernel), Cpp *>)
      Kernel(Out, Cond, In, N);
    else
      Kernel(Out, In, Cond, N);
  }
  return std::chrono::duration<double, std::nano>(Clock::now() - Start).count();
}

static constexpr std::array Kernels = {
    run<select_O3>, run<value_phi_O3>, run<select_late>,
    run<value_phi_late>, run<conditional_copy>, run<guarded_copy>,
#ifdef COMPARE_PR
    run<pr_O3>,
#endif
};
static constexpr int Densities[] = {0, 5, 50, 95, 100};

static void fillMask(Byte *Cond, size_t N, int Pct, std::mt19937 &Rng) {
  // Round to the nearest count and share one shuffled mask across kernels.
  // Include noncanonical true bytes.
  for (size_t I = 0; I < N; ++I)
    Cond[I] = I < (N * Pct + 50) / 100 ? 1 + Rng() % 255 : 0;
  std::shuffle(Cond, Cond + N, Rng);
}

static void check() {
  std::mt19937 Rng(123);
  for (size_t N = 0; N <= 257; ++N) {
    for (int Pct : Densities) {
      std::vector<Word> In(N + 2), Initial(N + 2);
      std::vector<Byte> Cond(N + 1);
      fillMask(Cond.data(), N, Pct, Rng);
      for (size_t I = 0; I < N + 2; ++I) {
        In[I] = (Word(Rng()) << 32) | Rng();
        Initial[I] = ~In[I];
      }
      for (size_t Offset : {0u, 1u}) {
        auto Expected = Initial;
        for (size_t I = 0; I < N; ++I)
          if (Cond[I])
            Expected[I + Offset] = In[I + Offset];
        for (size_t K = 0; K < Kernels.size(); ++K) {
          auto Out = Initial;
          Kernels[K](Out.data() + Offset, Pct ? In.data() + Offset : nullptr,
                     Cond.data(), N, 1);
          if (Out != Expected) {
            std::fprintf(stderr, "Mismatch: kernel=%zu n=%zu pct=%d offset=%zu\n",
                         K, N, Pct, Offset);
            std::exit(1);
          }
        }
      }
    }
  }
  std::fprintf(stderr, "Differential checks passed.\n");
}

int main(int argc, char **argv) {
  check();
  if (argc == 2 && std::string_view(argv[1]) == "--check-only")
    return 0;
  if (argc != 1)
    return 2;
  std::mt19937 Rng(212787);
  std::printf("n,pct,round,select_O3,phi_O3,select_late,phi_late,ternary,guarded");
#ifdef COMPARE_PR
  std::printf(",pr_O3");
#endif
  std::puts("");
  for (size_t N : {1, 2, 3, 4, 5, 6, 7, 8, 15, 16, 17, 31, 32, 64, 1024,
                   32768, 8388608}) {
    size_t Calls = std::clamp<size_t>((1u << 22) / N, 1, 1u << 19);
    std::vector<Word> In(N), Out(N);
    std::vector<Byte> Cond(N);
    for (size_t I = 0; I < N; ++I)
      In[I] = (Word(Rng()) << 32) | Rng();
    for (int Pct : Densities) {
      fillMask(Cond.data(), N, Pct, Rng);
      std::fill(Out.begin(), Out.end(), 0);
      std::array<size_t, Kernels.size()> Order;
      std::iota(Order.begin(), Order.end(), 0);
      // Round zero warms up the buffers. Repeating a copy is idempotent.
      for (int Round = 0; Round <= 15; ++Round) {
        std::shuffle(Order.begin(), Order.end(), Rng);
        double Times[Kernels.size()];
        for (size_t K : Order)
          Times[K] = Kernels[K](Out.data(), In.data(), Cond.data(), N, Calls) /
                     (Calls * N);
        if (Round) {
          std::printf("%zu,%d,%d", N, Pct, Round);
          for (double Time : Times)
            std::printf(",%.6f", Time);
          std::puts("");
        }
      }
    }
    std::fflush(stdout);
  }
}
