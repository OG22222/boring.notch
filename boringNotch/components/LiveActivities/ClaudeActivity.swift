//
//  ClaudeActivity.swift
//  boringNotch
//
//  Shows what Claude Code is doing in the closed notch.
//
//  Claude Code hooks (configured in ~/.claude/settings.json) POST a tiny
//  JSON body — session id, event name, tool name, notification type — to a
//  listener bound to 127.0.0.1. Nothing else is sent: no prompts, no file
//  contents. The hooks are fire-and-forget, so the app being closed (or this
//  listener being off) never affects Claude Code.
//
//  Several sessions can run at once; the notch shows the most urgent one:
//  needs-you > working > error/done. Sessions that go quiet expire so the
//  mascot can't get stuck (an Esc-interrupted turn sends no Stop event).
//

import AppKit
import Combine
import Defaults
import Network
import SwiftUI

// MARK: - State

enum ClaudeActivityState: String, CaseIterable, Identifiable {
    case idle, working, needsInput, done, error

    var id: String { rawValue }

    var label: String {
        switch self {
        case .idle: "Idle"
        case .working: "Working"
        case .needsInput: "Needs you"
        case .done: "Done"
        case .error: "Error"
        }
    }
}

@MainActor
final class ClaudeActivityManager: ObservableObject {
    static let shared = ClaudeActivityManager()

    /// Loopback port the hook script posts to. Must match notch-ping.sh.
    static let port: UInt16 = 47823

    /// How long the done check / error X stays up.
    static let flashDuration: TimeInterval = 5
    /// A working session with no tool running and no events for this long is
    /// treated as finished (covers Esc-interrupted turns, which send no Stop).
    static let workingTimeout: TimeInterval = 120
    /// A tool can legitimately run for a long time (builds, tests) without
    /// any hook firing in between.
    static let toolRunningTimeout: TimeInterval = 600
    /// Someone walked away from a permission prompt; stop nagging eventually.
    static let needsInputTimeout: TimeInterval = 900
    /// Forget idle sessions entirely after this long.
    static let forgetTimeout: TimeInterval = 3600

    /// What the notch shows (respects the setting and the debug preview).
    @Published private(set) var displayState: ClaudeActivityState = .idle
    /// Debug preview from Settings; overrides live state while set.
    @Published var previewState: ClaudeActivityState? { didSet { recompute() } }
    @Published private(set) var isListening = false
    @Published private(set) var activeSessionCount = 0
    @Published private(set) var lastEventDescription: String?

    private struct Session {
        var phase: ClaudeActivityState = .idle
        var toolRunning = false
        var lastEvent = Date()
        var flashUntil: Date?
    }

    private var sessions: [String: Session] = [:]
    private var listener: NWListener?
    private var ticker: Timer?
    private var enabledObserver: Task<Void, Never>?
    private let queue = DispatchQueue(label: "boringNotch.claudeActivity.listener")

    private init() {
        enabledObserver = Task { [weak self] in
            for await enabled in Defaults.updates(.claudeActivityEnabled) {
                guard let self else { return }
                if enabled { self.start() } else { self.stop() }
            }
        }
    }

    // MARK: Lifecycle

    private func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // Bind to loopback only: nothing off this Mac can reach it.
            params.requiredLocalEndpoint = .hostPort(
                host: .ipv4(.loopback),
                port: NWEndpoint.Port(rawValue: Self.port)!
            )
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready: self?.isListening = true
                    case .failed(let error):
                        NSLog("ClaudeActivity listener failed: %@", "\(error)")
                        self?.isListening = false
                        self?.listener?.cancel()
                        self?.listener = nil
                    case .cancelled: self?.isListening = false
                    default: break
                    }
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            NSLog("ClaudeActivity could not start listener: %@", "\(error)")
        }

        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        ticker?.invalidate()
        ticker = nil
        sessions.removeAll()
        isListening = false
        recompute()
    }

    // MARK: Networking (tiny HTTP/1.1, POST only)

    nonisolated private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
        // Never let a half-open client hold a connection open.
        queue.asyncAfter(deadline: .now() + 3) { connection.cancel() }
    }

    nonisolated private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }

            if let body = Self.completeBody(in: buffer) {
                let response = "HTTP/1.1 204 No Content\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                if let event = ClaudeHookEvent(json: body) {
                    Task { @MainActor in self?.handle(event) }
                }
                return
            }

            if error != nil || isComplete || buffer.count > 16_384 {
                connection.cancel()
                return
            }
            self?.receive(on: connection, buffer: buffer)
        }
    }

    /// Returns the body once headers and Content-Length bytes have arrived.
    nonisolated private static func completeBody(in buffer: Data) -> Data? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headers = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self).lowercased()
        var length = 0
        for line in headers.split(separator: "\r\n") where line.hasPrefix("content-length:") {
            length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let body = buffer[headerEnd.upperBound...]
        guard body.count >= length else { return nil }
        return Data(body.prefix(length))
    }

    // MARK: State machine

    func handle(_ event: ClaudeHookEvent) {
        guard Defaults[.claudeActivityEnabled] else { return }
        let now = Date()
        var session = sessions[event.sessionID] ?? Session()
        session.lastEvent = now

        switch event.name {
        case "SessionStart":
            session.phase = .idle
            session.toolRunning = false
        case "UserPromptSubmit":
            session.phase = .working
            session.toolRunning = false
            session.flashUntil = nil
        case "PreToolUse":
            session.phase = .working
            session.toolRunning = true
            session.flashUntil = nil
        case "PostToolUse", "PostToolUseFailure":
            // A failed tool (grep with no matches, a failing test) is normal
            // mid-turn; Claude keeps working. Only API errors show red.
            session.phase = .working
            session.toolRunning = false
            session.flashUntil = nil
        case "PermissionRequest":
            session.phase = .needsInput
            session.toolRunning = false
        case "Notification":
            switch event.notificationType {
            case "permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input":
                session.phase = .needsInput
                session.toolRunning = false
            case "idle_prompt":
                // Claude is sitting at the input box. Clears interrupted turns.
                if session.flashUntil == nil {
                    session.phase = .idle
                    session.toolRunning = false
                }
            default:
                break
            }
        case "Stop":
            session.phase = .done
            session.toolRunning = false
            session.flashUntil = now.addingTimeInterval(Self.flashDuration)
        case "StopFailure":
            session.phase = .error
            session.toolRunning = false
            session.flashUntil = now.addingTimeInterval(Self.flashDuration)
        case "SessionEnd":
            sessions[event.sessionID] = nil
            lastEventDescription = event.name
            recompute()
            return
        default:
            break
        }

        sessions[event.sessionID] = session
        lastEventDescription = [event.name, event.toolName].compactMap { $0 }.joined(separator: " · ")
        recompute()
    }

    private func tick() {
        let now = Date()
        for (id, var session) in sessions {
            let quiet = now.timeIntervalSince(session.lastEvent)
            switch session.phase {
            case .done, .error:
                if let until = session.flashUntil, now >= until {
                    session.phase = .idle
                    session.flashUntil = nil
                }
            case .working:
                let limit = session.toolRunning ? Self.toolRunningTimeout : Self.workingTimeout
                if quiet > limit {
                    session.phase = .idle
                    session.toolRunning = false
                }
            case .needsInput:
                if quiet > Self.needsInputTimeout { session.phase = .idle }
            case .idle:
                if quiet > Self.forgetTimeout {
                    sessions[id] = nil
                    continue
                }
            }
            sessions[id] = session
        }
        recompute()
    }

    private func recompute() {
        let phases = sessions.values.map(\.phase)
        activeSessionCount = phases.filter { $0 != .idle }.count

        let live: ClaudeActivityState
        if phases.contains(.needsInput) { live = .needsInput }
        else if phases.contains(.working) { live = .working }
        else if phases.contains(.error) { live = .error }
        else if phases.contains(.done) { live = .done }
        else { live = .idle }

        let next: ClaudeActivityState
        if let previewState { next = previewState }
        else if Defaults[.claudeActivityEnabled] { next = live }
        else { next = .idle }

        if next != displayState { displayState = next }
    }
}

/// The only fields we read from a hook payload. Anything else in the body is
/// ignored, and the hook script doesn't send anything else anyway.
struct ClaudeHookEvent {
    let sessionID: String
    let name: String
    let toolName: String?
    let notificationType: String?

    init?(json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        func field(_ key: String, max: Int) -> String? {
            guard let value = object[key] as? String, !value.isEmpty, value.count <= max else { return nil }
            return value
        }
        guard let sessionID = field("session_id", max: 128),
              let name = field("hook_event_name", max: 64)
        else { return nil }
        self.sessionID = sessionID
        self.name = name
        self.toolName = field("tool_name", max: 128)
        self.notificationType = field("notification_type", max: 64)
    }
}

// MARK: - Closed-notch view

/// Laid out like `NotificationLiveActivity`: mascot left of the camera
/// cutout, a black spacer across it, indicator on the right. Both sides use
/// the album-art size so the notch never gets taller than it is for music.
struct ClaudeLiveActivity: View {
    @EnvironmentObject private var vm: BoringViewModel
    let state: ClaudeActivityState

    private var itemSize: CGFloat { max(0, vm.effectiveClosedNotchHeight - 12) }

    var body: some View {
        // Both side slots share one width so the black centre stays exactly
        // over the camera cutout.
        let slot = ClawdSprite.slotWidth(for: itemSize)
        HStack {
            ClawdSprite(state: state, height: itemSize)
                .frame(width: slot, height: itemSize)

            Rectangle()
                .fill(.black)
                .frame(width: vm.closedNotchSize.width - cornerRadiusInsets.closed.top)

            ClaudeIndicator(state: state, size: itemSize)
                .frame(width: slot, height: itemSize)
        }
        .frame(height: vm.effectiveClosedNotchHeight)
    }
}

/// Clawd, drawn from the same 11×8 pixel grid as clawd.png, so it stays
/// razor sharp at any notch size and its eyes, arms and legs can animate.
/// Every rectangle lands on whole device pixels; nothing is resampled.
struct ClawdSprite: View {
    let state: ClaudeActivityState
    let height: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    static let bodyColor = Color(red: 204 / 255, green: 123 / 255, blue: 94 / 255)
    static let cols = 11
    static let rows = 8
    /// Source cells are a touch taller than wide (terminal-cell aspect).
    static let cellAspect: CGFloat = 1.1

    /// Width of each side slot in the closed notch: wide enough for the
    /// sprite, rounded up so layout and chin width agree.
    static func slotWidth(for height: CGFloat) -> CGFloat {
        ceil(height / CGFloat(rows) / cellAspect * CGFloat(cols)) + 2
    }

    struct Pose {
        var eyeDX: Int = 0          // device px
        var eyeDY: Int = 0          // device px
        var eyeOpen: CGFloat = 1    // 1 open … 0.25 blink / squint
        var leftArmLift = 0         // cells (+ up, − droop)
        var rightArmLift = 0
        var liftedLegs: Set<Int> = []   // leg columns drawn one row short
        var y: CGFloat = 0          // points (+ down)
        var x: CGFloat = 0          // points
    }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let pose = reduceMotion ? Pose() : Self.pose(for: state, at: context.date.timeIntervalSinceReferenceDate)
            Canvas(rendersAsynchronously: false) { ctx, size in
                draw(pose, in: ctx, size: size)
            }
        }
    }

    // MARK: Drawing

    private func draw(_ pose: Pose, in ctx: GraphicsContext, size: CGSize) {
        let s = max(displayScale, 1)
        // Whole device pixels per cell.
        let rowPx = max(1, floor(height * s / CGFloat(Self.rows)))
        let colPx = max(1, (rowPx / Self.cellAspect).rounded())
        let spriteW = colPx * CGFloat(Self.cols), spriteH = rowPx * CGFloat(Self.rows)
        let originX = floor((size.width * s - spriteW) / 2 + pose.x * s)
        let originY = floor((size.height * s - spriteH) / 2 + pose.y * s)

        func rect(_ c: CGFloat, _ r: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: (originX + c * colPx) / s, y: (originY + r * rowPx) / s,
                   width: w * colPx / s, height: h * rowPx / s)
        }
        let fill = GraphicsContext.Shading.color(Self.bodyColor)

        // Head + torso rows 0-5, cols 1-9.
        ctx.fill(Path(rect(1, 0, 9, 6)), with: fill)
        // Arms: two rows tall, normally rows 2-3.
        ctx.fill(Path(rect(0, CGFloat(2 - pose.leftArmLift), 1, 2)), with: fill)
        ctx.fill(Path(rect(10, CGFloat(2 - pose.rightArmLift), 1, 2)), with: fill)
        // Legs: cols 1, 3, 7, 9, rows 6-7 (one row when lifted).
        for leg in [1, 3, 7, 9] {
            let h: CGFloat = pose.liftedLegs.contains(leg) ? 1 : 2
            ctx.fill(Path(rect(CGFloat(leg), 6, 1, h)), with: fill)
        }
        // Eyes: one cell each at cols 2 and 8, row 2. Blinks/squints shrink
        // toward the middle, snapped to whole pixels.
        let eyeH = max(1, (rowPx * pose.eyeOpen).rounded())
        for col in [2, 8] {
            let x = originX + CGFloat(col) * colPx + CGFloat(pose.eyeDX)
            let y = originY + 2 * rowPx + floor((rowPx - eyeH) / 2) + CGFloat(pose.eyeDY)
            ctx.fill(Path(CGRect(x: x / s, y: y / s, width: colPx / s, height: eyeH / s)),
                     with: .color(.black))
        }
    }

    // MARK: Animation

    /// Pose as a pure function of time, so there's no animation state to
    /// get stuck. Movement stays within ±3pt so it never leaves the pill.
    static func pose(for state: ClaudeActivityState, at t: TimeInterval) -> Pose {
        var p = Pose()
        func cycle(_ period: Double) -> Double { t.truncatingRemainder(dividingBy: period) / period }

        switch state {
        case .working:
            // Thinking: gentle bob, feet shuffling, eyes drifting up and
            // across as if pondering, the odd blink.
            p.y = (sin(t * 2 * .pi / 1.4) * 1.0).rounded()
            p.liftedLegs = cycle(0.8) < 0.5 ? [1, 7] : [3, 9]
            let look = cycle(4.0)
            if look < 0.25 { p.eyeDX = 0; p.eyeDY = 0 }
            else if look < 0.5 { p.eyeDX = 1; p.eyeDY = -1 }
            else if look < 0.75 { p.eyeDX = -1; p.eyeDY = -1 }
            else { p.eyeDX = 0; p.eyeDY = -1 }
            if cycle(3.3) > 0.95 { p.eyeOpen = 0.25 }

        case .needsInput:
            // Waiting on you: hops with feet tucked and waves both arms.
            let hop = cycle(0.9)
            if hop < 0.4 {
                p.y = -(sin(hop / 0.4 * .pi) * 3).rounded()
                p.liftedLegs = [1, 3, 7, 9]
            }
            let wave = cycle(0.6) < 0.5
            p.leftArmLift = wave ? 1 : 0
            p.rightArmLift = wave ? 0 : 1

        case .done:
            // Finished: happy squint, arms up, little celebration hops.
            let hop = cycle(0.6)
            if hop < 0.45 {
                p.y = -(sin(hop / 0.45 * .pi) * 2.5).rounded()
                p.liftedLegs = [1, 3, 7, 9]
            }
            p.leftArmLift = 1
            p.rightArmLift = 1
            p.eyeOpen = 0.4
            p.eyeDY = -1

        case .error:
            // Something broke: arms droop, eyes go flat, a short shiver.
            p.leftArmLift = -1
            p.rightArmLift = -1
            p.eyeOpen = 0.3
            p.eyeDY = 1
            if cycle(1.5) < 0.3 { p.x = cycle(0.1) < 0.5 ? -1 : 1 }

        case .idle:
            break
        }
        return p
    }
}

struct ClaudeIndicator: View {
    let state: ClaudeActivityState
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let claudeOrange = Color(red: 0.851, green: 0.467, blue: 0.341) // #D97757
    static let amber = Color(red: 1.0, green: 0.722, blue: 0.0)            // #FFB800

    var body: some View {
        ZStack {
            switch state {
            case .working:
                workingDots
            case .needsInput:
                needsInputPulse
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .resizable().scaledToFit()
                    .frame(width: size * 0.7, height: size * 0.7)
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            case .error:
                Image(systemName: "xmark.circle.fill")
                    .resizable().scaledToFit()
                    .frame(width: size * 0.7, height: size * 0.7)
                    .foregroundStyle(.red)
                    .transition(.scale.combined(with: .opacity))
            case .idle:
                EmptyView()
            }
        }
        .animation(.smooth(duration: 0.25), value: state)
    }

    /// Claude Code's own terminal spinner: the star glyph breathes
    /// · ✢ ✳ ✶ ✻ ✽ and back again, in Claude orange.
    static let spinnerFrames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

    private var workingDots: some View {
        TimelineView(.periodic(from: .now, by: 0.12)) { context in
            let frames = Self.spinnerFrames
            let i = reduceMotion ? 3 : Int(context.date.timeIntervalSinceReferenceDate / 0.12) % frames.count
            Text(frames[i])
                .font(.system(size: size * 0.85, weight: .bold, design: .monospaced))
                .foregroundStyle(Self.claudeOrange)
                .frame(width: size, height: size)
                .minimumScaleFactor(0.5)
        }
    }

    /// Amber dot with an expanding ring, like the notification pulse.
    private var needsInputPulse: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let phase = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.2) / 1.2
            ZStack {
                Circle()
                    .stroke(Self.amber, lineWidth: 1.5)
                    .scaleEffect(1 + phase * 0.8)
                    .opacity(0.8 * (1 - phase))
                    .frame(width: size * 0.5, height: size * 0.5)
                Circle()
                    .fill(Self.amber)
                    .frame(width: size * 0.38, height: size * 0.38)
            }
        }
    }
}
