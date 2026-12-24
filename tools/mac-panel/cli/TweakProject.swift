// SPDX-License-Identifier: GPL-3.0-or-later
// `carryseed tweak new` and `tweak install dir=`: a tweak's folder on this Mac, made and built
// here by the command itself. Not among the MCP server's tools: a client of that may have no
// other way to run a program on this Mac, and a folder's build.sh is one.
import Foundation

private func file(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL }

func newTweak(_ request: [String: Any]) throws -> Never {
    guard let name = request["name"] as? String, name.range(of: "^[A-Za-z][A-Za-z0-9]{0,63}$", options: .regularExpression) != nil else {
        throw Failure(message: "`tweak new` needs name=NAME: letters and digits, a letter first.")
    }
    let bundle = request["bundle"] as? String ?? "com.apple.springboard"
    guard bundle.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil else { throw Failure(message: "\"\(bundle)\" is not a bundle identifier.") }
    let folder = file(request["dir"] as? String ?? ".").appendingPathComponent(name)
    guard !FileManager.default.fileExists(atPath: folder.path) else { throw Failure(message: "\(folder.path) is there already.") }
    let source = """
    // \(name): a tweak for \(bundle). Build and install it:
    //   carryseed tweak install dir=\(name)
    #import <UIKit/UIKit.h>
    #import <dlfcn.h>
    #import <objc/runtime.h>

    #define LOG(...) NSLog(@"\(name): " __VA_ARGS__)

    // ElleKit's MSHookMessageEx, found at run time, so that this builds with the iOS SDK alone.
    static void (*hookMessage)(Class, SEL, IMP, IMP *);

    // Hooks an instance method (a class method: give object_getClass(theClass)), and says so in
    // the log where the class or the method is not there.
    static BOOL hook(NSString *className, SEL selector, void *replacement, void *original) {
      Class target = NSClassFromString(className);
      if (!target || !class_getInstanceMethod(target, selector)) {
        LOG(@"no -[%@ %@] here", className, NSStringFromSelector(selector));
        return NO;
      }
      hookMessage(target, selector, (IMP)replacement, (IMP *)original);
      return YES;
    }

    // An example, which changes nothing: each view controller that comes up is logged.
    // Find what to hook with `carryseed views` and `carryseed classes`, and put it here instead.
    static void (*originalViewDidAppear)(UIViewController *, SEL, BOOL);
    static void newViewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
      originalViewDidAppear(self, _cmd, animated);
      LOG(@"%@ is up", NSStringFromClass(self.class));
    }

    __attribute__((constructor)) static void start(void) {
      // This runs before the app does: hook here, and leave what needs its screen to the hooks.
      void *ellekit = dlopen("/var/jb/usr/lib/libellekit.dylib", RTLD_NOW);
      hookMessage = ellekit ? dlsym(ellekit, "MSHookMessageEx") : NULL;
      if (!hookMessage) {
        LOG(@"ElleKit is not here (%s)", dlerror());
        return;
      }
      hook(@"UIViewController", @selector(viewDidAppear:), newViewDidAppear, &originalViewDidAppear);
      LOG(@"loaded");
    }

    """
    let build = """
    #!/bin/sh
    # Builds \(name).dylib for iOS (arm64e and arm64) with Xcode's iOS SDK, signed ad hoc.
    set -e
    cd "$(dirname "$0")"
    xcrun --sdk iphoneos clang -arch arm64e -arch arm64 -miphoneos-version-min=15.0 -O1 -Wall \\
      -dynamiclib -fobjc-arc -framework UIKit -framework Foundation -framework CoreGraphics \\
      -framework QuartzCore -o \(name).dylib *.m
    codesign -f -s - \(name).dylib

    """
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(source.utf8).write(to: folder.appendingPathComponent(name + ".m"))
        try Data("{ Filter = { Bundles = ( \"\(bundle)\" ); }; }\n".utf8).write(to: folder.appendingPathComponent(name + ".plist"))
        let script = folder.appendingPathComponent("build.sh")
        try Data(build.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    } catch { throw Failure(message: "Cannot write in \(folder.path): \(error.localizedDescription)") }
    let answer: [String: Any] = ["ok": true, "made": folder.path, "files": [name + ".m", name + ".plist", "build.sh"],
                                 "next": "carryseed tweak install dir=\(folder.path)"]
    let data = try JSONSerialization.data(withJSONObject: answer, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}

/// Builds a tweak's folder and answers with what to install: the .dylib its build.sh made, or the
/// package of a Theos project.
func buildTweak(_ path: String) throws -> URL {
    let folder = file(path), files = FileManager.default
    func has(_ name: String) -> Bool { files.fileExists(atPath: folder.appendingPathComponent(name).path) }
    let theos = !has("build.sh") && has("Makefile")
    guard theos || has("build.sh") else { throw Failure(message: "\(folder.path) has no build.sh and no Makefile (`tweak new` makes a folder with one).") }
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: theos ? "/usr/bin/make" : "/bin/sh")
    process.arguments = theos ? ["package", "THEOS_PACKAGE_SCHEME=rootless"] : ["build.sh"]
    process.currentDirectoryURL = folder
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = pipe
    let started = Date()
    do { try process.run() } catch { throw Failure(message: "Cannot build \(folder.path): \(error.localizedDescription)") }
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Failure(message: "It does not build; nothing was installed.\n" + output.suffix(8000)) }
    // (Warnings are worth seeing too.)
    FileHandle.standardError.write(Data(output.utf8))
    let place = theos ? folder.appendingPathComponent("packages") : folder
    let made = ((try? files.contentsOfDirectory(at: place, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
        .filter { $0.pathExtension == (theos ? "deb" : "dylib") }
        .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        .filter { $0.1 >= started.addingTimeInterval(-2) }
        .max { $0.1 < $1.1 }
    guard let made else { throw Failure(message: "The build ended well and made no \(theos ? "package in \(place.path)" : ".dylib in \(folder.path)").") }
    return made.0
}
