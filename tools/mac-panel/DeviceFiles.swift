// SPDX-License-Identifier: GPL-3.0-or-later
//
// The files of a running device's user (docker/devicefiles.py, over the device's own web service):
// what the Files app keeps on the device, each installed app's Documents, and Photos. What the
// Files window shows (FilesWindow.swift), what a drop on a device's window does, and `carryseed files`.

import Foundation

struct FilesError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct DeviceFiles: Sendable {
    struct Place: Decodable, Sendable {
        let place: String
        let name: String
    }

    struct Entry: Decodable, Equatable, Sendable {
        let name: String
        let kind: String
        let size: Int64?
        let modified: Double?
        var isFolder: Bool { kind == "folder" }
    }

    static let files = "files", photos = "photos"
    static let pictures: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "dng", "bmp", "avif", "mov", "mp4", "m4v"]

    static func isPicture(_ file: URL) -> Bool { pictures.contains(file.pathExtension.lowercased()) }

    let base: URL

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 300  // (between bytes; Photos takes its time over a video)
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private func url(_ what: String, _ query: [String: String] = [:]) -> URL {
        var parts = URLComponents(url: base.appendingPathComponent(what), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            // (A plus is a space to the other end, and URLComponents leaves it as it is.)
            parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return parts.url!
    }

    private struct Problem: Decodable { let error: String }

    private static func check(_ response: URLResponse, _ data: Data?) throws {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let said = data.flatMap { try? JSONDecoder().decode(Problem.self, from: $0) }?.error
            throw FilesError(message: said ?? "The device refused (\((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
    }

    private func ask<Answer: Decodable>(_ what: String, _ query: [String: String] = [:]) async throws -> Answer {
        let (data, response) = try await Self.session.data(from: url(what, query))
        try Self.check(response, data)
        return try JSONDecoder().decode(Answer.self, from: data)
    }

    func places() async throws -> [Place] {
        struct Answer: Decodable { let places: [Place] }
        return try await (ask("api/files") as Answer).places
    }

    func list(_ place: String, _ path: String) async throws -> [Entry] {
        struct Answer: Decodable { let entries: [Entry] }
        // Folders first, then as the Finder sorts names: "Scan 2" before "Scan 10".
        return try await (ask("api/files/list", ["place": place, "path": path]) as Answer).entries.sorted {
            $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func post(_ what: String, _ place: String, _ path: String) async throws {
        var request = URLRequest(url: url(what))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["place": place, "path": path])
        let (data, response) = try await Self.session.data(for: request)
        try Self.check(response, data)
    }

    func makeFolder(_ place: String, _ path: String) async throws { try await post("api/files/folder", place, path) }
    func delete(_ place: String, _ path: String) async throws { try await post("api/files/delete", place, path) }

    /// Tells how far a transfer is, from 0 to 1.
    private final class Progress: NSObject, URLSessionTaskDelegate, Sendable {
        let report: @Sendable (Double) -> Void
        init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytes: Int64, totalBytesSent sent: Int64, totalBytesExpectedToSend total: Int64) {
            if total > 0 { report(Double(sent) / Double(total)) }
        }
    }

    /// Copies one file of the Mac's to `path` in a place. Returns the name it got there: where one of
    /// its name is there already, "Name 2.txt".
    func put(_ file: URL, _ place: String, _ path: String, replace: Bool = false, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> String {
        var query = ["place": place, "path": path]
        if replace { query["replace"] = "1" }
        var request = URLRequest(url: url("api/files/put", query))
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await Self.session.upload(for: request, fromFile: file, delegate: Progress(progress))
        try Self.check(response, data)
        struct Answer: Decodable { let name: String }
        return try JSONDecoder().decode(Answer.self, from: data).name
    }

    /// Copies one file of the device's to `file` on the Mac, which must not be there yet.
    func get(_ place: String, _ path: String, to file: URL) async throws {
        let (temporary, response) = try await Self.session.download(from: url("api/files/get", ["place": place, "path": path]))
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Self.check(response, (response as? HTTPURLResponse)?.statusCode == 200 ? nil : try? Data(contentsOf: temporary))
        try FileManager.default.moveItem(at: temporary, to: file)
    }

    /// Copies a file or a folder of the device's, with what it holds, to `file` on the Mac.
    func getAll(_ place: String, _ path: String, folder: Bool, to file: URL) async throws {
        guard folder else { return try await get(place, path, to: file) }
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        for entry in try await list(place, path) {
            try Task.checkCancellation()
            // (A name of the device's is one component of a path here.)
            guard !entry.name.contains("/"), entry.name != "..", entry.name != "." else { continue }
            try await getAll(place, Self.join(path, entry.name), folder: entry.isFolder, to: file.appendingPathComponent(entry.name))
        }
    }

    static func join(_ path: String, _ name: String) -> String { path.isEmpty ? name : path + "/" + name }

    /// "Name 2.txt" where "Name.txt" is taken, as the Finder and Files name a second one.
    static func freeName(_ name: String, taken: (String) -> Bool) -> String {
        guard taken(name) else { return name }
        let whole = name as NSString, ending = whole.pathExtension
        let stem = ending.isEmpty ? name : whole.deletingPathExtension
        for i in 2..<10000 {
            let other = "\(stem) \(i)" + (ending.isEmpty ? "" : "." + ending)
            if !taken(other) { return other }
        }
        return name
    }

    /// What is copied for a drop or a choice of the user's: each file with its path in the place, and
    /// the folders to make, which may be empty. Hidden files and links are left out.
    struct Load: Sendable {
        var files: [(file: URL, path: String)] = []
        var folders: [String] = []
    }

    static func load(_ urls: [URL], into folder: String, taken: Set<String>) -> Load {
        var load = Load(), taken = taken
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true else { continue }
            guard values?.isDirectory == true else {
                load.files.append((url, join(folder, url.lastPathComponent)))  // (the device gives it a free name)
                continue
            }
            let name = freeName(url.lastPathComponent) { taken.contains($0.lowercased()) }
            taken.insert(name.lowercased())
            let top = join(folder, name), depth = url.standardizedFileURL.pathComponents.count
            load.folders.append(top)
            let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey], options: [.skipsHiddenFiles])
            while let inner = walk?.nextObject() as? URL {
                let kind = try? inner.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                let path = join(top, inner.standardizedFileURL.pathComponents.dropFirst(depth).joined(separator: "/"))
                if kind?.isDirectory == true { load.folders.append(path) }
                else if kind?.isRegularFile == true { load.files.append((inner, path)) }
            }
        }
        return load
    }

    /// Copies files and folders of the Mac's into a folder of a place, telling of each and how far it
    /// is. Returns how many files went, and what went wrong with the others.
    func add(_ urls: [URL], to place: String, _ folder: String = "", told: @escaping @Sendable (String, Int, Int, Double) -> Void) async throws -> (added: Int, failed: [String]) {
        if place != Self.photos, !folder.isEmpty { try await makeFolder(place, folder) }  // (or it is there)
        let there = place == Self.photos ? [] : try await list(place, folder).map { $0.name.lowercased() }
        let load = await Task.detached { Self.load(urls, into: folder, taken: Set(there)) }.value
        if place != Self.photos { for made in load.folders { try await makeFolder(place, made) } }
        var failed: [String] = []
        let files = place == Self.photos ? load.files.filter { Self.isPicture($0.file) } : load.files
        for (index, (file, path)) in files.enumerated() {
            try Task.checkCancellation()
            let name = file.lastPathComponent
            told(name, index + 1, files.count, 0)
            do { _ = try await put(file, place, path) { told(name, index + 1, files.count, $0) } }
            catch is CancellationError { throw CancellationError() }
            catch { failed.append("\(name): \(error.localizedDescription)") }
        }
        return (files.count - failed.count, failed)
    }
}
