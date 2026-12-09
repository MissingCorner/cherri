import AppKit
import SwiftUI

/// Screen overlay mode: the live transcript as subtitles in a borderless
/// panel that floats above every other window (full-screen apps included).
/// Drag it anywhere, resize the container, change text size and color —
/// all remembered across launches.

enum SubtitleOverlayStyle {
    static let fontSizeKey = "overlayFontSize"
    static let colorKey = "overlayTextColor"
    /// How many earlier lines stay on screen above the latest one.
    static let retainedLinesKey = "overlayRetainedLines"
    static let defaultRetainedLines = 0
    static let retainedLinesRange = 0...5
    static let defaultFontSize = 30.0
    static let fontSizeRange = 14.0...96.0
    static let fontSizeStep = 2.0
    static let defaultColor = "#FFFFFF"
    static let presetColors = ["#FFFFFF", "#FFE14D", "#7CFC9A", "#6FE3FF", "#FF8AD8"]

    static var fontSize: Double {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: fontSizeKey) == nil
            ? defaultFontSize : defaults.double(forKey: fontSizeKey)
    }

    /// Shared by the overlay's − / + buttons and the menu commands.
    static func adjustFontSize(by delta: Double) {
        let next = min(max(fontSize + delta, fontSizeRange.lowerBound), fontSizeRange.upperBound)
        UserDefaults.standard.set(next, forKey: fontSizeKey)
    }
}

// MARK: - Panel controller

@MainActor
final class SubtitleOverlayController: NSObject {
    private static let frameName = "CherriSubtitleOverlay"
    private static let minSize = NSSize(width: 260, height: 64)

    private var panel: NSPanel?
    private var resizeOrigin: (mouse: NSPoint, frame: NSRect)?

    func setVisible(_ visible: Bool, state: AppState) {
        guard visible else {
            panel?.orderOut(nil)
            return
        }
        let panel = self.panel ?? makePanel(state: state)
        self.panel = panel
        // A saved position can point at a display that is no longer attached.
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            panel.setFrame(Self.defaultFrame(), display: false)
        }
        panel.orderFrontRegardless()
    }

    private func makePanel(state: AppState) -> NSPanel {
        // Non-activating: clicking or dragging the subtitles never pulls
        // focus (or the keyboard) away from the meeting app underneath.
        let panel = NSPanel(
            contentRect: Self.defaultFrame(),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false)
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = Self.minSize
        let hosting = NSHostingView(
            rootView: SubtitleOverlayView(store: state.captionStore, controller: self)
                .environmentObject(state))
        // The user sizes the container; the text must never resize the panel.
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.setFrameUsingName(Self.frameName)
        NotificationCenter.default.addObserver(
            self, selector: #selector(frameChanged(_:)),
            name: NSWindow.didMoveNotification, object: panel)
        NotificationCenter.default.addObserver(
            self, selector: #selector(frameChanged(_:)),
            name: NSWindow.didEndLiveResizeNotification, object: panel)
        return panel
    }

    /// Bottom-center of the main screen, like film subtitles.
    private static func defaultFrame() -> NSRect {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(visible.width * 0.6, 1100)
        return NSRect(x: visible.midX - width / 2, y: visible.minY + 48, width: width, height: 140)
    }

    @objc private func frameChanged(_ note: Notification) {
        panel?.saveFrame(usingName: Self.frameName)
    }

    // MARK: Resize grip (bottom-right corner; top-left stays put)

    func dragResize() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        if resizeOrigin == nil {
            resizeOrigin = (mouse, panel.frame)
        }
        guard let origin = resizeOrigin else { return }
        let width = max(Self.minSize.width, origin.frame.width + (mouse.x - origin.mouse.x))
        let height = max(Self.minSize.height, origin.frame.height - (mouse.y - origin.mouse.y))
        panel.setFrame(
            NSRect(x: origin.frame.minX, y: origin.frame.maxY - height, width: width, height: height),
            display: true)
    }

    func endResize() {
        resizeOrigin = nil
        panel?.saveFrame(usingName: Self.frameName)
    }

    // MARK: Custom color

    func pickCustomColor() {
        let picker = NSColorPanel.shared
        picker.showsAlpha = false
        picker.setTarget(self)
        picker.setAction(#selector(customColorPicked(_:)))
        if let hex = UserDefaults.standard.string(forKey: SubtitleOverlayStyle.colorKey),
           let color = NSColor(hex: hex) {
            picker.color = color
        }
        // Keep the picker reachable even where it overlaps the subtitles.
        if let panel { picker.level = panel.level + 1 }
        picker.orderFrontRegardless()
    }

    @objc private func customColorPicked(_ sender: NSColorPanel) {
        UserDefaults.standard.set(sender.color.hexString, forKey: SubtitleOverlayStyle.colorKey)
    }
}

// MARK: - Overlay view

struct SubtitleOverlayView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: CaptionStore
    let controller: SubtitleOverlayController

    @AppStorage(SubtitleOverlayStyle.fontSizeKey) private var fontSize = SubtitleOverlayStyle.defaultFontSize
    @AppStorage(SubtitleOverlayStyle.colorKey) private var colorHex = SubtitleOverlayStyle.defaultColor
    @AppStorage(SubtitleOverlayStyle.retainedLinesKey) private var retainedLines = SubtitleOverlayStyle.defaultRetainedLines
    @State private var hovering = false
    @State private var resizing = false

    private var showChrome: Bool { hovering || resizing }
    private var textColor: Color { Color(nsColor: NSColor(hex: colorHex) ?? .white) }

    /// The latest line plus however many earlier ones the user keeps (none
    /// by default). Meeting mode subtitles the other side (what you need to
    /// read); the in-person Live mode shows both directions, as its caption
    /// feed does.
    private var lines: [Caption] {
        let range = SubtitleOverlayStyle.retainedLinesRange
        let kept = min(max(retainedLines, range.lowerBound), range.upperBound)
        return Array(store.captions.filter { state.shownLiveMode || $0.speaker == .them }.suffix(1 + kept))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.black.opacity(showChrome ? 0.72 : 0.5))
            subtitles
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay {
            if showChrome {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.white.opacity(0.3), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
        .overlay(alignment: .topTrailing) {
            if showChrome { toolbar.padding(8) }
        }
        .overlay(alignment: .bottomTrailing) {
            if showChrome { resizeGrip }
        }
        .background(HoverTracker { hovering = $0 })
        .animation(.easeOut(duration: 0.15), value: showChrome)
    }

    // MARK: Subtitles — the latest line, with any kept earlier ones dimmed above

    private var subtitles: some View {
        let visible = lines
        return VStack(spacing: fontSize * 0.18) {
            if visible.isEmpty {
                Text(state.isRunning ? "Listening…" : "Subtitles appear here — drag to move")
                    .opacity(0.55)
            }
            ForEach(visible) { line in
                Text(line.text)
                    .opacity(line.id == visible.last?.id ? (line.isFinal ? 1.0 : 0.9) : 0.6)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .font(.system(size: fontSize, weight: .semibold, design: .rounded))
        .foregroundStyle(textColor)
        .shadow(color: .black.opacity(0.85), radius: 2, y: 1)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.2), value: visible.last?.id)
    }

    // MARK: Hover controls

    private var toolbar: some View {
        HStack(spacing: 8) {
            iconButton("minus", help: "Smaller text") {
                SubtitleOverlayStyle.adjustFontSize(by: -SubtitleOverlayStyle.fontSizeStep)
            }
            Text("\(Int(fontSize))")
                .font(.caption.monospacedDigit())
                .frame(minWidth: 20)
            iconButton("plus", help: "Larger text") {
                SubtitleOverlayStyle.adjustFontSize(by: SubtitleOverlayStyle.fontSizeStep)
            }

            separator

            ForEach(SubtitleOverlayStyle.presetColors, id: \.self) { hex in
                Button {
                    colorHex = hex
                } label: {
                    Circle()
                        .fill(Color(nsColor: NSColor(hex: hex) ?? .white))
                        .frame(width: 14, height: 14)
                        .overlay {
                            Circle().strokeBorder(
                                Color.white.opacity(hex == colorHex ? 1 : 0.25),
                                lineWidth: hex == colorHex ? 2 : 1)
                                .padding(-3)
                        }
                        .padding(3)
                }
                .buttonStyle(.plain)
            }
            iconButton("paintpalette", help: "Custom color…") {
                controller.pickCustomColor()
            }

            separator

            iconButton("xmark", help: "Hide the subtitle overlay") {
                state.overlayEnabled = false
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.75), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
    }

    private var separator: some View {
        Rectangle()
            .fill(Color.white.opacity(0.25))
            .frame(width: 1, height: 14)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .bold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var resizeGrip: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.white.opacity(0.85))
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        resizing = true
                        controller.dragResize()
                    }
                    .onEnded { _ in
                        controller.endResize()
                        resizing = false
                    })
            .help("Drag to resize")
    }
}

/// Hover tracking that works while Cherri is in the background — the
/// overlay sits over other apps, where SwiftUI's `onHover` stays quiet.
private struct HoverTracker: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onChange = onChange
    }

    final class TrackingView: NSView {
        var onChange: ((Bool) -> Void)?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))
        }

        override func mouseEntered(with event: NSEvent) { onChange?(true) }
        override func mouseExited(with event: NSEvent) { onChange?(false) }
        // Never intercept clicks: dragging and the buttons belong to SwiftUI.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - Hex colors

extension NSColor {
    convenience init?(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1)
    }

    var hexString: String {
        guard let rgb = usingColorSpace(.sRGB) else { return SubtitleOverlayStyle.defaultColor }
        return String(
            format: "#%02X%02X%02X",
            Int((rgb.redComponent * 255).rounded()),
            Int((rgb.greenComponent * 255).rounded()),
            Int((rgb.blueComponent * 255).rounded()))
    }
}
