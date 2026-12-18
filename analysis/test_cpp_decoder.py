#!/usr/bin/env python3
"""test_cpp_decoder.py — host-compile the decoder from windows/mactouch_probe.cpp (the part that
does not touch Win32) against the conformance vectors, so the C++ decoder and the Python decoder
are both checked against windows/vectors.txt on macOS/Linux.

It extracts `struct Touch/Frame`, `decode_report`, `hex2bin`, `cmd_decode` from the C++ source,
wraps them with a small main() (vectors + a 0xF7 double report + a +-4096 boundary vector),
compiles with clang++ (or g++) and runs it.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
CPP = os.path.join(ROOT, "windows", "mactouch_probe.cpp")
VECTORS = os.path.join(ROOT, "windows", "vectors.txt")

SHIM = r"""
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <cstdint>
#include <string>
#include <vector>
"""

MAIN = r"""
int main(int argc, char** argv) {
    int rc = cmd_decode(argc > 1 ? argv[1] : "vectors.txt");
    if (rc != 0) { printf("vector test FAILED (rc=%d)\n", rc); return 1; }
    // 0xF7 double report: first report no click, second report click=1
    uint8_t wrap[] = {0xF7, 0x04, 0x31, 0x00, 0x00, 0x00, 0x31, 0x01, 0x00, 0x00};
    Frame fr[2] = {};
    int nf = decode_report(wrap, sizeof wrap, fr);
    printf("double report: frames=%d click0=%d click1=%d\n", nf, nf > 0 ? fr[0].click : -1, nf > 1 ? fr[1].click : -1);
    if (nf != 2 || fr[0].click != 0 || fr[1].click != 1) { printf("0xF7 test FAILED\n"); return 1; }
    // boundary vector x=-4096, y=+4096 (y stored negated)
    uint8_t bnd[] = {0x31, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x82, 0x14, 0x12, 0x0c, 0x3c, 0x81};
    nf = decode_report(bnd, sizeof bnd, fr);
    printf("boundary: frames=%d x=%d y=%d n=%d\n", nf, fr[0].t[0].x, fr[0].t[0].y, fr[0].n);
    if (nf != 1 || fr[0].t[0].x != -4096 || fr[0].t[0].y != 4096) { printf("boundary test FAILED\n"); return 1; }
    printf("all host tests OK\n");
    return 0;
}
"""


def main():
    src = open(CPP).read()
    i = src.index("struct Touch {")
    k = src.index("static int hex2bin(")
    l = src.index("static int cmd_decode(")
    m = src.index("// ───────────── enumeration ─────────────")
    code = SHIM + src[i:k] + src[k:m] + MAIN
    cc = shutil.which("clang++") or shutil.which("g++")
    if not cc:
        print("SKIP: no C++ compiler found")
        return 0
    d = tempfile.mkdtemp(prefix="mt_dec_")
    cf = os.path.join(d, "dec_host.cpp")
    exe = os.path.join(d, "dec_host")
    open(cf, "w").write(code)
    r = subprocess.run([cc, "-std=c++17", "-O1", cf, "-o", exe], capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stdout, r.stderr)
        print("compile FAILED")
        return 1
    r = subprocess.run([exe, VECTORS], capture_output=True, text=True)
    print(r.stdout.strip())
    if r.returncode != 0 or "mismatches: 0" not in r.stdout or "all host tests OK" not in r.stdout:
        print(r.stderr)
        print("C++ decoder test FAILED")
        return 1
    print("C++ decoder test OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
