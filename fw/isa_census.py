# SPDX-License-Identifier: GPL-3.0-or-later

# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy"]
# ///
"""Count instructions in a dyld shared cache's executable mappings that need CPU
features beyond Armv8.0, or that a native-execution host must rewrite; and, apart, those of
features newer than the first Apple silicon Macs', which decide the Macs a firmware's
generation runs on (tools/fwprep/devices.json: its generations' cpuFeatures).

Scans every executable mapping of every subcache file. Data inside executable
mappings (strings, constants) can match a mask by chance; with 20+ fixed bits that
is a few hundred words in a few GB, so counts are approximate in their last digits
(the "udf" line gauges that noise). A class with fewer fixed bits is approximate, and says so.

On a Mac the second table also says whether this Mac's processor has each feature
(sysctl hw.optional.arm.FEAT_*).

usage: uv run fw/isa_census.py CACHE_DIR
"""
import struct
import subprocess
import sys
from pathlib import Path

import numpy as np

# name: (mask, value, what a native Armv8.0 host must do)
CLASSES = {
    "LSE ld<op>/swp":      (0x3F208C00, 0x38200000, "needs LSE (v8.1)"),
    "LSE cas":             (0x3FA07C00, 0x08A07C00, "needs LSE (v8.1)"),
    "LSE casp":            (0xBFA07C00, 0x08207C00, "needs LSE (v8.1)"),
    "ldapr":               (0x3FFFFC00, 0x38BFC000, "v8.3, 1:1 -> ldar"),
    "ldapur/stlur":        (0x3F200C00, 0x19000000, "v8.4"),
    "pac/aut/xpac (dp1)":  (0xFFFFC000, 0xDAC10000, "v8.3, 1:1 -> nop"),
    "pacga":               (0xFFE0FC00, 0x9AC03000, "v8.3, 1:1 -> eor"),
    "br/blr/ret *A*":      (0xFE9FF800, 0xD61F0800, "v8.3, 1:1 -> br/blr/ret"),
    "ldraa/ldrab":         (0xFF200400, 0xF8200400, "v8.3, ldr if offset fits"),
    "fjcvtzs":             (0xFFFFFC00, 0x1E7E0000, "v8.3, multi-instruction"),
    "fp16 scalar (approx)":(0xFF200000, 0x1EE00000, "v8.2 FP16"),
    "sdot/udot vector":    (0xBFA0FC00, 0x0E809400, "v8.2 DotProd"),
    "mrs tpidrro_el0":     (0xFFFFFFE0, 0xD53BD060, "1:1 rewrite (Linux keeps 0)"),
    "svc #0x80":           (0xFFFFFFFF, 0xD4001001, "trap (seccomp) or rewrite"),
    "hint pac (paciasp..)":(0xFFFFFD1F, 0xD503211F, "nop on v8.0: free"),
}
# Features newer than an Apple M1's (Armv8.5 without these). name: (mask, value, the
# feature, its hw.optional.arm sysctl or None). The encodings are the Arm A-profile
# reference's; `REFINE` narrows the classes whose opcode field a mask alone cannot.
NEWER = {
    "bti (hint)":          (0xFFFFFF3F, 0xD503241F, "BTI v8.5: nop where absent", "FEAT_BTI"),
    "wfet/wfit":           (0xFFFFFFC0, 0xD5031000, "WFxT v8.7", "FEAT_WFxT"),
    "bfcvt":               (0xFFFFFC00, 0x1E634000, "BF16 v8.6", "FEAT_BF16"),
    "bfdot vector":        (0xBFE0FC00, 0x2E40FC00, "BF16 v8.6", "FEAT_BF16"),
    "usdot vector":        (0xBFE0FC00, 0x0E809C00, "I8MM v8.6", "FEAT_I8MM"),
    "smmla/ummla/usmmla":  (0xBFE0F400, 0x4E80A400, "I8MM v8.6", "FEAT_I8MM"),
    "frint32/64":          (0xFFBE7C00, 0x1E284000, "FRINTTS v8.5", "FEAT_FRINTTS"),
    "axflag/xaflag/cfinv": (0xFFFFFFDF, 0xD500401F, "FlagM, FlagM2", "FEAT_FlagM2"),
    "mops cpy*/set* (approx)":(0x3B200C00, 0x19000400, "MOPS v8.8", "FEAT_MOPS"),
    "bc.cond (approx)":    (0xFF000010, 0x54000010, "HBC v8.8", "FEAT_HBC"),
    "cssc abs/cnt/ctz":    (0x7FFFE000, 0x5AC00000, "CSSC v8.9", "FEAT_CSSC"),
    "cssc min/max reg":    (0x7FE0F000, 0x1AC06000, "CSSC v8.9", "FEAT_CSSC"),
    "cssc min/max imm":    (0x7FF00000, 0x11C00000, "CSSC v8.9", "FEAT_CSSC"),
    "lse128 (approx)":     (0xFF20EC00, 0x19200000, "LSE128 v9.4", "FEAT_LSE128"),
    "reta*sppc":           (0xFFC0001F, 0x5500001F, "PAuth_LR v9.5: fwprep -> ret", "FEAT_PAuth_LR"),
    "pac{nb}i*sppc":       (0xFFFFDBFF, 0xDAC183FE, "PAuth_LR v9.5: fwprep -> nop", "FEAT_PAuth_LR"),
    "auti*sppc label":     (0xFFC0001F, 0xF380001F, "PAuth_LR v9.5: fwprep -> nop", "FEAT_PAuth_LR"),
    "addpt/subpt":         (0xBFE0E000, 0x9A002000, "CPA v9.5: fwprep -> add/sub", "FEAT_CPA"),
    "maddpt/msubpt":       (0xFFE00000, 0x9B600000, "CPA v9.5: fwprep -> madd/msub", "FEAT_CPA"),
    "cb<cc> (approx)":     (0x7E000000, 0x74000000, "CMPBR v9.6", "FEAT_CMPBR"),
    "mte irg/gmi/subp":    (0xFFE0E800, 0x9AC00000, "MTE", "FEAT_MTE"),
    "mte addg/subg":       (0xBFC0C000, 0x91800000, "MTE", "FEAT_MTE"),
    "mte stg/ldg family":  (0xFF200000, 0xD9200000, "MTE", "FEAT_MTE"),
    "smstart/smstop":      (0xFFFFF8FF, 0xD503407F, "SME", "FEAT_SME"),
    "sme (approx)":        (0x9E000000, 0x80000000, "SME", "FEAT_SME"),
    "sve (approx)":        (0x1E000000, 0x04000000, "SVE, or SME streaming", "FEAT_SME"),
    "udf (high half zero)":(0xFFFF0000, 0x00000000, "data and padding: the noise", None),
}


def refine(name: str, words, hit):
    """Narrow a class's hits by the opcode field (bits 15-10) its mask leaves open."""
    op = (words >> 10) & 0x3F
    if name == "cssc abs/cnt/ctz":  # ctz 6, cnt 7, abs 8, with opcode2 zero
        return hit & (op >= 6) & (op <= 8) & (((words >> 16) & 0x1F) == 0)
    if name == "mte irg/gmi/subp":  # subp 0, irg 4, gmi 5
        return hit & ((op == 0) | (op == 4) | (op == 5))
    return hit


def host_has(sysctl: str | None) -> str:
    """Whether this Mac's processor has the feature: "yes", "no", "unlisted" where this macOS
    has no such sysctl (the Mac app takes that for no), or "" off a Mac."""
    if sysctl is None or sys.platform != "darwin":
        return ""
    out = subprocess.run(["/usr/sbin/sysctl", "-n", "hw.optional.arm." + sysctl], capture_output=True, text=True)
    return {"1": "yes", "0": "no"}.get(out.stdout.strip(), "unlisted")


MRS_MASK, MRS_VAL = 0xFFF00000, 0xD5300000  # mrs Xt, S3_op1_Cn_Cm_op2


def mappings(path: Path):
    with path.open("rb") as f:
        hdr = f.read(0x200)
        if not hdr.startswith(b"dyld_v1"):
            return []
        off, count = struct.unpack_from("<II", hdr, 0x10)
        f.seek(off)
        out = []
        for _ in range(count):
            addr, size, foff, maxp, initp = struct.unpack("<QQQII", f.read(32))
            out.append((addr, size, foff, maxp, initp))
        return out


def main(cache_dir: str) -> None:
    files = sorted(p for p in Path(cache_dir).glob("dyld_shared_cache_arm64e*")
                   if p.suffix not in (".atlas", ".symbols", ".map"))
    totals = {k: 0 for k in CLASSES}
    newer = {k: 0 for k in NEWER}
    examples: dict[str, list[str]] = {k: [] for k in NEWER}
    sysregs: dict[int, int] = {}
    words_total = 0
    for p in files:
        for addr, size, foff, maxp, initp in mappings(p):
            if not (initp & 4):  # VM_PROT_EXECUTE
                continue
            words = np.fromfile(p, dtype="<u4", count=size // 4, offset=foff)
            words_total += words.size
            for name, (mask, val, _) in CLASSES.items():
                totals[name] += int(np.count_nonzero((words & mask) == val))
            for name, (mask, val, _, _) in NEWER.items():
                hit = refine(name, words, (words & mask) == val)
                count = int(np.count_nonzero(hit))
                newer[name] += count
                if count and len(examples[name]) < 3:
                    i = int(np.argmax(hit))
                    examples[name].append(f"{addr + 4 * i:#x}:{int(words[i]):08x}")
            mrs = words[(words & MRS_MASK) == MRS_VAL]
            regs, counts = np.unique(mrs & 0xFFFFFFE0, return_counts=True)
            for r, c in zip(regs.tolist(), counts.tolist()):
                sysregs[r] = sysregs.get(r, 0) + c
    print(f"executable words scanned: {words_total:,} ({words_total * 4 / 2**30:.2f} GiB)\n")
    print(f"{'class':24} {'count':>12}  host action")
    for name, (_, _, action) in CLASSES.items():
        print(f"{name:24} {totals[name]:>12,}  {action}")
    print("\nfeatures newer than the first Apple silicon Macs' (the first few: address:word)")
    print(f"{'class':24} {'count':>12}  {'feature':28} {'this Mac':9} examples")
    for name, (_, _, feature, sysctl) in NEWER.items():
        print(f"{name:24} {newer[name]:>12,}  {feature:28} {host_has(sysctl):9} {' '.join(examples[name])}")
    print("\nmrs system registers (op0=3), by count:")
    for r, c in sorted(sysregs.items(), key=lambda x: -x[1])[:25]:
        op1, crn, crm, op2 = (r >> 16) & 7, (r >> 12) & 15, (r >> 8) & 15, (r >> 5) & 7
        print(f"  S3_{op1}_C{crn}_C{crm}_{op2:<3} {c:>10,}")


if __name__ == "__main__":
    main(sys.argv[1])
