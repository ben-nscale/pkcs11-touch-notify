// Shows "Touch your security key" until killed. The PKCS#11 shim starts this just before a
// signature and kills it (SIGKILL) when the signature returns, so the panel lives exactly as long
// as the key is waiting for a touch.

import AppKit

let message = "Touch your security key"

// Don't show anything for signatures that finish without a touch (for example a cached touch
// policy): the shim kills us before the panel appears.
let showDelay = Duration.milliseconds(250)

// Backstop in case the shim never kills us.
let maxLifetime = Duration.seconds(60)

let panelSize = NSSize(width: 460, height: 120)
let cornerRadius: CGFloat = 22
let borderWidth: CGFloat = 4
let margin: CGFloat = 24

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

var panels: [NSPanel] = []

Task {
    try? await Task.sleep(for: showDelay)
    // Every display, so it is in view whichever screen you are looking at.
    panels = NSScreen.screens.map(makePanel)
    for panel in panels {
        panel.alphaValue = 0
        panel.orderFrontRegardless()
    }
    await NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.15
        for panel in panels {
            panel.animator().alphaValue = 1
        }
    }
    NSAccessibility.post(
        element: panels.first as Any,
        notification: .announcementRequested,
        userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
    )
}

Task {
    try? await Task.sleep(for: maxLifetime)
    exit(0)
}

app.run()

@MainActor
func makePanel(on screen: NSScreen) -> NSPanel {
    let panel = NSPanel(
        contentRect: NSRect(origin: .zero, size: panelSize),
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

    let bounds = NSRect(origin: .zero, size: panelSize)
    let background = NSVisualEffectView(frame: bounds)
    background.material = .hudWindow
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = cornerRadius
    background.layer?.masksToBounds = true

    // Accent-coloured border that pulses, drawn as its own layer so only it fades.
    let border = CALayer()
    border.frame = bounds
    border.cornerRadius = cornerRadius
    border.borderWidth = borderWidth
    border.borderColor = NSColor.controlAccentColor.cgColor
    border.add(pulse(from: 1, to: 0.25), forKey: "pulse")
    background.layer?.addSublayer(border)

    let icon = NSImageView()
    icon.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil)
    icon.symbolConfiguration = .init(pointSize: 40, weight: .semibold)
    icon.contentTintColor = .controlAccentColor
    icon.wantsLayer = true
    icon.layer?.add(pulse(from: 1, to: 0.4), forKey: "pulse")

    let label = NSTextField(labelWithString: message)
    label.font = .systemFont(ofSize: 24, weight: .bold)

    let row = NSStackView(views: [icon, label])
    row.orientation = .horizontal
    row.spacing = 18
    row.translatesAutoresizingMaskIntoConstraints = false
    background.addSubview(row)
    NSLayoutConstraint.activate([
        row.centerXAnchor.constraint(equalTo: background.centerXAnchor),
        row.centerYAnchor.constraint(equalTo: background.centerYAnchor),
    ])
    panel.contentView = background

    // Bottom-right corner, inside the visible frame so it clears the Dock.
    let area = screen.visibleFrame
    panel.setFrameOrigin(NSPoint(x: area.maxX - panelSize.width - margin, y: area.minY + margin))
    return panel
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
