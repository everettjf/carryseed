// SPDX-License-Identifier: GPL-3.0-or-later
//
// A device's Snapshots window: its snapshots (Snapshots.swift) as the tree they make, from left to
// right, each a card with the screen as it was. The branch the device is on is drawn in the accent
// colour and ends at "Now" where the device has been used since its last snapshot. The bar below is the
// selected one's: Go Back, Rename, New Device and Delete.

import AppKit

@MainActor
final class SnapshotsWindow: NSObject, NSWindowDelegate {
    let device: Device
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let keeper: SnapshotKeeper
    private let store: DeviceStore?
    private let devicesChanged: () -> Void
    private let state: () -> String

    private let summary = NSTextField(labelWithString: "")
    private lazy var save = NSButton(title: "Save Snapshot…", target: self, action: #selector(saveNow))
    private let spinner = NSProgressIndicator()
    private let scroll = NSScrollView()
    private let tree = SnapshotTree()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let chosenName = NSTextField(labelWithString: "")
    private let chosenFacts = NSTextField(labelWithString: "")
    private lazy var goBack = NSButton(title: "Go Back…", target: self, action: #selector(restoreSelected))
    private lazy var rename = NSButton(title: "Rename…", target: self, action: #selector(renameSelected))
    private lazy var copy = NSButton(title: "New Device", target: self, action: #selector(copySelected))
    private lazy var delete = NSButton(title: "Delete…", target: self, action: #selector(deleteSelected))
    private var selected: String?
    private var snapshots = [Snapshot]()
    private var live: NSImage?

    init(device: Device, keeper: SnapshotKeeper, store: DeviceStore?, state: @escaping () -> String, devicesChanged: @escaping () -> Void) {
        self.device = device
        self.keeper = keeper
        self.store = store
        self.state = state
        self.devicesChanged = devicesChanged
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 600, height: 400)
        window.center()
        window.initialFirstResponder = save
        window.setFrameAutosaveName("CarryseedSnapshots")
        build()
    }

    private func build() {
        summary.font = .systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        save.bezelColor = .controlAccentColor
        save.image = NSImage(systemSymbolName: "camera.on.rectangle", accessibilityDescription: nil)
        save.imagePosition = .imageLeading
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [summary, gap, spinner, save])

        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.backgroundColor = .controlBackgroundColor
        scroll.documentView = tree
        tree.choose = { [weak self] id in self?.selected = id; self?.showSelected() }
        tree.open = { [weak self] id in self?.selected = id; self?.showSelected(); self?.restoreSelected() }
        tree.saveNow = { [weak self] in self?.saveNow() }

        hint.stringValue = "A snapshot keeps the whole device as it is: apps, files, settings and tweaks. Save one before you try something, and go back to it whenever you like."
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center
        hint.preferredMaxLayoutWidth = 380

        chosenName.font = .systemFont(ofSize: 13, weight: .semibold)
        chosenFacts.font = .systemFont(ofSize: 11)
        chosenFacts.textColor = .secondaryLabelColor
        for label in [chosenName, chosenFacts] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let words = NSStackView(views: [chosenName, chosenFacts])
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        words.setHuggingPriority(.defaultLow, for: .horizontal)
        copy.toolTip = "Make another device that starts as this snapshot"
        for button in [goBack, rename, copy, delete] { button.setContentHuggingPriority(.required, for: .horizontal) }
        let space = NSView()
        // It takes what the words leave, and gives way to them.
        let none = space.widthAnchor.constraint(equalToConstant: 0)
        none.priority = .init(200)
        none.isActive = true
        let footer = NSStackView(views: [words, space, goBack, rename, copy, delete])
        footer.spacing = 8
        footer.distribution = .fill

        let content = window.contentView!
        let lines = [NSBox(), NSBox()]
        for line in lines { line.boxType = .separator }
        for view in [header, lines[0], scroll, hint, lines[1], footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            lines[0].topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.topAnchor.constraint(equalTo: lines[0].bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            lines[1].topAnchor.constraint(equalTo: scroll.bottomAnchor),
            footer.topAnchor.constraint(equalTo: lines[1].bottomAnchor, constant: 10),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            footer.heightAnchor.constraint(equalToConstant: 34),
            hint.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -28),
        ] + lines.flatMap { [$0.leadingAnchor.constraint(equalTo: content.leadingAnchor), $0.trailingAnchor.constraint(equalTo: content.trailingAnchor)] })
    }

    func show() {
        refresh()
        look()
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { refresh(); look() }

    /// "Now" shows the screen as it is when the window comes to the front.
    private func look() {
        keeper.look(device) { [weak self] image in
            guard let self else { return }
            live = image.map { NSImage(cgImage: $0, size: .zero) }
            refresh()
        }
    }

    func refresh() {
        window.title = "Snapshots of " + device.name
        snapshots = device.snapshots
        if selected == nil || !snapshots.contains(where: { $0.id == selected }) { selected = device.snapshot }
        let on = state()
        let busy = device.working != nil
        summary.stringValue = device.working ?? (snapshots.isEmpty ? "No snapshots yet" : "\(snapshots.count) snapshot\(snapshots.count == 1 ? "" : "s")")
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        save.isEnabled = !busy && device.installed && device.connected && (on == "Running" || on == "Stopped")
        hint.isHidden = !snapshots.isEmpty
        tree.show(snapshots, current: device.snapshot, changed: device.snapshotChanged, now: on, live: on == "Running" ? live : nil,
                  symbol: device.model.cardSymbol, selected: selected)
        showSelected()
    }

    private var chosen: Snapshot? { snapshots.first { $0.id == selected } }

    private func showSelected() {
        tree.selected = selected
        let snapshot = chosen
        chosenName.stringValue = snapshot?.name ?? (snapshots.isEmpty ? "" : "Select a snapshot")
        chosenFacts.stringValue = snapshot.map {
            // What no other clone shares: about what deleting it frees.
            var facts = [$0.created.formatted(date: .abbreviated, time: .shortened),
                         ByteCountFormatter.string(fromByteCount: $0.own, countStyle: .file) + " of its own"]
            if $0.automatic { facts.append("saved by itself") } else if $0.agent { facts.append("saved by an agent") }
            if $0.id == device.snapshot, !device.snapshotChanged { facts.append("the device is here") }
            return facts.joined(separator: " · ")
        } ?? ""
        chosenFacts.toolTip = chosenFacts.stringValue
        let on = state(), free = snapshot != nil && device.working == nil
        goBack.isEnabled = free && (on == "Running" || on == "Stopped") && !(snapshot?.id == device.snapshot && !device.snapshotChanged)
        rename.isEnabled = free
        delete.isEnabled = free
        copy.isEnabled = free && store != nil
        for button in [goBack, rename, copy, delete] { button.isHidden = snapshot == nil }
    }

    // MARK: Actions

    private func ask(_ title: String, _ detail: String, name: String, _ verb: String, then: @escaping (String) -> Void) {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        field.setAccessibilityLabel("Name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let given = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            then(given.isEmpty ? name : given)
        }
    }

    private func failed(_ error: Error) {
        refresh()
        // (The sheet that asked may still be on its way out.)
        DispatchQueue.main.async { [self] in NSAlert(error: error).beginSheetModal(for: window) }
    }

    @objc func saveNow() {
        ask("Save a snapshot of \(device.name)",
            state() == "Running" ? "It goes on running: this takes a moment." : "", name: device.freeSnapshotName(), "Save") { [self] name in
            Task {
                do {
                    selected = try await keeper.save(device, name: name).id
                    refresh()
                } catch { failed(error) }
            }
        }
    }

    @objc private func restoreSelected() {
        guard let snapshot = chosen, goBack.isEnabled, window.attachedSheet == nil else { return }
        let changed = device.snapshotChanged
        let alert = NSAlert()
        alert.messageText = "Go back to “\(snapshot.name)”?"
        alert.informativeText = "\(device.name) will be as it was on \(snapshot.created.formatted(date: .abbreviated, time: .shortened)): its apps, files, settings and tweaks."
            + (changed ? " Save it as it is now first, and you can come back to that too." : "")
            + (state() == "Running" ? "\n\n\(device.model.os) restarts." : "")
        if changed {
            alert.addButton(withTitle: "Save and Go Back")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Go Back Without Saving").hasDestructiveAction = true
        } else {
            alert.addButton(withTitle: "Go Back")
            alert.addButton(withTitle: "Cancel")
        }
        alert.beginSheetModal(for: window) { [self] response in
            guard response != .alertSecondButtonReturn, response != .cancel else { return }
            Task {
                do {
                    try await keeper.restore(device, to: snapshot, keep: response == .alertFirstButtonReturn)
                    refresh()
                } catch { failed(error) }
            }
        }
    }

    @objc private func renameSelected() {
        guard let snapshot = chosen else { return }
        ask("Rename “\(snapshot.name)”", "", name: snapshot.name, "Rename") { [self] name in
            do { try device.rename(snapshot, to: name) } catch { return failed(error) }
            refresh()
        }
    }

    @objc private func copySelected() {
        guard let snapshot = chosen, let store else { return }
        do {
            _ = try store.duplicate(device, snapshot: snapshot)
            devicesChanged()
        } catch { failed(error) }
    }

    @objc private func deleteSelected() {
        guard let snapshot = chosen, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(snapshot.name)”?"
        alert.informativeText = "The device can no longer go back to it. The other snapshots and the device itself stay as they are. This cannot be undone."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [self] response in
            guard response == .alertSecondButtonReturn, device.working == nil else { return }
            do { try device.delete(snapshot) } catch { return failed(error) }
            selected = snapshot.parent
            refresh()
        }
    }
}

/// The tree itself: its cards, laid out from left to right, and the lines between them.
@MainActor
private final class SnapshotTree: NSView {
    var choose: (String) -> Void = { _ in }
    var open: (String) -> Void = { _ in }
    var saveNow: () -> Void = {}
    var selected: String? { didSet { for (id, card) in cards { card.selected = id == selected } } }

    private static let nowID = "now"
    private static let gap = NSSize(width: 44, height: 20), margin: CGFloat = 28
    private var cards = [String: SnapshotCard]()
    private var lines = [(from: String, to: String, live: Bool)]()
    private var places = [String: (column: Int, row: Int)]()
    private var pictures = [String: NSImage]()
    private var shown = ""
    private var height: CGFloat = 0, middle: CGFloat = 0  // a card's, and its picture's middle

    override var isFlipped: Bool { true }

    func show(_ snapshots: [Snapshot], current: String?, changed: Bool, now: String, live: NSImage?, symbol: String, selected: String?) {
        // Drawn again only for a change, so that a refresh takes neither the scroll place nor the focus.
        let key = snapshots.map { "\($0.id)\($0.name)\($0.parent ?? "")" }.joined() + "\(current ?? "")\(changed)\(now)\(live.map { "\(ObjectIdentifier($0))" } ?? "")"
        guard key != shown else { return }
        shown = key
        let ids = Set(snapshots.map(\.id))
        pictures = pictures.filter { ids.contains($0.key) }
        for card in cards.values { card.removeFromSuperview() }
        cards = [:]; lines = []; places = [:]

        var children = [String?: [String]]()
        let parents = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0.parent.flatMap { ids.contains($0) ? $0 : nil }) })
        for snapshot in snapshots { children[parents[snapshot.id] ?? nil, default: []].append(snapshot.id) }
        let from = current.flatMap { ids.contains($0) ? $0 : nil }
        if changed || from == nil { children[from, default: []].append(Self.nowID) }
        // The branch the device is on.
        var branch = Set([Self.nowID]), at = from
        while let id = at, branch.insert(id).inserted { at = parents[id] ?? nil }
        // A card's first child is beside it, the others below that one's own branch.
        var row = 0
        func place(_ id: String, _ column: Int) {
            guard places[id] == nil else { return }
            places[id] = (column, row)
            for (index, child) in (children[id] ?? []).enumerated() {
                if index > 0 { row += 1 }
                place(child, column + 1)
                lines.append((id, child, branch.contains(child)))
            }
        }
        for (index, root) in (children[nil] ?? []).enumerated() {
            if index > 0 { row += 1 }
            place(root, 0)
        }

        for snapshot in snapshots where pictures[snapshot.id] == nil { pictures[snapshot.id] = NSImage(contentsOf: snapshot.picture) }
        let shapes = (Array(pictures.values) + [live].compactMap { $0 }).map { $0.size.height / max(1, $0.size.width) }
        let tall = min(146, max(96, 18 + (SnapshotCard.width - 18) * (shapes.max() ?? 0.8)).rounded())
        height = tall + 44
        middle = 4 + tall / 2
        for snapshot in snapshots {
            let here = snapshot.id == from && !changed
            let card = SnapshotCard(name: snapshot.name, detail: Self.when(snapshot.created), picture: pictures[snapshot.id], symbol: symbol,
                                    badge: here ? "Now" : nil, dashed: false, pictureHeight: tall)
            card.chosen = { [weak self] in self?.choose(snapshot.id) }
            card.opened = { [weak self] in self?.open(snapshot.id) }
            cards[snapshot.id] = card
        }
        if places[Self.nowID] != nil {
            let card = SnapshotCard(name: "Now", detail: now == "Running" ? "Running, not saved" : now == "Stopped" ? "Not saved" : now,
                                    picture: live, symbol: symbol, badge: nil, dashed: true, pictureHeight: tall)
            card.chosen = {}
            card.opened = { [weak self] in self?.saveNow() }
            cards[Self.nowID] = card
        }
        // In reading order, which is the keyboard's and VoiceOver's too.
        for (_, card) in cards.sorted(by: { a, b in let p = places[a.key]!, q = places[b.key]!; return (p.row, p.column) < (q.row, q.column) }) { addSubview(card) }
        self.selected = selected
        for (id, place) in places {
            cards[id]?.setFrameOrigin(NSPoint(x: Self.margin + CGFloat(place.column) * (SnapshotCard.width + Self.gap.width),
                                              y: Self.margin + CGFloat(place.row) * (height + Self.gap.height)))
        }
        let columns = CGFloat((places.values.map(\.column).max() ?? 0) + 1), rows = CGFloat(row + 1)
        setFrameSize(NSSize(width: 2 * Self.margin + columns * SnapshotCard.width + (columns - 1) * Self.gap.width,
                            height: 2 * Self.margin + rows * height + (rows - 1) * Self.gap.height))
        needsDisplay = true
        if let here = cards[Self.nowID] ?? from.flatMap({ cards[$0] }) { scrollToVisible(here.frame.insetBy(dx: -Self.margin, dy: -Self.margin)) }
    }

    private static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "Today, " + date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    override func draw(_ dirtyRect: NSRect) {
        // (The device's own branch last, over the others.)
        for line in lines.sorted(by: { !$0.live && $1.live }) {
            guard let from = cards[line.from]?.frame, let to = cards[line.to]?.frame else { continue }
            let a = NSPoint(x: from.maxX, y: from.minY + middle), b = NSPoint(x: to.minX, y: to.minY + middle)
            let path = NSBezierPath()
            path.lineWidth = 2
            path.move(to: a)
            if a.y == b.y { path.line(to: b) } else {
                let x = (a.x + b.x) / 2, r: CGFloat = 10
                path.line(to: NSPoint(x: x - r, y: a.y))
                path.curve(to: NSPoint(x: x, y: a.y + r), controlPoint1: NSPoint(x: x, y: a.y), controlPoint2: NSPoint(x: x, y: a.y))
                path.line(to: NSPoint(x: x, y: b.y - r))
                path.curve(to: NSPoint(x: x + r, y: b.y), controlPoint1: NSPoint(x: x, y: b.y), controlPoint2: NSPoint(x: x, y: b.y))
                path.line(to: b)
            }
            (line.live ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setStroke()
            path.stroke()
        }
    }
}

@MainActor
private final class SnapshotCard: NSView {
    static let width: CGFloat = 132
    /// As high as the pictures of this device need.
    private let pictureHeight: CGFloat
    var chosen: () -> Void = {}
    var opened: () -> Void = {}
    var selected = false { didSet { needsDisplay = true; setAccessibilityValue(selected ? "Selected" : nil) } }
    private let picture: NSImage?
    private let symbol: NSImage?
    private let badge: String?
    private let dashed: Bool

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { NSRect(x: 0, y: 0, width: bounds.width, height: pictureHeight + 8) }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 10, yRadius: 10).fill() }

    init(name: String, detail: String, picture: NSImage?, symbol: String, badge: String?, dashed: Bool, pictureHeight: CGFloat) {
        self.pictureHeight = pictureHeight
        self.picture = picture
        self.symbol = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .ultraLight).applying(.init(hierarchicalColor: .secondaryLabelColor)))
        self.badge = badge
        self.dashed = dashed
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: pictureHeight + 44))
        for (text, y, font, color) in [(name, pictureHeight + 11, NSFont.systemFont(ofSize: 12, weight: .medium), NSColor.labelColor),
                                       (detail, pictureHeight + 27, NSFont.systemFont(ofSize: 10.5), NSColor.secondaryLabelColor)] {
            let label = NSTextField(labelWithString: text)
            label.font = font
            label.textColor = color
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.frame = NSRect(x: 0, y: y, width: Self.width, height: 16)
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        toolTip = name
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name + ", " + detail + (badge == nil ? "" : ", the device is here"))
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: 1, y: 5, width: bounds.width - 2, height: pictureHeight - 2)
        let frame = NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10)
        NSColor.windowBackgroundColor.setFill()
        frame.fill()
        if selected {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            frame.fill()
        }
        if let picture, picture.size.width > 0, picture.size.height > 0 {
            let room = box.insetBy(dx: 8, dy: 8)
            let scale = min(room.width / picture.size.width, room.height / picture.size.height)
            let size = NSSize(width: picture.size.width * scale, height: picture.size.height * scale)
            let place = NSRect(x: room.midX - size.width / 2, y: room.midY - size.height / 2, width: size.width, height: size.height)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: place, xRadius: 7, yRadius: 7).addClip()
            NSGraphicsContext.current?.imageInterpolation = .high
            picture.draw(in: place, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        } else if let symbol {
            symbol.draw(in: NSRect(x: box.midX - symbol.size.width / 2, y: box.midY - symbol.size.height / 2, width: symbol.size.width, height: symbol.size.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        frame.lineWidth = selected ? 2 : 1
        if dashed { frame.setLineDash([5, 4], count: 2, phase: 0) }
        (selected || dashed ? NSColor.controlAccentColor : .separatorColor).setStroke()
        frame.stroke()
        if let badge {
            let words: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white]
            let size = badge.size(withAttributes: words)
            let pill = NSRect(x: box.maxX - size.width - 18, y: box.minY + 6, width: size.width + 12, height: size.height + 4)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
            badge.draw(at: NSPoint(x: pill.minX + 6, y: pill.minY + 2), withAttributes: words)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { opened() } else { chosen() }
    }
    // Moved to with the keyboard, it is the selected one; a window that opens on it leaves the selection.
    override func becomeFirstResponder() -> Bool {
        if NSApp.currentEvent?.type == .keyDown { chosen() }
        return true
    }
    override func keyDown(with event: NSEvent) {
        if ["\r", " "].contains(event.charactersIgnoringModifiers) { opened() } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        if dashed { opened() } else { chosen() }
        return true
    }
}
