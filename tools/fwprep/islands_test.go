// SPDX-License-Identifier: GPL-3.0-or-later

package main

import "testing"

// Every CSSC form, W and X, with the flags free after it or not, gets an island that branches
// back to the word after it; a result into ZR is a NOP; anything else is no island.
// (From CaiRuJi's tests in #23.)
func TestIslandCode(t *testing.T) {
	const pc, at = 0x180008000, 0x181000000
	for _, base := range []uint32{0x5ac01800, 0x5ac01c00, 0x5ac02000, 0x1ac06000, 0x11c00000} {
		for _, sf := range []uint32{0, 1 << 31} {
			for _, dead := range []bool{true, false} {
				w := sf | base | 1<<5
				code, nop := islandCode(w, pc, at, dead)
				if nop || len(code) < 2 {
					t.Fatalf("%#x: no island", w)
				}
				last := code[len(code)-1]
				back := int64(at+4*(len(code)-1)) + int64(int32(last<<6)>>4)
				if last>>26 != 5 || back != pc+4 {
					t.Fatalf("%#x: the island goes back to %#x", w, back)
				}
				if len(code)*4 > islandMaxSize {
					t.Fatalf("%#x: an island of %d words, more than islandMaxSize", w, len(code))
				}
				if _, nop := islandCode(w|31, pc, at, dead); !nop {
					t.Fatalf("%#x: a result into ZR is not a NOP", w|31)
				}
			}
		}
	}
	if code, nop := islandCode(0xd503201f, pc, at, false); nop || len(code) != 0 {
		t.Fatal("an island for a NOP")
	}
}
