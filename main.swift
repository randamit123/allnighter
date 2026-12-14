// Allnighter: a menu bar toggle for `pmset disablesleep`.
// When on, the Mac never sleeps, even with the lid closed, so long-running
// work can continue overnight.

import AppKit

let pmset = "/usr/bin/pmset"

/// Returns true when `pmset -g` output reports `SleepDisabled 1`.
func parseSleepDisabled(_ pmsetOutput: String) -> Bool {
    for line in pmsetOutput.split(whereSeparator: \.isNewline) {
        let tokens = line.split(whereSeparator: \.isWhitespace)
        if tokens.first == "SleepDisabled" {
            return tokens.count > 1 && tokens[1] == "1"
        }
    }
    return false
}

/// Runs a command and returns its exit status and standard output.
func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let pipe = Pipe()
    process.standardOutput = pipe
    do {
        try process.run()
    } catch {
        return (-1, "")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

func isSleepDisabled() -> Bool {
    parseSleepDisabled(run(pmset, ["-g"]).output)
}

/// Sets `disablesleep` using the passwordless sudo rule installed by setup.sh,
/// falling back to the macOS administrator password dialog.
func setSleepDisabled(_ disabled: Bool) {
    let value = disabled ? "1" : "0"
    if run("/usr/bin/sudo", ["-n", pmset, "-a", "disablesleep", value]).status == 0 { return }
    let source = "do shell script \"\(pmset) -a disablesleep \(value)\" with administrator privileges"
    NSAppleScript(source: source)?.executeAndReturnError(nil)
}

if CommandLine.arguments.contains("--selftest") {
    let cases: [(input: String, expected: Bool)] = [
        (" SleepDisabled\t\t1\n sleep 1", true),
        (" SleepDisabled\t\t0\n", false),
        ("sleep 1\n", false),
        (" SleepDisabledFoo 1\n", false),
    ]
    for (input, expected) in cases where parseSleepDisabled(input) != expected {
        print("selftest failed for input: \(input.debugDescription)")
        exit(1)
    }
    print("selftest passed")
    exit(0)
}

/// A menu row that runs `onClick` when clicked outside `field`, and
/// highlights on hover like a normal menu item.
final class ClickableRow: NSStackView {
    var onClick: (() -> Void)?
    weak var field: NSView?
    private var hovered = false { didSet { needsDisplay = true } }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    private func inField(_ point: NSPoint) -> Bool { field?.frame.contains(point) ?? false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return inField(convert(point, from: superview)) ? hit : self
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if !inField(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard hovered else { return }
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let toggleItem = NSMenuItem(title: "", action: #selector(toggle), keyEquivalent: "")
    private let timedItem = NSMenuItem()
    private let hoursField = NSTextField(string: "2")

    /// When a timed lock-in ends; saved so it survives a relaunch.
    private var deadline: Date? {
        get { UserDefaults.standard.object(forKey: "deadline") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "deadline") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        toggleItem.target = self
        hoursField.target = self
        hoursField.action = #selector(lockInForHours) // Return in the field.
        hoursField.cell?.sendsActionOnEndEditing = false // Not when the menu just closes.
        hoursField.controlSize = .small
        hoursField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hoursField.widthAnchor.constraint(equalToConstant: 40).isActive = true
        hoursField.heightAnchor.constraint(equalToConstant: 17).isActive = true
        let labels = ["Lock in for", "hours"].map(NSTextField.init(labelWithString:))
        labels.forEach { $0.font = .menuFont(ofSize: 0) }
        let row = ClickableRow(views: [labels[0], hoursField, labels[1]])
        // Left inset lines the text up with standard menu item titles.
        row.edgeInsets = NSEdgeInsets(top: 3, left: 16, bottom: 3, right: 14)
        row.frame.size = row.fittingSize
        row.field = hoursField
        row.onClick = { [weak self] in self?.lockInForHours() }
        timedItem.view = row

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(toggleItem)
        menu.addItem(timedItem)
        statusItem.menu = menu
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    // Re-read the setting each time the menu opens, in case it changed elsewhere.
    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
    }

    private func hours() -> Double? {
        Double(hoursField.stringValue).flatMap { $0 > 0 ? $0 : nil }
    }

    @objc private func toggle() {
        setSleepDisabled(!isSleepDisabled())
        deadline = nil // Manual lock-in is indefinite; clock-out cancels any timer.
        refresh()
    }

    @objc private func lockInForHours() {
        guard let hours = hours() else { return NSSound.beep() }
        setSleepDisabled(true)
        guard isSleepDisabled() else { return } // Password dialog cancelled.
        deadline = Date().addingTimeInterval(hours * 3600)
        statusItem.menu?.cancelTracking()
        refresh()
    }

    private func refresh() {
        var on = isSleepDisabled()
        // End an expired timer; forget one if sleep was re-enabled elsewhere.
        if let end = deadline, !on || end <= Date() {
            if on { setSleepDisabled(false) }
            on = false
            deadline = nil
        }
        let minutesLeft = deadline.map { Int(($0.timeIntervalSinceNow / 60).rounded(.up)) }
        toggleItem.title = !on ? "Locked In Mode (never sleep)"
            : minutesLeft.map { "Clock Out (\($0 / 60)h \($0 % 60)m left)" } ?? "Clock Out (let it sleep)"
        timedItem.isHidden = on
        guard let button = statusItem.button else { return }
        button.image = NSImage(
            systemSymbolName: on ? "cup.and.saucer.fill" : "moon.zzz",
            accessibilityDescription: "Allnighter"
        )
        button.image?.isTemplate = true
        button.toolTip = on ? "Allnighter: on" : "Allnighter: off"
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
