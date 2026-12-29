// Experiment only: exercise the two fixtures at different pipeline positions.
// No general matcher, profitability policy or attempt to preserve metadata.
#include "llvm/Analysis/TargetTransformInfo.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/InstIterator.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Plugins/PassPlugin.h"
#include "llvm/Transforms/Utils/BasicBlockUtils.h"
#include "llvm/Transforms/Utils/Local.h"
#include <cstdlib>

using namespace llvm;

namespace {
struct Probe : OptionalPassInfoMixin<Probe> {
  PreservedAnalyses run(Function &F, FunctionAnalysisManager &AM) {
    if (F.getName() != "select_base" && F.getName() != "conditional_copy")
      return PreservedAnalyses::all();

    for (Instruction &I : instructions(F)) {
      auto *L = dyn_cast<LoadInst>(&I);
      if (!L || !L->isSimple() || !L->getType()->isIntegerTy())
        continue;
      auto *Next = L->getNextNode();
      if (isa<GetElementPtrInst>(Next))
        Next = Next->getNextNode();
      auto *Store = dyn_cast<StoreInst>(Next);
      if (!Store || !Store->isSimple() || Store->getValueOperand() != L ||
          Store->getParent() != L->getParent())
        continue;
      auto *Ptr = dyn_cast<Instruction>(L->getPointerOperand());
      if (!Ptr)
        continue;
      auto *GEP = dyn_cast<GetElementPtrInst>(Ptr);
      auto *Sel = dyn_cast<SelectInst>(GEP ? GEP->getPointerOperand() : Ptr);
      if (!Sel || !Sel->getCondition()->getType()->isIntegerTy(1))
        continue;

      // Diagnostic only. Let LV choose widening, gathering or scalarization.
      if (std::getenv("PROBE_TTI")) {
        auto &TTI = AM.getResult<TargetIRAnalysis>(F);
        errs() << "probe masked="
               << TTI.isLegalMaskedLoad(L->getType(), L->getAlign(),
                                        L->getPointerAddressSpace())
               << " load-uses=" << L->getNumUses()
               << " ptr-uses=" << Ptr->getNumUses() << "\n";
      }

      // Clang can compute the output address between the load and store.
      if (L->getNextNode() != Store) {
        auto *Dst = dyn_cast_or_null<GetElementPtrInst>(L->getNextNode());
        if (!Dst || Dst != Store->getPointerOperand() ||
            llvm::is_contained(Dst->operands(), L))
          continue;
        Dst->moveBefore(L->getIterator());
      }
      IRBuilder<> B(L);
      Value *Safe = B.CreateFreeze(Sel->getCondition(), "safe");
      Instruction *Then, *Else;
      SplitBlockAndInsertIfThenElse(Safe, L, &Then, &Else);
      auto Read = [&](Value *Addr, Instruction *Term) {
        B.SetInsertPoint(Term);
        if (GEP) {
          // Reuse precisely the address that the unconditional store uses.
          // Keep a duplicate-GEP control to test the LV masking decision.
          auto *Dst = dyn_cast<GetElementPtrInst>(Store->getPointerOperand());
          if (!std::getenv("PROBE_DUP_GEP") && Dst &&
              Addr == Dst->getPointerOperand() && GEP->getNumIndices() == 1 &&
              Dst->getNumIndices() == 1 &&
              GEP->getSourceElementType() == Dst->getSourceElementType() &&
              GEP->getOperand(1) == Dst->getOperand(1)) {
            Addr = Dst;
          } else {
            auto *Copy = GEP->clone();
            Copy->setOperand(0, Addr);
            Addr = B.Insert(Copy);
          }
        }
        return B.CreateAlignedLoad(L->getType(), Addr, L->getAlign());
      };
      Value *T = Read(Sel->getTrueValue(), Then);
      Value *E = Read(Sel->getFalseValue(), Else);
      B.SetInsertPoint(L);
      auto *Phi = B.CreatePHI(L->getType(), 2, "probe.value");
      Phi->addIncoming(T, Then->getParent());
      Phi->addIncoming(E, Else->getParent());
      L->replaceAllUsesWith(Phi);
      L->eraseFromParent();
      RecursivelyDeleteTriviallyDeadInstructions(Ptr);
      errs() << "PHI probe: " << F.getName() << "\n";
      return PreservedAnalyses::none();
    }
    return PreservedAnalyses::all();
  }
};
} // namespace

extern "C" LLVM_ATTRIBUTE_WEAK PassPluginLibraryInfo llvmGetPassPluginInfo() {
  return {LLVM_PLUGIN_API_VERSION, "phi-probe", LLVM_VERSION_STRING,
          [](PassBuilder &PB) {
            PB.registerVectorizerStartEPCallback(
                [](FunctionPassManager &PM, OptimizationLevel) {
                  PM.addPass(Probe());
                });
            PB.registerPipelineParsingCallback(
                [](StringRef Name, FunctionPassManager &PM,
                   ArrayRef<PassBuilder::PipelineElement>) {
                  if (Name != "phi-probe")
                    return false;
                  PM.addPass(Probe());
                  return true;
                });
          }};
}
