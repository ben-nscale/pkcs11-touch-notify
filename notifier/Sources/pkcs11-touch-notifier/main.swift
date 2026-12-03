// Shows "Touch your security key" until killed. The PKCS#11 shim starts this just before a
// signature and kills it (SIGKILL) when the signature returns, so the panel lives exactly as long
// as the key is waiting for a touch. Below the headline it says what is being signed and who
// asked, when that can be worked out (see TouchContext).

import AppKit
import TouchContext

let headline = "Touch your security key"
let unexpectedHeadline = "Unexpected touch request"

// Don't show anything for signatures that finish without a touch (for example a cached touch
// policy): the shim kills us before the panel appears.
let showDelay = Duration.milliseconds(250)

// Backstop in case the shim never kills us.
let maxLifetime = Duration.seconds(60)

let panelWidth: CGFloat = 460
let cornerRadius: CGFloat = 22
let borderWidth: CGFloat = 4
let margin: CGFloat = 24
let padding: CGFloat = 22

// One pulse of the border and icon, roughly the rhythm of the YubiKey's blinking LED.
let pulsePeriod: CFTimeInterval = 0.7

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

// Worked out now, while the client is still connected and git's signing buffer still exists.
let request = currentRequest(helper: parent)
var context = request?.context ?? TouchContext()
if let request, request.otherClients > 0, let requester = context.requester {
    context.requester = "\(requester) (+\(request.otherClients) other)"
}
logRequest(request)

var panels: [NSPanel] = []

Task {
    try? await Task.sleep(for: showDelay)
    // Every display, so it is in view whichever screen you are looking at.
    panels = NSScreen.screens.map { makePanel(on: $0, context: context) }
    for panel in panels {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
    }
    await NSAnimationContext.runAnimationGroup { animation in
        animation.duration = 0.15
        for panel in panels {
            panel.animator().alphaValue = 1
        }
    }
    let announcement = ([context.unexpected ? unexpectedHeadline : headline] + [context.operation].compactMap(\.self))
        .joined(separator: ". ")
    NSAccessibility.post(
        element: panels.first as Any,
        notification: .announcementRequested,
        userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue]
    )
}

Task {
    try? await Task.sleep(for: maxLifetime)
    exit(0)
}

app.run()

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

@MainActor
func makePanel(on screen: NSScreen, context: TouchContext) -> NSPanel {
    let color: NSColor = context.unexpected ? .systemRed : .controlAccentColor

    let icon = NSImageView()
    icon.image = NSImage(
        systemSymbolName: context.unexpected ? "exclamationmark.triangle.fill" : "key.fill",
        accessibilityDescription: nil
    )
    icon.symbolConfiguration = .init(pointSize: 40, weight: .semibold)
    icon.contentTintColor = color
    icon.wantsLayer = true
    icon.layer?.add(pulse(from: 1, to: 0.4), forKey: "pulse")
    icon.setContentHuggingPriority(.required, for: .horizontal)

    var lines = [label(context.unexpected ? unexpectedHeadline : headline, size: 22, weight: .bold)]
    if let operation = context.operation {
        lines.append(label(operation, size: 15, weight: .semibold))
    }
    if let requester = context.requester {
        lines.append(label(requester, size: 13, weight: .regular, color: .secondaryLabelColor))
    }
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
    let border = CALayer()
    border.frame = background.bounds
    border.cornerRadius = cornerRadius
    border.borderWidth = borderWidth
    border.borderColor = color.cgColor
    border.add(pulse(from: 1, to: 0.25), forKey: "pulse")
    background.layer?.addSublayer(border)

    let panel = NSPanel(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    // Above normal and full-screen windows, on every Space, never stealing focus or clicks.
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.ignoresMouseEvents = true
    panel.contentView = background

    // Bottom-right corner, inside the visible frame so it clears the Dock.
    let area = screen.visibleFrame
    panel.setFrameOrigin(NSPoint(x: area.maxX - size.width - margin, y: area.minY + margin))
    return panel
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
