// SPDX-License-Identifier: GPL-3.0-or-later
//
// A running device's Files window (Device > Files…): the places of DeviceFiles.swift as the Finder's
// list shows folders. Files are dragged in and out, or go with the buttons below; a double-click
// opens a copy on the Mac. It looks again every few seconds, so what an app writes comes up.

import AppKit
import UniformTypeIdentifiers

@MainActor
final class FilesWindow: NSObject, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuItemValidation {
    /// A row: a place, or a file or folder in one.
    final class Row: NSObject {
        let place: String, path: String, name: String
        weak var parent: Row?
        var entry: DeviceFiles.Entry?
        var children: [Row]?
        init(place: String, path: String, name: String, parent: Row?, entry: DeviceFiles.Entry?) {
            self.place = place; self.path = path; self.name = name; self.parent = parent; self.entry = entry
        }
        var isPlace: Bool { entry == nil }
        var isFolder: Bool { entry?.isFolder ?? true }
    }

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let deviceName: () -> String
    private let system: String
    private let files: () -> DeviceFiles?

    private let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private lazy var addButton = NSButton(title: "Add Files…", target: self, action: #selector(add(_:)))
    private lazy var saveButton = NSButton(title: "Save to Mac…", target: self, action: #selector(save(_:)))
    private lazy var deleteButton = NSButton(title: "Delete…", target: self, action: #selector(remove(_:)))
    private lazy var cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))

    private var places: [Row] = []
    private var watch: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var problem: String?
    private var said: String?  // of the last transfer
    fileprivate nonisolated static let promises: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(system: String, deviceName: @escaping () -> String, files: @escaping () -> DeviceFiles?) {
        self.system = system
        self.deviceName = deviceName
        self.files = files
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 520, height: 300)
        window.center()
        window.setFrameAutosaveName("CarryseedFiles")
        build()
    }

    private func build() {
        for (id, title, width) in [("name", "Name", 340.0), ("modified", "Date Modified", 160.0), ("size", "Size", 80.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = id == "name" ? 160 : 60
            column.resizingMask = id == "name" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            if id == "size" { column.headerCell.alignment = .right }
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.rowHeight = 22
        outline.autosaveTableColumns = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(open(_:))
        outline.registerForDraggedTypes([.fileURL])
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask([], forLocal: true)
        outline.setAccessibilityLabel("Files")
        let menu = NSMenu()
        for (title, action) in [("Open a Copy", #selector(open(_:))), ("Save to Mac…", #selector(save(_:))), ("Add Files…", #selector(add(_:))),
                                ("New Folder…", #selector(newFolder(_:))), ("Delete…", #selector(remove(_:)))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        outline.menu = menu
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        hint.font = .systemFont(ofSize: 13)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center
        hint.preferredMaxLayoutWidth = 380
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.controlSize = .small
        bar.widthAnchor.constraint(equalToConstant: 110).isActive = true
        cancelButton.controlSize = .small
        let footer = NSStackView(views: [status, bar, cancelButton, addButton, saveButton, deleteButton])
        footer.spacing = 8
        footer.distribution = .fill
        for button in [cancelButton, addButton, saveButton, deleteButton] { button.setContentHuggingPriority(.required, for: .horizontal) }

        let content = window.contentView!, line = NSBox()
        line.boxType = .separator
        for view in [scroll, hint, line, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 10),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            footer.heightAnchor.constraint(equalToConstant: 28),
            hint.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    // MARK: Showing

    func show() {
        window.title = "Files on " + deviceName()
        window.makeKeyAndOrderFront(nil)
        update()
        guard watch == nil else { return }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                await self?.look()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        watch?.cancel()
        watch = nil
    }

    /// Reads the places, and the folders that are open, again.
    private func look() async {
        guard let files = files() else {
            places = []
            problem = nil
            outline.reloadData()
            return update()
        }
        do {
            let found = try await files.places()
            let old = Dictionary(places.map { ($0.place, $0) }, uniquingKeysWith: { a, _ in a })
            let new = found.map { old[$0.place] ?? Row(place: $0.place, path: "", name: $0.name, parent: nil, entry: nil) }
            let first = places.isEmpty
            if new != places {
                places = new
                outline.reloadData()
            }
            problem = nil
            if first, let top = places.first, top.place == DeviceFiles.files { outline.expandItem(top) }
            for place in places { await look(place, files) }
        } catch {
            problem = error.localizedDescription
        }
        update()
    }

    private func look(_ row: Row, _ files: DeviceFiles) async {
        guard row.isFolder, outline.isItemExpanded(row), let entries = try? await files.list(row.place, row.path) else { return }
        show(entries, in: row)
        for child in row.children ?? [] where child.isFolder { await look(child, files) }
    }

    private func show(_ entries: [DeviceFiles.Entry], in row: Row) {
        guard row.children == nil || row.children!.map({ $0.entry! }) != entries else { return }
        let old = Dictionary((row.children ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let selected = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? Row }
        row.children = entries.map { entry in
            if let same = old[entry.name], same.isFolder == entry.isFolder { same.entry = entry; return same }
            return Row(place: row.place, path: DeviceFiles.join(row.path, entry.name), name: entry.name, parent: row, entry: entry)
        }
        outline.reloadItem(row, reloadChildren: true)
        outline.selectRowIndexes(IndexSet(selected.map { outline.row(forItem: $0) }.filter { $0 >= 0 }), byExtendingSelection: false)
    }

    private func update() {
        let on = files() != nil
        hint.stringValue = !on ? "\(deviceName()) is not running. Start it to see its files."
            : problem ?? (places.isEmpty && watch != nil ? "Looking…" : "")
        hint.isHidden = !places.isEmpty
        let rows = selection
        addButton.isEnabled = on && work == nil && target != nil
        saveButton.isEnabled = on && work == nil && !rows.isEmpty
        deleteButton.isEnabled = on && work == nil && !rows.isEmpty && rows.allSatisfy { !$0.isPlace && $0.place != DeviceFiles.photos }
        bar.isHidden = work == nil
        cancelButton.isHidden = work == nil
        if work == nil { status.stringValue = said ?? (places.isEmpty ? "" : "Drag files here, or from here to your Mac.") }
        status.toolTip = status.stringValue
    }

    /// The rows an action is for: the selected ones, or the one a menu was opened on. A row in a
    /// folder that is selected too goes with it.
    private var selection: [Row] {
        var rows = outline.selectedRowIndexes
        if outline.clickedRow >= 0, !rows.contains(outline.clickedRow) { rows = IndexSet(integer: outline.clickedRow) }
        let all = rows.compactMap { outline.item(atRow: $0) as? Row }
        return all.filter { row in
            var up = row.parent
            while let above = up {
                if all.contains(where: { $0 === above }) { return false }
                up = above.parent
            }
            return true
        }
    }

    /// Where files are added: the selected folder, or the one the selected file is in.
    private var target: Row? {
        guard let row = selection.first else { return places.first }
        return row.isFolder ? row : row.parent
    }

    // MARK: The list

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let row = item as? Row else { return places.count }
        return row.children?.count ?? 0
    }
    func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Row)?.children?[index] ?? places[index]
    }
    func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Row)?.isFolder ?? false }
    func outlineViewSelectionDidChange(_ notification: Notification) { update() }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let row = notification.userInfo?["NSObject"] as? Row, let files = files() else { return }
        Task { await look(row, files) }
    }

    func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? Row, let column else { return nil }
        let id = column.identifier
        let cell = view.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            var left = cell.leadingAnchor
            if id.rawValue == "name" {
                let icon = NSImageView()
                icon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(icon)
                cell.imageView = icon
                NSLayoutConstraint.activate([icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                                             icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16)])
                left = icon.trailingAnchor
            } else {
                text.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                text.textColor = .secondaryLabelColor
                if id.rawValue == "size" { text.alignment = .right }
            }
            NSLayoutConstraint.activate([text.leadingAnchor.constraint(equalTo: left, constant: 4), text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                         text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }()
        switch id.rawValue {
        case "modified": cell.textField?.stringValue = row.entry?.modified.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) } ?? ""
        case "size": cell.textField?.stringValue = row.entry?.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
        default:
            cell.textField?.stringValue = row.name
            cell.imageView?.image = icon(row)
        }
        return cell
    }

    private func icon(_ row: Row) -> NSImage? {
        if row.isPlace {
            let symbol = row.place == DeviceFiles.files ? "folder.fill" : row.place == DeviceFiles.photos ? "photo.on.rectangle" : "app.dashed"
            return NSImage(systemSymbolName: symbol, accessibilityDescription: row.name)
        }
        if row.isFolder { return NSWorkspace.shared.icon(for: .folder) }
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: (row.name as NSString).pathExtension) ?? .data)
    }

    // MARK: Dragging

    func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let row = item as? Row, !row.isPlace else { return nil }
        let type = row.isFolder ? UTType.folder : UTType(filenameExtension: (row.name as NSString).pathExtension) ?? .data
        let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        promise.userInfo = Promise(files: files(), place: row.place, path: row.path, name: row.name, folder: row.isFolder)
        return promise
    }

    private func dropped(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    func outlineView(_ view: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard work == nil, files() != nil, let row = item as? Row ?? places.first, let folder = row.isFolder ? row : row.parent else { return [] }
        let urls = dropped(info)
        guard !urls.isEmpty, folder.place != DeviceFiles.photos || urls.contains(where: DeviceFiles.isPicture) else { return [] }
        view.setDropItem(folder, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ view: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let folder = item as? Row else { return false }
        let urls = dropped(info)
        guard !urls.isEmpty else { return false }
        add(urls, to: folder)
        return true
    }

    // MARK: Actions

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard files() != nil, work == nil else { return false }
        let rows = selection
        switch item.action {
        case #selector(open(_:)): return rows.count == 1 && !rows[0].isFolder
        case #selector(save(_:)): return !rows.isEmpty
        case #selector(remove(_:)): return !rows.isEmpty && rows.allSatisfy { !$0.isPlace && $0.place != DeviceFiles.photos }
        case #selector(newFolder(_:)): return target.map { $0.place != DeviceFiles.photos } ?? false
        default: return target != nil
        }
    }

    /// Runs one transfer; its name and how far it is show at the bottom.
    private func run(_ what: @escaping (DeviceFiles, @escaping @Sendable (String, Int, Int, Double) -> Void) async throws -> String?) {
        guard work == nil, let files = files() else { return }
        said = nil
        bar.doubleValue = 0
        work = Task {
            do {
                said = try await what(files) { name, index, count, done in
                    Task { @MainActor in
                        guard self.work != nil else { return }
                        self.status.stringValue = count > 1 ? "\(name) (\(index) of \(count))" : name
                        self.bar.doubleValue = (Double(index - 1) + done) / Double(max(count, 1))
                    }
                }
            } catch {
                said = Task.isCancelled ? "Cancelled" : error.localizedDescription
            }
            work = nil
            await look()
        }
        update()
    }

    @objc private func cancel(_ sender: Any?) { work?.cancel() }

    private func add(_ urls: [URL], to folder: Row) {
        outline.expandItem(folder)
        let system = system
        run { files, told in
            let (added, failed) = try await files.add(urls, to: folder.place, folder.path, told: told)
            if let first = failed.first { return "Not added: " + first + (failed.count > 1 ? " and \(failed.count - 1) more" : "") }
            if folder.place == DeviceFiles.photos && added == 0 { return "Photos takes pictures and videos." }
            return "Added \(added) file\(added == 1 ? "" : "s") to \(folder.isPlace && folder.place == DeviceFiles.files ? "Files in \(system)" : folder.name)"
        }
    }

    @objc private func add(_ sender: Any?) {
        guard let folder = target else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = folder.place != DeviceFiles.photos
        if folder.place == DeviceFiles.photos { panel.allowedContentTypes = [.image, .movie] }
        panel.prompt = "Add"
        panel.message = "Choose files to copy to \(folder.name) on \(deviceName())"
        panel.beginSheetModal(for: window) { [weak self] answer in
            if answer == .OK { self?.add(panel.urls, to: folder) }
        }
    }

    @objc private func save(_ sender: Any?) {
        let rows = selection
        guard !rows.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save"
        panel.message = rows.count == 1 ? "Choose where to save \u{201C}\(rows[0].name)\u{201D}" : "Choose where to save \(rows.count) items"
        panel.beginSheetModal(for: window) { [weak self] answer in
            if answer == .OK, let folder = panel.url { self?.save(rows, in: folder) }
        }
    }

    private func save(_ rows: [Row], in folder: URL) {
        run { files, told in
            for (index, row) in rows.enumerated() {
                told(row.name, index + 1, rows.count, 0)
                let name = DeviceFiles.freeName(row.name.replacingOccurrences(of: "/", with: ":")) { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
                try await files.getAll(row.place, row.path, folder: row.isFolder, to: folder.appendingPathComponent(name))
            }
            return "Saved \(rows.count) item\(rows.count == 1 ? "" : "s") in \(folder.lastPathComponent)"
        }
    }

    @objc private func open(_ sender: Any?) {
        guard let row = selection.first else { return }
        if row.isFolder {
            if outline.isItemExpanded(row) { outline.collapseItem(row) } else { outline.expandItem(row) }
            return
        }
        run { files, told in
            told(row.name, 1, 1, 0)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("carryseed-files-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(row.name)
            try await files.get(row.place, row.path, to: copy)
            // What a device's app wrote is not the Mac's to run: the Mac treats it as downloaded.
            var values = URLResourceValues(), marked = copy
            values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Carryseed", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
            try? marked.setResourceValues(values)
            guard NSWorkspace.shared.open(copy) else { throw FilesError(message: "No app on this Mac opens \(row.name).") }
            return "Opened a copy of \(row.name)"
        }
    }

    @objc private func newFolder(_ sender: Any?) {
        guard let parent = target, window.attachedSheet == nil else { return }
        let alert = NSAlert(), field = NSTextField(string: "New Folder")
        alert.messageText = "New folder in \(parent.name)"
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        field.setAccessibilityLabel("Name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard answer == .alertFirstButtonReturn, !name.isEmpty, !name.contains("/") else { return }
            self?.outline.expandItem(parent)
            self?.run { files, _ in
                try await files.makeFolder(parent.place, DeviceFiles.join(parent.path, name))
                return nil
            }
        }
    }

    @objc private func remove(_ sender: Any?) {
        let rows = selection
        guard !rows.isEmpty, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = rows.count == 1 ? "Delete \u{201C}\(rows[0].name)\u{201D}?" : "Delete \(rows.count) items?"
        alert.informativeText = "It is deleted from \(deviceName()) at once. You cannot undo this."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn else { return }
            self?.run { files, _ in
                for row in rows { try await files.delete(row.place, row.path) }
                return "Deleted \(rows.count == 1 ? rows[0].name : "\(rows.count) items")"
            }
        }
    }
}

/// What a row dragged to the Finder stands for.
private struct Promise: Sendable {
    let files: DeviceFiles?
    let place: String, path: String, name: String
    let folder: Bool
}

extension FilesWindow: NSFilePromiseProviderDelegate {
    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String {
        (provider.userInfo as? Promise)?.name.replacingOccurrences(of: "/", with: ":") ?? "File"
    }

    nonisolated func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.promises }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler done: @escaping (Error?) -> Void) {
        guard let promise = provider.userInfo as? Promise, let files = promise.files else { return done(FilesError(message: "The device is not running.")) }
        nonisolated(unsafe) let done = done
        Task {
            do { try await files.getAll(promise.place, promise.path, folder: promise.folder, to: url); done(nil) } catch { done(error) }
        }
    }
}
