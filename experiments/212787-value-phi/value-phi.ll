target triple = "x86_64-unknown-linux-gnu"
define void @value_phi(ptr noalias %out, ptr noalias %in, ptr noalias %cond, i64 %n) {
entry:
  %zero = icmp eq i64 %n, 0
  br i1 %zero, label %exit, label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %latch]
  %cp = getelementptr inbounds i8, ptr %cond, i64 %i
  %c = load i8, ptr %cp, align 1
  %b = icmp ne i8 %c, 0
  %dst = getelementptr inbounds i64, ptr %out, i64 %i
  %safe = freeze i1 %b
  br i1 %safe, label %yes, label %no
yes:
  %src = getelementptr inbounds i64, ptr %in, i64 %i
  %u = load i64, ptr %src, align 8
  br label %join
no:
  %w = load i64, ptr %dst, align 8
  br label %join
join:
  %v = phi i64 [%u, %yes], [%w, %no]
  store i64 %v, ptr %dst, align 8
  br label %latch
latch:
  %next = add nuw i64 %i, 1
  %end = icmp eq i64 %next, %n
  br i1 %end, label %exit, label %loop
exit:
  ret void
}
