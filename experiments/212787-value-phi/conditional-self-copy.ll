; RUN: opt -passes=loop-vectorize -mtriple=x86_64-linux-gnu -mcpu=x86-64-v3 -S %s | FileCheck %s

; Issue #212787: out[i] = cond[i] ? in[i] : out[i].
; The condition varies by lane. Only the selected input must be readable.

; FIXME: Recognize the unit-stride accesses through the selected base.
define void @select_base(ptr noalias %out, ptr noalias %in, ptr noalias %cond, i64 %n) {
; CHECK-LABEL: define void @select_base(
; CHECK-NOT: vector.body:
; CHECK: [[BASE:%.*]] = select i1 %take, ptr %in, ptr %out
; CHECK: getelementptr inbounds i64, ptr [[BASE]], i64 %i
; CHECK: ret void
entry:
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %exit, label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %cp = getelementptr inbounds i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp, align 1
  %take = icmp ne i8 %c, 0
  %dst = getelementptr inbounds i64, ptr %out, i64 %i
  %base = select i1 %take, ptr %in, ptr %out
  %ptr = getelementptr inbounds i64, ptr %base, i64 %i
  %v = load i64, ptr %ptr, align 8
  store i64 %v, ptr %dst, align 8
  %next = add nuw i64 %i, 1
  %done = icmp eq i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret void
}

; FIXME: The two GEPs can also precede the select, with the arms swapped.
define void @select_geps(ptr noalias %out, ptr noalias %in, ptr noalias %cond, i64 %n) {
; CHECK-LABEL: define void @select_geps(
; CHECK-NOT: vector.body:
; CHECK: [[PTR:%.*]] = select i1 %keep, ptr %dst, ptr %src
; CHECK: load i64, ptr [[PTR]]
; CHECK: ret void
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
