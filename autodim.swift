// Autodim-Plus — a menu bar app that dims selected displays when nothing happens on them
// and wakes them when the cursor enters, when you type in a window that sits on them,
// or (optionally) when a new unread message arrives in Apple Mail.
//
// A display with a controllable backlight (the built-in one) is dimmed by lowering its
// brightness; other displays (e.g. an external OLED) are covered with a black window. The dim
// level sets how far: at 100% (the default) the backlight is off and the window is opaque, which
// on an OLED turns the pixels off. Nothing is dimmed unless at least two displays are active.

import AppKit
import IOKit.pwr_mgt

// MARK: - Localization (English, Polish)

let isPolish = Locale.preferredLanguages.first?.hasPrefix("pl") ?? false
func L(_ en: String, _ pl: String) -> String { isPolish ? pl : en }

// MARK: - Log

let logDirectory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Logs/autodim-plus")
let logURL = logDirectory.appendingPathComponent("app.log")
let oldLogURL = logDirectory.appendingPathComponent("app.old.log")
let errorLogURL = logDirectory.appendingPathComponent("error.log")
let oldErrorLogURL = logDirectory.appendingPathComponent("error.old.log")

let maxLogSize = 250_000  // bytes

/// Neither writing a file nor freopen creates missing folders.
func createLogDirectory() {
    try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
}

/// Moves a log over the size limit aside, replacing the previous old one.
func rotateIfLarge(_ url: URL, to oldURL: URL) {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    guard (size ?? 0) > maxLogSize else { return }
    try? FileManager.default.removeItem(at: oldURL)
    try? FileManager.default.moveItem(at: url, to: oldURL)
}

func log(_ message: String) {
    let stamp = ISO8601DateFormatter.string(
        from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withFullTime])
    let line = Data("\(stamp) \(message)\n".utf8)
    rotateIfLarge(logURL, to: oldLogURL)
    if let handle = try? FileHandle(forWritingTo: logURL) {
        // The throwing calls: a failed write (full disk) loses the line instead of crashing.
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
        try? handle.close()
    } else {
        createLogDirectory()  // first run, or deleted since
        try? line.write(to: logURL)
    }
}

// MARK: - Settings (UserDefaults)

enum Settings {
    static let defaults = UserDefaults.standard
    static let timeoutChoices: [TimeInterval] = [60, 120, 180, 300, 600, 900, 1800]

    static var timeout: TimeInterval {
        get {
            let value = defaults.double(forKey: "timeout")
            return value > 0 ? value : 180
        }
        set { defaults.set(newValue, forKey: "timeout") }
    }
    static var dimLevel: Float {
        get {
            let value = defaults.object(forKey: "dimLevel") as? NSNumber
            return value.map { min(max($0.floatValue, 0), 1) } ?? 1
        }
        set {
            defaults.set(newValue, forKey: "dimLevel")
        }
    }
    static var wakeOnMail: Bool {
        get { defaults.object(forKey: "wakeOnMail") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "wakeOnMail") }
    }
    /// UUIDs of the displays to dim; nil = nothing chosen yet (defaults to the built-in display only).
    static var managedDisplays: Set<String>? {
        get { defaults.stringArray(forKey: "managedDisplays").map(Set.init) }
        set { defaults.set(newValue.map(Array.init), forKey: "managedDisplays") }
    }
    static func wakeBrightness(for uuid: String) -> Float {
        if let value = defaults.object(forKey: "brightness.\(uuid)") as? Float { return value }
        return 0.6
    }
    static func setWakeBrightness(_ value: Float, for uuid: String) {
        defaults.set(value, forKey: "brightness.\(uuid)")
    }
    /// Backlight level a display was dimmed to; nil = not dimmed. Persisted, so it outlives the
    /// Display object (lid closed and reopened) and the app (crash).
    static func dimmedBrightness(for uuid: String) -> Float? {
        defaults.object(forKey: "dimmed.\(uuid)") as? Float
    }
    static func setDimmedBrightness(_ value: Float?, for uuid: String) {
        defaults.set(value, forKey: "dimmed.\(uuid)")
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    seconds < 60 ? "\(Int(seconds)) s" : "\(Int(seconds / 60)) min"
}

// MARK: - Backlight (private DisplayServices API — the same one the brightness keys use)

enum Backlight {
    typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    typealias CanChangeFn = @convention(c) (CGDirectDisplayID) -> Bool

    private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getFn = dlsym(handle, "DisplayServicesGetBrightness").map {
        unsafeBitCast($0, to: GetFn.self)
    }
    private static let setFn = dlsym(handle, "DisplayServicesSetBrightness").map {
        unsafeBitCast($0, to: SetFn.self)
    }
    private static let canChangeFn = dlsym(handle, "DisplayServicesCanChangeBrightness").map {
        unsafeBitCast($0, to: CanChangeFn.self)
    }

    static func isSupported(_ display: CGDirectDisplayID) -> Bool {
        guard setFn != nil, get(display) != nil else { return false }
        return CGDisplayIsBuiltin(display) != 0 || canChangeFn?(display) == true
    }

    static func get(_ display: CGDirectDisplayID) -> Float? {
        var value: Float = 0
        guard let getFn, getFn(display, &value) == 0 else { return nil }
        return value
    }

    static func fade(_ display: CGDirectDisplayID, to target: Float, duration: TimeInterval = 0.4) {
        guard let setFn else { return }
        let start = get(display) ?? target
        let steps = 16
        for step in 1...steps {
            _ = setFn(display, start + (target - start) * Float(step) / Float(steps))
            Thread.sleep(forTimeInterval: duration / Double(steps))
        }
    }
}

/// Whether the lock screen is showing.
func screenIsLocked() -> Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

// MARK: - Display

final class Display {
    let id: CGDirectDisplayID
    let uuid: String
    let name: String
    let isBuiltin: Bool
    let usesBacklight: Bool  // false → black overlay window
    var lastActivity = Date()
    var dimmedByUs = false
    var restoredAt = Date.distantPast  // when wake() last restored the backlight
    var overlay: NSWindow?

    init(id: CGDirectDisplayID, uuid: String, name: String) {
        self.id = id
        self.uuid = uuid
        self.name = name
        isBuiltin = CGDisplayIsBuiltin(id) != 0
        usesBacklight = Backlight.isSupported(id)
        dimmedByUs = usesBacklight && Settings.dimmedBrightness(for: uuid) != nil
    }

    var bounds: CGRect { CGDisplayBounds(id) }  // global coordinates, (0,0) at the top-left
    var screen: NSScreen? { NSScreen.screens.first { $0.displayID == id } }
    var methodDescription: String {
        usesBacklight
            ? L("dims backlight", "przyciemnia podświetlenie")
            : L("black overlay", "czarna plansza")
    }

    var isDark: Bool {
        if usesBacklight {
            return dimmedByUs || (Backlight.get(id) ?? 1) < 0.01
        }
        return overlay != nil
    }

    func dim() {
        if usesBacklight {
            let current = Backlight.get(id) ?? Settings.wakeBrightness(for: uuid)
            // Remember what to restore, but only on the way from lit to dimmed.
            if !dimmedByUs { Settings.setWakeBrightness(current, for: uuid) }
            // Never brighter than the user had it.
            let target = min(1 - Settings.dimLevel, Settings.wakeBrightness(for: uuid))
            Backlight.fade(id, to: target)
            Settings.setDimmedBrightness(target, for: uuid)
        } else {
            if overlay == nil, let screen {
                let window = NSWindow(
                    contentRect: screen.frame, styleMask: .borderless, backing: .buffered,
                    defer: false)
                window.isReleasedWhenClosed = false
                window.backgroundColor = .black
                window.level = .screenSaver
                window.collectionBehavior = [
                    .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
                ]
                window.alphaValue = 0
                window.orderFrontRegardless()
                overlay = window
            }
            if let overlay {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.4
                    overlay.animator().alphaValue = CGFloat(Settings.dimLevel)
                }
            }
        }
        dimmedByUs = true
    }

    func wake() {
        if usesBacklight {
            // Brightness raised by hand while dimmed is kept. On the lock screen macOS may
            // change it by itself, so there the saved value is always restored.
            let raised =
                dimmedByUs && !screenIsLocked()
                && (Backlight.get(id) ?? 0) > (Settings.dimmedBrightness(for: uuid) ?? 0) + 0.02
            if !raised {
                Backlight.fade(id, to: Settings.wakeBrightness(for: uuid))
                restoredAt = Date()
            }
            Settings.setDimmedBrightness(nil, for: uuid)
        } else {
            overlay?.close()
            overlay = nil
        }
        dimmedByUs = false
        lastActivity = Date()
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

// MARK: - User activity

let mouseEvents: [CGEventType] = [
    .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
    .leftMouseDragged, .rightMouseDragged, .scrollWheel,
]

/// When the most recent event of any of the given types happened.
func lastEventDate(_ types: [CGEventType]) -> Date {
    let age =
        types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
        .min() ?? .infinity
    return Date(timeIntervalSinceNow: -age)
}

/// On-screen windows of an app, front to back.
func windows(of pid: pid_t) -> [FrontWindow] {
    guard
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return [] }
    return windows.compactMap { window in
        guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
            window[kCGWindowLayer as String] as? Int == 0,
            let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
            let frame = CGRect(dictionaryRepresentation: boundsDict),
            frame.width > 50, frame.height > 50,
            let id = window[kCGWindowNumber as String] as? CGWindowID
        else { return nil }
        return FrontWindow(id: id, frame: frame)
    }
}

/// The frontmost window of the active app.
struct FrontWindow {
    let id: CGWindowID
    let frame: CGRect
}

func frontWindow() -> FrontWindow? {
    guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
    return windows(of: pid).first
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// Whether some app (video playback, a call) is currently preventing display sleep.
func displaySleepIsPrevented() -> Bool {
    var status: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
        let assertions = status?.takeRetainedValue() as? [String: Int]
    else { return false }
    return (assertions["PreventUserIdleDisplaySleep"] ?? 0) > 0
        || (assertions["NoDisplaySleepAssertion"] ?? 0) > 0
}

// MARK: - Menu bar icon

/// A monitor with its screen half shaded along the diagonal; with a pause sign while paused.
func makeStatusIcon(paused: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.set()
        let screen = NSRect(x: 1.25, y: 5.25, width: 15.5, height: 10.5)
        let outline = NSBezierPath(roundedRect: screen, xRadius: 2.25, yRadius: 2.25)
        outline.lineWidth = 1.5
        outline.stroke()

        let stand = NSBezierPath()
        stand.move(to: NSPoint(x: 9, y: 5.25))
        stand.line(to: NSPoint(x: 9, y: 2.5))
        stand.move(to: NSPoint(x: 5.75, y: 2.25))
        stand.line(to: NSPoint(x: 12.25, y: 2.25))
        stand.lineWidth = 1.5
        stand.lineCapStyle = .round
        stand.stroke()

        if paused {
            NSBezierPath(
                roundedRect: NSRect(x: 6.25, y: 8, width: 1.75, height: 5), xRadius: 0.5,
                yRadius: 0.5
            ).fill()
            NSBezierPath(
                roundedRect: NSRect(x: 10, y: 8, width: 1.75, height: 5), xRadius: 0.5, yRadius: 0.5
            ).fill()
        } else {
            NSGraphicsContext.saveGraphicsState()
            outline.addClip()
            let shade = NSBezierPath()
            shade.move(to: NSPoint(x: screen.minX, y: screen.minY))
            shade.line(to: NSPoint(x: screen.maxX, y: screen.maxY))
            shade.line(to: NSPoint(x: screen.maxX, y: screen.minY))
            shade.close()
            shade.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        return true
    }
    image.isTemplate = true
    return image
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    var displays: [Display] = []
    var pausedUntil: Date?
    var ignoreActivityBefore = Date.distantPast  // after "Dim now", don't wake from the click itself
    var wakeRestoreItems: [DispatchWorkItem] = []
    var signalSources: [DispatchSourceSignal] = []
    var previousFront: FrontWindow?
    var hasFrontBaseline = false  // the window already in front at launch isn't a switch

    var managedDisplays: [Display] { displays.filter(isManaged) }
    func isManaged(_ display: Display) -> Bool {
        Settings.managedDisplays?.contains(display.uuid) ?? display.isBuiltin
    }

    // MARK: Launch and quit

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Redirected here rather than by launchd, so the file can be rotated first. Its size is
        // only checked at launch. This also overrides the path in older LaunchAgent plists.
        createLogDirectory()
        rotateIfLarge(errorLogURL, to: oldErrorLogURL)
        _ = freopen(errorLogURL.path, "a", stderr)
        refreshDisplays()
        let displayList =
            displays
            .map {
                "\($0.name) [\($0.methodDescription)\(isManaged($0) ? L(", dimmed", ", wygaszany") : "")]"
            }
            .joined(separator: "; ")
        log(
            L(
                "Autodim-Plus started (dims after \(formatDuration(Settings.timeout)), mail=\(Settings.wakeOnMail), displays: \(displayList))",
                "Autodim-Plus start (wygaszanie po \(formatDuration(Settings.timeout)), poczta=\(Settings.wakeOnMail), ekrany: \(displayList))"
            ))

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            // Helps when a menu bar manager or a crowded menu bar hides the icon.
            let screenName = statusItem.button?.window?.screen?.localizedName ?? L("none", "brak")
            log(
                L(
                    "Menu bar icon: visible=\(statusItem.isVisible), screen=\(screenName)",
                    "Ikona w pasku menu: widoczna=\(statusItem.isVisible), ekran=\(screenName)"))
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshDisplays),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for name in [
            NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(systemDidWake), name: name, object: nil)
        }
        // Unlocking posts none of the above; this notification is undocumented.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(systemDidWake),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil)
        let timer = Timer(
            timeInterval: 0.3, target: self, selector: #selector(tick), userInfo: nil, repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)

        // Give the displays their brightness back on logout / when the service is stopped.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.wakeAll(reason: L("quitting", "zamykanie"))
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }

        if Settings.wakeOnMail, let count = unreadMailCount() {
            // Query once right away so the permission prompt shows up now, not at the first dim.
            log(
                L(
                    "Mail: \(count) unread, wake on new mail is active",
                    "Poczta: \(count) nieprzeczytanych, wybudzanie przy nowej poczcie aktywne"))
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        wakeAll(reason: L("quitting", "zamykanie"))
    }

    // MARK: Displays

    func displayUUID(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else {
            return nil
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    @objc func refreshDisplays() {
        var updated: [Display] = []
        for screen in NSScreen.screens {
            guard let id = screen.displayID, let uuid = displayUUID(id) else { continue }
            if let existing = displays.first(where: { $0.uuid == uuid && $0.id == id }) {
                existing.overlay?.setFrame(screen.frame, display: true)
                updated.append(existing)
            } else {
                updated.append(Display(id: id, uuid: uuid, name: screen.localizedName))
            }
        }
        for removed in displays where !updated.contains(where: { $0 === removed }) {
            removed.overlay?.close()
        }
        displays = updated
    }

    func wakeAll(reason: String) {
        for display in displays where display.dimmedByUs {
            log("\(display.name): " + L("restoring (\(reason))", "przywracam (\(reason))"))
            display.wake()
        }
    }

    @objc func systemDidWake(_ _: Notification) {
        // Collected before wakeAll. Includes displays that activity has only just woken.
        // Retries also override brightness raised by hand: it can't be told apart from macOS
        // changing it during wake.
        let targets = managedDisplays.filter {
            $0.usesBacklight && ($0.dimmedByUs || Date().timeIntervalSince($0.restoredAt) < 5)
        }
        wakeAll(reason: L("system wake", "wybudzenie systemu"))
        // Time spent asleep or locked doesn't count as inactivity.
        displays.forEach { $0.lastActivity = Date() }
        // A repeated notification with nothing new to restore leaves pending retries running.
        guard !targets.isEmpty else { return }
        wakeRestoreItems.forEach { $0.cancel() }
        wakeRestoreItems = [0.5, 1.5, 3.0].map { delay in
            let item = DispatchWorkItem { [weak self] in self?.restoreBacklight(targets) }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return item
        }
    }

    private func restoreBacklight(_ targets: [Display]) {
        for target in targets {
            // Skip displays that are gone or dimmed again in the meantime (e.g. "Dim now").
            guard let display = displays.first(where: { $0.uuid == target.uuid }),
                !display.dimmedByUs
            else { continue }
            let brightness = Settings.wakeBrightness(for: display.uuid)
            if abs((Backlight.get(display.id) ?? brightness) - brightness) > 0.02 {
                Backlight.fade(display.id, to: brightness)
            }
        }
    }

    // MARK: Main loop

    @objc func tick() {
        if let until = pausedUntil {
            guard Date() >= until else { return }
            resume()
        }
        // Never leave the only display black.
        guard displays.count >= 2 else {
            wakeAll(reason: L("only one display left", "został jeden ekran"))
            return
        }

        let now = Date()
        let cursor = CGEvent(source: nil)?.location ?? .zero
        let mouseDate = lastEventDate(mouseEvents)
        let keyDate = lastEventDate([.keyDown])
        let mouseFresh = now.timeIntervalSince(mouseDate) < 2 && mouseDate > ignoreActivityBefore
        let keyFresh = now.timeIntervalSince(keyDate) < 2 && keyDate > ignoreActivityBefore
        // Checked every tick: a switch can happen without any input (an app finishing its launch).
        let front = frontWindow()
        let previous = previousFront
        let compareFront = hasFrontBaseline
        if !screenIsLocked() {
            previousFront = front
            hasFrontBaseline = true
        }

        for display in managedDisplays {
            let dark = display.isDark

            let cursorHere = display.bounds.contains(cursor)
            let mouseActive = cursorHere && mouseFresh
            let frontHere = front.map { display.bounds.contains($0.frame.center) } ?? false
            let typingActive = keyFresh && frontHere
            // True once, when a window becomes active here or the active window is moved here.
            let windowArrived =
                compareFront && frontHere && !screenIsLocked()
                && (front?.id != previous?.id
                    || !(previous.map { display.bounds.contains($0.frame.center) } ?? false))

            if mouseActive || typingActive || windowArrived {
                display.lastActivity = now
                if dark {
                    let source =
                        mouseActive
                        ? L("cursor", "kursor")
                        : typingActive
                            ? L("keyboard", "klawiatura") : L("active window", "aktywne okno")
                    log(
                        "\(display.name): "
                            + L("activity (\(source)) → waking", "aktywność (\(source)) → wybudzam")
                    )
                    display.wake()
                }
            } else if !dark && !screenIsLocked()
                && now.timeIntervalSince(display.lastActivity) >= Settings.timeout
            {
                // A video or a call on the display the cursor is parked on — leave it on.
                if cursorHere && displaySleepIsPrevented() { continue }
                log(
                    "\(display.name): "
                        + L(
                            "no activity for \(formatDuration(Settings.timeout)) → dimming",
                            "brak aktywności od \(formatDuration(Settings.timeout)) → wygaszam"))
                display.dim()
            }
        }

        checkMail()
    }

    // MARK: New mail (Apple Mail; needs the "Automation → Mail" permission)

    let mailBundleID = "com.apple.mail"
    let mailPollInterval: TimeInterval = 10
    lazy var unreadCountScript = NSAppleScript(
        source: """
            with timeout of 3 seconds
                tell application id "\(mailBundleID)" to get unread count of inbox
            end timeout
            """)!
    var lastMailPoll = Date.distantPast
    var lastUnreadCount: Int?
    var lastMailError: Int?

    /// Unread count of the inbox; nil when Mail isn't running or permission is missing.
    func unreadMailCount() -> Int? {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: mailBundleID).isEmpty
        else { return nil }
        var error: NSDictionary?
        let result = unreadCountScript.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code != lastMailError {
                let hint =
                    code == -1743
                    ? L(
                        " — permission missing: System Settings → Privacy & Security → Automation → Autodim-Plus → Mail",
                        " — brak zgody: Ustawienia systemowe → Prywatność i ochrona → Automatyzacja → Autodim-Plus → Poczta"
                    )
                    : ""
                log(
                    L("Can't read Mail (error \(code))", "Nie mogę odczytać Poczty (błąd \(code))")
                        + hint)
                lastMailError = code
            }
            return nil
        }
        if lastMailError != nil {
            log(L("Reading Mail works again", "Odczyt Poczty znów działa"))
            lastMailError = nil
        }
        return Int(result.int32Value)
    }

    /// When the unread count grows, wakes the dimmed displays that hold a Mail window.
    func checkMail() {
        let darkDisplays = managedDisplays.filter(\.isDark)
        // The baseline for the unread count is re-established at every dim.
        guard Settings.wakeOnMail, !darkDisplays.isEmpty else {
            lastUnreadCount = nil
            return
        }
        guard Date().timeIntervalSince(lastMailPoll) >= mailPollInterval else { return }
        lastMailPoll = Date()
        guard let count = unreadMailCount() else {
            lastUnreadCount = nil
            return
        }
        defer { lastUnreadCount = count }
        guard let previous = lastUnreadCount, count > previous else { return }

        let mailWindows = NSRunningApplication.runningApplications(
            withBundleIdentifier: mailBundleID
        )
        .flatMap { windows(of: $0.processIdentifier).map(\.frame) }
        let targets = darkDisplays.filter { display in
            mailWindows.contains { display.bounds.contains($0.center) }
        }
        if targets.isEmpty {
            log(
                L(
                    "New mail (\(previous) → \(count)), but no Mail window is on a dimmed display — skipping",
                    "Nowa poczta (\(previous) → \(count)), ale okno Poczty nie leży na wygaszonym ekranie — pomijam"
                ))
        }
        for display in targets {
            log(
                "\(display.name): "
                    + L(
                        "new mail (\(previous) → \(count)) → waking for \(formatDuration(Settings.timeout))",
                        "nowa poczta (\(previous) → \(count)) → wybudzam na \(formatDuration(Settings.timeout))"
                    ))
            display.wake()
        }
    }

    // MARK: Pause

    func pause(until date: Date) {
        pausedUntil = date
        log(
            date == .distantFuture
                ? L("Paused until resumed", "Wstrzymano do odwołania")
                : L("Paused until \(timeString(date))", "Wstrzymano do \(timeString(date))"))
        wakeAll(reason: L("pause", "pauza"))
        updateIcon()
    }

    func resume() {
        pausedUntil = nil
        displays.forEach { $0.lastActivity = Date() }
        log(L("Resumed", "Wznowiono"))
        updateIcon()
    }

    func timeString(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
    }

    func updateIcon() {
        let paused = pausedUntil != nil
        statusItem.button?.image = makeStatusIcon(paused: paused)
        statusItem.button?.toolTip =
            paused
            ? L("Autodim-Plus — paused", "Autodim-Plus — wstrzymany")
            : L(
                "Autodim-Plus — dims after \(formatDuration(Settings.timeout))",
                "Autodim-Plus — wygasza po \(formatDuration(Settings.timeout))")
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status: String
        if let until = pausedUntil {
            status =
                until == .distantFuture
                ? L("Paused until resumed", "Wstrzymany do odwołania")
                : L("Paused until \(timeString(until))", "Wstrzymany do \(timeString(until))")
        } else if displays.count < 2 {
            status = L("Single display — nothing to dim", "Jeden ekran — nic nie wygaszam")
        } else if managedDisplays.isEmpty {
            status = L("No displays selected for dimming", "Nie wybrano ekranów do wygaszania")
        } else {
            status = L(
                "Dims after \(formatDuration(Settings.timeout)) of inactivity",
                "Wygasza po \(formatDuration(Settings.timeout)) bezczynności")
        }
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())

        if pausedUntil != nil {
            menu.addItem(item(L("Resume now", "Wznów teraz"), #selector(resumeClicked)))
        } else {
            menu.addItem(item(L("Dim now", "Wygaś teraz"), #selector(dimNowClicked)))
        }

        let pauseMenu = NSMenu()
        let pauseChoices: [(String, TimeInterval)] = [
            (L("15 minutes", "15 minut"), 900), (L("30 minutes", "30 minut"), 1800),
            (L("1 hour", "1 godzinę"), 3600), (L("2 hours", "2 godziny"), 7200),
        ]
        for (title, seconds) in pauseChoices {
            pauseMenu.addItem(item(title, #selector(pauseClicked), value: seconds))
        }
        pauseMenu.addItem(.separator())
        pauseMenu.addItem(
            item(L("Until resumed", "Do odwołania"), #selector(pauseClicked), value: 0.0))
        menu.addItem(submenu(L("Pause for", "Wstrzymaj na"), pauseMenu))
        menu.addItem(.separator())

        let timeoutMenu = NSMenu()
        var choices = Settings.timeoutChoices
        if !choices.contains(Settings.timeout) { choices = (choices + [Settings.timeout]).sorted() }
        for seconds in choices {
            timeoutMenu.addItem(
                item(
                    formatDuration(seconds), #selector(timeoutClicked), value: seconds,
                    checked: seconds == Settings.timeout))
        }
        menu.addItem(submenu(L("Dim after", "Wygaszaj po"), timeoutMenu))

        let dimMenu = NSMenu()
        let dimChoices: [Float] = [1.0, 0.99, 0.95, 0.9, 0.75, 0.5]

        for level in dimChoices {
            dimMenu.addItem(
                item(
                    "\(Int(level * 100))%",
                    #selector(dimLevelClicked),
                    value: NSNumber(value: level),
                    checked: level == Settings.dimLevel
                ))
        }

        menu.addItem(submenu(L("Dim level", "Poziom wygaszenia"), dimMenu))

        let displayMenu = NSMenu()
        for display in displays {
            displayMenu.addItem(
                item(
                    "\(display.name) (\(display.methodDescription))", #selector(displayClicked),
                    value: display.uuid, checked: isManaged(display)))
        }
        menu.addItem(submenu(L("Dimmed displays", "Wygaszane ekrany"), displayMenu))

        menu.addItem(
            item(
                L("Wake on new mail (Apple Mail)", "Wybudzaj przy nowej poczcie (Poczta Apple)"),
                #selector(wakeOnMailClicked), checked: Settings.wakeOnMail))
        menu.addItem(
            item(
                L("Launch at login", "Uruchamiaj przy logowaniu"),
                #selector(launchAtLoginClicked), checked: LoginItem.isEnabled))
        menu.addItem(.separator())
        menu.addItem(item(L("Show log", "Pokaż log"), #selector(showLogClicked)))
        menu.addItem(item(L("Quit Autodim-Plus", "Zakończ Autodim-Plus"), #selector(quitClicked)))
    }

    func item(_ title: String, _ action: Selector, value: Any? = nil, checked: Bool = false)
        -> NSMenuItem
    {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        item.state = checked ? .on : .off
        return item
    }

    func submenu(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @objc func dimLevelClicked(_ sender: NSMenuItem) {
        guard let level = sender.representedObject as? NSNumber else { return }

        Settings.dimLevel = level.floatValue
        log(
            L(
                "Dim level: \(Int(level.floatValue * 100))%",
                "Poziom wygaszenia: \(Int(level.floatValue * 100))%"))

        for display in managedDisplays where display.dimmedByUs {
            display.dim()
        }
    }

    @objc func dimNowClicked() {
        guard displays.count >= 2 else { return }
        ignoreActivityBefore = Date().addingTimeInterval(1)
        for display in managedDisplays where !display.isDark {
            log("\(display.name): " + L("dimming on request", "wygaszam na żądanie"))
            display.dim()
        }
    }

    @objc func pauseClicked(_ sender: NSMenuItem) {
        let seconds = sender.representedObject as? TimeInterval ?? 0
        pause(until: seconds > 0 ? Date().addingTimeInterval(seconds) : .distantFuture)
    }

    @objc func resumeClicked() { resume() }

    @objc func timeoutClicked(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? TimeInterval else { return }
        Settings.timeout = seconds
        log(
            L(
                "Dim timeout: \(formatDuration(seconds))",
                "Czas wygaszania: \(formatDuration(seconds))"))
        updateIcon()
    }

    @objc func displayClicked(_ sender: NSMenuItem) {
        guard let uuid = sender.representedObject as? String,
            let display = displays.first(where: { $0.uuid == uuid })
        else { return }
        var managed = Settings.managedDisplays ?? Set(displays.filter(\.isBuiltin).map(\.uuid))
        if managed.contains(uuid) {
            managed.remove(uuid)
            if display.dimmedByUs { display.wake() }
        } else {
            managed.insert(uuid)
            display.lastActivity = Date()
        }
        Settings.managedDisplays = managed
        log(
            "\(display.name): "
                + (managed.contains(uuid)
                    ? L("will be dimmed", "będzie wygaszany")
                    : L("will not be dimmed", "nie będzie wygaszany")))
    }

    @objc func wakeOnMailClicked() {
        Settings.wakeOnMail.toggle()
        log(
            L(
                "Wake on new mail: \(Settings.wakeOnMail ? "on" : "off")",
                "Wybudzanie przy nowej poczcie: \(Settings.wakeOnMail ? "włączone" : "wyłączone")"))
        if Settings.wakeOnMail { _ = unreadMailCount() }  // ask for the permission right away if it's missing
    }

    @objc func launchAtLoginClicked() {
        LoginItem.isEnabled.toggle()
        log(
            L(
                "Launch at login: \(LoginItem.isEnabled ? "on" : "off")",
                "Uruchamianie przy logowaniu: \(LoginItem.isEnabled ? "włączone" : "wyłączone")"))
    }

    @objc func showLogClicked() { NSWorkspace.shared.open(logURL) }

    @objc func quitClicked() { NSApp.terminate(nil) }
}

// MARK: - Launch at login (LaunchAgent)

enum LoginItem {
    static let label = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
    static let plistURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LaunchAgents/\(label).plist")

    static var isEnabled: Bool {
        get { FileManager.default.fileExists(atPath: plistURL.path) }
        set {
            guard newValue else {
                try? FileManager.default.removeItem(at: plistURL)
                return
            }
            guard let executable = Bundle.main.executablePath else { return }
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [executable],
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false],  // restart after a crash, but not after "Quit"
                "ProcessType": "Interactive",
            ]
            try? FileManager.default.createDirectory(
                at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            (plist as NSDictionary).write(to: plistURL, atomically: true)
        }
    }
}

// MARK: - main

if let bundleID = Bundle.main.bundleIdentifier,
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1
{
    exit(0)  // already running
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
