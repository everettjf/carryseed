// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bytes"
	"regexp"
	"testing"
)

func TestUnitsOfAModelDiffer(t *testing.T) {
	defer func() { unitID = "" }()
	names := []string{"serial-number", "mlb-serial-number", "unique-chip-id", "mac-address-wifi0", "mac-address-bluetooth0", "local-mac-address"}
	of := func(unit string) map[string][]byte {
		unitID = unit
		got := map[string][]byte{"uuid": []byte(unitUUID("any"))}
		for _, n := range names {
			got[n] = unitFill(n, fills[n])
			if len(got[n]) != len(fills[n]) {
				t.Errorf("%s: %d bytes, want %d", n, len(got[n]), len(fills[n]))
			}
		}
		return got
	}
	none, a, b, again := of(""), of("A1"), of("B2"), of("A1")
	for n := range a {
		if n != "uuid" && !bytes.Equal(none[n], fills[n]) {
			t.Errorf("%s changed without a unit", n)
		}
		if bytes.Equal(a[n], b[n]) || bytes.Equal(a[n], none[n]) {
			t.Errorf("%s is another unit's: %x", n, a[n])
		}
		if !bytes.Equal(a[n], again[n]) {
			t.Errorf("%s is not the same again", n)
		}
	}
	if !bytes.Equal(a["mac-address-wifi0"], a["local-mac-address"]) || bytes.Equal(a["mac-address-wifi0"], a["mac-address-bluetooth0"]) {
		t.Errorf("addresses: %x %x %x", a["mac-address-wifi0"], a["local-mac-address"], a["mac-address-bluetooth0"])
	}
	if s := cstr(a["serial-number"]); !regexp.MustCompile(`^F2LX[0-9B-Z]{4}0D27$`).MatchString(s) {
		t.Errorf("serial number %q", s)
	}
	if u := string(a["uuid"]); !regexp.MustCompile(`^[0-9A-F]{8}-[0-9A-F]{4}-4[0-9A-F]{3}-[89AB][0-9A-F]{3}-[0-9A-F]{12}$`).MatchString(u) {
		t.Errorf("UUID %q", u)
	}
	unitID = ""
	if got := unitStamp("1\n"); got != "1\n" {
		t.Errorf("stamp %q", got)
	}
}
