// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// A device tree of one node: its name.
func tinyTree() []byte {
	b := u32(1)
	b = append(b, u32(0)...)
	name := make([]byte, 32)
	copy(name, "name")
	b = append(b, name...)
	b = append(b, u32(12)...)
	return append(b, []byte("device-tree\x00")...)
}

func TestRefreshRegistry(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, registryDir)
	tree := filepath.Join(t.TempDir(), "DeviceTree.d27ap.im4p")
	if err := os.WriteFile(tree, tinyTree(), 0o644); err != nil {
		t.Fatal(err)
	}

	// A root without a device tree or an existing registry cannot be refreshed.
	if _, err := refreshRegistry(root, ""); err == nil {
		t.Fatal("refresh without a device tree succeeded")
	}

	// A root made before the stamp: made again from the tree given, which it keeps.
	if made, err := refreshRegistry(root, tree); err != nil || !made {
		t.Fatalf("first refresh: made %v, err %v", made, err)
	}
	for _, f := range []string{registryFile, registryStamp, registryTree} {
		if _, err := os.Stat(filepath.Join(dir, f)); err != nil {
			t.Fatalf("%s: %v", f, err)
		}
	}

	// Up to date: nothing to do.
	if made, err := refreshRegistry(root, ""); err != nil || made {
		t.Fatalf("second refresh: made %v, err %v", made, err)
	}

	// An older version's: made again from the kept tree.
	if err := os.WriteFile(filepath.Join(dir, registryStamp), []byte("0\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if made, err := refreshRegistry(root, ""); err != nil || !made {
		t.Fatalf("stale refresh: made %v, err %v", made, err)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, registryStamp)); string(b) != registryVersion {
		t.Fatalf("stamp %q", b)
	}
}

func TestRefreshWithTruncatedRetainedTree(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, registryDir)
	tree := filepath.Join(t.TempDir(), "DeviceTree.d27ap.im4p")
	original := tinyTree()
	if err := os.WriteFile(tree, original, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := installRegistry(root, tree); err != nil {
		t.Fatal(err)
	}
	stamp := filepath.Join(dir, registryStamp)
	if err := os.WriteFile(stamp, []byte("2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	kept := filepath.Join(dir, registryTree)
	if err := os.WriteFile(kept, original[:10], 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := refreshRegistry(root, ""); err == nil {
		t.Fatal("refresh accepted a truncated retained tree")
	}
	if b, err := os.ReadFile(stamp); err != nil || string(b) != "2\n" {
		t.Fatalf("failed refresh changed the stamp: %q, %v", b, err)
	}
	if made, err := refreshRegistry(root, tree); !made || err != nil {
		t.Fatalf("fallback refresh: made %v, err %v", made, err)
	}
	if b, err := os.ReadFile(kept); err != nil || !bytes.Equal(b, original) {
		t.Fatalf("retained tree was not repaired: %v", err)
	}
	if b, err := os.ReadFile(stamp); err != nil || string(b) != registryVersion {
		t.Fatalf("stamp after fallback: %q, %v", b, err)
	}
}

func TestMigrateLegacyBatteryRegistry(t *testing.T) {
	for _, tc := range []struct {
		name, stamp string
		hasBattery  bool
		motion      []string // the motion services it has
	}{
		{name: "local IPSW without a version"},
		{name: "version 2 without a retained tree", stamp: "2\n", hasBattery: true},
		{name: "version 3 without a retained tree", stamp: "3\n", hasBattery: true},
		{name: "version 4 without a retained tree", stamp: "4\n", hasBattery: true, motion: []string{"accel", "gyro", "compass"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			dir := filepath.Join(root, registryDir)
			if err := os.MkdirAll(dir, 0o755); err != nil {
				t.Fatal(err)
			}
			dt, err := parseDT(tinyTree())
			if err != nil {
				t.Fatal(err)
			}
			legacy := buildRegistry(dt, false)
			platform := legacy.children[0]
			// Registries before version 4 have no motion sensors, version 4 no device motion
			// or orientation.
			kept := platform.children[:0]
			for _, service := range platform.children {
				motion := slices.ContainsFunc(motionServices(&ids{}), func(m *regNode) bool { return m.name == service.name })
				if !motion || slices.Contains(tc.motion, service.name) {
					kept = append(kept, service)
				}
			}
			platform.children = kept
			var batteryID uint64
			for i, service := range platform.children {
				if service.class != "AppleSmartBattery" {
					continue
				}
				if tc.hasBattery {
					batteryID = service.id
					service.props.set("Serial", vStr("legacy-serial"))
				} else {
					platform.children = append(platform.children[:i], platform.children[i+1:]...)
				}
				break
			}
			path := filepath.Join(dir, registryFile)
			if err := os.WriteFile(path, serializeRegistry(nodeValue(legacy)), 0o644); err != nil {
				t.Fatal(err)
			}
			if tc.stamp != "" {
				if err := os.WriteFile(filepath.Join(dir, registryStamp), []byte(tc.stamp), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			if made, err := refreshRegistry(root, ""); err != nil || !made {
				t.Fatalf("migration: made %v, err %v", made, err)
			}

			b, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			r := registryReader{data: b[4:]}
			migrated, err := r.value(0)
			if err != nil {
				t.Fatal(err)
			}
			_, children, _ := registryNodes(migrated)
			if !bytes.Equal(serializeRegistry(children[1]), serializeRegistry(nodeValue(legacy.children[1]))) {
				t.Fatal("migration changed the device tree")
			}
			_, services, _ := registryNodes(children[0])
			found := 0
			motion := map[value]int{}
			for _, service := range services {
				node, _, _ := registryNodes(service)
				class, _ := node.get("class")
				name, _ := node.get("name")
				motion[name]++
				if class != vStr("AppleSmartBattery") {
					continue
				}
				found++
				id, _ := node.get("id")
				props, _ := node.get("props")
				serial, _ := props.(vDict).get("Serial")
				if serial != vStr("IDROIDBATTERY001") || (tc.hasBattery && id != vNum(batteryID)) {
					t.Fatalf("unexpected battery identity: id %v, serial %v", id, serial)
				}
			}
			if found != 1 {
				t.Fatalf("found %d battery services", found)
			}
			for _, name := range []string{"accel", "gyro", "compass", "devicemotion", "northmotion", "compassheading", "orientation"} {
				if motion[vStr(name)] != 1 {
					t.Fatalf("found %d %s services", motion[vStr(name)], name)
				}
			}
			if made, err := refreshRegistry(root, ""); err != nil || made {
				t.Fatalf("second refresh: made %v, err %v", made, err)
			}
		})
	}
}

// The fuse state that lets a phone's firmware skip its activation is the phone's alone: a
// watch's tree keeps what its template has.
func TestFuseStateIsThePhonesAlone(t *testing.T) {
	tree := func(model string) *dtNode {
		return &dtNode{
			props: []dtProp{{name: "model", value: []byte(model + "\x00")}},
			children: []*dtNode{{props: []dtProp{
				{name: "name", value: []byte("chosen\x00")},
				{name: "effective-production-status-ap", value: u32(1)},
			}}},
		}
	}
	var find func(n *regNode) *regNode
	find = func(n *regNode) *regNode {
		if n.name == "chosen" {
			return n
		}
		for _, c := range n.children {
			if f := find(c); f != nil {
				return f
			}
		}
		return nil
	}
	chosen := func(model string) vDict {
		n := find(buildRegistry(tree(model), false))
		if n == nil {
			t.Fatalf("%s: no chosen", model)
		}
		return n.props
	}
	get := func(d vDict, k string) (value, bool) {
		v, i := d.get(k)
		return v, i >= 0
	}
	phone, watch := chosen("iPhone14,7"), chosen("Watch7,1")
	if v, ok := get(phone, "effective-production-status-ap"); !ok || !bytes.Equal([]byte(v.(vData)), u32(0)) {
		t.Errorf("phone: effective-production-status-ap = %v, want the demoted state", v)
	}
	if _, ok := get(phone, "certificate-production-status"); !ok {
		t.Error("phone: no certificate-production-status")
	}
	if v, ok := get(watch, "effective-production-status-ap"); !ok || !bytes.Equal([]byte(v.(vData)), u32(1)) {
		t.Errorf("watch: effective-production-status-ap = %v, want the template's", v)
	}
	if _, ok := get(watch, "certificate-production-status"); ok {
		t.Error("watch: certificate-production-status was added")
	}
	if v, ok := get(watch, "display-scale"); !ok || !bytes.Equal([]byte(v.(vData)), u32(2)) {
		t.Errorf("watch: display-scale = %v, want 2", v)
	}
	// An iPad has the phone's fuse state (SpringBoard, and an activation to be past) at @2x.
	pad := chosen("iPad14,1")
	if v, ok := get(pad, "effective-production-status-ap"); !ok || !bytes.Equal([]byte(v.(vData)), u32(0)) {
		t.Errorf("iPad: effective-production-status-ap = %v, want the demoted state", v)
	}
	if v, ok := get(pad, "display-scale"); !ok || !bytes.Equal([]byte(v.(vData)), u32(2)) {
		t.Errorf("iPad: display-scale = %v, want 2", v)
	}
	duo := chosen(duoDevice)
	for key, want := range map[string]uint32{"chip-id": 0x8160, "board-id": 14, "display-scale": 3} {
		if v, ok := get(duo, key); !ok || !bytes.Equal([]byte(v.(vData)), u32(want)) {
			t.Errorf("Duo: %s = %v, want %d", key, v, want)
		}
	}
	if _, ok := get(chosen(phoneDevice), "chip-id"); ok {
		t.Error("Duo chip ID leaked into the next phone registry")
	}
	if v, ok := get(chosen("iPhone14,7"), "display-scale"); !ok || !bytes.Equal([]byte(v.(vData)), u32(3)) {
		t.Errorf("phone, after the Duo registry: display-scale = %v, want 3", v)
	}
}

func TestMainTouchBinding(t *testing.T) {
	node := func(name, key string, num uint32) *dtNode {
		return &dtNode{props: []dtProp{{name: "name", value: []byte(name)}, {name: key, value: u32(num)}}}
	}
	for _, tc := range []struct {
		model string
		link  uint32
		bound bool
	}{
		{duoDevice, 17, true},
		{duoDevice, 23, false},
		{phoneDevice, 17, false},
	} {
		dt := &dtNode{props: []dtProp{{name: "model", value: []byte(tc.model)}},
			children: []*dtNode{node("disp0", "AAPL,phandle", 17), node("multi-touch", "service-display", tc.link)}}
		if tc.model == duoDevice {
			dt.children = append(dt.children, node("dispsec", "AAPL,phandle", 23),
				node("multi-touch2", "service-display", 23), node("als2a", "digitizer-location-id", 75),
				node("als", "digitizer-location-id", 74))
		}
		if (stampFor(dt) == registryVersion) != (tc.model == phoneDevice) {
			t.Errorf("%s: unexpected registry stamp %q", tc.model, stampFor(dt))
		}
		var touches []vDict
		for _, service := range buildRegistry(dt, false).children[0].children {
			if service.name == "touchscreen" {
				touches = append(touches, service.props)
			}
		}
		if len(touches) != 1 {
			t.Fatalf("%s: got %d touchscreens", tc.model, len(touches))
		}
		uuid, _ := touches[0].get("displayUUID")
		loc, _ := touches[0].get("LocationID")
		if tc.bound {
			if uuid != vStr("<main>") || loc != vNum(74) {
				t.Errorf("main touchscreen: displayUUID=%v LocationID=%v", uuid, loc)
			}
		} else if uuid != nil || loc != vNum(0) {
			t.Errorf("%s: unexpected binding displayUUID=%v LocationID=%v", tc.model, uuid, loc)
		}
	}
}

// The motion sensors' services are the phone's: nothing feeds a watch's.
func TestMotionServicesAreThePhonesAlone(t *testing.T) {
	tree := func(model string) *dtNode {
		return &dtNode{props: []dtProp{{name: "model", value: []byte(model + "\x00")}}}
	}
	var count func(n *regNode) int
	count = func(n *regNode) int {
		c := 0
		for _, m := range motionServices(&ids{}) {
			if n.name == m.name && n.class == m.class {
				c++
			}
		}
		for _, child := range n.children {
			c += count(child)
		}
		return c
	}
	want := len(motionServices(&ids{}))
	if n := count(buildRegistry(tree("iPhone14,7"), false)); n != want {
		t.Errorf("phone: %d motion services, want %d", n, want)
	}
	if n := count(buildRegistry(tree("Watch7,1"), false)); n != 0 {
		t.Errorf("watch: %d motion services, want none", n)
	}
	if n := count(buildRegistry(tree("iPad14,1"), false)); n != want {
		t.Errorf("iPad: %d motion services, want %d", n, want)
	}
}

// CoreMotion looks for an iPhone Duo's accelerometer and gyro by where they are; the other
// phones have one of each, at none.
func TestDuoMotionSensorsHaveTheirPlace(t *testing.T) {
	for model, want := range map[string]vNum{duoDevice: duoIMULocation, "iPhone19,2": 0, phoneDevice: 0} {
		dt := &dtNode{props: []dtProp{{name: "model", value: []byte(model)}}}
		found := 0
		for _, s := range buildRegistry(dt, false).children[0].children {
			if s.name == "accel" || s.name == "gyro" {
				found++
				if loc, _ := s.props.get("LocationID"); loc != want {
					t.Errorf("%s: %s at %v, want %v", model, s.name, loc, want)
				}
			}
		}
		if found != 2 {
			t.Errorf("%s: %d of the two sensors", model, found)
		}
	}
}

// A watch's platform expert is found as an IOPlatformExpertDevice and names the chip
// (MobileGestalt's HardwarePlatform).
func TestWatchPlatformExpertNamesTheChip(t *testing.T) {
	dt := &dtNode{props: []dtProp{{name: "model", value: []byte("Watch7,1\x00")}}}
	p := buildRegistry(dt, false).children[0]
	if v, _ := p.props.get("platform-name"); v == nil || string(v.(vData)) != watchPlatform {
		t.Errorf("platform-name = %v", v)
	}
	if !slices.Contains(p.chain, "IOPlatformExpertDevice") {
		t.Errorf("chain = %v", p.chain)
	}
}

// A panel lit from behind has its backlight's driver, with the product's range from the
// tree; one whose pixels light themselves (the phone's) has none.
func TestBacklightDriverIsTheLitPanelsAlone(t *testing.T) {
	tree := func(model string, lit bool) *dtNode {
		light := &dtNode{props: []dtProp{{name: "name", value: []byte("backlight\x00")},
			{name: "LmaxProduct", value: u32(500 << 16)}, {name: "LmidProduct", value: u32(140 << 16)},
			{name: "LminProduct", value: u32(2 << 16)}}}
		if lit {
			light.props = append(light.props, dtProp{name: "milliAmps2DACTablePart1", value: make([]byte, 512)})
		}
		return &dtNode{props: []dtProp{{name: "model", value: []byte(model + "\x00")}}, children: []*dtNode{light}}
	}
	var find func(n *regNode) *regNode
	find = func(n *regNode) *regNode {
		for _, c := range n.children {
			if c.class == "AppleARMBacklight" {
				if n.name != "backlight" {
					t.Errorf("the driver is under %q, want the tree's backlight node", n.name)
				}
				return c
			}
			if f := find(c); f != nil {
				return f
			}
		}
		return nil
	}
	if d := find(buildRegistry(tree("iPhone14,7", false), false)); d != nil {
		t.Error("phone: a backlight driver")
	}
	d := find(buildRegistry(tree("iPad14,1", true), false))
	if d == nil {
		t.Fatal("iPad: no backlight driver")
	}
	if v, _ := d.props.get("backlight-control"); v != vBool(true) {
		t.Errorf("backlight-control = %v", v)
	}
	params, _ := d.props.get("IODisplayParameters")
	nits, _ := params.(vDict).get("BrightnessMilliNits")
	for k, want := range map[string]uint64{"min": 2000, "max": 500000, "value": 140000} {
		if v, _ := nits.(vDict).get(k); v != vNum(want) {
			t.Errorf("BrightnessMilliNits %s = %v, want %d", k, v, want)
		}
	}
	cal, _ := d.props.get("backlight-calibration-parameters")
	if v, _ := cal.(vDict).get("lMaxPanel"); v != vNum(500<<16) {
		t.Errorf("lMaxPanel = %v, want 500 nits in 16.16", v)
	}
}

// buildMacRegistry seeds housing-color and an empty syscfg-v2-data header on /chosen so
// libMobileGestalt does not wait 5 seconds per AppKit launch for AppleDiagnosticDataAccessReadOnly.
func TestMacChosenSysCfgAndHousingColor(t *testing.T) {
	chosenNode := &dtNode{props: []dtProp{{name: "name", value: []byte("chosen\x00")}}}
	dt := &dtNode{
		props: []dtProp{
			{name: "name", value: []byte("device-tree\x00")},
			{name: "model", value: []byte("MacBookAir10,1\x00")},
		},
		children: []*dtNode{chosenNode},
	}
	reg := buildMacRegistry(dt)
	var find func(n *regNode, name string) *regNode
	find = func(n *regNode, name string) *regNode {
		if n.name == name {
			return n
		}
		for _, c := range n.children {
			if f := find(c, name); f != nil {
				return f
			}
		}
		return nil
	}
	chosen := find(reg, "chosen")
	if chosen == nil {
		t.Fatal("chosen node missing from macOS registry")
	}
	wantHousing := []byte{1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0}
	if v, idx := chosen.props.get("housing-color"); idx < 0 || !bytes.Equal([]byte(v.(vData)), wantHousing) {
		t.Errorf("housing-color = %v, want %x", v, wantHousing)
	}
	wantSysCfg := []byte{
		'g', 'f', 'C', 'S',
		24, 0, 0, 0,
		24, 0, 0, 0,
		2, 0, 2, 0,
		0, 0, 0, 0,
		0, 0, 0, 0,
	}
	if v, idx := chosen.props.get("syscfg-v2-data"); idx < 0 || !bytes.Equal([]byte(v.(vData)), wantSysCfg) {
		t.Errorf("syscfg-v2-data = %v, want %x", v, wantSysCfg)
	}
	if got := stampFor(dt); got != macRegistryVersion {
		t.Errorf("stampFor(Mac) = %q, want %q", got, macRegistryVersion)
	}
}

func tinyMacTree() []byte {
	prop := func(k string, v []byte) []byte {
		var p []byte
		name := make([]byte, 32)
		copy(name, k)
		p = append(p, name...)
		p = append(p, u32(uint32(len(v)))...)
		p = append(p, v...)
		for len(p)%4 != 0 {
			p = append(p, 0)
		}
		return p
	}
	// Root node: 2 props (name, model), 1 child (chosen).
	var b []byte
	b = append(b, u32(2)...)
	b = append(b, u32(1)...)
	b = append(b, prop("name", []byte("device-tree\x00"))...)
	b = append(b, prop("model", []byte("MacBookAir10,1\x00"))...)
	// Child node: 1 prop (name=chosen), 0 children.
	b = append(b, u32(1)...)
	b = append(b, u32(0)...)
	b = append(b, prop("name", []byte("chosen\x00"))...)
	return b
}

func TestRefreshMacRegistryUpgradesFromMac1(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, registryDir)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, registryTree), tinyMacTree(), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, registryStamp), []byte("mac-1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, registryFile), []byte("old-mac-1-registry"), 0o644); err != nil {
		t.Fatal(err)
	}

	// First refresh upgrades mac-1 -> current macRegistryVersion from the retained DeviceTree without a fallback path.
	if made, err := refreshRegistry(root, ""); err != nil || !made {
		t.Fatalf("mac-1 upgrade: made=%v, err=%v", made, err)
	}
	if b, err := os.ReadFile(filepath.Join(dir, registryStamp)); err != nil || string(b) != macRegistryVersion {
		t.Fatalf("stamp = %q (%v), want %q", b, err, macRegistryVersion)
	}
	rebuilt, err := os.ReadFile(filepath.Join(dir, registryFile))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"housing-color", "syscfg-v2-data", "AppleSmartBattery", "IOPMPowerSource"} {
		if !bytes.Contains(rebuilt, []byte(want)) {
			t.Fatalf("rebuilt macOS registry missing %q", want)
		}
	}

	// An existing mac-2 root also upgrades to mac-3 with AppleSmartBattery.
	if err := os.WriteFile(filepath.Join(dir, registryStamp), []byte("mac-2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, registryFile), []byte("old-mac-2-registry"), 0o644); err != nil {
		t.Fatal(err)
	}
	if made, err := refreshRegistry(root, ""); err != nil || !made {
		t.Fatalf("mac-2 upgrade: made=%v, err=%v", made, err)
	}
	if b, err := os.ReadFile(filepath.Join(dir, registryStamp)); err != nil || string(b) != macRegistryVersion {
		t.Fatalf("stamp after mac-2 upgrade = %q (%v), want %q", b, err, macRegistryVersion)
	}
	rebuilt2, err := os.ReadFile(filepath.Join(dir, registryFile))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(rebuilt2, []byte("AppleSmartBattery")) || !bytes.Contains(rebuilt2, []byte("IOPMPowerSource")) {
		t.Fatalf("mac-2 upgraded registry missing AppleSmartBattery or IOPMPowerSource")
	}

	// Second refresh with matching stamp and a valid registry.bin must be a no-op
	// and leave registry.bin untouched.
	sentinel := serializeRegistry(nodeValue(&regNode{name: "keep-current-mac-registry"}))
	if err := os.WriteFile(filepath.Join(dir, registryFile), sentinel, 0o644); err != nil {
		t.Fatal(err)
	}
	if made, err := refreshRegistry(root, ""); err != nil || made {
		t.Fatalf("second refresh: made=%v, err=%v (want no-op)", made, err)
	}
	if got, err := os.ReadFile(filepath.Join(dir, registryFile)); err != nil || !bytes.Equal(got, sentinel) {
		t.Fatalf("second refresh modified registry.bin: %q (%v)", got, err)
	}
}

func TestRefreshRegistryRebuildsCorruptOrMissing(t *testing.T) {
	root := t.TempDir()
	tree := filepath.Join(t.TempDir(), "DeviceTree")
	if err := os.WriteFile(tree, tinyTree(), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := installRegistry(root, tree); err != nil {
		t.Fatal(err)
	}
	regPath := filepath.Join(root, registryDir, registryFile)

	// Zero-filled registry.bin with matching registry.version must rebuild from kept DeviceTree.
	if err := os.WriteFile(regPath, make([]byte, 4096), 0o644); err != nil {
		t.Fatal(err)
	}
	if made, err := refreshRegistry(root, ""); err != nil || !made {
		t.Fatalf("zeroed registry.bin: made=%v, err=%v (want rebuild)", made, err)
	}
	if _, err := readRegistry(regPath); err != nil {
		t.Fatalf("rebuilt registry.bin invalid: %v", err)
	}

	// Missing registry.bin with matching registry.version must also rebuild from kept DeviceTree.
	if err := os.Remove(regPath); err != nil {
		t.Fatal(err)
	}
	if made, err := refreshRegistry(root, ""); err != nil || !made {
		t.Fatalf("missing registry.bin: made=%v, err=%v (want rebuild)", made, err)
	}
	if _, err := readRegistry(regPath); err != nil {
		t.Fatalf("rebuilt missing registry.bin invalid: %v", err)
	}
}

// The mini has volume and power buttons, no ring switch, and a single composited plane.
func TestPadDisplayAndButtons(t *testing.T) {
	dt := &dtNode{props: []dtProp{{name: "model", value: []byte("iPad14,1")}},
		children: []*dtNode{{props: []dtProp{{name: "name", value: []byte("disp0")}}}}}
	var buttons, framebuffer bool
	var visit func(*regNode)
	visit = func(n *regNode) {
		switch n.name {
		case "buttons":
			buttons = true
		case "ringer":
			t.Error("iPad has a ring switch")
		}
		if n.class == "IOMobileFramebufferShim" {
			framebuffer = true
			layers, _ := n.props.get("IOMFBNumLayers")
			count, _ := layers.(vDict).get("MaxNumLayers")
			full, _ := layers.(vDict).get("FullFrameRequired")
			if count != vU32(1) || full != vBool(true) {
				t.Errorf("iPad layers = %v", layers)
			}
		}
		for _, child := range n.children {
			visit(child)
		}
	}
	visit(buildRegistry(dt, false))
	if !buttons || !framebuffer {
		t.Errorf("iPad buttons = %t, framebuffer = %t", buttons, framebuffer)
	}
}

// Apple Vision Pro (RealityDevice14,1) synthesizes disp0 under arm-io and uses pointer + keyboard
// + buttons HID services (no 2D touchscreen or ringer switch).
func TestVisionDisplayAndHID(t *testing.T) {
	dt := &dtNode{props: []dtProp{{name: "model", value: []byte("RealityDevice14,1\x00")}},
		children: []*dtNode{{props: []dtProp{{name: "name", value: []byte("arm-io\x00")}}}}}
	var pointer, keyboard, buttons, framebuffer bool
	var visit func(*regNode)
	visit = func(n *regNode) {
		switch n.name {
		case "pointer":
			pointer = true
		case "keyboard":
			keyboard = true
		case "buttons":
			buttons = true
		case "touchscreen", "ringer":
			t.Errorf("visionOS unexpectedly registered %q", n.name)
		}
		if n.class == "IOMobileFramebufferShim" {
			framebuffer = true
		}
		for _, child := range n.children {
			visit(child)
		}
	}
	visit(buildRegistry(dt, false))
	if !pointer || !keyboard || !buttons || !framebuffer {
		t.Errorf("vision pointer=%t keyboard=%t buttons=%t framebuffer=%t", pointer, keyboard, buttons, framebuffer)
	}
}

// IOMobileFramebuffer waits 30 seconds for as many framebuffers as arm-io has display pipes: a
// model's external pipes, with no framebuffer, must not be there.
func TestDisplayPipesHaveFramebuffers(t *testing.T) {
	pipe := func(name, kind string) *dtNode {
		return &dtNode{props: []dtProp{{name: "name", value: []byte(name + "\x00")}, {name: "device_type", value: []byte(kind + "\x00")}}}
	}
	for _, model := range []string{"iPhone14,7", "iPhone19,2", "iPhone19,4", "iPad14,1", "iPad16,8"} {
		pipes := []*dtNode{pipe("disp0", "display-subsystem"), pipe("dispext0", "ext-display-subsystem"), pipe("dispext1", "ext-display-subsystem")}
		if model == duoDevice {
			pipes = append(pipes, pipe("dispsec", "display-subsystem"))
		}
		dt := &dtNode{props: []dtProp{{name: "name", value: []byte("device-tree")}, {name: "model", value: []byte(model)}},
			children: []*dtNode{{props: []dtProp{{name: "name", value: []byte("arm-io")}}, children: pipes}}}
		var displays, frames int
		var visit func(*regNode)
		visit = func(n *regNode) {
			if v, i := n.props.get("device_type"); i >= 0 && strings.Contains(string(v.(vData)), "display-subsystem") {
				displays++
			}
			if n.class == "IOMobileFramebufferShim" {
				frames++
			}
			for _, c := range n.children {
				visit(c)
			}
		}
		visit(buildRegistry(dt, false))
		if displays == 0 || displays != frames {
			t.Errorf("%s: %d display pipes, %d framebuffers", model, displays, frames)
		}
	}
}
