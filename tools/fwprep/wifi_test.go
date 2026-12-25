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

func TestWifiKnownNetwork(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, wifiPrefs)
	names := func() (got []string, doc map[string]any) {
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := plist.Unmarshal(raw, &doc); err != nil {
			t.Fatal(err)
		}
		list, _ := doc["List of known networks"].([]any)
		for _, n := range list {
			got = append(got, n.(map[string]any)["SSID_STR"].(string))
		}
		return got, doc
	}
	add := func() {
		if err := wifiKnownNetwork(root); err != nil {
			t.Fatal(err)
		}
	}
	add() // before the first start: no folder, no file
	if got, _ := names(); len(got) != 1 || got[0] != wifiSSID {
		t.Fatalf("a new device knows %v", got)
	}
	// Forgotten in Settings, it stays forgotten.
	if err := writePlist(path, map[string]any{"JoinMode": "Preferred"}); err != nil {
		t.Fatal(err)
	}
	add()
	if got, _ := names(); len(got) != 0 {
		t.Fatalf("back after it was forgotten: %v", got)
	}
	// A device from before: what wifid keeps there stays, and a network already known is not doubled.
	for range 2 {
		if err := os.Remove(filepath.Join(root, wifiAdded)); err != nil {
			t.Fatal(err)
		}
		add()
		if got, doc := names(); len(got) != 1 || doc["JoinMode"] != "Preferred" {
			t.Fatalf("%v in %v", got, doc)
		}
	}
}

func TestBluetoothOff(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "private/var/mobile/Library/Preferences/com.apple.BTServer.plist")
	for range 2 {
		if err := bluetoothOff(root); err != nil {
			t.Fatal(err)
		}
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]string
	if _, err := plist.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc["defaultPoweredState"] != "off" || doc["defaultAirplaneModePowerState"] != "off" {
		t.Fatalf("%v", doc)
	}
}
