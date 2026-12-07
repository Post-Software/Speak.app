import Cocoa
import SwiftUI

/// A small floating pill that shows when Speak is listening or transcribing,
/// so it is obvious on screen (not only in the menu bar) that dictation is active.
final class RecordingIndicatorModel: ObservableObject {
    enum Phase: Equatable {
        case hidden
        case recording
        case transcribing
    }

    static let barCount = 18

    @Published var phase: Phase = .hidden
    @Published var levels: [CGFloat] = Array(repeating: 0, count: RecordingIndicatorModel.barCount)
    @Published var elapsed: TimeInterval = 0

    func push(level: CGFloat) {
        var next = levels
        next.removeFirst()
        next.append(max(0, min(1, level)))
        levels = next
    }

    func resetLevels() {
        levels = Array(repeating: 0, count: Self.barCount)
        elapsed = 0
    }
}

final class RecordingIndicatorController: NSObject, NSWindowDelegate {
    private static let positionKey = "recordingIndicatorOrigin"
    private static let panelSize = NSSize(width: 236, height: 48)

    private let model = RecordingIndicatorModel()
    private var panel: NSPanel?
    private var meterTimer: Timer?
    private var startedAt: Date?

    /// Returns the current microphone level in 0...1.
    var levelProvider: (() -> Float)?
    /// Called when the user clicks the stop button on the pill.
    var onStop: (() -> Void)?

    func showRecording() {
        model.resetLevels()
        model.phase = .recording
        startedAt = Date()
        presentPanel()
        startMetering()
    }

    func showTranscribing() {
        stopMetering()
        model.phase = .transcribing
        presentPanel()
    }

    func hide() {
        stopMetering()
        model.phase = .hidden
        panel?.orderOut(nil)
    }

    // MARK: - Panel

    private func presentPanel() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !panel.isVisible {
            panel.setFrameOrigin(initialOrigin(for: panel))
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.delegate = self

        let view = RecordingIndicatorView(model: model) { [weak self] in
            self?.onStop?()
        }
        let hosting = DraggableHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: Self.panelSize)
        panel.contentView = hosting
        return panel
    }

    /// Bottom-center of the screen with the mouse, unless the user dragged it somewhere else before.
    private func initialOrigin(for panel: NSPanel) -> NSPoint {
        if let stored = UserDefaults.standard.string(forKey: Self.positionKey) {
            let point = NSPointFromString(stored)
            let frame = NSRect(origin: point, size: panel.frame.size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
                return point
            }
        }

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(
            x: visible.midX - panel.frame.width / 2,
            y: visible.minY + 72
        )
    }

    func windowDidMove(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: Self.positionKey)
    }

    // MARK: - Metering

    private func startMetering() {
        stopMetering()
        let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let level = CGFloat(self.levelProvider?() ?? 0)
            self.model.push(level: level)
            if let startedAt = self.startedAt {
                self.model.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
    }
}

/// Lets the user drag the pill from anywhere and click the stop button without focusing Speak first.
private final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - SwiftUI view

struct RecordingIndicatorView: View {
    @ObservedObject var model: RecordingIndicatorModel
    var onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .recording:
                PulsingDot()
                LevelBars(levels: model.levels)
                Text(Self.format(model.elapsed))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                    .frame(width: 36, alignment: .trailing)
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.red))
                }
                .buttonStyle(PlainButtonStyle())
                .help("Stop recording")
            case .transcribing:
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle())
                    .scaleEffect(0.55)
                    .frame(width: 18, height: 18)
                Text("Transcribing…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
            case .hidden:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .frame(width: 236, height: 48)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.82))
                .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
        )
        .colorScheme(.dark)
    }

    static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct PulsingDot: View {
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 10, height: 10)
            .opacity(pulse ? 0.35 : 1.0)
            .animation(Animation.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
            .onAppear { pulse = true }
            .onDisappear { pulse = false }
    }
}

private struct LevelBars: View {
    let levels: [CGFloat]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 3, height: 3 + levels[index] * 21)
            }
        }
        .frame(height: 24)
        .animation(.linear(duration: 0.05), value: levels)
    }
}
