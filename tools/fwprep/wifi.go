// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/blacktop/go-plist"
)

const (
	networkPrefs = "private/var/preferences/SystemConfiguration/preferences.plist"
	wifiPrefs    = "private/var/preferences/SystemConfiguration/com.apple.wifi.plist"
	// The network was added once: who forgets it in Settings has forgotten it.
	wifiAdded = "private/var/preferences/SystemConfiguration/.carryseed-wifi-added"
	wifiSSID  = "Carryseed" // kSsid in kernel/wifi.cpp
)

// wifiServices makes en0's network service one of Wi-Fi. configd made it on the device's first
// start, and until 0.16 en0 was an Ethernet interface there: left as it is, Settings would show an
// Ethernet with no connection beside the Wi-Fi. The service keeps its settings (a proxy, say).
// Before the first start there is no file, and configd makes the service right by itself.
func wifiServices(root string) error {
	path := filepath.Join(root, networkPrefs)
	raw, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	doc := map[string]any{}
	if _, err := plist.Unmarshal(raw, &doc); err != nil {
		return fmt.Errorf("%s: %w", networkPrefs, err)
	}
	changed := false
	services, _ := doc["NetworkServices"].(map[string]any)
	for _, s := range services {
		service, _ := s.(map[string]any)
		face, _ := service["Interface"].(map[string]any)
		if face["DeviceName"] != "en0" || face["Hardware"] != "Ethernet" {
			continue
		}
		face["Hardware"] = "AirPort"
		for _, named := range []map[string]any{service, face} {
			if named["UserDefinedName"] == "Ethernet" {
				named["UserDefinedName"] = "Wi-Fi"
			}
		}
		changed = true
	}
	if !changed {
		return nil
	}
	out, err := plist.Marshal(doc, plist.BinaryFormat)
	if err != nil {
		return err
	}
	st, err := os.Stat(path)
	if err != nil {
		return err
	}
	return writeFileAtomicMode(path, out, st.Mode().Perm())
}

// wifiKnownNetwork puts ikernel's one network among those wifid knows, as if it had been joined
// before. wifid joins no other by itself, so without it Control Center's Wi-Fi button turns the
// network off and never on again.
func wifiKnownNetwork(root string) error {
	added := filepath.Join(root, wifiAdded)
	if _, err := os.Stat(added); err == nil {
		return nil
	}
	path := filepath.Join(root, wifiPrefs)
	doc, mode := map[string]any{}, os.FileMode(0o644)
	raw, err := os.ReadFile(path)
	if err == nil {
		if _, err := plist.Unmarshal(raw, &doc); err != nil {
			return fmt.Errorf("%s: %w", wifiPrefs, err)
		}
		if st, err := os.Stat(path); err == nil {
			mode = st.Mode().Perm()
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	const list = "List of known networks"
	known, _ := doc[list].([]any)
	have := false
	for _, n := range known {
		network, _ := n.(map[string]any)
		have = have || network["SSID_STR"] == wifiSSID
	}
	if !have {
		now := time.Now()
		doc[list] = append(known, map[string]any{
			"SSID":     []byte(wifiSSID),
			"SSID_STR": wifiSSID,
			"AP_MODE":  2,
			"RSN_IE": map[string]any{ // what build_ies in kernel/wifi.cpp says: OWE, no password
				"IE_KEY_RSN_AUTHSELS": []int{18},
				"IE_KEY_RSN_MCIPHER":  4,
				"IE_KEY_RSN_UCIPHERS": []int{4},
				"IE_KEY_RSN_VERSION":  1,
			},
			"enabled":    true,
			"addedAt":    now,
			"lastJoined": now,
		})
		out, err := plist.Marshal(doc, plist.BinaryFormat)
		if err != nil {
			return err
		}
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return err
		}
		if err := writeFileAtomicMode(path, out, mode); err != nil {
			return err
		}
	}
	return os.WriteFile(added, nil, 0o644)
}

// bluetoothOff says that Bluetooth is off, with Airplane Mode and without it, as it shows with no
// chip here. With no value each counts as on, and when Airplane Mode was switched bluetoothd turned
// the missing chip on and aborted.
func bluetoothOff(root string) error {
	for _, key := range []string{"defaultPoweredState", "defaultAirplaneModePowerState"} {
		if err := seedMobilePref(root, "com.apple.BTServer", key, "off"); err != nil {
			return err
		}
	}
	return nil
}
