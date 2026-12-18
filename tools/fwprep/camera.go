// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/blacktop/go-plist"
)

type cameraLens struct {
	Width, Height                       int
	PixelSize, FocalLength, LensFNumber *float64
	HasAutoFocus                        *bool
}

// The capture profile is in a folder named after the device's target type: D27 on the phone,
// whose root has no identity file, or the identity's target_type on another device's root.
const cameraProfile = "System/Library/PrivateFrameworks/CMCapture.framework/D27/AVCaptureSession.plist"

const padCameraProfile = "System/Library/PrivateFrameworks/CMCapture.framework/J310/AVCaptureSession.plist"

func cameraProfileFor(root string) string {
	data, err := os.ReadFile(filepath.Join(root, "System/Library/Caches/idroid", identityFile))
	if err != nil {
		return cameraProfile
	}
	fallback := cameraProfile
	for _, line := range strings.Split(string(data), "\n") {
		if line == "machine=iPad14,1" {
			fallback = padCameraProfile
		}
		if target, ok := strings.CutPrefix(line, "target_type="); ok && target != "" {
			return "System/Library/PrivateFrameworks/CMCapture.framework/" + strings.ToUpper(target) + "/AVCaptureSession.plist"
		}
	}
	return fallback
}

// cameraModel says whether the root is of a model the table (devices.json) gives a camera;
// a root without an identity is the phone's.
func cameraModel(root string) bool {
	m := modelsByID[rootMachine(root)]
	return m != nil && m.Capabilities.Camera
}

// rootMachine is the model a root is of; a root without an identity is the phone's.
func rootMachine(root string) string {
	machine := phoneModel
	data, _ := os.ReadFile(filepath.Join(root, "System/Library/Caches/idroid", identityFile))
	for _, line := range strings.Split(string(data), "\n") {
		if m, ok := strings.CutPrefix(line, "machine="); ok {
			machine = m
		}
	}
	return machine
}

// Where CMCapture finds the provider for an AppleCamera service. On the phone it is a file
// of the root, which the guest provider replaces. The x1 generation's shared cache has
// Apple's own plug-in at that path, and dyld takes the cache's over any file there: on
// those roots the provider is a file of another name, which a code patch of the cache
// (x1ProviderPatch, cache.go) has CMCapture ask for.
const (
	cameraProvider   = "System/Library/MediaCapture/ISP.mediacapture"
	x1CameraProvider = "System/Library/MediaCapture/ISH.mediacapture"
)

// The lens names the app's inventory uses, and what the guest provider makes of each: the stream
// byte its open of the kernel's device sends the app (iDroidStream) and the Fig port type its
// stream answers (iDroidPortType). "Back Ultra Wide Camera" is the back camera at its widest zoom
// ratio (the app's CameraLink.widestZoom); its D27 device is the profile's ultra wide one.
const ultraWideCamera = "Back Ultra Wide Camera"

// J310's Center Stage lens is its only front camera (tiann/iDroid 861fe16).
const padFrontCamera = "Front Ultra Wide Camera"

var cameraLensKinds = map[string]struct {
	stream int
	port   string
}{
	"Back Camera":   {5, "PortTypeBack"},
	ultraWideCamera: {6, "PortTypeBackSuperWide"},
	"Front Camera":  {7, "PortTypeFront"},
}

// profileLensName is the inventory's name of the D27 profile device `unique`, or "" for none: the
// wide lenses by their own names, and the ultra wide one by any name that says so.
func profileLensName(unique string) string {
	switch unique {
	case "Back Camera", "Front Camera", ultraWideCamera:
		return unique
	}
	folded := strings.ToLower(strings.ReplaceAll(unique, " ", ""))
	if strings.HasPrefix(folded, "back") && (strings.Contains(folded, "ultrawide") || strings.Contains(folded, "superwide")) &&
		!strings.Contains(folded, "dual") && !strings.Contains(folded, "triple") {
		return ultraWideCamera
	}
	return ""
}

func cameraCmd(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("camera needs ROOT PROVIDER CAPABILITIES.json")
	}
	var lenses map[string]cameraLens
	inventory, err := os.ReadFile(args[2])
	if err != nil {
		return err
	}
	if err := json.Unmarshal(inventory, &lenses); err != nil {
		return err
	}
	for name, lens := range lenses {
		if _, known := cameraLensKinds[name]; !known || lens.Width <= 0 || lens.Height <= 0 ||
			lens.Width > 4096 || lens.Height > 4096 || lens.Width*lens.Height > 4096*3072 || (lens.Width|lens.Height)&1 != 0 {
			return fmt.Errorf("unsupported camera %q geometry %dx%d", name, lens.Width, lens.Height)
		}
	}
	root := args[0]
	path := filepath.Join(root, cameraProfileFor(root))
	original := path + ".idroid-original"
	source, err := os.ReadFile(original)
	if os.IsNotExist(err) {
		source, err = os.ReadFile(path)
		if err == nil {
			err = writeFileAtomic(original, source)
		}
	}
	if err != nil {
		return err
	}
	profile, err := configureCameraProfileIn(source, lenses, filepath.Dir(path))
	if err != nil {
		return err
	}
	module, err := os.ReadFile(args[1])
	if err != nil {
		return err
	}
	if len(module) == 0 {
		return fmt.Errorf("empty camera provider")
	}
	target := filepath.Join(root, cameraProvider)
	if x1Model(rootMachine(root)) != nil {
		target = filepath.Join(root, x1CameraProvider)
	}
	if err = os.MkdirAll(filepath.Dir(target), 0755); err != nil {
		return err
	}
	if err = writeCameraFile(target, module); err != nil {
		return err
	}
	if err = writeCameraFile(path, profile); err != nil {
		return err
	}
	// CMCapture reads the profile of the device's own target type (J310, D28), but
	// guest/camera/provider.m reads D27 on every device: the models the table gives a
	// camera have theirs there too.
	if provided := filepath.Join(root, cameraProfile); path != provided &&
		(path == filepath.Join(root, padCameraProfile) || cameraModel(root)) {
		if err = os.MkdirAll(filepath.Dir(provided), 0755); err != nil {
			return err
		}
		if err = writeCameraFile(provided, profile); err != nil {
			return err
		}
	}
	if err = defaultCameraEncoding(root); err != nil {
		return err
	}
	return publishCameraServices(filepath.Join(root, registryDir, registryFile))
}

// A folding phone's profile (V68) has no "Front Camera": each screen has cameras of its own,
// and the device above the outer screen, the one that runs here, is this one. Its entry holds
// only the name of a file beside the profile (deviceInfoBase) that has the rest. So does the
// iPhone 18 Pro's (V63) front camera's entry, which has the iPad's name (padFrontCamera).
const outerFrontCamera = "Outer Wide Camera"

// mergeDeviceInfoBase fills a profile's device from the file beside the profile that its
// deviceInfoBase names, and from the file that one names in turn (the iPhone 18 Pro's front
// camera: Charleston-v2-Camera.plist, then Charleston-v1-Camera.plist, which has the session
// presets). What is nearer the device stands; dictionaries on both sides are merged.
func mergeDeviceInfoBase(device map[string]any, dir string) error {
	for depth := 0; depth < 8; depth++ {
		base, _ := device["deviceInfoBase"].(string)
		delete(device, "deviceInfoBase")
		if base == "" {
			return nil
		}
		if base != filepath.Base(base) {
			return fmt.Errorf("deviceInfoBase %q is not a file beside the profile", base)
		}
		data, err := os.ReadFile(filepath.Join(dir, base))
		if err != nil {
			return err
		}
		var rest map[string]any
		if _, err := plist.Unmarshal(data, &rest); err != nil {
			return fmt.Errorf("%s: %v", base, err)
		}
		mergeUnder(device, rest)
	}
	return fmt.Errorf("deviceInfoBase: too long a chain")
}

// mergeUnder puts what under has into over where over has nothing of that key.
func mergeUnder(over, under map[string]any) {
	for key, value := range under {
		own, has := over[key]
		if !has {
			over[key] = value
			continue
		}
		ownDict, a := own.(map[string]any)
		underDict, b := value.(map[string]any)
		if a && b {
			mergeUnder(ownDict, underDict)
		}
	}
}

func configureCameraProfile(source []byte, lenses map[string]cameraLens) ([]byte, error) {
	return configureCameraProfileIn(source, lenses, "")
}

// configureCameraProfileIn is configureCameraProfile for a profile in dir, where the files its
// devices name are ("" for none).
func configureCameraProfileIn(source []byte, lenses map[string]cameraLens, dir string) ([]byte, error) {
	var profile map[string]any
	if _, err := plist.Unmarshal(source, &profile); err != nil {
		return nil, err
	}
	devices, _ := profile["AVCaptureDevices"].([]any)
	for _, entry := range devices {
		device, _ := entry.(map[string]any)
		unique := device["uniqueName"]
		if (unique != outerFrontCamera && unique != padFrontCamera) || dir == "" {
			continue
		}
		if err := mergeDeviceInfoBase(device, dir); err != nil {
			return nil, err
		}
	}
	var active []any
	seen := map[string]bool{}
	// The back camera's preset names, which the ultra wide device takes where it has none.
	backPresets := map[string]any{}
	hasFront := false
	for _, entry := range devices {
		device, _ := entry.(map[string]any)
		switch unique, _ := device["uniqueName"].(string); unique {
		case "Back Camera":
			multi, _ := device["MultiStream"].(map[string]any)
			backPresets, _ = multi["AVCaptureSessionPresets"].(map[string]any)
		case "Front Camera":
			hasFront = true
		}
	}
	for _, entry := range devices {
		device, _ := entry.(map[string]any)
		unique, _ := device["uniqueName"].(string)
		name := profileLensName(unique)
		if (unique == padFrontCamera || unique == outerFrontCamera) && !hasFront && !seen["Front Camera"] {
			// Presented as the phone's front camera: under its own name, with the phone's port
			// type, iPadOS never opened it. Its distortion correction is the Apple ISP's.
			name = "Front Camera"
			device["uniqueName"] = name
			delete(device, "geometricDistortionCorrection")
			delete(device, "GeometricDistortionCorrectionExpandsImageDimensions")
			delete(device, "geometricDistortionCorrectionForSmartCropEnabled")
			delete(device, "cameraSensorOrientationCompensationDegreesCWByPortType")
		}
		lens, ok := lenses[name]
		if !ok || seen[name] {
			continue
		}
		seen[name] = true
		multi, _ := device["MultiStream"].(map[string]any)
		presets, _ := multi["AVCaptureSessionPresets"].(map[string]any)
		if len(presets) == 0 && name == ultraWideCamera {
			// D27's ultra wide device has no presets of its own (an S24 Ultra's firmware): it
			// takes the back camera's names, each set to this lens's own format below.
			presets = map[string]any{}
			for p := range backPresets {
				presets[p] = map[string]any{}
			}
		}
		if len(presets) == 0 {
			if name == ultraWideCamera { // optional: only this lens is left out
				fmt.Fprintf(os.Stderr, "camera: %s has no session presets; left out\n", name)
				delete(seen, name)
				continue
			}
			return nil, fmt.Errorf("%s has no session presets", name)
		}
		format := fmt.Sprintf("%dx%d", lens.Width, lens.Height)
		video := format
		formats := map[string]any{"Common": map[string]any{}, format: map[string]any{
			"Width": lens.Width, "Height": lens.Height, "CaptureStreamFormat": format, "MaxFrameRateOverride": 30}}
		if lens.Width >= 1280 && lens.Height >= 720 {
			video = "720p30"
			formats[video] = map[string]any{"Width": 1280, "Height": 720, "CaptureStreamFormat": format, "MaxFrameRateOverride": 30}
		}
		for p := range presets {
			if p == "Common" {
				continue
			}
			f := video
			if strings.Contains(p, "Photo") {
				f = format
			}
			presets[p] = map[string]any{"DeviceFormat": f, "MinFrameRate": 15, "MaxFrameRate": 30}
		}
		device["stillImageNoiseReductionAndFusionScheme"] = 0
		device["MultiStream"] = map[string]any{"AVCaptureSessionPresets": presets, "AVCaptureDeviceFormats": formats,
			"FigCaptureStreamFormats": map[string]any{format: map[string]any{"SensorWidth": lens.Width, "SensorHeight": lens.Height, "MaxFrameRate": 30}}}
		if lens.HasAutoFocus != nil {
			device["hasAutoFocus"] = *lens.HasAutoFocus
			if !*lens.HasAutoFocus {
				device["smoothAutoFocusSupported"] = false
			}
		}
		props := map[string]any{}
		for key, value := range map[string]*float64{"PixelSize": lens.PixelSize, "FocalLength": lens.FocalLength, "LensFNumber": lens.LensFNumber} {
			if value != nil {
				props[key] = *value
			}
		}
		// Focus tracking of an object takes a segmentation mask from the ISP's stream (the x1
		// generation's profiles have it): the provider has no such output, and a graph that
		// asks for one is not built.
		for key := range device {
			if strings.HasPrefix(key, "ContinuousAutoFocusTracking") {
				device[key] = false
			}
		}
		device["iDroidLensProperties"] = props
		kind := cameraLensKinds[name]
		device["iDroidStream"] = kind.stream
		device["iDroidPortType"] = kind.port
		active = append(active, device)
	}
	// The ultra wide lens is optional: a profile without its device keeps the other two.
	want := len(lenses)
	if _, wide := lenses[ultraWideCamera]; wide && !seen[ultraWideCamera] {
		fmt.Fprintf(os.Stderr, "camera: the profile has no rear ultra wide device; %s left out\n", ultraWideCamera)
		want--
	}
	if len(active) == 0 || len(active) != want {
		return nil, fmt.Errorf("no matching camera profile for the available lenses")
	}
	profile["AVCaptureDevices"] = active
	// Trim the firmware's large initial camera memory pools and turn off Apple-ISP/Neural
	// effects (Portrait blur/lighting, SemanticRendering, SoftISP, SmartCamera) that the
	// Camera2 NV12 passthrough never uses, so cameracaptured fits alongside iOS on 8 GB
	// phones without pinning hundreds of megabytes or prewarming unused compute shaders.
	if common, ok := profile["AVCaptureDeviceCommonSettings"].(map[string]any); ok {
		if _, ok := common["initialMemoryPoolSizeDistributionsMB"].(map[string]any); ok {
			common["initialMemoryPoolSizeDistributionsMB"] = map[string]any{
				"Default": 8, "RealTime": 24, "WriteCombine": 4,
			}
		}
		for _, k := range []string{
			"BackgroundBlurSupported", "BackgroundReplacementSupported",
			"ReactionEffectsSupported", "StudioLightingSupported",
			"smartCameraSupported", "softISPSupported",
			"livePhotoVitalityScoringSupported", "objectDetectionSupported",
			"faceTrackingSupported",
		} {
			if _, ok := common[k]; ok {
				common[k] = false
			}
		}
		// The renderers that take semantic masks from the ISP's stream (Photographic Styles and
		// its kin, on the x1 generation's profiles): with any of them on, the Camera app's graph
		// asks the stream for a mask output the provider has not, and is not built.
		for _, k := range []string{"SemanticRenderingVersion", "SmartStyleRenderingVersion",
			"TextureStyleRenderingVersion", "SubjectRelightingPreviewVersion"} {
			if _, ok := common[k]; ok {
				common[k] = 0
			}
		}
		delete(common, "SupportedSemanticSegmentationMatteURNs")
	}
	return plist.Marshal(profile, plist.BinaryFormat)
}

func writeCameraFile(path string, data []byte) error {
	old, err := os.ReadFile(path)
	if err == nil && bytes.Equal(old, data) {
		return nil
	}
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	return writeFileAtomic(path, data)
}

// The D27 software capture path can encode JPEG. Only seed the default when
// the guest user has not already selected a capture format.
func defaultCameraEncoding(root string) error {
	path := filepath.Join(root, "private/var/mobile/Library/Preferences/com.apple.camera.plist")
	prefs := map[string]any{}
	raw, err := os.ReadFile(path)
	if err == nil {
		if _, err = plist.Unmarshal(raw, &prefs); err != nil {
			return err
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	if _, ok := prefs["CAMUserPreferenceCaptureEncodingBehavior"]; ok {
		return nil
	}
	prefs["CAMUserPreferenceCaptureEncodingBehavior"] = 1
	// CameraUI otherwise migrates Most Compatible back to High Efficiency
	// on first launch, requesting a file type the software encoder lacks.
	prefs["CAMUserPreferenceDidPerformSpatialOverCaptureHighEfficiencyUpgrade"] = true
	out, err := plist.Marshal(prefs, plist.BinaryFormat)
	if err != nil {
		return err
	}
	if err = os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	return writeFileAtomic(path, out)
}

func publishCameraServices(path string) error {
	tree, err := readRegistry(path)
	if err != nil {
		return err
	}
	_, children, _ := registryNodes(tree)
	for _, child := range children {
		platform, services, _ := registryNodes(child)
		class, _ := platform.get("class")
		if class != vStr("AppleARMPE") {
			continue
		}
		ids := &ids{maxRegistryID(tree) + 1}
		for _, s := range cameraServices(ids) {
			idx := -1
			for i, entry := range services {
				node, _, _ := registryNodes(entry)
				cls, _ := node.get("class")
				if cls == vStr(s.class) {
					id, _ := node.get("id")
					v, ok := id.(vNum)
					if !ok {
						return fmt.Errorf("invalid %s service ID", s.class)
					}
					s.id = uint64(v)
					idx = i
					break
				}
			}
			if idx < 0 {
				services = append(services, nodeValue(s))
			} else {
				services[idx] = nodeValue(s)
			}
		}
		platform.set("children", services)
		return writeCameraFile(path, serializeRegistry(tree))
	}
	return fmt.Errorf("camera registry has no AppleARMPE")
}
