target triple = "x86_64-unknown-linux-gnu"
define void @select_base(ptr noalias %out, ptr noalias %in, ptr noalias %cond, i64 %n) {
entry:
  %zero = icmp eq i64 %n, 0
  br i1 %zero, label %exit, label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %latch]
  %cp = getelementptr inbounds i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp, align 1
  %b = icmp ne i8 %c, 0
  %dst = getelementptr inbounds i64, ptr %out, i64 %i
  %s = select i1 %b, ptr %in, ptr %out
  %p = getelementptr inbounds i64, ptr %s, i64 %i
  %v = load i64, ptr %p, align 8
  store i64 %v, ptr %dst, align 8
  br label %latch
latch:
  %next = add nuw i64 %i, 1
  %end = icmp eq i64 %next, %n
  br i1 %end, label %exit, label %loop
exit:
  ret void
}
