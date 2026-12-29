"""Execute policy.py's SSE/AVX2 outputs on x86-64, including overlapping buffers."""
import ctypes as ct
import random
import subprocess
import sys
from pathlib import Path

tools, out = (Path(s).resolve() for s in sys.argv[1:])
cases = ["normal", "normal_sse", "i32", "i16", "multi_use", "noalias_removed",
         "reverse", "stride2", "dependence", "both_accessed", "n4", "n4_keep",
         "n8_keep", "disabled", "volatile", "atomic"]
objects = []
for case in cases:
    for version in ["plain", "probe"]:
        ir = (out / f"{case}-{version}.ll").read_text()
        name = f"{case}_{version}"
        obj = out / (name + ".o")
        subprocess.run([tools / "llc", "-relocation-model=pic", "-filetype=obj",
                        "-o", obj], input=ir.replace("@select_base(", f"@{name}("),
                       text=True, check=True)
        objects.append(obj)
lib = out / "policy.so"
subprocess.run(["clang", "-shared", *objects, "-o", lib], check=True)
api = ct.CDLL(str(lib))
rng = random.Random(212787)
count = 0
for case in cases:
    word = {"i32": ct.c_uint32, "i16": ct.c_uint16}.get(case, ct.c_uint64)
    size = ct.sizeof(word)
    mask = (1 << (size * 8)) - 1
    lengths = {"n4": [4], "n4_keep": [4], "n8_keep": [8]}.get(case, range(66))
    for n in lengths:
        length = 2 * n + 32
        for mode in ("zero", "ones", "random"):
            cond = (ct.c_uint8 * n)(*[0 if mode == "zero" else 255 if mode == "ones"
                                     else rng.choice([0, 128]) for _ in range(n)])
            old = [rng.getrandbits(8 * size) for _ in range(length)]
            inp = [rng.getrandbits(8 * size) for _ in range(length)]
            for delta in ([None, -8, -1, 0, 1, 8] if case == "noalias_removed" else [None]):
                start = 8 + (delta or 0)
                expected = old.copy()
                other = [0] * length
                for i in range(n):
                    j = 2 * i if case == "stride2" else n - 1 - i if case == "reverse" else i
                    value = expected[start + j]
                    if cond[i]:
                        value = inp[j] if delta is None else expected[8 + j]
                    expected[start + j + (case == "dependence")] = value
                    if case == "multi_use":
                        other[i] = value
                    if case == "both_accessed":
                        other[i] = (inp[i] + 1) & mask
                for version in ("plain", "probe"):
                    data = (word * length)(*old)
                    src = (word * length)(*inp)
                    aux = (word * length)()
                    ptr = ct.byref(data, 8 * size) if delta is not None else src
                    if mode == "zero" and case != "both_accessed" and delta is None:
                        ptr = None
                    args = [ct.byref(data, start * size), ptr, cond, ct.c_uint64(n)]
                    if case in ("multi_use", "both_accessed"):
                        args.append(aux)
                    fn = getattr(api, f"{case}_{version}")
                    fn.restype = None
                    fn(*args)
                    if list(data) != expected or list(aux) != other or list(src) != inp:
                        raise RuntimeError((case, version, n, mode, delta))
                    count += 1
print(f"Passed {count} calls on {len(cases)} host cases, with and without expansion")
