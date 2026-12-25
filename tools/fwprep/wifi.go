// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"fmt"
	"os"
	"path/filepath"

	"github.com/blacktop/go-plist"
)

const networkPrefs = "private/var/preferences/SystemConfiguration/preferences.plist"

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
