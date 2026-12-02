import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import ServiceManagement

private let brightnessUpCode = 2
private let brightnessDownCode = 3
private let systemDefinedEvent = CGEventType(rawValue: 14)!

private let captureKeysKey = "captureBrightnessKeys"
private let lastPercentKey = "lastPercent"

var keyTap: CFMachPort?
var captureBrightnessKeys = false
private var lastKeyNudge = Date.distantPast

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate!

    let ddc = DDCDisplay()
    let hud = BrightnessHUD()
    let popover = NSPopover()
    let controller = BrightnessController()

    var statusItem: NSStatusItem!
    var currentPercent = UserDefaults.standard.object(forKey: lastPercentKey) as? Int ?? 50
    var displayName = "BenQ GW2786TC"
    private var hasReading = false
    private var hotKeyUp: EventHotKeyRef?
    private var hotKeyDown: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        installStatusItem()
        installPopover()
        registerHotkeys()
        refreshCapturePreference()
        startKeyTapIfAllowed()

        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wake),
            name: NSWorkspace.didWakeNotification, object: nil
        )

        refreshFromMonitor(showFailure: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotKeyUp { UnregisterEventHotKey(hotKeyUp) }
        if let hotKeyDown { UnregisterEventHotKey(hotKeyDown) }
    }

    func installMenu() {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit BenQ Brightness", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let root = NSMenu()
        let item = NSMenuItem()
        item.submenu = appMenu
        root.addItem(item)
        NSApp.mainMenu = root
    }

    func installStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        if let image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "Monitor brightness") {
            image.isTemplate = true
            button.image = image
        }
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        button.target = self
        button.action = #selector(statusClick)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp, .scrollWheel])
        updateTitle()
    }

    func installPopover() {
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = true
        controller.onChange = { [weak self] percent in
            self?.apply(percent, feedback: false, fromSlider: true)
        }
        controller.onRetry = { [weak self] in
            self?.ddc.invalidate()
            self?.refreshFromMonitor(showFailure: true)
        }
        controller.onKeysRequested = { [weak self] in
            self?.requestBrightnessKeys()
        }
    }

    func updateTitle() {
        statusItem.button?.title = hasReading ? " \(currentPercent)" : " …"
    }

    func apply(_ percent: Int, feedback: Bool, fromSlider: Bool = false) {
        let next = min(100, max(0, percent))
        currentPercent = next
        UserDefaults.standard.set(next, forKey: lastPercentKey)
        updateTitle()
        if !fromSlider {
            controller.reflect(percent: next, name: displayName, reachable: true)
        }
        ddc.write(percent: next)
        if feedback, !popover.isShown {
            hud.show(percent: next, name: displayName)
        }
    }

    func nudge(_ delta: Int) {
        guard hasReading else { return }
        let now = Date()
        if now.timeIntervalSince(lastKeyNudge) < 0.045 { return }
        lastKeyNudge = now
        let next = min(100, max(0, currentPercent + delta))
        guard next != currentPercent else { return }
        apply(next, feedback: true)
    }

    func refreshFromMonitor(showFailure: Bool) {
        ddc.read { [weak self] reading in
            guard let self else { return }
            if let reading {
                self.displayName = reading.name
                self.currentPercent = reading.percent
                self.hasReading = true
                UserDefaults.standard.set(reading.percent, forKey: lastPercentKey)
                self.updateTitle()
                self.controller.reflect(percent: reading.percent, name: reading.name, reachable: true)
            } else if showFailure || self.popover.isShown {
                self.controller.reflect(percent: self.currentPercent, name: self.displayName, reachable: false)
            }
            self.controller.updateKeyRow()
        }
    }

    @objc func statusClick() {
        guard let event = NSApp.currentEvent else { return }
        switch event.type {
        case .scrollWheel:
            let delta: Int
            if event.hasPreciseScrollingDeltas {
                delta = Int((event.scrollingDeltaY / 6.0).rounded())
            } else {
                delta = event.scrollingDeltaY > 0 ? 4 : (event.scrollingDeltaY < 0 ? -4 : 0)
            }
            if delta != 0 { nudge(delta) }
        case .rightMouseUp:
            showContextMenu()
        default:
            togglePopover()
        }
    }

    func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        controller.reflect(percent: currentPercent, name: displayName, reachable: hasReading)
        controller.updateKeyRow()
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        refreshFromMonitor(showFailure: true)
        startKeyTapIfAllowed()
    }

    func showContextMenu() {
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Brightness…", action: #selector(openFromMenu), keyEquivalent: "")
        open.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit BenQ Brightness", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc func openFromMenu() {
        togglePopover()
    }

    @objc func displaysChanged() {
        ddc.invalidate()
        refreshFromMonitor(showFailure: false)
    }

    @objc func wake() {
        ddc.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshFromMonitor(showFailure: false)
        }
    }

    func refreshCapturePreference() {
        if UserDefaults.standard.object(forKey: captureKeysKey) == nil {
            captureBrightnessKeys = !Self.hasBuiltinDisplay()
            UserDefaults.standard.set(captureBrightnessKeys, forKey: captureKeysKey)
        } else {
            captureBrightnessKeys = UserDefaults.standard.bool(forKey: captureKeysKey)
        }
    }

    func requestBrightnessKeys() {
        captureBrightnessKeys = true
        UserDefaults.standard.set(true, forKey: captureKeysKey)
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            startKeyTapIfAllowed()
        }
        controller.updateKeyRow()
    }

    func startKeyTapIfAllowed() {
        guard captureBrightnessKeys, keyTap == nil, AXIsProcessTrusted() else { return }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << systemDefinedEvent.rawValue),
            callback: keyTapCallback,
            userInfo: nil
        ) else { return }
        keyTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        controller.updateKeyRow()
    }

    func registerHotkeys() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(GetApplicationEventTarget(), hotKeyCallback, 1, &spec, nil, nil)
        let signature = OSType(0x4251_4252) // 'BQBR'
        RegisterEventHotKey(
            UInt32(kVK_UpArrow), UInt32(controlKey | optionKey),
            EventHotKeyID(signature: signature, id: 1),
            GetApplicationEventTarget(), 0, &hotKeyUp
        )
        RegisterEventHotKey(
            UInt32(kVK_DownArrow), UInt32(controlKey | optionKey),
            EventHotKeyID(signature: signature, id: 2),
            GetApplicationEventTarget(), 0, &hotKeyDown
        )
    }

    static func hasBuiltinDisplay() -> Bool {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) != 0 }
    }
}

private func hotKeyCallback(
    _ next: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return status }
    let delta = hotKeyID.id == 1 ? 5 : -5
    DispatchQueue.main.async { AppDelegate.shared.nudge(delta) }
    return noErr
}

private func keyTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let keyTap { CGEvent.tapEnable(tap: keyTap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard captureBrightnessKeys, type.rawValue == systemDefinedEvent.rawValue,
          let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 else {
        return Unmanaged.passUnretained(event)
    }
    let keyCode = (nsEvent.data1 & 0xFFFF0000) >> 16
    let keyState = (nsEvent.data1 & 0xFF00) >> 8
    let pressed = keyState == 0x0A
    guard pressed else { return Unmanaged.passUnretained(event) }
    let delta: Int
    if keyCode == brightnessUpCode { delta = 5 }
    else if keyCode == brightnessDownCode { delta = -5 }
    else { return Unmanaged.passUnretained(event) }
    DispatchQueue.main.async { AppDelegate.shared.nudge(delta) }
    return nil
}

final class BrightnessController: NSViewController {
    var onChange: ((Int) -> Void)?
    var onRetry: (() -> Void)?
    var onKeysRequested: (() -> Void)?

    private let nameLabel = NSTextField(labelWithString: "BenQ GW2786TC")
    private let percentLabel = NSTextField(labelWithString: "—")
    private let slider = NSSlider(value: 50, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let keysButton = NSButton(title: "Use the brightness keys", target: nil, action: nil)
    private let retryButton = NSButton(title: "Try again", target: nil, action: nil)
    private let login = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
    private let quit = NSButton(title: "Quit", target: nil, action: nil)
    private var applying = false

    override func loadView() {
        let root = NSView()
        view = root

        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.textColor = .secondaryLabelColor

        percentLabel.font = .monospacedDigitSystemFont(ofSize: 34, weight: .semibold)
        percentLabel.textColor = .labelColor

        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.controlSize = .large

        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.preferredMaxLayoutWidth = 248
        hint.stringValue = "Scroll the menu bar icon, or press ⌃⌥↑ and ⌃⌥↓."

        status.font = .systemFont(ofSize: 11)
        status.textColor = .systemOrange
        status.preferredMaxLayoutWidth = 248
        status.isHidden = true

        keysButton.bezelStyle = .rounded
        keysButton.target = self
        keysButton.action = #selector(enableKeys)
        keysButton.isHidden = true

        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(retry)
        retryButton.isHidden = true

        login.target = self
        login.action = #selector(toggleLogin)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        login.font = .systemFont(ofSize: 12)

        quit.bezelStyle = .rounded
        quit.target = NSApp
        quit.action = #selector(NSApplication.terminate(_:))

        let footer = NSStackView(views: [login, NSView(), quit])
        footer.orientation = .horizontal
        footer.alignment = .centerY

        let stack = NSStackView(views: [nameLabel, percentLabel, slider, hint, status, keysButton, retryButton, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(2, after: nameLabel)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        slider.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: 280),
            slider.widthAnchor.constraint(equalToConstant: 248),
            footer.widthAnchor.constraint(equalToConstant: 248)
        ])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let height = view.fittingSize.height
        if height > 40 {
            preferredContentSize = NSSize(width: 280, height: height)
        }
    }

    func reflect(percent: Int, name: String, reachable: Bool) {
        applying = true
        nameLabel.stringValue = name
        percentLabel.stringValue = "\(percent)%"
        slider.doubleValue = Double(percent)
        slider.isEnabled = reachable
        status.isHidden = reachable
        retryButton.isHidden = reachable
        if !reachable {
            status.stringValue = "Can’t reach the monitor. On the BenQ, open the menu and turn System → DDC/CI on, then try again."
        }
        applying = false
        if view.fittingSize.height > 40 {
            preferredContentSize = NSSize(width: 280, height: view.fittingSize.height)
        }
    }

    func updateKeyRow() {
        let wantsKeys = UserDefaults.standard.bool(forKey: captureKeysKey)
        let live = keyTap != nil
        keysButton.isHidden = live || !wantsKeys && AXIsProcessTrusted()
        if live {
            hint.stringValue = "Brightness keys, scroll, or ⌃⌥↑ / ⌃⌥↓."
        } else if wantsKeys && !AXIsProcessTrusted() {
            keysButton.isHidden = false
            keysButton.title = "Allow brightness keys"
            hint.stringValue = "Scroll the menu bar icon, or press ⌃⌥↑ and ⌃⌥↓. Brightness keys need Accessibility access."
        } else if !wantsKeys && !AppDelegate.hasBuiltinDisplay() {
            keysButton.isHidden = false
            keysButton.title = "Use the brightness keys"
            hint.stringValue = "Scroll the menu bar icon, or press ⌃⌥↑ and ⌃⌥↓."
        } else {
            hint.stringValue = "Scroll the menu bar icon, or press ⌃⌥↑ and ⌃⌥↓."
        }
    }

    @objc private func sliderMoved() {
        guard !applying else { return }
        let percent = Int(slider.doubleValue.rounded())
        percentLabel.stringValue = "\(percent)%"
        onChange?(percent)
    }

    @objc private func retry() { onRetry?() }
    @objc private func enableKeys() { onKeysRequested?() }

    @objc private func toggleLogin(_ sender: NSButton) {
        do {
            if sender.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            sender.state = sender.state == .on ? .off : .on
            status.isHidden = false
            status.stringValue = "Couldn’t change the login item. \(error.localizedDescription)"
        }
    }
}

final class BrightnessHUD {
    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 230, height: 64),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: true
    )
    private let percentLabel = NSTextField(labelWithString: "50%")
    private let bar = NSBox()
    private let fill = NSBox()
    private var hideWork: DispatchWorkItem?

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        let effect = NSVisualEffectView(frame: panel.contentView!.bounds)
        effect.material = .hudWindow
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        panel.contentView = effect

        let title = NSTextField(labelWithString: "Brightness")
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.textColor = .secondaryLabelColor

        percentLabel.font = .monospacedDigitSystemFont(ofSize: 18, weight: .semibold)
        percentLabel.textColor = .labelColor

        bar.boxType = .custom
        bar.fillColor = NSColor.white.withAlphaComponent(0.18)
        bar.borderWidth = 0
        bar.cornerRadius = 2
        fill.boxType = .custom
        fill.fillColor = .white
        fill.borderWidth = 0
        fill.cornerRadius = 2

        for item in [title, percentLabel, bar, fill] {
            item.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(item)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            title.topAnchor.constraint(equalTo: effect.topAnchor, constant: 10),
            percentLabel.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -16),
            percentLabel.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -16),
            bar.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14),
            bar.heightAnchor.constraint(equalToConstant: 4),
            fill.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            fill.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            fill.heightAnchor.constraint(equalToConstant: 4),
            fill.widthAnchor.constraint(equalTo: bar.widthAnchor, multiplier: 0.5)
        ])
    }

    func show(percent: Int, name: String) {
        percentLabel.stringValue = "\(percent)%"
        if let width = fill.constraints.first(where: { $0.firstAttribute == .width }) {
            width.isActive = false
            fill.removeConstraint(width)
        }
        fill.widthAnchor.constraint(
            equalTo: bar.widthAnchor,
            multiplier: max(0.02, CGFloat(percent) / 100.0)
        ).isActive = true

        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let frame = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrame(
            NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 12, width: size.width, height: size.height),
            display: true
        )
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                self.panel.animator().alphaValue = 0
            } completionHandler: {
                self.panel.orderOut(nil)
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }
}
