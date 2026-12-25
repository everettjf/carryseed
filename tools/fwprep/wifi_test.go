// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/blacktop/go-plist"
)

func TestWifiServices(t *testing.T) {
	root := t.TempDir()
	if err := wifiServices(root); err != nil {
		t.Fatalf("before the first start: %v", err)
	}
	service := func(device, hardware, name string) map[string]any {
		return map[string]any{
			"UserDefinedName": name,
			"Proxies":         map[string]any{"HTTPEnable": 1},
			"Interface":       map[string]any{"DeviceName": device, "Hardware": hardware, "UserDefinedName": hardware},
		}
	}
	path := filepath.Join(root, networkPrefs)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writePlist(path, map[string]any{"NetworkServices": map[string]any{
		"A": service("en0", "Ethernet", "Ethernet"),
		"B": service("en5", "Ethernet", "Dock"),
		"C": service("en0", "Ethernet", "At home"),
	}}); err != nil {
		t.Fatal(err)
	}
	for range 2 { // the second time there is nothing to do
		if err := wifiServices(root); err != nil {
			t.Fatal(err)
		}
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		NetworkServices map[string]struct {
			UserDefinedName string
			Proxies         map[string]any
			Interface       struct{ DeviceName, Hardware, UserDefinedName string }
		}
	}
	if _, err := plist.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string][2]string{"A": {"AirPort", "Wi-Fi"}, "B": {"Ethernet", "Dock"}, "C": {"AirPort", "At home"}} {
		got := doc.NetworkServices[id]
		if got.Interface.Hardware != want[0] || got.UserDefinedName != want[1] || len(got.Proxies) != 1 {
			t.Errorf("%s: %+v", id, got)
		}
	}
	if err := os.WriteFile(path, []byte("bplist00"), 0o600); err != nil {
		t.Fatal(err)
	}
	if wifiServices(root) == nil {
		t.Error("a damaged file is no error")
	}
}
