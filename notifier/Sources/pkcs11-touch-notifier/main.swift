// Shows "Touch your security key" until killed. The PKCS#11 shim starts this just before a
// signature and kills it (SIGKILL) when the signature returns, so the panel lives exactly as long
// as the key is waiting for a touch. Below the headline it says what is being signed and who
// asked, when that can be worked out (see TouchContext), and how long until the key gives up.

import AppKit
import TouchContext

let headline = "Touch your security key"
let unexpectedHeadline = "Unexpected touch request"
let cancelledHeadline = "Request cancelled"

// Played when the panel appears, from /System/Library/Sounds. A light tap normally, something
// that sounds wrong when the requester is unexpected.
let sound = "Tink"
let unexpectedSound = "Basso"

// Don't show anything for signatures that finish without a touch (for example a cached touch
// policy): the shim kills us before the panel appears.
let showDelay = Duration.milliseconds(250)

// How long the YubiKey waits for a touch before refusing the signature. Set by its firmware;
// we're started when the signature starts, so we count from our own launch.
let touchTimeout = Duration.seconds(15)

// How long the "cancelled" panel stays before fading out.
let cancelledLinger = Duration.seconds(2)

// Backstop in case the shim never kills us.
let maxLifetime = Duration.seconds(60)

let panelWidth: CGFloat = 460
let cornerRadius: CGFloat = 22
let borderWidth: CGFloat = 4
let margin: CGFloat = 24
let padding: CGFloat = 22

// One pulse of the border and icon, roughly the rhythm of the YubiKey's blinking LED.
let pulsePeriod: CFTimeInterval = 0.7

let started = ContinuousClock.now

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

// Exit with our parent (ssh-pkcs11-helper), in case it dies without killing us. Once the parent
// is gone we are reparented to launchd (pid 1), so check after setting up the watch.
let parent = getppid()
let parentWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
parentWatch.setEventHandler { exit(0) }
parentWatch.resume()
if getppid() != parent || parent == 1 {
    exit(0)
}

// `--preview` shows a made-up request, for trying the panel out (`make demo`) and screenshots.
let preview = CommandLine.arguments.contains("--preview")

// Worked out now, while the client is still connected and git's signing buffer still exists.
let request = preview ? nil : currentRequest(helper: parent)
var context = request?.context ?? TouchContext()
if let request, request.otherClients > 0, let requester = context.requester {
    context.requester = "\(requester) (+\(request.otherClients) other)"
}
if preview {
    context = TouchContext(
        operation: "Sign commit “fix: handle empty input” in my-project",
        requester: "Claude Code (my-project) in Ghostty"
    )
} else {
    logRequest(request)
}

var panels: [TouchPanel] = []
var cancelled = false

// The client normally outlives us: it gets its signature only after the shim has killed us. If it
// exits first, it was stopped (Ctrl-C) while the key was still waiting.
let clientWatch = request?.chain.first.map { client in
    let watch = DispatchSource.makeProcessSource(identifier: client.pid, eventMask: .exit, queue: .main)
    watch.setEventHandler {
        MainActor.assumeIsolated { cancel(client: client) }
    }
    watch.resume()
    return watch
}

Task {
    try? await Task.sleep(for: showDelay)
    guard !cancelled else { return }
    // Every display, so it is in view whichever screen you are looking at.
    panels = NSScreen.screens.map { TouchPanel(on: $0, context: context) }
    for panel in panels {
        panel.show()
    }
    // Once, not per display. A system sound, so it follows the user's output device and volume.
    NSSound(named: context.unexpected ? unexpectedSound : sound)?.play()
    let announcement = ([context.unexpected ? unexpectedHeadline : headline] + [context.operation].compactMap(\.self))
        .joined(separator: ". ")
    NSAccessibility.post(
        element: panels.first?.window as Any,
        notification: .announcementRequested,
        userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue]
    )
}

// Counts down to the key's timeout, once a second.
Task {
    while true {
        let text: String
        if let left = secondsLeft() {
            text = cancelled ? "Key stops blinking in \(left) s" : "Times out in \(left) s"
        } else {
            text = cancelled ? "Key has stopped waiting" : "Timing out…"
        }
        for panel in panels {
            panel.setCountdown(text)
        }
        try? await Task.sleep(for: .milliseconds(250))
    }
}

Task {
    try? await Task.sleep(for: maxLifetime)
    exit(0)
}

app.run()

/// Whole seconds until the key gives up, or nil once it has.
func secondsLeft() -> Int? {
    let left = touchTimeout - (ContinuousClock.now - started)
    guard left > .zero else { return nil }
    return Int((Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18).rounded(.up))
}

@MainActor
func cancel(client: Proc) {
    guard !cancelled else { return }
    cancelled = true
    FileHandle.standardError.write(
        Data("pkcs11-touch-notifier: cancelled, \(client.name)[\(client.pid)] exited\n".utf8))
    for panel in panels {
        panel.showCancelled()
    }
    // The key keeps waiting until it times out, but nobody wants the signature any more.
    Task {
        try? await Task.sleep(for: panels.isEmpty ? .zero : cancelledLinger)
        for panel in panels {
            panel.window.animator().alphaValue = 0
        }
        try? await Task.sleep(for: .milliseconds(300))
        exit(0)
    }
}

/// One line per request in the agent's log (our stderr), a record of what asked for touches.
func logRequest(_ request: Request?) {
    var fields = ["pkcs11-touch-notifier:"]
    if let request, let client = request.chain.first {
        fields.append(request.context.operation ?? "unknown operation")
        fields.append("| \(request.context.requester ?? "unknown requester")")
        fields.append("| client \(client.name)[\(client.pid)]")
        if let session = client.env["CLAUDE_CODE_SESSION_ID"] {
            fields.append("claude-session \(session)")
        }
        if request.context.unexpected {
            fields.append("UNEXPECTED")
        }
    } else {
        fields.append("could not identify the requester")
    }
    FileHandle.standardError.write(Data((fields.joined(separator: " ") + "\n").utf8))
}

/// The panel on one display.
@MainActor
final class TouchPanel {
    let window: NSPanel
    private let icon = NSImageView()
    private let headlineLabel: NSTextField
    private let countdownLabel: NSTextField
    private let border = CALayer()

    init(on screen: NSScreen, context: TouchContext) {
        let color: NSColor = context.unexpected ? .systemRed : .controlAccentColor

        icon.image = NSImage(
            systemSymbolName: context.unexpected ? "exclamationmark.triangle.fill" : "key.fill",
            accessibilityDescription: nil
        )
        icon.symbolConfiguration = .init(pointSize: 40, weight: .semibold)
        icon.contentTintColor = color
        icon.wantsLayer = true
        icon.layer?.add(pulse(from: 1, to: 0.4), forKey: "pulse")
        icon.setContentHuggingPriority(.required, for: .horizontal)

        headlineLabel = label(context.unexpected ? unexpectedHeadline : headline, size: 22, weight: .bold)
        countdownLabel = label(" ", size: 13, weight: .medium, color: .secondaryLabelColor)
        countdownLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        var lines = [headlineLabel]
        if let operation = context.operation {
            lines.append(label(operation, size: 15, weight: .semibold))
        }
        if let requester = context.requester {
            lines.append(label(requester, size: 13, weight: .regular, color: .secondaryLabelColor))
        }
        lines.append(countdownLabel)
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3

        let row = NSStackView(views: [icon, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 18
        row.translatesAutoresizingMaskIntoConstraints = false

        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = cornerRadius
        background.layer?.masksToBounds = true
        background.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: padding),
            row.trailingAnchor.constraint(lessThanOrEqualTo: background.trailingAnchor, constant: -padding),
            row.topAnchor.constraint(equalTo: background.topAnchor, constant: padding),
            row.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -padding),
            background.widthAnchor.constraint(equalToConstant: panelWidth),
        ])
        background.layoutSubtreeIfNeeded()
        let size = NSSize(width: panelWidth, height: max(120, background.fittingSize.height))
        background.frame = NSRect(origin: .zero, size: size)

        // Border that pulses, drawn as its own layer so only it fades.
        border.frame = background.bounds
        border.cornerRadius = cornerRadius
        border.borderWidth = borderWidth
        border.borderColor = color.cgColor
        border.add(pulse(from: 1, to: 0.25), forKey: "pulse")
        background.layer?.addSublayer(border)

        window = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Above normal and full-screen windows, on every Space, never stealing focus or clicks.
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.contentView = background

        // Bottom-right corner, inside the visible frame so it clears the Dock.
        let area = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: area.maxX - size.width - margin, y: area.minY + margin))
    }

    /// Fades in. animator() rather than runAnimationGroup, whose closure older SDKs don't mark as
    /// safe to send between threads.
    func show() {
        window.alphaValue = 0
        window.orderFrontRegardless()
        window.animator().alphaValue = 1
    }

    func setCountdown(_ text: String) {
        countdownLabel.stringValue = text
    }

    /// Grey, still, and no longer asking for a touch.
    func showCancelled() {
        headlineLabel.stringValue = cancelledHeadline
        icon.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.layer?.removeAllAnimations()
        border.removeAllAnimations()
        border.borderColor = NSColor.secondaryLabelColor.cgColor
    }
}

@MainActor
func label(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor = .labelColor) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return label
}

func pulse(from: Double, to: Double) -> CABasicAnimation {
    let animation = CABasicAnimation(keyPath: "opacity")
    animation.fromValue = from
    animation.toValue = to
    animation.duration = pulsePeriod / 2
    animation.autoreverses = true
    animation.repeatCount = .infinity
    animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    return animation
}
