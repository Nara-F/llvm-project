// Experiment only. Kernels are compiled separately, without LTO.
#include <algorithm>
#include <array>
#include <chrono>
#include <cstdio>
#include <numeric>
#include <random>
#include <vector>

using Word = unsigned long long;
using Byte = unsigned char;
using std::size_t;
using Kernel = void(Word *, const Word *, const Byte *, size_t);
#define CASE(Name) extern "C" Kernel Name;
#include "cases.inc"
#undef CASE

static constexpr std::array Kernels = {
#define CASE(Name) &Name,
#include "cases.inc"
#undef CASE
};

int main() {
  std::mt19937 Rng(212787);
  for (size_t N = 0; N <= 257; ++N) {
    std::vector<Byte> Cond(N);
    std::vector<Word> In(N + 2), Init(N + 2);
    std::iota(In.begin(), In.end(), 101ULL);
    std::iota(Init.begin(), Init.end(), 1ULL);
    for (int Mode : {0, 1, 2}) {
      for (auto &C : Cond)
        C = Mode == 0 ? 0 : Mode == 1 ? 255 : (Rng() & 1 ? 128 : 0);
      auto Ref = Init;
      for (size_t I = 0; I < N; ++I)
        if (Cond[I])
          Ref[I + 1] = In[I + 1];
      for (auto K : Kernels) {
        auto Out = Init;
        K(Out.data() + 1, Mode ? In.data() + 1 : nullptr, Cond.data(), N);
        if (Out != Ref) {
          std::fprintf(stderr, "Mismatch n=%zu mode=%d\n", N, Mode);
          return 1;
        }
      }
    }
  }
  std::fprintf(stderr, "%zu kernels passed differential checks\n", Kernels.size());
  std::printf("n,pct,round");
#define CASE(Name) std::printf("," #Name);
#include "cases.inc"
#undef CASE
  std::puts("");
  for (size_t N : {1, 2, 3, 4, 5, 6, 7, 8, 12, 15, 16, 17, 31, 32, 64, 1024,
                   32768, 8388608}) {
    size_t Calls = std::clamp<size_t>((1u << 21) / N, 1, 1u << 19);
    std::vector<Byte> Cond(N);
    std::vector<Word> In(N), Out(N);
    std::iota(In.begin(), In.end(), 1ULL);
    for (int Pct : {0, 5, 50, 95, 100}) {
      if (N < 1024 && Pct != 50)
        continue;
      std::fill(Out.begin(), Out.end(), 0);
      std::fill(Cond.begin(), Cond.end(), 0);
      std::fill_n(Cond.begin(), (N * Pct + 50) / 100, 128);
      std::shuffle(Cond.begin(), Cond.end(), Rng);
      std::array<size_t, Kernels.size()> Order;
      std::iota(Order.begin(), Order.end(), 0);
      for (int Round = 0; Round <= 21; ++Round) {
        std::shuffle(Order.begin(), Order.end(), Rng);
        std::array<double, Kernels.size()> Times;
        for (auto Id : Order) {
          auto K = Kernels[Id];
          using Clock = std::chrono::steady_clock;
          auto Start = Clock::now();
          for (size_t J = 0; J < Calls; ++J)
            K(Out.data(), In.data(), Cond.data(), N);
          Times[Id] = std::chrono::duration<double, std::nano>(Clock::now() - Start)
                          .count() / (Calls * N);
        }
        if (!Round)
          continue;
        std::printf("%zu,%d,%d", N, Pct, Round);
        for (auto T : Times)
          std::printf(",%.6f", T);
        std::puts("");
      }
    }
  }
}
