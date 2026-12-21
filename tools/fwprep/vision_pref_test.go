// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/blacktop/go-plist"
)

func TestDefaultVisionMeshPayload(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "private/var/mobile/Library/Preferences/com.apple.RealityEnvironment.plist")
	// Not a Vision root: nothing written.
	if err := defaultVisionMeshPayload(root); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); err == nil {
		t.Fatal("wrote the default on a root that is not a Vision Pro's")
	}
	sv := filepath.Join(root, "System/Library/CoreServices/SystemVersion.plist")
	if err := os.MkdirAll(filepath.Dir(sv), 0o755); err != nil {
		t.Fatal(err)
	}
	b, _ := plist.Marshal(map[string]any{"ProductName": "xrOS"}, plist.XMLFormat)
	if err := os.WriteFile(sv, b, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := defaultVisionMeshPayload(root); err != nil {
		t.Fatal(err)
	}
	read := func() map[string]any {
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		m := map[string]any{}
		if _, err := plist.Unmarshal(raw, &m); err != nil {
			t.Fatal(err)
		}
		return m
	}
	if v, ok := read()["com.apple.re.EnableMeshPayload"].(bool); !ok || v {
		t.Fatalf("EnableMeshPayload = %v, want false", read()["com.apple.re.EnableMeshPayload"])
	}
	// A value the user set stays.
	out, _ := plist.Marshal(map[string]any{"com.apple.re.EnableMeshPayload": true, "x": 1}, plist.BinaryFormat)
	if err := os.WriteFile(path, out, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := defaultVisionMeshPayload(root); err != nil {
		t.Fatal(err)
	}
	if v := read()["com.apple.re.EnableMeshPayload"]; v != true {
		t.Fatalf("overwrote the user's value: %v", v)
	}
}

func TestDefaultTVHomeButton(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "private/var/mobile/Library/Preferences/com.apple.PineBoardServices.plist")
	if err := defaultTVHomeButton(root); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); err == nil {
		t.Fatal("wrote the default on a root that is not an Apple TV's")
	}
	sv := filepath.Join(root, "System/Library/CoreServices/SystemVersion.plist")
	if err := os.MkdirAll(filepath.Dir(sv), 0o755); err != nil {
		t.Fatal(err)
	}
	b, _ := plist.Marshal(map[string]any{"ProductName": "Apple TVOS"}, plist.XMLFormat)
	if err := os.WriteFile(sv, b, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := defaultTVHomeButton(root); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	m := map[string]any{}
	if _, err := plist.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	if v, ok := m["WatchListButtonEnabled"].(bool); !ok || v {
		t.Fatalf("WatchListButtonEnabled = %v, want false", m["WatchListButtonEnabled"])
	}
}
