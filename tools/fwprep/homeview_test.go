// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"slices"
	"testing"
)

// A HomeView's registry has the volume its usermanagerd keeps the local user in, the classes
// newfs_apfs looks for, one display and one touch screen, and no remote's keyboard.
// (From tiann/iDroid#4356.)
func TestHomeViewRegistry(t *testing.T) {
	dt := &dtNode{props: []dtProp{{name: "name", value: []byte("device-tree")}, {name: "model", value: []byte("HomeAccessory17,1")}},
		children: []*dtNode{{props: []dtProp{{name: "name", value: []byte("arm-io")}},
			children: []*dtNode{{props: []dtProp{{name: "name", value: []byte("disp0")}}}}}}}
	var frames, touches, users int
	var media, scheme bool
	var visit func(*regNode)
	visit = func(n *regNode) {
		switch n.name {
		case "User":
			users++
			bsd, _ := n.props.get("BSD Name")
			role, _ := n.props.get("RoleValue")
			if n.class != "AppleAPFSVolume" || bsd != vStr("disk0s1s8") || role != vNum(2) {
				t.Errorf("user volume %s %v %v", n.class, bsd, role)
			}
		case "AppleAPFSContainer":
			scheme = slices.Equal(n.chain, []string{"AppleAPFSContainer", "AppleAPFSContainerScheme", "IOPartitionScheme",
				"IOStorage", "IOService", "IORegistryEntry", "OSObject"})
			if last := n.children[len(n.children)-1]; last.name != "User" || len(n.children) != 8 {
				t.Errorf("volume 7 is %s of %d", last.name, len(n.children))
			}
		case "Container":
			media = slices.Contains(n.chain, "AppleAPFSMedia")
		case "keyboard":
			t.Error("a remote's keyboard")
		case "touchscreen":
			touches++
		}
		if n.class == "IOMobileFramebufferShim" {
			frames++
		}
		for _, child := range n.children {
			visit(child)
		}
	}
	visit(buildRegistry(dt, false))
	if users != 1 || !media || !scheme || frames != 1 || touches != 1 {
		t.Errorf("user volumes %d, media %t, scheme %t, displays %d, touch screens %d", users, media, scheme, frames, touches)
	}
}
