// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

// The models themselves are Models.swift's (the table, tools/fwprep/devices.json).
@MainActor
final class Device {
    let folder: URL
    let model: DeviceModel
    let legacy: Bool
    var id: String { folder.lastPathComponent }
    var disk: URL { folder.appendingPathComponent("data.img") }
    var name: String { values["name"] as? String ?? model.name }
    var created: Date { values["created"] as? Date ?? .distantPast }
    fileprivate var values: [String: Any]
    private var plist: URL { folder.appendingPathComponent("device.plist") }

    init(folder: URL, model: DeviceModel = .first, values: [String: Any] = [:], legacy: Bool = false) {
        self.folder = folder
        self.model = model
        self.legacy = legacy
        self.values = values
    }

    fileprivate func save(_ updated: [String: Any]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: updated, format: .binary, options: 0)
        try data.write(to: plist, options: .atomic)
        values = updated
    }

    private func value(_ key: String) -> Any? {
        let defaults = UserDefaults.standard
        if legacy { return defaults.object(forKey: key) }
        return defaults.volatileDomain(forName: UserDefaults.argumentDomain)[key] ?? values[key]
    }

    func string(forKey key: String) -> String? { value(key) as? String }
    func array(forKey key: String) -> [Any]? { value(key) as? [Any] }
    func integer(forKey key: String) -> Int {
        (value(key) as? NSNumber)?.intValue ?? (value(key) as? NSString)?.integerValue ?? 0
    }
    func bool(forKey key: String) -> Bool {
        (value(key) as? NSNumber)?.boolValue ?? (value(key) as? NSString)?.boolValue ?? false
    }
    func set(_ value: Any?, forKey key: String) {
        guard key != "model" else { return }
        if legacy { UserDefaults.standard.set(value, forKey: key); return }
        var updated = values
        updated[key] = value
        do { try save(updated) }
        catch { NSApp.presentError(error) }
    }

    func setting(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) -> Int {
        let value = integer(forKey: key)
        return min(range.upperBound, max(range.lowerBound, value == 0 ? fallback : value))
    }

    /// Set up: iOS has been prepared on its disk once (the first start makes data.img).
    var installed: Bool { FileManager.default.fileExists(atPath: disk.path) }

    var cpu: Int { setting("vmCPU", GuestVM.defaultCPU, GuestVM.cpuRange) }
    var memory: Int { (setting("vmMemory", model.defaultMemory, GuestVM.memoryRange) + 1023) / 1024 * 1024 }

    nonisolated static func lock(_ folder: URL) throws -> FileHandle {
        let fd = open(folder.appendingPathComponent("vm.lock").path,
                      O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        if fd < 0 && errno == EWOULDBLOCK {
            throw NSError(domain: "Carryseed", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Another copy of Carryseed is using this disk. Quit it and try again."])
        }
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // After a crash, krun-vm can still hold its flock on data.img while it flushes the disk.
    nonisolated static func lockDisk(_ folder: URL) throws -> FileHandle? {
        let fd = open(folder.appendingPathComponent("data.img").path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        if fd < 0 && errno == EWOULDBLOCK {
            throw NSError(domain: "Carryseed", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "This device is still shutting down. Try again in a few seconds."])
        }
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

@MainActor
final class DeviceStore {
    private let files = FileManager.default
    private let directory: URL
    private(set) var devices = [Device]()

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("Carryseed")) throws {
        directory = root.appendingPathComponent("Devices")
        if !files.fileExists(atPath: directory.path) {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            try migrate(root)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for folder in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where UUID(uuidString: folder.lastPathComponent) != nil {
            do {
                let data = try Data(contentsOf: folder.appendingPathComponent("device.plist"))
                guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      values["name"] is String, values["created"] is Date,
                      let id = values["model"] as? String, let model = DeviceModel.named(id)
                else { throw CocoaError(.fileReadCorruptFile) }
                devices.append(Device(folder: folder, model: model, values: values))
            } catch {
                fputs("Skipping device \(folder.lastPathComponent): \(error.localizedDescription)\n", stderr)
            }
        }
        devices.sort { $0.created < $1.created }
    }

    // Publish the whole directory with a single rename. If interrupted, resume the
    // same UUID on the next launch, even if the disk has already moved.
    private func migrate(_ root: URL) throws {
        let stage = root.appendingPathComponent(".Devices-migration")
        guard files.fileExists(atPath: root.appendingPathComponent("data.img").path)
                || files.fileExists(atPath: stage.path) else { return }
        let lock = try Device.lock(root)
        defer { try? lock.close() }
        let diskLock = try Device.lockDisk(root)
        defer { try? diskLock?.close() }
        guard !files.fileExists(atPath: directory.path) else { return }
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        let folder = try files.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil)
            .first { UUID(uuidString: $0.lastPathComponent) != nil } ?? stage.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let stagedLock = try Device.lockDisk(folder)
        defer { try? stagedLock?.close() }
        var values: [String: Any] = ["name": "iPhone", "model": "iPhone14,7", "created": Date()]
        // Never save transient command-line overrides into the migrated device.
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let persisted = UserDefaults.standard.persistentDomain(forName: domain)
        for key in ["vmCPU", "vmMemory", "packagesSileo", "packagesTweaks", "packagesRoothide",
                    "packagesRemove", "packagesInstalled", "CameraSource", "CameraVideoPath",
                    "Location", "LocationMode", "LocationCustom", "MotionHeading"] {
            values[key] = persisted?[key]
        }
        try Device(folder: folder).save(values)
        for name in ["gpu", "data.img"] {
            let old = root.appendingPathComponent(name)
            let new = folder.appendingPathComponent(name)
            if files.fileExists(atPath: old.path) {
                guard renamex_np(old.path, new.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
        }
        guard files.fileExists(atPath: folder.appendingPathComponent("data.img").path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try files.moveItem(at: stage, to: directory)
        try files.removeItem(at: root.appendingPathComponent("vm.lock"))
    }

    /// The first free name for a new device of this model: "iPhone", then "iPhone 2", "iPhone 3"…
    func freeName(for model: DeviceModel) -> String {
        var name = model.name
        var index = 1
        while devices.contains(where: { $0.name == name }) {
            index += 1
            name = "\(model.name) \(index)"
        }
        return name
    }

    func create(model: DeviceModel = .first, name: String? = nil) throws -> Device {
        try add(name: name ?? freeName(for: model), model: model, source: nil)
    }

    func duplicate(_ source: Device) throws -> Device {
        let lock = try Device.lock(source.folder)
        defer { try? lock.close() }
        let diskLock = try Device.lockDisk(source.folder)
        defer { try? diskLock?.close() }
        return try add(name: source.name + " copy", model: source.model, source: source)
    }

    private func add(name: String, model: DeviceModel, source: Device?) throws -> Device {
        let folder = directory.appendingPathComponent(UUID().uuidString)
        let stage = directory.appendingPathComponent("." + folder.lastPathComponent)
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: stage) }
        var values = source?.values ?? ["model": model.identifier]
        values["name"] = name
        values["created"] = Date()
        try Device(folder: stage, model: model).save(values)
        if let source, files.fileExists(atPath: source.disk.path),
           clonefile(source.disk.path, stage.appendingPathComponent("data.img").path, 0) != 0 {
            let reason = NSError(domain: NSPOSIXErrorDomain, code: Int(errno)).localizedDescription
            throw NSError(domain: "Carryseed", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Could not clone the disk for \(source.name). \(reason)"])
        }
        try files.moveItem(at: stage, to: folder)
        let device = Device(folder: folder, model: model, values: values)
        devices.append(device)
        return device
    }

    func rename(_ device: Device, to name: String) throws {
        var values = device.values
        values["name"] = name
        try device.save(values)
    }

    func delete(_ device: Device) throws {
        let lock = try Device.lock(device.folder)
        defer { try? lock.close() }
        let diskLock = try Device.lockDisk(device.folder)
        defer { try? diskLock?.close() }
        try files.trashItem(at: device.folder, resultingItemURL: nil)
        devices.removeAll { $0 === device }
    }
}
