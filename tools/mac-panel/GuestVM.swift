// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

private func systemError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

// The service's TCP ports in the VM (panel, audio, web, volume, camera) reach the app as local
// TCP ports on 127.0.0.1. Each connection opens a vsock connection to the same port in the guest,
// which krun-vm offers as a Unix socket for each port. In the guest vm/vsock-relay connects it on
// to the service.
// Each direction copies on its own thread so screen traffic never holds up touches and keys.
private func blocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
}

private func copy(from source: Int32, to destination: Int32) {
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    outer: while true {
        let n = read(source, &buffer, buffer.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        var offset = 0
        while offset < n {
            let w = buffer.withUnsafeBytes { write(destination, $0.baseAddress! + offset, n - offset) }
            if w < 0 && errno == EINTR { continue }
            if w <= 0 { break outer }
            offset += w
        }
    }
    shutdown(destination, SHUT_WR)
    shutdown(source, SHUT_RD)
}

private func loopbackListener() throws -> (Int32, UInt16) {
    let listener = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard listener >= 0 else { throw systemError() }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, length) == 0 && listen(listener, 16) == 0 &&
                getsockname(listener, $0, &length) == 0
        }
    }
    guard bound else { let error = systemError(); close(listener); throw error }
    return (listener, UInt16(bigEndian: address.sin_port))
}

// The socket gpu-host shows the screen through (gpu/host/display_out_mac.mm), while the VM runs;
// nil otherwise.
final class HostDisplaySocket: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var path: String? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

func connectUnix(_ path: String) -> Int32? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    // Raise macOS AF_UNIX stream buffers from the 8 KiB default to 256 KiB for panel/audio/camera.
    var bufSize: Int32 = 256 * 1024
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
    }
    if !connected { close(fd); return nil }
    return fd
}

final class PortBridge: @unchecked Sendable {
    let guestPort: UInt32
    private(set) var port: UInt16 = 0
    private let listener: Int32
    private let source: DispatchSourceRead
    @MainActor var forward: String?  // the VM's socket for this port

    init(guestPort: UInt32) throws {
        self.guestPort = guestPort
        (listener, port) = try loopbackListener()
        let fd = listener
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            let error = systemError()
            close(fd)
            throw error
        }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accepting() } }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source.cancel() }

    @MainActor private func forwardClient(_ client: Int32) {
        guard let forward else { close(client); return }
        DispatchQueue.global().async {
            guard let guest = connectUnix(forward) else { close(client); return }
            Self.relay(client, guest)
        }
    }

    private static func relay(_ client: Int32, _ guest: Int32) {
        blocking(guest)
        blocking(client)
        var one: Int32 = 1
        _ = setsockopt(guest, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bufSize: Int32 = 256 * 1024
        _ = setsockopt(client, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(client, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        let done = DispatchGroup()
        for (source, destination) in [(client, guest), (guest, client)] {
            done.enter()
            Thread.detachNewThread {
                pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
                copy(from: source, to: destination)
                done.leave()
            }
        }
        done.notify(queue: .global()) { close(client); close(guest) }
    }

    @MainActor private func accepting() {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; return }
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            forwardClient(client)
        }
    }
}

@MainActor
final class GuestVM: NSObject {
    let device: Device
    let displaySocket = HostDisplaySocket()
    let panelSocket = HostDisplaySocket()
    let audioSocket = HostDisplaySocket()
    var shouldStart: (() -> Bool)?
    var webPanelURL: URL? {
        guard running, ports.count == 5 else { return nil }
        return URL(string: "http://127.0.0.1:\(ports[2])")
    }
    private let files = FileManager.default
    private let resources = Bundle.main.resourceURL?.appendingPathComponent("vm")
    var disk: URL { device.disk }
    let log: URL

    init(device: Device) {
        self.device = device
        let logs = URL.homeDirectory.appendingPathComponent("Library/Logs/Carryseed")
        log = (device.legacy ? logs : logs.appendingPathComponent(device.id)).appendingPathComponent("vm.log")
    }

    private let gpuBin = Bundle.main.resourceURL?.appendingPathComponent("gpu/bin")
    // Linux (vm/) and the VM with the Mac's GPU (gpu/, bundle-gpu.sh) are both in the bundle.
    private var complete: Bool {
        guard let resources, let gpuBin else { return false }
        let lib = gpuBin.deletingLastPathComponent().appendingPathComponent("lib/libkrun.dylib")
        return ["Image", "rootfs.img"].allSatisfy {
            files.fileExists(atPath: resources.appendingPathComponent($0).path)
        } && files.fileExists(atPath: lib.path) && ["gpu-host", "krun-vm", "gvproxy"].allSatisfy {
            files.isExecutableFile(atPath: gpuBin.appendingPathComponent($0).path)
        }
    }
    private var gpu: GPUBoot?
    private var bridges = [PortBridge]()
    private var diskLock: FileHandle?
    private var stopCallbacks: [(Bool) -> Void] = []
    var changed: (() -> Void)?
    private(set) var state = "Pending"
    private(set) var failure: String?
    var running: Bool {
        guard stopCallbacks.isEmpty && failure == nil else { return false }
        return gpu != nil && state == "Running"
    }
    var ports: [UInt16] { bridges.map(\.port) }
    var active: Bool { gpu != nil }
    static let mib: UInt64 = 1 << 20
    static let cpuRange = 1...ProcessInfo.processInfo.activeProcessorCount
    // In GiB steps (start()); the GPU's 2 GiB come on top.
    static let memoryRange: ClosedRange<Int> = {
        let total = Int(ProcessInfo.processInfo.physicalMemory / mib)
        return 4096...max(4096, (total - 4096) / 1024 * 1024)
    }()
    static var defaultCPU: Int {
        var perf: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &perf, &size, nil, 0) == 0, perf > 0 {
            return min(max(2, Int(perf)), 8)
        }
        return min(max(2, ProcessInfo.processInfo.activeProcessorCount - 2), 8)
    }
    static var defaultMemory: Int { min(8192, max(4096, Int(ProcessInfo.processInfo.physicalMemory / mib / 2))) }
    private(set) var cpu = 0
    private(set) var memory = 0

    // Settings > Packages: which packages, if any. Rootless (sileoKey): Sileo and the Procursus
    // packages under /var/jb, with tweaks in SpringBoard and every app when tweaksKey is on.
    // roothide (roothideKey): roothide's Sileo and packages in a jbroot, with tweaks in the apps
    // picked in Settings (the data disk keeps that list). Never both: a kind stays until it is
    // removed. Off by default; read at every start (docker/entrypoint.sh, krun-vm's
    // CARRYSEED_PACKAGES).
    nonisolated static let sileoKey = "packagesSileo"
    nonisolated static let tweaksKey = "packagesTweaks"
    nonisolated static let roothideKey = "packagesRoothide"
    // Settings > Packages > Remove, with both off: the next start deletes the installed kind and
    // the downloads ("remove", fwprep jb -remove). Cleared once iOS reports them gone.
    nonisolated static let removeKey = "packagesRemove"
    // The kind iOS last reported installed ("rootless" or "roothide"; absent: none), so that
    // Settings holds the other back while iOS is not running to say.
    nonisolated static let installedKey = "packagesInstalled"
    var packages: String? {
        guard device.model.capabilities.packages else { return nil }
        if device.bool(forKey: Self.roothideKey) { return "roothide" }
        guard device.bool(forKey: Self.sileoKey) else { return device.bool(forKey: Self.removeKey) ? "remove" : nil }
        return device.bool(forKey: Self.tweaksKey) ? "sileo,tweaks" : "sileo"
    }

    // App-wide, read at each VM start. Follow the fastest screen unless explicitly set.
    static var refresh: Int {
        let chosen = UserDefaults.standard.integer(forKey: "displayRefresh")
        if chosen == 60 || chosen == 120 { return chosen }
        return NSScreen.screens.contains { $0.maximumFramesPerSecond >= 120 } ? 120 : 60
    }

    private func report(_ status: String, _ error: String? = nil) {
        state = status
        failure = error
        changed?()
    }

    nonisolated private static func prepareStorage(disk: URL, log: URL, reset: Bool,
                                                   name: String, moving: Bool, external: Bool) throws -> FileHandle? {
        let fm = FileManager.default
        let directory = disk.deletingLastPathComponent()
        guard !moving else {
            throw NSError(domain: "Carryseed", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "\(name) is being moved to another place. Start it when that is done."])
        }
        guard !external || fm.fileExists(atPath: directory.path) else {
            throw NSError(domain: "Carryseed", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "\(name)'s storage is not connected: \(directory.path). Connect the disk it is on and start it again."])
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = try Device.lock(directory)
        do {
            // Probe before changing the disk or logs. krun-vm takes this lock itself at launch.
            let probe = try Device.lockDisk(directory)
            defer { try? probe?.close() }
            if reset && fm.fileExists(atPath: disk.path) { try fm.removeItem(at: disk) }
            let fd = open(disk.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
            if fd >= 0 {
                defer { close(fd) }
                if ftruncate(fd, 64 << 30) != 0 {
                    let error = systemError()
                    try? fm.removeItem(at: disk)
                    throw error
                }
            } else if errno != EEXIST {
                throw systemError()
            }
            let logDir = log.deletingLastPathComponent()
            try fm.createDirectory(at: logDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: log.path) {
                let previous = logDir.appendingPathComponent("vm.previous.log")
                if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                try fm.moveItem(at: log, to: previous)
            }
            return lock
        } catch {
            try? lock.close()
            throw error
        }
    }

    private func prepareBridges() throws {
        if bridges.isEmpty {
            bridges = try [27042, 27043, 8080, 27045, 27046].map { try PortBridge(guestPort: $0) }
        }
    }

    func start(reset: Bool = false) {
        guard !active, shouldStart?() != false else { return }
        // A model this Mac's processor cannot run (Models.swift) is not started: its windows
        // say why in place of Start, and so does whatever else asks.
        if let reason = device.model.unavailable {
            report("Failed", reason)
            return
        }
        cpu = device.cpu
        memory = device.memory
        guard complete, let gpuBin, let resources else {
            report("Failed", "This copy of Carryseed is incomplete. Download it again from carryseed’s releases.")
            return
        }
        let boot = GPUBoot()
        gpu = boot
        report("Starting")
        let diskURL = disk, logURL = log, model = device.model, pkg = packages
        let deviceName = device.name, deviceMoving = device.moving, deviceExternal = device.external
        let cpus = cpu, mem = memory
        Task {
            do {
                diskLock = try await Task.detached(priority: .userInitiated) {
                    try GuestVM.prepareStorage(disk: diskURL, log: logURL, reset: reset,
                                               name: deviceName, moving: deviceMoving, external: deviceExternal)
                }.value
                try prepareBridges()
            } catch {
                gpu = nil
                diskLock = nil
                let callbacks = stopCallbacks
                stopCallbacks.removeAll()
                report("Failed", error.localizedDescription)
                callbacks.forEach { $0(true) }
                return
            }
            let reason = await boot.run(bin: gpuBin, resources: resources, disk: diskURL, log: logURL,
                                        cpu: cpus, memory: mem, model: model, bridges: bridges,
                                        display: displaySocket, panelSocket: panelSocket,
                                        audioSocket: audioSocket, packages: pkg) { report("Running") }
            gpu = nil
            diskLock = nil
            let callbacks = stopCallbacks
            stopCallbacks.removeAll()
            if let reason { report("Failed", reason) }
            else if callbacks.isEmpty { report("Failed", "Linux shut down unexpectedly.") }
            else { report("Stopped") }
            callbacks.forEach { $0(true) }
        }
    }

    func stop(_ completion: @escaping (Bool) -> Void) {
        guard let gpu else { completion(true); return }
        stopCallbacks.append(completion)
        guard !gpu.stopRequested else { return }
        gpu.stopRequested = true
        report("Stopping")
    }

    @objc func restart() { stop { [self] stopped in if stopped { start() } } }
    @objc func showLog() {
        if !NSWorkspace.shared.open(log) {
            let alert = NSAlert()
            alert.messageText = "Could not open the Linux console log"
            alert.informativeText = log.path
            alert.runModal()
        }
    }
}

// One owner per boot. A restart may reuse the bridges and disk only once krun-vm exits.
@MainActor
private final class GPUBoot {
    private let vm = Process()
    private let exited = AsyncStream<String?>.makeStream()
    var stopRequested = false {
        didSet { exited.continuation.yield(nil) }
    }

    // krun-vm (spikes/mac-gpu/krun-vm.c): the guest's RAM in shared memory, gpu-host over it, and
    // libkrun's VM with every port a socket in `sockets`. gpu-host's output goes to its log.
    func run(bin: URL, resources: URL, disk: URL, log: URL, cpu: Int, memory: Int,
             model: DeviceModel, bridges: [PortBridge], display: HostDisplaySocket,
             panelSocket: HostDisplaySocket, audioSocket: HostDisplaySocket,
             packages: String?, ready: () -> Void) async -> String? {
        guard !stopRequested else { return nil }
        let home = disk.deletingLastPathComponent().appendingPathComponent("gpu")
        let hostLog = log.deletingLastPathComponent().appendingPathComponent("gpu-host.log")
        // Keep the sockets' paths below sockaddr_un's limit even with a long per-user TMPDIR.
        var template = Array("/tmp/carryseed.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { return systemError().localizedDescription }
        let sockets = String(cString: template)
        defer { try? FileManager.default.removeItem(atPath: sockets) }
        var failure: String?
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = home.path
            env["TMPDIR"] = home.path
            // Persistent MTLBinaryArchive cache across boots (reims-vgpu-metal).
            if env["CARRYSEED_METAL_ARCHIVE"] == nil {
                env["CARRYSEED_METAL_ARCHIVE"] = home.appendingPathComponent("metal-pipeline-cache.metallib").path
            }
            // The guest's network: gvproxy's NAT (bundle-gpu.sh).
            env["CARRYSEED_GVPROXY"] = bin.appendingPathComponent("gvproxy").path
            // The screen straight from gpu-host's layer into the window (main.swift's HostDisplay).
            env["CARRYSEED_DISPLAY"] = "\(sockets)/display.sock"
            env["CARRYSEED_DEVICE"] = model.identifier
            env["CARRYSEED_MODE"] = "\(Int(model.pixels.width))x\(Int(model.pixels.height))"
            if env["CARRYSEED_REFRESH"] == nil { env["CARRYSEED_REFRESH"] = String(GuestVM.refresh) }
            // (Set already: a test's choice, which leaves Settings' as they are.)
            if env["CARRYSEED_PACKAGES"] == nil { env["CARRYSEED_PACKAGES"] = packages }
            vm.environment = env
            vm.executableURL = bin.appendingPathComponent("krun-vm")
            // Two 1 GiB huge pages (the GPU region, the surface RAM) come out of the guest's RAM.
            vm.arguments = [
                bin.deletingLastPathComponent().appendingPathComponent("lib/libkrun.dylib").path,
                bin.appendingPathComponent("gpu-host").path,
                resources.appendingPathComponent("Image").path,
                resources.appendingPathComponent("rootfs.img").path,
                disk.path, sockets, String(cpu), String(memory + 2048), log.path,
            ]
            let output = try FileHandle.createLog(hostLog)
            vm.standardOutput = output
            vm.standardError = output
            vm.standardInput = FileHandle.nullDevice
            let continuation = exited.continuation
            vm.terminationHandler = { child in
                continuation.yield(child.terminationStatus == 0 ? nil :
                    "The VM exited unexpectedly (\(child.terminationStatus)). See \(hostLog.path).")
            }
            try vm.run()
            // krun-vm makes the port sockets once gpu-host listens, just before the VM starts.
            let panel = "\(sockets)/27042.sock"
            let deadline = ContinuousClock.now + .seconds(15)
            while vm.isRunning && !stopRequested && !FileManager.default.fileExists(atPath: panel) {
                if ContinuousClock.now >= deadline {
                    throw NSError(domain: "Carryseed", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "The VM did not start within 15 seconds. See \(hostLog.path)."])
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            if vm.isRunning && !stopRequested {
                for bridge in bridges { bridge.forward = "\(sockets)/\(bridge.guestPort).sock" }
                display.path = "\(sockets)/display.sock"
                panelSocket.path = "\(sockets)/27042.sock"
                audioSocket.path = "\(sockets)/27043.sock"
                ready()
            }
            // The first event wins: the VM's exit, or a stop.
            for await reason in exited.stream { failure = reason; break }
        } catch { failure = error.localizedDescription }

        bridges.forEach { $0.forward = nil }
        display.path = nil
        panelSocket.path = nil
        audioSocket.path = nil
        if vm.isRunning {
            // The guest's own shutdown (vm/init: port 27044; iOS shuts down as at its Power Off,
            // for up to 8 seconds, then Linux), then krun-vm's end.
            let shutdown = "\(sockets)/27044.sock"
            await Task.detached { if let fd = connectUnix(shutdown) { close(fd) } }.value
            await wait(seconds: 20)
            if vm.isRunning {
                vm.terminate()
                await wait(seconds: 3)
            }
            if vm.isRunning {
                kill(vm.processIdentifier, SIGKILL)
                while vm.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }
        exited.continuation.finish()
        return failure
    }

    private func wait(seconds: Int) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while vm.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

private extension FileHandle {
    static func createLog(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

