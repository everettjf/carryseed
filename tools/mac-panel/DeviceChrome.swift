// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// Keep the panel at the same screen coordinates while its frame opens around it.
/// Only the backing layer and the controls animate, never the guest or its hit area.
final class DeviceChrome: NSView {
    static let rim: CGFloat = 8
    static let header: CGFloat = 38
    private static let bar = CGSize(width: 56, height: 6)
    static let extra = CGSize(width: 2 * rim, height: header + rim)
    private let panel: NSView
    private let shell = CALayer()
    /// Behind the controls in full screen, where they lie over the picture.
    private let strip = NSView()
    private let title = NSTextField(labelWithString: "")
    private let actions = NSStackView()
    private let controlsMenu: NSMenu
    private var lights: [NSButton] = []
    private var area: NSTrackingArea?
    private var shown = false
    private var dismiss: DispatchWorkItem?
    private var menuOpen = false
    /// The pointer is over the window: a bar above the picture shows where the controls are.
    private var pointed = false
    private let grabber = CALayer()
    private var whole: NSTrackingArea?
    /// Before the picture comes the controls stay, and a little longer with it: whoever starts
    /// a device sees once where they are.
    var waiting = true {
        didSet {
            guard waiting != oldValue else { return }
            if waiting { reveal() } else { scheduleDismiss(after: 3) }
        }
    }
    /// View > Always Show Device Controls, of every window.
    static let alwaysKey = "AlwaysShowDeviceControls"
    static var always: Bool { UserDefaults.standard.bool(forKey: alwaysKey) }
    func alwaysChanged() {
        let full = window?.styleMask.contains(.fullScreen) == true
        if Self.always && !full { reveal() } else { scheduleDismiss(after: 1) }
    }
    var shape: CGSize { didSet { needsLayout = true } }
    /// The device's name: which of several windows this is. Its end gives way where it is long.
    var name: String { didSet { showName() } }

    init(window: NSWindow, panel: NSView, name: String, shape: CGSize, primary: [NSToolbarItem], menu: NSMenu) {
        self.panel = panel
        self.shape = shape
        self.name = name
        self.controlsMenu = menu
        super.init(frame: window.contentView?.bounds ?? .zero)
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = self
        wantsLayer = true
        shell.backgroundColor = NSColor(white: 0.08, alpha: 1).cgColor
        shell.cornerCurve = .continuous
        shell.borderWidth = 0.5
        shell.borderColor = NSColor(white: 1, alpha: 0.17).cgColor
        shell.opacity = 0
        layer?.addSublayer(shell)
        grabber.backgroundColor = NSColor(white: 1, alpha: 0.75).cgColor
        grabber.borderColor = NSColor(white: 0, alpha: 0.45).cgColor
        grabber.borderWidth = 0.5
        grabber.cornerRadius = Self.bar.height / 2
        grabber.opacity = 0
        layer?.addSublayer(grabber)
        panel.layer?.masksToBounds = true
        panel.layer?.cornerCurve = .continuous
        addSubview(panel)
        lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        strip.wantsLayer = true
        strip.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.85).cgColor
        strip.isHidden = true
        addSubview(strip)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingTail
        title.allowsDefaultTighteningForTruncation = true
        showName()
        addSubview(title)
        actions.appearance = NSAppearance(named: .darkAqua)
        actions.spacing = 0
        for item in primary {
            addButton(item.image, item.label, item.target, item.action, tag: item.tag)
        }
        addButton(NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil),
                  "More Device Controls", self, #selector(showMenu(_:)))
        addSubview(actions)
        for control in lights + [strip, title, actions] { control.alphaValue = 0 }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(fullScreenChanged), name: name, object: window)
        }
        reveal()
    }

    required init?(coder: NSCoder) { nil }

    /// Whether the item is one of this window's own menu, not of the menu bar.
    func owns(_ item: NSMenuItem) -> Bool { item.menu === controlsMenu }

    private func showName() {
        title.stringValue = name
        title.toolTip = name
    }

    private func addButton(_ image: NSImage?, _ label: String, _ target: AnyObject?, _ action: Selector?, tag: Int = 0) {
        let button = NSButton(image: image ?? NSImage(), target: target, action: action)
        button.tag = tag
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        button.contentTintColor = .white
        button.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        actions.addArrangedSubview(button)
    }

    @objc private func showMenu(_ sender: NSButton) {
        window?.makeKey()
        reveal()
        menuOpen = true
        controlsMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: sender)
        menuOpen = false
        scheduleDismiss()
    }

    override func layout() {
        super.layout()
        let full = window?.styleMask.contains(.fullScreen) == true
        // Nothing shows through beside the picture in full screen.
        window?.backgroundColor = full ? .black : .clear
        strip.isHidden = !full
        strip.frame = CGRect(x: 0, y: bounds.maxY - Self.header, width: bounds.width, height: Self.header)
        let available = full ? bounds : bounds.insetBy(dx: Self.rim, dy: Self.rim)
        let height = max(0, available.height - (full ? 0 : Self.header - Self.rim))
        let scale = min(available.width / shape.width, height / shape.height)
        let size = CGSize(width: shape.width * scale, height: shape.height * scale)
        panel.frame = CGRect(x: bounds.midX - size.width / 2, y: available.minY + (height - size.height) / 2,
                             width: size.width, height: size.height)
        // In line with the window buttons; in full screen those are in a window of the system's.
        let buttons = lights.filter { $0.window === window }.map { convert($0.bounds, from: $0) }
        let middle = buttons.first?.midY ?? bounds.maxY - Self.header / 2
        actions.frame = CGRect(x: bounds.maxX - actions.fittingSize.width - 6,
                               y: middle - 14, width: actions.fittingSize.width, height: 28)
        let left = (buttons.map(\.maxX).max() ?? 6) + 8
        let line = title.fittingSize.height
        title.frame = CGRect(x: left, y: middle - line / 2,
                             width: max(0, actions.frame.minX - 4 - left), height: line)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grabber.frame = CGRect(x: panel.frame.midX - Self.bar.width / 2, y: panel.frame.maxY + 5,
                               width: Self.bar.width, height: Self.bar.height)
        shell.frame = shown ? bounds : panel.frame
        shell.cornerRadius = shown ? 20 : panel.layer?.cornerRadius ?? 0
        CATransaction.commit()
        // AppKit does not always ask for new areas when the window turns: the old ones would
        // leave the top edge of a turned window dead.
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: hotZone, options: [.activeAlways, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        self.area = area
        if let whole { removeTrackingArea(whole) }
        let whole = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited],
                                   owner: self, userInfo: nil)
        addTrackingArea(whole)
        self.whole = whole
        // A window that turned or shrank away from under the pointer: the areas that would have
        // said so are gone. Controls that are about to close anyway keep their time.
        guard let window else { return }
        let pointer = window.mouseLocationOutsideOfEventStream
        if pointed, !bounds.contains(pointer) { point(false) }
        if shown, dismiss == nil, !hotZone.contains(pointer) { scheduleDismiss() }
    }

    // The controls that always show do so in a window only: in full screen they close as the
    // others do, and they are back with the window.
    @objc private func fullScreenChanged() {
        showGrabber()
        alwaysChanged()
    }

    private var hotZone: CGRect {
        CGRect(x: 0, y: bounds.maxY - Self.header - 24, width: bounds.width, height: Self.header + 24)
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === whole { point(true) } else { reveal() }
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === whole { point(false) } else { scheduleDismiss() }
    }

    private func point(_ inside: Bool) {
        pointed = inside
        showGrabber()
    }

    // Not in full screen: the top edge is where the Mac has its own menu bar there.
    private func showGrabber() {
        let full = window?.styleMask.contains(.fullScreen) == true
        CATransaction.begin()
        CATransaction.setDisableActions(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationDuration(0.2)
        grabber.opacity = pointed && !shown && !full ? 1 : 0
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        reveal()
        window?.performDrag(with: event)
        scheduleDismiss()
    }

    private func reveal() {
        dismiss?.cancel()
        dismiss = nil
        setShown(true)
    }

    // A moment later, so that the pointer may slip off the controls on its way to one.
    private func scheduleDismiss(after delay: TimeInterval = 0.5) {
        dismiss?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.dismiss = nil
            guard let self, let window, !menuOpen, !waiting,
                  !Self.always || window.styleMask.contains(.fullScreen), !NSWorkspace.shared.isVoiceOverEnabled,
                  !hotZone.contains(window.mouseLocationOutsideOfEventStream),
                  (window.firstResponder as? NSView)?.isDescendant(of: actions) != true else { return }
            setShown(false)
        }
        dismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc private func accessibilityChanged() {
        if NSWorkspace.shared.isVoiceOverEnabled { reveal() } else { scheduleDismiss() }
    }

    private func setShown(_ visible: Bool) {
        guard visible != shown else { return }
        shown = visible
        showGrabber()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(reduce)
        CATransaction.setAnimationDuration(0.26)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.18, 0.8, 0.25, 1))
        shell.frame = visible ? bounds : panel.frame
        shell.cornerRadius = visible ? 20 : panel.layer?.cornerRadius ?? 0
        shell.opacity = visible ? 1 : 0
        CATransaction.commit()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduce ? 0 : visible ? 0.38 : 0.09
            for control in lights + [strip, title, actions] { control.animator().alphaValue = visible ? 1 : 0 }
        } completionHandler: { [weak self] in
            self?.window?.invalidateShadow()
        }
    }
}
