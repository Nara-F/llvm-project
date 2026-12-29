; RUN: opt -passes=loop-vectorize -mtriple=x86_64-linux-gnu -mcpu=x86-64-v3 -S %s | FileCheck %s
; RUN: opt -passes='require<block-freq>,print<access-info>,loop-vectorize,verify<domtree>,verify<loops>,verify<scalar-evolution>' \
; RUN:   -mtriple=x86_64-linux-gnu -mcpu=x86-64-v3 -S %s 2>/dev/null | FileCheck %s
; RUN: opt -passes=loop-vectorize -mtriple=x86_64-linux-gnu -mcpu=x86-64-v2 -S %s | FileCheck %s --check-prefix=SSE

; Issue #212787: out[i] = cond[i] ? in[i] : out[i].
; The condition varies by lane. Only the selected input must be readable.

; The destination address can be computed between the load and the store.
define void @select_base(ptr noalias %out, ptr noalias %in, ptr noalias %cond, i64 %n) {
; CHECK-LABEL: define void @select_base(
; CHECK-NOT: vector.memcheck
; CHECK: vector.body:
; CHECK: [[OLD:%.*]] = load <4 x i64>, ptr [[DST:%[^,]+]],
; CHECK: [[NEW:%.*]] = call <4 x i64> @llvm.masked.load.{{.*}}<4 x i1> [[MASK:%[^,]+]],
; CHECK: [[VAL:%.*]] = select <4 x i1> [[MASK]], <4 x i64> [[NEW]], <4 x i64> [[OLD]]
; CHECK: store <4 x i64> [[VAL]], ptr [[DST]],
entry:
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %exit, label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %cp = getelementptr inbounds i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp, align 1
  %take = icmp ne i8 %c, 0
  %base = select i1 %take, ptr %in, ptr %out
  %ptr = getelementptr inbounds i64, ptr %base, i64 %i
  %v = load i64, ptr %ptr, align 8
  %dst = getelementptr inbounds i64, ptr %out, i64 %i
  store i64 %v, ptr %dst, align 8
  %next = add nuw i64 %i, 1
  %done = icmp eq i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret void
}

; The two GEPs can also precede the select, with the arms swapped.
define void @select_geps(ptr noalias %out, ptr noalias %in, ptr noalias %cond, i64 %n) {
; CHECK-LABEL: define void @select_geps(
; CHECK-NOT: vector.memcheck
; CHECK: vector.body:
; CHECK: [[COPY:%.*]] = xor <4 x i1> [[KEEP:%[^,]+]], splat (i1 true)
; CHECK: [[NEW:%.*]] = call <4 x i64> @llvm.masked.load.{{.*}}<4 x i1> [[COPY]],
; CHECK: [[OLD:%.*]] = load <4 x i64>, ptr [[DST:%[^,]+]],
; CHECK: [[VAL:%.*]] = select <4 x i1> [[KEEP]], <4 x i64> [[OLD]], <4 x i64> [[NEW]]
; CHECK: store <4 x i64> [[VAL]], ptr [[DST]],
;
; Check the scalar CFG when the cost model rejects vectorization.
; SSE-LABEL: define void @select_geps(
; SSE-NOT: vector.body:
; SSE: [[SAFE:%.*]] = freeze i1 %keep
; SSE-NEXT: br i1 [[SAFE]], label %[[KEEP:.*]], label %[[COPY:.*]]
; SSE: [[OLD:%.*]] = load i64, ptr %dst
; SSE: [[NEW:%.*]] = load i64, ptr %src
; SSE: [[VAL:%.*]] = phi i64 [ [[NEW]], %[[COPY]] ], [ [[OLD]], %[[KEEP]] ]
; SSE-NEXT: store i64 [[VAL]], ptr %dst
entry:
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %exit, label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %cp = getelementptr inbounds i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp, align 1
  %keep = icmp eq i8 %c, 0
  %dst = getelementptr inbounds i64, ptr %out, i64 %i
  %src = getelementptr inbounds i64, ptr %in, i64 %i
  %ptr = select i1 %keep, ptr %dst, ptr %src
  %v = load i64, ptr %ptr, align 8
  store i64 %v, ptr %dst, align 8
  %next = add nuw i64 %i, 1
  %done = icmp eq i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret void
}

; Selecting the loaded values exposes both access patterns to the vectorizer.
define void @value_phi(ptr noalias %out, ptr noalias %in, ptr noalias %cond, i64 %n) {
; CHECK-LABEL: define void @value_phi(
; CHECK-NOT: vector.memcheck
; CHECK: vector.body:
; CHECK: [[OLD:%.*]] = load <4 x i64>, ptr [[DST:%[^,]+]],
; CHECK: [[NEW:%.*]] = call <4 x i64> @llvm.masked.load.{{.*}}<4 x i1> [[MASK:%[^,]+]],
; CHECK: [[VAL:%.*]] = select <4 x i1> [[MASK]], <4 x i64> [[NEW]], <4 x i64> [[OLD]]
; CHECK: store <4 x i64> [[VAL]], ptr [[DST]],
entry:
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %exit, label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %join ]
  %cp = getelementptr inbounds i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp, align 1
  %take = icmp ne i8 %c, 0
  %dst = getelementptr inbounds i64, ptr %out, i64 %i
  %safe = freeze i1 %take
  br i1 %safe, label %copy, label %keep

copy:
  %src = getelementptr inbounds i64, ptr %in, i64 %i
  %new = load i64, ptr %src, align 8
  br label %join

keep:
  %old = load i64, ptr %dst, align 8
  br label %join

join:
  %v = phi i64 [ %new, %copy ], [ %old, %keep ]
  store i64 %v, ptr %dst, align 8
  %next = add nuw i64 %i, 1
  %done = icmp eq i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret void
}

; A second use of the load must also use the PHI. The read of out[i-1]
; depends on the preceding iteration's store, so LAA must still reject it.
define void @dependent(ptr %out, ptr noalias %other, ptr noalias %cond, i64 %n) {
; CHECK-LABEL: define void @dependent(
; CHECK-NOT: vector.body:
; CHECK: load i64, ptr %dst
; CHECK: [[VAL:%.*]] = phi i64 [
; CHECK-NEXT: store i64 [[VAL]], ptr %dst
; CHECK-NEXT: store i64 [[VAL]], ptr %extra
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %next = add nuw i64 %i, 1
  %cp = getelementptr i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp
  %take = icmp ne i8 %c, 0
  %src = getelementptr i64, ptr %out, i64 %i
  %dst = getelementptr i64, ptr %out, i64 %next
  %extra = getelementptr i64, ptr %other, i64 %i
  %ptr = select i1 %take, ptr %src, ptr %dst
  %v = load i64, ptr %ptr
  store i64 %v, ptr %dst
  store i64 %v, ptr %extra
  %done = icmp eq i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret void
}

; Neither a different index nor a non-simple access is a conditional copy.
define void @unmatched(ptr %out, ptr %in, ptr %cond, i64 %n) {
; CHECK-LABEL: define void @unmatched(
; CHECK: %base = select i1 %take, ptr %in, ptr %out
; CHECK: %v = load i64, ptr %ptr
; CHECK-NEXT: store i64 %v, ptr %next.dst
; CHECK: %a = load volatile i64, ptr %ptr
; CHECK-NEXT: store i64 %a, ptr %dst
; CHECK: %b = load i64, ptr %ptr
; CHECK-NEXT: store atomic i64 %b, ptr %dst monotonic
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %next = add nuw i64 %i, 1
  %cp = getelementptr i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp
  %take = icmp ne i8 %c, 0
  %dst = getelementptr i64, ptr %out, i64 %i
  %next.dst = getelementptr i64, ptr %out, i64 %next
  %base = select i1 %take, ptr %in, ptr %out
  %ptr = getelementptr i64, ptr %base, i64 %i
  %v = load i64, ptr %ptr
  store i64 %v, ptr %next.dst
  %a = load volatile i64, ptr %ptr
  store i64 %a, ptr %dst
  %b = load i64, ptr %ptr
  store atomic i64 %b, ptr %dst monotonic, align 8
  %done = icmp eq i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret void
}

define void @disabled(ptr %out, ptr %in, i64 %n) {
; CHECK-LABEL: define void @disabled(
; CHECK: %ptr = select i1 %take, ptr %src, ptr %dst
; CHECK-NEXT: %v = load i64, ptr %ptr
; CHECK-NEXT: store i64 %v, ptr %dst
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %take = icmp ult i64 %i, 42
  %src = getelementptr i64, ptr %in, i64 %i
  %dst = getelementptr i64, ptr %out, i64 %i
  %ptr = select i1 %take, ptr %src, ptr %dst
  %v = load i64, ptr %ptr
  store i64 %v, ptr %dst
  %next = add nuw i64 %i, 1
  %done = icmp eq i64 %next, %n
  br i1 %done, label %exit, label %loop, !llvm.loop !0

exit:
  ret void
}

!0 = distinct !{!0, !1}
!1 = !{!"llvm.loop.vectorize.disable"}
