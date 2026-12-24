// SPDX-License-Identifier: GPL-3.0-or-later
//
// Snapshots of a device: its disk as it was at a moment, to go back to. Each is a folder beside
// the disk (Device.storage/snapshots/<id>) with an APFS clone of data.img, which shares what has
// not changed since with the disk and the other snapshots, a picture of the screen, and
// snapshot.plist: its name, when it was made, and the snapshot the disk came from then
// ("parent"). The parents make a tree: going back to one and saving again starts a branch.
// Every clone is whole by itself, so any can be deleted; its children go to its parent.
//
// Which snapshot the disk comes from now, and whether it has been used since, are in
// device.plist ("snapshot", "snapshotChanged").

import AppKit

struct Snapshot: Sendable {
    let id: String
    let folder: URL
    var name: String
    let created: Date
    var parent: String?
    /// Made by Carryseed on the way to another one: the oldest of these go by themselves.
    let automatic: Bool
    /// Made by an agent (the `carryseed` command), which may delete it again.
    let agent: Bool
    /// What device.plist says of the disk's packages (Settings > Packages), which go back with it.
    let settings: Data

    var disk: URL { folder.appendingPathComponent("data.img") }
    var picture: URL { folder.appendingPathComponent("screen.jpg") }

    /// The bytes that no other clone shares: what deleting it gives back.
    var own: Int64 { Self.own(disk) }

    static func own(_ file: URL) -> Int64 {
        var wanted = attrlist()
        wanted.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        wanted.forkattr = attrgroup_t(bitPattern: ATTR_CMNEXT_PRIVATESIZE)
        var answer = [UInt8](repeating: 0, count: 16)  // its length (4 bytes), then the size
        guard getattrlist(file.path, &wanted, &answer, answer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return 0 }
        return answer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }

    /// Of a folder; nil if there is no whole snapshot in it.
    init?(folder: URL) {
        guard UUID(uuidString: folder.lastPathComponent) != nil,
              let data = try? Data(contentsOf: folder.appendingPathComponent("snapshot.plist")),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = values["name"] as? String, let created = values["created"] as? Date,
              FileManager.default.fileExists(atPath: folder.appendingPathComponent("data.img").path) else { return nil }
        self.init(id: folder.lastPathComponent, folder: folder, name: name, created: created, parent: values["parent"] as? String,
                  automatic: values["automatic"] as? Bool ?? false, agent: values["agent"] as? Bool ?? false,
                  settings: values["settings"] as? Data ?? Data())
    }

    init(id: String, folder: URL, name: String, created: Date, parent: String?, automatic: Bool, agent: Bool, settings: Data) {
        self.id = id
        self.folder = folder
        self.name = name
        self.created = created
        self.parent = parent
        self.automatic = automatic
        self.agent = agent
        self.settings = settings
    }

    fileprivate func save(in folder: URL? = nil) throws {
        var values: [String: Any] = ["name": name, "created": created, "automatic": automatic, "agent": agent, "settings": settings]
        values["parent"] = parent
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            .write(to: (folder ?? self.folder).appendingPathComponent("snapshot.plist"), options: .atomic)
    }

    static func problem(_ what: String, _ advice: String? = nil) -> NSError {
        var info = [NSLocalizedDescriptionKey: what]
        info[NSLocalizedRecoverySuggestionErrorKey] = advice
        return NSError(domain: "Carryseed", code: 20, userInfo: info)
    }

    /// Every snapshot in a folder of them, the oldest first.
    static func all(in folder: URL) -> [Snapshot] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .compactMap(Snapshot.init(folder:)).sorted { ($0.created, $0.id) < ($1.created, $1.id) }
    }

    /// Clones `disk` into a new snapshot. The disk must be still: its device stopped, or its
    /// filesystem held (GuestVM.hold); `whole` is asked after the clone whether it was so throughout.
    static func make(of disk: URL, in all: URL, name: String, parent: String?, automatic: Bool, agent: Bool, settings: Data,
                     picture: Data?, whole: () async throws -> Void = {}) async throws -> Snapshot {
        let files = FileManager.default
        let id = UUID().uuidString
        let stage = all.appendingPathComponent("." + id), folder = all.appendingPathComponent(id)
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: stage) }
        let cloned = clonefile(disk.path, stage.appendingPathComponent("data.img").path, 0) == 0 ? 0 : errno
        try await whole()
        guard cloned == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(cloned)) }
        try picture?.write(to: stage.appendingPathComponent("screen.jpg"))
        let made = Snapshot(id: id, folder: folder, name: name, created: Date(), parent: parent,
                            automatic: automatic, agent: agent, settings: settings)
        try made.save(in: stage)
        try files.moveItem(at: stage, to: folder)
        return made
    }

    /// Puts a clone of the snapshot's disk in place of `disk`, in one rename.
    func restore(to disk: URL) throws {
        let next = disk.deletingLastPathComponent().appendingPathComponent(".data.img.next")
        try? FileManager.default.removeItem(at: next)
        guard clonefile(self.disk.path, next.path, 0) == 0, rename(next.path, disk.path) == 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            try? FileManager.default.removeItem(at: next)
            throw error
        }
    }
}

@MainActor
extension Device {
    static let snapshotKey = "snapshot"
    static let snapshotChangedKey = "snapshotChanged"
    /// Settings that say what is on the disk: they go back with it.
    private static let diskSettings = [GuestVM.sileoKey, GuestVM.tweaksKey, GuestVM.roothideKey, GuestVM.removeKey, GuestVM.installedKey]
    /// How many of the snapshots made by themselves are kept.
    private static let automaticKept = 5

    var snapshotsFolder: URL { storage.appendingPathComponent("snapshots") }
    var snapshots: [Snapshot] { connected ? Snapshot.all(in: snapshotsFolder) : [] }
    /// The one the disk comes from.
    var snapshot: String? { string(forKey: Self.snapshotKey) }
    /// Whether the disk has been used since (iOS has run on it).
    var snapshotChanged: Bool { snapshot == nil || bool(forKey: Self.snapshotChangedKey) }

    /// The disk is now this snapshot's (nil: a new one, of none).
    func setSnapshot(_ id: String?, changed: Bool) {
        if string(forKey: Self.snapshotKey) != id { set(id, forKey: Self.snapshotKey) }
        if bool(forKey: Self.snapshotChangedKey) != changed { set(changed, forKey: Self.snapshotChangedKey) }
    }

    var diskSettingsData: Data {
        var values = [String: Any]()
        for key in Self.diskSettings {
            if key == GuestVM.installedKey { values[key] = string(forKey: key) } else { values[key] = bool(forKey: key) }
        }
        return (try? PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)) ?? Data()
    }

    static func diskSettings(_ data: Data) -> [String: Any?] {
        let values = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
        return Dictionary(uniqueKeysWithValues: diskSettings.map { ($0, values[$0]) })
    }

    func rename(_ snapshot: Snapshot, to name: String) throws {
        var changed = snapshot
        changed.name = name
        try changed.save()
    }

    /// Deletes a snapshot; the ones made from it, and the disk, then come from its parent.
    func delete(_ snapshot: Snapshot) throws {
        for var child in snapshots where child.parent == snapshot.id {
            child.parent = snapshot.parent
            try child.save()
        }
        if self.snapshot == snapshot.id { setSnapshot(snapshot.parent, changed: true) }
        // Out of the list in one step, then its files.
        let gone = snapshot.folder.deletingLastPathComponent().appendingPathComponent("." + snapshot.id)
        try FileManager.default.moveItem(at: snapshot.folder, to: gone)
        DispatchQueue.global(qos: .utility).async { try? FileManager.default.removeItem(at: gone) }
    }

    /// Lets the oldest of the snapshots made by themselves go, but never one of `keep`.
    func trimSnapshots(keep: Set<String>) {
        let automatic = snapshots.filter { $0.automatic }
        for old in automatic.prefix(max(0, automatic.count - Self.automaticKept)) where !keep.contains(old.id) {
            try? delete(old)
        }
    }

    /// A name for the next one: "Snapshot 3" after "Snapshot 2", or "Autosave 3".
    func freeSnapshotName(_ kind: String = "Snapshot") -> String {
        let last = snapshots.compactMap { $0.name.hasPrefix(kind + " ") ? Int($0.name.dropFirst(kind.count + 1)) : nil }.max() ?? 0
        return "\(kind) \(last + 1)"
    }
}

/// Saves snapshots of a device and goes back to them, off the main thread. The app delegate has one,
/// and gives it the device's VM and screen where it has a window.
@MainActor
final class SnapshotKeeper {
    private let vm: (Device) -> GuestVM?
    private let screen: (Device, @escaping (CGImage?) -> Void) -> Void
    var changed: () -> Void = {}

    init(vm: @escaping (Device) -> GuestVM?, screen: @escaping (Device, @escaping (CGImage?) -> Void) -> Void) {
        self.vm = vm
        self.screen = screen
    }

    /// The device's screen now; nil where it shows none.
    func look(_ device: Device, _ done: @escaping (CGImage?) -> Void) {
        guard vm(device)?.running == true else { return done(nil) }
        screen(device, done)
    }

    private func ready(_ device: Device) throws {
        guard device.connected else { throw Snapshot.problem("\(device.name)’s storage is not connected.", "Connect the disk it is on: \(device.storage.path)") }
        guard device.installed, !device.hasFirmwareFile else { throw Snapshot.problem("\(device.name) is not set up yet.", "Finish its first start first.") }
        guard device.working == nil else { throw Snapshot.problem("\(device.name) is busy.", "Try again when it is done.") }
    }

    /// The screen now, small. nil where the device shows none.
    private func picture(_ device: Device) async -> Data? {
        guard vm(device)?.running == true else { return nil }
        let image: CGImage? = await withCheckedContinuation { done in screen(device) { done.resume(returning: $0) } }
        guard let image else { return nil }
        let scale = min(1, 640 / CGFloat(max(image.width, image.height)))
        let size = CGSize(width: (CGFloat(image.width) * scale).rounded(), height: (CGFloat(image.height) * scale).rounded())
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        // A screen that is off, or iOS still coming up, is nothing to tell a snapshot by.
        let bytes = UnsafeRawBufferPointer(start: context.data, count: context.bytesPerRow * context.height)
        let lit = stride(from: 1, to: bytes.count, by: 4 * 31).reduce(0) { $0 + (bytes[$1] > 24 ? 1 : 0) }
        guard lit * 200 > bytes.count / (4 * 31) else { return nil }
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) }
    }

    /// Saves the device as it is now. It may be running: iOS then waits a moment, no more.
    func save(_ device: Device, name: String, automatic: Bool = false, agent: Bool = false) async throws -> Snapshot {
        try ready(device)
        let machine = vm(device)
        if let machine, machine.active, machine.state != "Running" { throw Snapshot.problem("\(device.name) is \(machine.state.lowercased()).", "Try again when it is done.") }
        device.working = "Saving…"
        changed()
        defer { device.working = nil; changed() }
        let running = machine?.running == true
        let picture = await picture(device)
        let made: Snapshot
        if running, let machine {
            made = try await saveRunning(device, machine, name: name, automatic: automatic, agent: agent, picture: picture)
        } else {
            made = try await saveStopped(device, name: name, automatic: automatic, agent: agent, picture: device.snapshotChanged ? nil : previousPicture(device))
        }
        device.setSnapshot(made.id, changed: running)
        return made
    }

    /// Of a disk unchanged since its snapshot, that one's.
    private func previousPicture(_ device: Device) -> Data? {
        device.snapshots.first { $0.id == device.snapshot }.flatMap { try? Data(contentsOf: $0.picture) }
    }

    private func saveRunning(_ device: Device, _ machine: GuestVM, name: String, automatic: Bool, agent: Bool, picture: Data?) async throws -> Snapshot {
        guard await machine.answers("api/setup")?["ready"] as? Bool == true else {
            throw Snapshot.problem("\(device.name) is still starting.", "Save it when iOS is up, or shut it down first.")
        }
        guard await machine.answers("api/hold", post: true)?["held"] as? Bool == true else {
            _ = await machine.answers("api/release", post: true)
            throw Snapshot.problem("\(device.name) could not hold its disk still.", "Shut it down and save it then.")
        }
        let disk = device.disk, all = device.snapshotsFolder, parent = device.snapshot, settings = device.diskSettingsData
        let late = Snapshot.problem("\(device.name) did not hold its disk still long enough.", "Try again, or shut it down and save it then.")
        do {
            return try await Task.detached(priority: .userInitiated) {
                try await Snapshot.make(of: disk, in: all, name: name, parent: parent, automatic: automatic, agent: agent, settings: settings, picture: picture) {
                    // The clone is made: let iOS go on. Only one held to here is whole.
                    guard await machine.answers("api/release", post: true)?["held"] as? Bool == true else { throw late }
                }
            }.value
        } catch {
            _ = await machine.answers("api/release", post: true)  // where it failed before that
            throw error
        }
    }

    /// Runs `work` with a stopped device's disk to itself, waiting for a VM that just ended to let it go.
    private func alone<T: Sendable>(_ device: Device, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let storage = device.storage
        return try await Task.detached(priority: .userInitiated) {
            for attempt in 0... {
                do {
                    let lock = try Device.lock(storage)
                    defer { try? lock.close() }
                    let disk = try Device.lockDisk(storage)
                    defer { try? disk?.close() }
                    return try await work()
                } catch let error as NSError where error.domain == "Carryseed" && error.code == 4 && attempt < 30 {
                    try await Task.sleep(for: .seconds(1))
                }
            }
            throw CancellationError()
        }.value
    }

    private func saveStopped(_ device: Device, name: String, automatic: Bool, agent: Bool, picture: Data?) async throws -> Snapshot {
        let disk = device.disk, all = device.snapshotsFolder, parent = device.snapshot, settings = device.diskSettingsData
        return try await alone(device) {
            try await Snapshot.make(of: disk, in: all, name: name, parent: parent, automatic: automatic, agent: agent, settings: settings, picture: picture)
        }
    }

    /// Goes back to a snapshot: shuts the device down if it runs, saves it as it is now if `keep`
    /// and it has changed, puts the snapshot's disk in place, and starts the device again if it ran.
    /// Answers with the snapshot made of what was there.
    @discardableResult
    func restore(_ device: Device, to snapshot: Snapshot, keep: Bool, agent: Bool = false) async throws -> Snapshot? {
        try ready(device)
        let machine = vm(device)
        if let machine, machine.active, machine.state != "Running" { throw Snapshot.problem("\(device.name) is \(machine.state.lowercased()).", "Try again when it is done.") }
        let ran = machine?.active == true
        device.working = "Going back…"
        changed()
        defer { device.working = nil; changed() }
        var kept: Snapshot?
        let picture = keep && device.snapshotChanged ? await picture(device) : nil
        if ran, let machine {
            await withCheckedContinuation { done in machine.stop { _ in done.resume() } }
        }
        let failure: Error?
        do {
            // (Asked again: it may have been started since it was last looked at.)
            if keep, device.snapshotChanged {
                kept = try await saveStopped(device, name: device.freeSnapshotName("Autosave"), automatic: true, agent: agent, picture: picture)
                device.setSnapshot(kept?.id, changed: false)
            }
            let disk = device.disk
            try await alone(device) { try snapshot.restore(to: disk) }
            for (key, value) in Device.diskSettings(snapshot.settings) { device.set(value, forKey: key) }
            device.setSnapshot(snapshot.id, changed: false)
            device.trimSnapshots(keep: Set([snapshot.id, kept?.id].compactMap { $0 }))
            failure = nil
        } catch { failure = error }
        device.working = nil
        if ran { machine?.start() }
        if let failure { throw failure }
        return kept
    }
}
