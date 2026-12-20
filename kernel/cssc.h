// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <bit>
#include <cstdint>
#include <type_traits>

namespace idroid::isa_compat {

// A64 FEAT_CSSC. Register 31 is ZR throughout. W writes clear the upper half.
template <typename U, typename Registers>
bool cssc(uint32_t insn, Registers& regs) {
  using S = std::make_signed_t<U>;
  const auto read = [&](unsigned r) -> U { return r == 31 ? 0 : regs[r]; };
  const U a = read((insn >> 5) & 31);
  U result;
  switch (insn & 0x7ffffc00u) {
    case 0x5ac01800: result = std::countr_zero(a); break;
    case 0x5ac01c00: result = std::popcount(a); break;
    case 0x5ac02000: result = S(a) < 0 ? U(0) - a : a; break;
    default: {
      unsigned op;
      U b;
      if ((insn & 0x7fe0f000u) == 0x1ac06000u) {
        op = (insn >> 10) & 3;
        b = read((insn >> 16) & 31);
      } else if ((insn & 0x7ff00000u) == 0x11c00000u) {
        op = (insn >> 18) & 3;
        const uint8_t imm = insn >> 10;
        b = (op & 1) ? U(imm) : U(int8_t(imm));
      } else {
        return false;
      }
      const bool less = (op & 1) ? a < b : S(a) < S(b);
      result = less == bool(op & 2) ? a : b;
    }
  }
  const unsigned rd = insn & 31;
  if (rd != 31) regs[rd] = result;
  return true;
}

template <typename Context>
bool emulate_cssc(uint32_t insn, Context& m) {
  if (!(insn >> 31 ? cssc<uint64_t>(insn, m.regs) : cssc<uint32_t>(insn, m.regs))) return false;
  m.pc += 4;
  return true;
}

}  // namespace idroid::isa_compat
