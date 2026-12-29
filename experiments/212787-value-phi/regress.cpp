// Linux x86-64 runtime checks for the pinned, unpatched LLVM build.
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <numeric>
#include <sys/mman.h>
#include <unistd.h>

using Word = unsigned long long;
using Byte = unsigned char;
using std::size_t;
extern "C" {
using Kernel = void(Word *, const Word *, const Byte *, size_t);
Kernel select_O3, value_phi, ref_overlap, phi_overlap;
extern volatile Byte entered;
}

static void checkGuardedInput() {
  // Let a vector straddle the page boundary. An unconditional read of even
  // one masked-off input lane will fault, although out remains writable.
  long Page = sysconf(_SC_PAGESIZE);
  if (Page < 4096)
    std::abort();
  auto *Map = static_cast<Byte *>(mmap(nullptr, 2 * Page, PROT_READ | PROT_WRITE,
                                      MAP_PRIVATE | MAP_ANONYMOUS, -1, 0));
  if (Map == MAP_FAILED || mprotect(Map + Page, Page, PROT_NONE)) {
    std::perror("guard page");
    std::exit(1);
  }
  for (size_t N = 0; N <= 65; ++N) {
    for (size_t Valid = 0; Valid <= N; ++Valid) {
      auto *In = reinterpret_cast<Word *>(Map + Page - Valid * sizeof(Word));
      std::array<Byte, 65> Cond{};
      std::fill_n(Cond.begin(), Valid, 0x80);
      std::iota(In, In + Valid, 101ULL);
      std::array<Word, 66> Ref{}, Phi{};
      std::iota(Ref.begin(), Ref.end(), 1ULL);
      Phi = Ref;
      select_O3(Ref.data(), In, Cond.data(), N);
      entered = 0;
      value_phi(Phi.data(), In, Cond.data(), N);
      if (Ref != Phi || entered != (N >= 16)) {
        std::fprintf(stderr, "Guard/path mismatch n=%zu valid=%zu entered=%d\n",
                     N, Valid, int(entered));
        std::exit(1);
      }
    }
  }
  munmap(Map, 2 * Page);
}

static void checkOverlap() {
  // For positive offsets a store can feed a later iteration's load. Preserve
  // sequential semantics in the oracle, including values written earlier.
  for (int Delta : {-8, -1, 0, 1, 8}) {
    for (size_t N = 0; N <= 65; ++N) {
      for (int Pattern = 0; Pattern < 3; ++Pattern) {
        std::array<Word, 82> Expected;
        std::iota(Expected.begin(), Expected.end(), 1ULL);
        auto Ref = Expected, Phi = Expected;
        std::array<Byte, 65> Cond{};
        const size_t Dst = 8 + Delta;
        for (size_t I = 0; I < N; ++I) {
          Cond[I] = Pattern == 0 || I % 3 == size_t(Pattern - 1);
          if (Cond[I])
            Expected[Dst + I] = Expected[8 + I];
        }
        ref_overlap(Ref.data() + Dst, Ref.data() + 8, Cond.data(), N);
        phi_overlap(Phi.data() + Dst, Phi.data() + 8, Cond.data(), N);
        if (Ref != Expected || Phi != Expected) {
          std::fprintf(stderr, "Overlap mismatch n=%zu delta=%d pattern=%d\n",
                       N, Delta, Pattern);
          std::exit(1);
        }
      }
    }
  }
}

int main() {
  checkGuardedInput();
  checkOverlap();
  std::puts("Guard pages, vector entry and overlap checks passed.");
}
