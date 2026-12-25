// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// Keep the panel at the same screen coordinates while its frame opens around it.
/// Only the backing layer and the controls animate, never the guest or its hit area.
final class DeviceChrome: NSView {
    static let rim: CGFloat = 8
    static let header: CGFloat = 38
    static let extra = CGSize(width: 2 * rim, height: header + rim)
    private let panel: NSView
    private let shell = CALayer()
    private let actions = NSStackView()
    private let controlsMenu: NSMenu
    private var lights: [NSButton] = []
    private var area: NSTrackingArea?
    private var shown = false
    private var dismiss: DispatchWorkItem?
    private var menuOpen = false
    var shape: CGSize { didSet { needsLayout = true } }

    init(window: NSWindow, panel: NSView, shape: CGSize, primary: [NSToolbarItem], menu: NSMenu) {
        self.panel = panel
        self.shape = shape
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
        panel.layer?.masksToBounds = true
        panel.layer?.cornerCurve = .continuous
        addSubview(panel)
        lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        actions.appearance = NSAppearance(named: .darkAqua)
        actions.spacing = 4
        for item in primary {
            addButton(item.image, item.label, item.target, item.action, tag: item.tag)
        }
        addButton(NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil),
                  "More Device Controls", self, #selector(showMenu(_:)))
        addSubview(actions)
        for control in lights + [actions] { control.alphaValue = 0 }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        reveal()
        scheduleDismiss()
    }

    required init?(coder: NSCoder) { nil }

    private func addButton(_ image: NSImage?, _ label: String, _ target: AnyObject?, _ action: Selector?, tag: Int = 0) {
        let button = NSButton(image: image ?? NSImage(), target: target, action: action)
        button.tag = tag
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        button.contentTintColor = .white
        button.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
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
        let available = full ? bounds : bounds.insetBy(dx: Self.rim, dy: Self.rim)
        let height = max(0, available.height - (full ? 0 : Self.header - Self.rim))
        let scale = min(available.width / shape.width, height / shape.height)
        let size = CGSize(width: shape.width * scale, height: shape.height * scale)
        panel.frame = CGRect(x: bounds.midX - size.width / 2, y: available.minY + (height - size.height) / 2,
                             width: size.width, height: size.height)
        actions.frame = CGRect(x: bounds.maxX - actions.fittingSize.width - 10,
                               y: bounds.maxY - 33, width: actions.fittingSize.width, height: 28)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shell.frame = shown ? bounds : panel.frame
        shell.cornerRadius = shown ? 20 : panel.layer?.cornerRadius ?? 0
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: hotZone, options: [.activeAlways, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        self.area = area
    }

    private var hotZone: CGRect {
        CGRect(x: 0, y: bounds.maxY - Self.header - 24, width: bounds.width, height: Self.header + 24)
    }

    override func mouseEntered(with event: NSEvent) { reveal() }
    override func mouseExited(with event: NSEvent) { scheduleDismiss() }

    override func mouseDown(with event: NSEvent) {
        reveal()
        window?.performDrag(with: event)
        scheduleDismiss()
    }

    private func reveal() {
        dismiss?.cancel()
        setShown(true)
    }

    private func scheduleDismiss() {
        dismiss?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let window, !menuOpen, !NSWorkspace.shared.isVoiceOverEnabled,
                  !hotZone.contains(window.mouseLocationOutsideOfEventStream),
                  (window.firstResponder as? NSView)?.isDescendant(of: actions) != true else { return }
            setShown(false)
        }
        dismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: work)
    }

    @objc private func accessibilityChanged() {
        if NSWorkspace.shared.isVoiceOverEnabled { reveal() } else { scheduleDismiss() }
    }

    private func setShown(_ visible: Bool) {
        guard visible != shown else { return }
        shown = visible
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
            for control in lights + [actions] { control.animator().alphaValue = visible ? 1 : 0 }
        } completionHandler: { [weak self] in
            self?.window?.invalidateShadow()
        }
    }
}
