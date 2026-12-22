// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/blacktop/go-plist"
)

func TestDropVisionMeshPayload(t *testing.T) {
	root := t.TempDir()
	sv := filepath.Join(root, "System/Library/CoreServices/SystemVersion.plist")
	path := filepath.Join(root, "private/var/mobile/Library/Preferences/com.apple.RealityEnvironment.plist")
	for _, p := range []string{sv, path} {
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	b, _ := plist.Marshal(map[string]any{"ProductName": "xrOS"}, plist.XMLFormat)
	if err := os.WriteFile(sv, b, 0o644); err != nil {
		t.Fatal(err)
	}
	// No file yet: none is made.
	if err := dropVisionMeshPayload(root); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); err == nil {
		t.Fatal("made a preferences file")
	}
	for value, left := range map[bool]int{false: 1, true: 2} {
		out, _ := plist.Marshal(map[string]any{"com.apple.re.EnableMeshPayload": value, "x": 1}, plist.BinaryFormat)
		if err := os.WriteFile(path, out, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := dropVisionMeshPayload(root); err != nil {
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
		if len(m) != left {
			t.Fatalf("seeded %v: left %v", value, m)
		}
	}
}

func TestDefaultVisionArgumentBuffers(t *testing.T) {
	root := t.TempDir()
	if err := defaultVisionArgumentBuffers(root); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(root, "private/var")); err == nil {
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
	if err := defaultVisionArgumentBuffers(root); err != nil {
		t.Fatal(err)
	}
	for _, user := range []string{"mobile", "root"} {
		raw, err := os.ReadFile(filepath.Join(root, "private/var", user, "Library/Preferences/.GlobalPreferences.plist"))
		if err != nil {
			t.Fatal(err)
		}
		m := map[string]any{}
		if _, err := plist.Unmarshal(raw, &m); err != nil {
			t.Fatal(err)
		}
		if m["com.apple.re.enableArgumentBuffersInVMs"] != true {
			t.Fatalf("%s: %v", user, m)
		}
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
