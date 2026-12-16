import AppKit
import ApplicationServices

// MARK: - Paths & settings

let home = FileManager.default.homeDirectoryForCurrentUser
let baseDir = home.appendingPathComponent(".claude/touchbar")
let sessionsDir = baseDir.appendingPathComponent("sessions")
let disabledFlag = baseDir.appendingPathComponent("disabled")
let launchAgent = home.appendingPathComponent("Library/LaunchAgents/com.claude.touchbar.plist")
let defaults = UserDefaults.standard

let claudeOrange = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)

let logFile = baseDir.appendingPathComponent("app.log")
func tlog(_ msg: String) {
    let line = "\(Date()) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: logFile) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
    else { try? line.write(to: logFile, atomically: true, encoding: .utf8) }
}

func isEnabled() -> Bool { !FileManager.default.fileExists(atPath: disabledFlag.path) }
func setEnabled(_ on: Bool) {
    if on { try? FileManager.default.removeItem(at: disabledFlag) }
    else { FileManager.default.createFile(atPath: disabledFlag.path, contents: Data()) }
}

// MARK: - DFRFoundation (C functions, resolved at runtime)

private let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW)
func dfrSetPresence(_ id: String, _ on: Bool) {
    typealias F = @convention(c) (CFString, Bool) -> Void
    if let s = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") { unsafeBitCast(s, to: F.self)(id as CFString, on) }
}
func dfrShowCloseBox(_ on: Bool) {
    typealias F = @convention(c) (Bool) -> Void
    if let s = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") { unsafeBitCast(s, to: F.self)(on) }
}

// MARK: - Session model

struct Session {
    var id = "", project = "", branch = "", cwd = "", state = "ready", activity = "", detail = ""
    var prompt = "", model = "", term = ""
    var ctx = 0, out = 0, inp = 0, tools = 0, turnTools = 0, agents = 0, pid = 0
    var updated = 0.0, turnStart = 0.0, turnEnd = 0.0, waitSince = 0.0
    var decision = ""
    var questions: [Question] = []

    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? String else { return nil }
        func s(_ k: String) -> String { d[k] as? String ?? "" }
        func i(_ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
        func f(_ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }
        self.id = id; project = s("project"); branch = s("branch"); cwd = s("cwd"); state = s("state")
        activity = s("activity"); detail = s("detail"); prompt = s("prompt"); model = s("model"); term = s("term")
        ctx = i("ctx"); out = i("out"); inp = i("inp"); tools = i("tools"); turnTools = i("turnTools")
        agents = i("agents"); pid = i("pid")
        updated = f("updated"); turnStart = f("turnStart"); turnEnd = f("turnEnd"); waitSince = f("waitSince")
        decision = s("decision")
        questions = (d["questions"] as? [[String: Any]] ?? []).map {
            Question(q: $0["q"] as? String ?? "", header: $0["h"] as? String ?? "",
                     opts: $0["opts"] as? [String] ?? [], multi: $0["multi"] as? Bool ?? false)
        }
    }

    var needsYou: Bool { state == "waiting" }
    var active: Bool { ["thinking", "working", "compacting"].contains(state) }
}

/// Color that stands for a session state (status pill and other-sessions badge).
func stateColor(_ state: String, pulse: CGFloat) -> NSColor {
    switch state {
    case "waiting": return NSColor.systemRed.withAlphaComponent(pulse)
    case "working": return .systemBlue
    case "thinking": return claudeOrange
    case "compacting": return .systemPurple
    case "done": return NSColor.systemGreen.withAlphaComponent(0.85)
    case "idle": return NSColor.systemYellow.withAlphaComponent(0.8)
    default: return NSColor(white: 0.35, alpha: 1)
    }
}

struct Question { let q: String; let header: String; let opts: [String]; let multi: Bool }

struct Btn { let label: String; let key: String; let color: NSColor; let action: String }

func processAlive(_ pid: Int) -> Bool {
    if pid <= 0 { return true }
    return kill(pid_t(pid), 0) == 0 || errno == EPERM
}

func loadSessions() -> [Session] {
    let fm = FileManager.default
    guard let files = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else { return [] }
    var out: [Session] = []
    let now = Date().timeIntervalSince1970
    for url in files where url.pathExtension == "json" {
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let s = Session(obj) else { continue }
        // Drop sessions whose Claude process died, or that are ancient with no pid.
        if !processAlive(s.pid) || (s.pid == 0 && now - s.updated > 6 * 3600) {
            try? fm.removeItem(at: url); continue
        }
        // Hide forgotten sessions (e.g. IDE background processes that never exit). The file stays,
        // so the session shows up again on its next event.
        if !s.needsYou && !s.active && now - s.updated > 12 * 3600 { continue }
        out.append(s)
    }
    return out.sorted { $0.updated > $1.updated }
}

// MARK: - Formatting

func fmtTokens(_ n: Int) -> String {
    let d = Double(n)
    if d >= 1_000_000 { return String(format: "%.2fM", d / 1_000_000) }
    if d >= 10_000 { return String(format: "%.0fk", d / 1000) }
    if d >= 1000 { return String(format: "%.1fk", d / 1000) }
    return "\(n)"
}

func fmtDuration(_ t: Double) -> String {
    let s = max(0, Int(t))
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

func prettyModel(_ m: String) -> String {
    if m.isEmpty { return "Claude" }
    var parts = m.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init)
    parts = parts.filter { !($0.count == 8 && Int($0) != nil) }  // drop date stamps
    guard let name = parts.first else { return m }
    let ver = parts.dropFirst().joined(separator: ".")
    return name.prefix(1).uppercased() + name.dropFirst() + (ver.isEmpty ? "" : " " + ver)
}

// MARK: - Claude spark icon

func drawSpark(in r: NSRect, color: NSColor, phase: CGFloat = 0) {
    let c = NSPoint(x: r.midX, y: r.midY)
    let R = min(r.width, r.height) / 2
    color.setStroke()
    let n = 12
    for i in 0..<n {
        let a = CGFloat(i) / CGFloat(n) * 2 * .pi + 0.26 + phase
        let len = R * (i % 3 == 0 ? 1.0 : (i % 2 == 0 ? 0.74 : 0.86))
        let p = NSBezierPath()
        p.lineWidth = max(1.2, R * 0.2)
        p.lineCapStyle = .round
        p.move(to: NSPoint(x: c.x + cos(a) * R * 0.12, y: c.y + sin(a) * R * 0.12))
        p.line(to: NSPoint(x: c.x + cos(a) * (len - p.lineWidth / 2), y: c.y + sin(a) * (len - p.lineWidth / 2)))
        p.stroke()
    }
}

func sparkImage(_ size: CGFloat, color: NSColor, template: Bool = false) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
        drawSpark(in: r.insetBy(dx: 1, dy: 1), color: color); return true
    }
    img.isTemplate = template
    return img
}

// MARK: - Pixel mascot

/// Draws the little Claude block creature. 11 x 5 pixel grid, origin = bottom-left of feet.
func drawMascot(at o: NSPoint, p: CGFloat, facing: CGFloat, legFrame: Int, arms: Int, blink: Bool, sitting: Bool,
                lookUp: Bool = false) {
    func px(_ c: CGFloat, _ r: CGFloat, _ color: NSColor, w: CGFloat = 1, h: CGFloat = 1) {
        let col = facing < 0 ? 11 - c - w : c   // mirror when facing left
        color.setFill()
        NSRect(x: o.x + col * p, y: o.y + (5 - r - h) * p, width: w * p, height: h * p).fill()
    }
    let top: CGFloat = sitting ? 1 : 0
    // body
    px(1, top, claudeOrange, w: 9, h: 4)
    // arms: 0 = down/side, 1 = left up, 2 = right up, 3 = both up
    px(0, arms & 1 != 0 ? top : top + 2, claudeOrange)
    px(10, arms & 2 != 0 ? top : top + 2, claudeOrange)
    // eyes (look toward travel direction)
    let eyeH: CGFloat = blink ? 0.3 : 1
    let shift: CGFloat = facing != 0 ? 1 : 0
    let up: CGFloat = lookUp ? 0.6 : 0
    px(3 + shift, top + 1 - up + (1 - eyeH), .black, h: eyeH)
    px(6 + shift, top + 1 - up + (1 - eyeH), .black, h: eyeH)
    // legs
    if !sitting {
        let cols: [CGFloat] = legFrame == 0 ? [1, 3, 7, 9] : [2, 4, 6, 8]
        for c in cols { px(c, 4, claudeOrange) }
    }
}

/// Hammer held at `hand`. Angle in radians: 0 = pointing right, pi/2 = straight up.
func drawHammer(hand: NSPoint, angle: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform()
    t.translateX(by: hand.x, yBy: hand.y)
    t.rotate(byRadians: angle)
    t.concat()
    NSColor(srgbRed: 0.72, green: 0.52, blue: 0.30, alpha: 1).setFill()
    NSRect(x: -3, y: -1.25, width: 14, height: 2.5).fill()
    NSColor(white: 0.82, alpha: 1).setFill()
    NSRect(x: 10, y: -5, width: 6, height: 10).fill()
    NSGraphicsContext.restoreGraphicsState()
}

func mascotImage(_ size: CGFloat) -> NSImage {
    NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
        let p = floor(r.width / 11)
        drawMascot(at: NSPoint(x: (r.width - 11 * p) / 2, y: (r.height - 5 * p) / 2), p: p, facing: 0,
                   legFrame: 0, arms: 0, blink: false, sitting: false)
        return true
    }
}

// MARK: - The Touch Bar view

final class ClaudeBarView: NSView {
    var sessions: [Session] = []
    var index = 0
    var showSessionBadge = true
    var zones: [(NSRect, String)] = []
    var onTap: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    var current: Session? { sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)] }

    // Interaction state
    var replyUntil = 0.0, interruptUntil = 0.0
    var answeredKey = ""
    var qIndex = 0, qKey = ""
    var flashAction = "", flashUntil = 0.0
    var notice = "", noticeUntil = 0.0
    func showNotice(_ t: String) { notice = t; noticeUntil = Date().timeIntervalSince1970 + 6; needsDisplay = true }

    func buttons(for s: Session, now: Double) -> [Btn] {
        let green = NSColor.systemGreen.withAlphaComponent(0.85), blue = NSColor.systemBlue
        let red = NSColor.systemRed.withAlphaComponent(0.85), gray = NSColor(white: 0.3, alpha: 1)
        let termBtn = Btn(label: "Terminal", key: "", color: gray, action: "term")
        if s.needsYou {
            if answeredKey == "\(s.id)|\(s.updated)" { return [] }
            switch s.decision {
            case "question":
                let key = "\(s.id)|\(s.waitSince)"
                if qKey != key { qKey = key; qIndex = 0 }
                if qIndex < s.questions.count {
                    let q = s.questions[qIndex]
                    if q.multi || q.opts.isEmpty {
                        return [Btn(label: "Multi-select — answer in terminal", key: "", color: gray, action: "term")]
                    }
                    var b: [Btn] = []
                    for (i, o) in q.opts.prefix(5).enumerated() {
                        b.append(Btn(label: o, key: "\(i + 1)", color: i == 0 ? blue : gray, action: "q:\(i + 1)"))
                    }
                    return b
                }
                return [Btn(label: "Submit answers", key: "⏎", color: green, action: "qsubmit"), termBtn]
            case "plan":
                return [Btn(label: "Approve", key: "1", color: green, action: "d:1"),
                        Btn(label: "Approve, review edits", key: "2", color: blue, action: "d:2"),
                        Btn(label: "Keep planning", key: "3", color: gray, action: "d:3")]
            default:
                return [Btn(label: "Yes", key: "1", color: green, action: "d:1"),
                        Btn(label: "Always", key: "2", color: blue, action: "d:2"),
                        Btn(label: "No", key: "esc", color: red, action: "d:esc"), termBtn]
            }
        }
        if now < interruptUntil && s.active {
            return [Btn(label: "■ Interrupt Claude", key: "esc", color: red, action: "k:esc"),
                    Btn(label: "Cancel", key: "", color: gray, action: "close")]
        }
        if now < replyUntil && ["done", "idle", "ready"].contains(s.state) {
            return [Btn(label: "Continue", key: "", color: green, action: "t:continue"),
                    Btn(label: "Yes", key: "", color: blue, action: "t:yes"),
                    Btn(label: "No", key: "", color: gray, action: "t:no"),
                    Btn(label: "OK, thanks", key: "", color: gray, action: "t:ok, thanks"),
                    Btn(label: "✕", key: "", color: gray, action: "close")]
        }
        return []
    }

    // Mascot animation state
    private var mx: CGFloat = 30
    private var mdir: CGFloat = 1
    private var lastT = 0.0
    private var lastWorking = 0.0
    private var swings = 0.0   // hammer swings made on the current wall (fraction = swing in progress)

    /// Thinking: stands still, looks up, with a thought bubble on whichever side has room.
    private func drawThinking(_ lane: NSRect, p: CGFloat, now: Double) {
        let mw = 11 * p, bubbleW: CGFloat = 28
        let side: CGFloat = mx + mw + 8 + bubbleW <= lane.maxX ? 1 : -1
        let blink = now.truncatingRemainder(dividingBy: 3.1) < 0.15
        drawMascot(at: NSPoint(x: round(mx), y: 1 + CGFloat(round(sin(now * 2) + 1) / 2)), p: p, facing: side,
                   legFrame: 0, arms: 0, blink: blink, sitting: false, lookUp: true)

        let edge = side > 0 ? mx + mw : mx   // mascot's side the bubble floats on
        NSColor(white: 0.9, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: edge + side * 2 - 1.5, y: 17, width: 3, height: 3)).fill()
        let b = NSRect(x: side > 0 ? edge + 6 : edge - 6 - bubbleW, y: 18, width: bubbleW, height: 11)
        NSBezierPath(roundedRect: b, xRadius: 5.5, yRadius: 5.5).fill()
        let lit = Int(now * 2.5) % 4   // dots appear one by one
        for k in 0..<3 {
            NSColor(white: k < lit ? 0.15 : 0.72, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: b.minX + 5 + CGFloat(k) * 7, y: b.midY - 2, width: 4, height: 4)).fill()
        }
    }

    /// Working: the mascot hammers a brick wall together, column by column from the right,
    /// stepping back as it grows. Thinking pauses the work and leaves the wall standing. A finished wall gets a short cheer, then the next one starts.
    private func drawBuilding(_ lane: NSRect, p: CGFloat, dt: Double, thinking: Bool, now: Double) {
        let mw = 11 * p, brickW: CGFloat = 14, brickH: CGFloat = 7
        let cols = 8, rows = 2, hitsPerBrick = 2
        let total = cols * rows * hitsPerBrick, impact = 0.8
        if thinking && swings == 0 { drawThinking(lane, p: p, now: now); return }
        func colX(_ c: Int) -> CGFloat { lane.maxX - 4 - brickW * CGFloat(c + 1) }

        // Walk to the column being built, then swing.
        let column = min(Int(swings) / (rows * hitsPerBrick), cols - 1)
        let dist = colX(column) - 2 - mw - mx
        let walking = !thinking && abs(dist) > 0.5
        if walking {
            let step = min(abs(dist), 75 * CGFloat(dt))
            mx += dist < 0 ? -step : step
            mdir = dist < -brickW - 1 ? -1 : 1   // small steps back keep facing the wall
        } else if !thinking || swings >= Double(total) {   // a started cheer always finishes
            mdir = 1
            swings += dt * 2
            if swings >= Double(total) + 2.5 { swings = 0 }
        }
        let cheering = swings >= Double(total)
        let u = swings.truncatingRemainder(dividingBy: 1)
        let hits = min(total, Int(swings) + (u >= impact ? 1 : 0))

        // Wall: finished bricks, plus the current one sticking out until it is hammered down.
        let current = min(Int(swings), total - 1) / hitsPerBrick
        var currentTop: CGFloat = 0
        for b in 0...current {
            let left = max(0, hitsPerBrick * (b + 1) - hits)
            let y = 1 + CGFloat(b % rows) * brickH + CGFloat(left) * 1.5
            if b == current { currentTop = y + brickH - 1 }
            let shade: CGFloat = (b / rows + b % rows) % 2 == 0 ? 0.62 : 0.48
            (cheering && Int(now * 8) % 2 == 0 ? NSColor.systemYellow
                : NSColor(srgbRed: shade, green: shade * 0.98, blue: shade * 1.08, alpha: 1)).setFill()
            NSRect(x: colX(b / rows), y: y, width: brickW - 1, height: brickH - 1).fill()
        }

        if cheering {
            let y = 1 + CGFloat(abs(sin(now * 8))) * 4
            drawMascot(at: NSPoint(x: round(mx), y: round(y)), p: p, facing: 1, legFrame: 0, arms: 3,
                       blink: false, sitting: false)
            return
        }

        if thinking { drawThinking(lane, p: p, now: now); return }

        // lift: 0 = hammer on the brick, 1 = fully raised
        var lift: CGFloat = 1
        if !walking {
            if u < 0.5 { lift = CGFloat(sin(u / 0.5 * .pi / 2)) }
            else if u >= impact { lift = 0 }
            else if u > 0.65 { lift = 1 - CGFloat(pow((u - 0.65) / (impact - 0.65), 2)) }
        }
        let y = 1 + (walking ? CGFloat(abs(sin(now * 12 * .pi))) * 2 : lift * 2)
        drawMascot(at: NSPoint(x: round(mx), y: round(y)), p: p, facing: mdir,
                   legFrame: walking ? Int(now * 12) % 2 : 0, arms: 0, blink: !walking && lift == 0, sitting: false)

        let hand = NSPoint(x: round(mx) + (mdir > 0 ? mw - 3 : 3), y: y + 12)
        let raised: CGFloat = 1.9
        let strike = asin(min(1, max(-1, (currentTop + 5 - hand.y) / 13)))
        let angle = strike + (raised - strike) * lift
        drawHammer(hand: hand, angle: mdir > 0 ? angle : .pi - angle)

        // sparks on impact
        if !walking && u >= impact {
            let ph = CGFloat((u - impact) / (1 - impact))
            NSColor.systemYellow.withAlphaComponent(1 - ph).setFill()
            for (dx, dy) in [(-9, 5), (-4, 10), (5, 10), (10, 5)] as [(CGFloat, CGFloat)] {
                NSRect(x: colX(column) + brickW / 2 + dx * (0.6 + ph), y: currentTop + dy * ph, width: 2.5, height: 2.5).fill()
            }
        }
    }

    private func drawMascotLane(_ lane: NSRect, state: String, now: Double) {
        let p: CGFloat = 5
        let mw = 11 * p
        let dt = lastT == 0 ? 0 : min(0.1, now - lastT)
        lastT = now
        let speed: CGFloat = state == "compacting" ? 22 : 0
        let minX = lane.minX + 2, maxX = lane.maxX - mw - 2
        let running = speed > 0
        let building = state == "working" || state == "thinking"
        if state == "working" { lastWorking = now }
        // Keep hammering briefly after a tool call, so quick calls don't flicker between the two poses.
        let thinking = state == "thinking" && now - lastWorking > 1.5
        if state == "done" { swings = 0 }   // next turn starts a new wall
        if building {
            // drawBuilding moves the mascot
        } else if running {
            mx += mdir * speed * CGFloat(dt)
            if mx >= maxX { mx = maxX; mdir = -1 }
            if mx <= minX { mx = minX; mdir = 1 }
        } else {
            mx = min(max(mx, minX), maxX)
        }

        // ground
        NSColor(white: 0.22, alpha: 1).setFill()
        NSRect(x: lane.minX, y: 0, width: lane.width, height: 1).fill()

        if building {
            drawBuilding(lane, p: p, dt: dt, thinking: thinking, now: now)
            return
        }

        var y: CGFloat = 1
        var legFrame = 0, arms = 0
        var blink = false, sitting = false
        let stepRate = Double(speed) / 6
        switch state {
        case "compacting":
            legFrame = Int(now * stepRate) % 2
            y += CGFloat(abs(sin(now * stepRate * .pi))) * 2
            arms = legFrame == 0 ? 1 : 2
            // dust puffs behind the feet
            let behind = mdir > 0 ? mx - 4 : mx + mw + 1
            for k in 0..<3 {
                let ph = (now * 3 + Double(k) / 3).truncatingRemainder(dividingBy: 1)
                NSColor(white: 0.6, alpha: CGFloat(0.6 * (1 - ph))).setFill()
                NSRect(x: behind - mdir * CGFloat(ph * 16), y: 1 + CGFloat(ph * 6), width: 3, height: 3).fill()
            }
        case "waiting":
            y += CGFloat(abs(sin(now * 6))) * 4
            arms = Int(now * 4) % 2 == 0 ? 3 : 1
            let bang = NSAttributedString(string: "!", attributes: [
                .font: NSFont.systemFont(ofSize: 22, weight: .black),
                .foregroundColor: NSColor.systemRed.withAlphaComponent(CGFloat(0.5 + 0.5 * sin(now * 10)))])
            let bx = mx + mw + 4 > lane.maxX - 10 ? mx - 12 : mx + mw + 4
            bang.draw(at: NSPoint(x: bx, y: 1))
        case "done":
            sitting = true
            blink = now.truncatingRemainder(dividingBy: 2.8) < 0.15
            arms = now.truncatingRemainder(dividingBy: 5) < 0.6 ? 3 : 0  // little cheer now and then
        default:  // ready / idle / no session
            y += CGFloat((sin(now * 2) + 1) * 0.5)
            blink = now.truncatingRemainder(dividingBy: 3.4) < 0.15
            if state == "idle" || state == "none" {
                sitting = true
                for k in 0..<2 {
                    let ph = (now * 0.5 + Double(k) * 0.5).truncatingRemainder(dividingBy: 1)
                    NSAttributedString(string: "z", attributes: [
                        .font: NSFont.systemFont(ofSize: CGFloat(9 + ph * 5), weight: .bold),
                        .foregroundColor: NSColor(white: 0.75, alpha: CGFloat(1 - ph))])
                        .draw(at: NSPoint(x: mx + mw + 2 + CGFloat(ph * 10), y: 4 + CGFloat(ph * 12)))
                }
            }
        }
        drawMascot(at: NSPoint(x: round(mx), y: round(y)), p: p, facing: running ? mdir : 0,
                   legFrame: legFrame, arms: arms, blink: blink, sitting: sitting)
    }

    override func touchesEnded(with event: NSEvent) {
        guard let t = event.touches(matching: .ended, in: self).first else { return }
        let p = t.location(in: self)
        let z = zones.first(where: { $0.0.contains(p) })
        tlog("tap at \(Int(p.x)),\(Int(p.y)) zone=\(z?.1 ?? "none")")
        if let z = z { onTap?(z.1) }
    }

    // Drawing helpers
    private func text(_ s: String, _ size: CGFloat, _ color: NSColor, weight: NSFont.Weight = .regular,
                      mono: Bool = false) -> NSAttributedString {
        let font = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
                        : NSFont.systemFont(ofSize: size, weight: weight)
        let ps = NSMutableParagraphStyle(); ps.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: ps])
    }
    private func draw(_ a: NSAttributedString, x: CGFloat, y: CGFloat, w: CGFloat) {
        a.draw(with: NSRect(x: x, y: y, width: w, height: a.size().height + 2),
               options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
    private func pill(_ r: NSRect, _ color: NSColor) {
        color.setFill(); NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill(); bounds.fill()
        zones.removeAll()
        let H = bounds.height, W = bounds.width
        let now = Date().timeIntervalSince1970
        let pulse = CGFloat(0.55 + 0.45 * sin(now * 5))
        let seg = NSColor(white: 0.16, alpha: 1)
        let dim = NSColor(white: 0.62, alpha: 1)
        var x: CGFloat = 4

        let laneR = NSRect(x: x, y: 0, width: 190, height: H)
        guard let s = current else {
            drawMascotLane(laneR, state: "none", now: now)
            draw(text("Claude Code — no active session", 13, dim), x: laneR.maxX + 10, y: (H - 16) / 2, w: 400)
            return
        }

        // 1. Mascot lane (builds while Claude works). Tap = minimize to control strip.
        drawMascotLane(laneR, state: s.state, now: now)
        zones.append((laneR, "icon")); x = laneR.maxX + 6

        // 2. State pill
        let label = ["waiting": "NEEDS YOU", "working": "WORKING", "thinking": "THINKING", "compacting": "COMPACTING",
                     "done": "YOUR TURN", "idle": "IDLE"][s.state] ?? "READY"
        let stateR = NSRect(x: x, y: 2, width: 104, height: H - 4)
        pill(stateR, stateColor(s.state, pulse: pulse))
        let la = text(label, 12, .white, weight: .bold)
        draw(la, x: stateR.midX - la.size().width / 2, y: (H - la.size().height) / 2, w: 100)
        zones.append((stateR, "pill")); x = stateR.maxX + 6

        // Badge: how many other sessions are open, in the color of the most urgent one (tap = next session)
        let others = sessions.filter { $0.id != s.id }
        let showBadge = showSessionBadge && !others.isEmpty
        if showBadge {
            let urgency = ["waiting", "done", "idle", "working", "thinking", "compacting"]
            let top = urgency.first { st in others.contains { $0.state == st } } ?? "ready"
            let r = NSRect(x: x, y: 2, width: 34, height: H - 4)
            pill(r, stateColor(top, pulse: pulse))
            let t = text("+\(others.count)", 13, .white, weight: .bold, mono: true)
            draw(t, x: r.midX - t.size().width / 2, y: (H - t.size().height) / 2, w: r.width)
            zones.append((r, "next")); x = r.maxX + 6
        }

        // Right-hand fixed segments, laid out from the right edge.
        var rx = W - 4
        func rightSeg(_ w: CGFloat) -> NSRect { rx -= w; let r = NSRect(x: rx, y: 2, width: w, height: H - 4); rx -= 5; return r }

        // 7. Model + session count (tap = next session)
        let modelR = rightSeg(sessions.count > 1 ? 96 : 84)
        pill(modelR, seg)
        draw(text(prettyModel(s.model), 11.5, .white, weight: .semibold), x: modelR.minX + 7, y: 13.5, w: modelR.width - 10)
        let sc = sessions.count > 1 ? "session \(min(index, sessions.count - 1) + 1)/\(sessions.count) ›" : "1 session"
        draw(text(sc, 9.5, sessions.count > 1 ? claudeOrange : dim), x: modelR.minX + 7, y: 2.5, w: modelR.width - 10)
        zones.append((modelR, "next"))

        let btns = buttons(for: s, now: now)
        if btns.isEmpty {
        // 6. Turn timer + tools
        let statR = rightSeg(104)
        pill(statR, seg)
        let elapsed: Double = s.turnStart == 0 ? 0 : ((s.turnEnd > s.turnStart ? s.turnEnd : (s.active || s.needsYou ? now : s.updated)) - s.turnStart)
        draw(text("⏱ " + fmtDuration(elapsed) + (s.agents > 0 ? "  ⧉\(s.agents)" : ""), 11.5, .white, weight: .medium, mono: true),
             x: statR.minX + 7, y: 13.5, w: statR.width - 10)
        draw(text("\(s.turnTools) tools · \(s.tools) total", 9.5, dim), x: statR.minX + 7, y: 2.5, w: statR.width - 10)

        // 5. Tokens: context bar + throughput
        let tokR = rightSeg(showBadge ? 148 : 168)   // make some room for the badge
        pill(tokR, seg)
        let window = s.ctx > 200_000 ? 1_000_000 : 200_000
        let frac = min(1, Double(s.ctx) / Double(window))
        let barColor: NSColor = frac > 0.85 ? .systemRed : (frac > 0.6 ? .systemYellow : claudeOrange)
        draw(text("ctx \(fmtTokens(s.ctx)) · \(Int(frac * 100))%", 11, .white, weight: .medium, mono: true),
             x: tokR.minX + 7, y: 13.5, w: tokR.width - 60)
        draw(text("↓\(fmtTokens(s.out))", 9.5, dim, mono: true), x: tokR.maxX - 52, y: 15, w: 48)
        let track = NSRect(x: tokR.minX + 7, y: 6, width: tokR.width - 62, height: 4)
        pill(track, NSColor(white: 0.3, alpha: 1))
        let fill = NSRect(x: track.minX, y: track.minY, width: max(4, track.width * CGFloat(frac)), height: 4)
        barColor.setFill(); NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
        draw(text("↑\(fmtTokens(s.inp))", 9.5, dim, mono: true), x: tokR.maxX - 52, y: 2.5, w: 48)

        // 4. Project + branch (tap = next session)
        let projR = rightSeg(min(190, max(110, W * 0.16)))
        pill(projR, seg)
        draw(text("📁 " + s.project, 11.5, .white, weight: .semibold), x: projR.minX + 7, y: 13.5, w: projR.width - 12)
        draw(text(s.branch.isEmpty ? "no git" : "⎇ " + s.branch, 9.5, dim), x: projR.minX + 7, y: 2.5, w: projR.width - 12)
        zones.append((projR, "next"))
        } else {
            // Interactive buttons take over the right side of the bar.
            let actW = max(170, (rx - x) * 0.3)
            var bx = x + actW + 6
            let bw = (rx - bx - CGFloat(btns.count - 1) * 5) / CGFloat(btns.count)
            for b in btns {
                let r = NSRect(x: bx, y: 2, width: bw, height: H - 4)
                pill(r, b.color)
                if flashAction == b.action && now < flashUntil { pill(r, NSColor(white: 1, alpha: 0.45)) }
                let lt = text(b.label, 12.5, .white, weight: .semibold)
                let kt = text(b.key, 9, NSColor(white: 1, alpha: 0.65), weight: .bold)
                let kw = b.key.isEmpty ? 0 : kt.size().width + 6
                let tw = min(lt.size().width, bw - kw - 12)
                let tx = r.midX - (tw + kw) / 2
                draw(lt, x: tx, y: (H - lt.size().height) / 2, w: tw + 1)
                if !b.key.isEmpty { draw(kt, x: tx + tw + 6, y: (H - kt.size().height) / 2, w: kw) }
                zones.append((r, "act:" + b.action))
                bx = r.maxX + 5
            }
            rx = x + actW
        }

        // 3. Activity (fills the middle). Tap = bring terminal forward.
        let actR = NSRect(x: x, y: 2, width: rx - x, height: H - 4)
        pill(actR, s.needsYou ? NSColor.systemRed.withAlphaComponent(0.18 + 0.12 * pulse) : seg)
        var main = s.activity.isEmpty ? "—" : s.activity
        if !s.detail.isEmpty { main += " · " + s.detail }
        var sub = s.prompt.isEmpty ? "" : "“" + s.prompt + "”"
        if s.decision == "question" && s.needsYou && qIndex < s.questions.count {
            let q = s.questions[qIndex]
            main = (q.header.isEmpty ? "" : q.header + ": ") + q.q
        }
        if !btns.isEmpty && !s.needsYou {
            main = btns.first?.action == "k:esc" ? "Interrupt Claude?" : "Quick reply"
            sub = btns.first?.action == "k:esc" ? "sends Esc to the terminal" : "pastes text + Return into the terminal"
        }
        if s.needsYou {
            let q = s.questions.count > 1 && qIndex < s.questions.count ? "Q\(qIndex + 1)/\(s.questions.count) · " : ""
            sub = q + "Waiting \(fmtDuration(now - (s.waitSince > 0 ? s.waitSince : s.updated)))"
                + (btns.isEmpty ? " — sent ✓" : " — tap an answer")
        }
        if now < noticeUntil { sub = "⚠ " + notice }
        draw(text(main, 12, .white, weight: .medium), x: actR.minX + 8, y: sub.isEmpty ? (H - 17) / 2 : 13.5, w: actR.width - 14)
        if !sub.isEmpty { draw(text(sub, 9.5, dim), x: actR.minX + 8, y: 2.5, w: actR.width - 14) }
        zones.append((actR, "terminal"))
    }
}

// MARK: - Controller

final class AppController: NSObject, NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate {
    let mainId = NSTouchBarItem.Identifier("com.claude.touchbar.main")
    let trayId = NSTouchBarItem.Identifier("com.claude.touchbar.tray")
    let touchBar = NSTouchBar()
    let barView = ClaudeBarView(frame: NSRect(x: 0, y: 0, width: 1085, height: 30))
    var trayItem: NSCustomTouchBarItem!
    var statusItem: NSStatusItem!
    var presented = false
    var minimized = false
    var lastWaitingIds = Set<String>()
    var pinnedId: String?
    var pinnedUntil = 0.0

    var keepVisible: Bool {
        get { defaults.bool(forKey: "keepVisibleWhenIdle") }
        set { defaults.set(newValue, forKey: "keepVisibleWhenIdle") }
    }

    var showSessionBadge: Bool {
        get { defaults.object(forKey: "showSessionBadge") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showSessionBadge"); barView.showSessionBadge = newValue }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        touchBar.delegate = self
        touchBar.defaultItemIdentifiers = [mainId]
        barView.showSessionBadge = showSessionBadge
        barView.onTap = { [weak self] z in self?.handleTap(z) }

        trayItem = NSCustomTouchBarItem(identifier: trayId)
        let b = NSButton(image: mascotImage(22), target: self, action: #selector(restore))
        b.bezelColor = .black
        trayItem.view = b
        NSTouchBarItem.addSystemTrayItem(trayItem)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = sparkImage(16, color: .black, template: true)
        let menu = NSMenu(); menu.delegate = self
        statusItem.menu = menu

        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        // ~30 fps redraw for the mascot animation (only while on screen)
        let anim = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self = self, self.presented, !self.minimized else { return }
            self.barView.needsDisplay = true
        }
        RunLoop.main.add(anim, forMode: .common)
        tick()
    }

    func touchBar(_ tb: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        item.view = barView
        return item
    }

    // MARK: polling / state

    func tick() {
        let sessions = loadSessions()
        let now = Date().timeIntervalSince1970

        // Choose which session to show: pinned (by tap) > needs-you > most recent.
        var idx = 0
        if let p = pinnedId, now < pinnedUntil, let i = sessions.firstIndex(where: { $0.id == p }) { idx = i }
        else if let i = sessions.firstIndex(where: { $0.needsYou }) { idx = i }
        barView.sessions = sessions
        barView.index = idx

        // Pop back up from the control strip when Claude newly needs a decision.
        let waiting = Set(sessions.filter { $0.needsYou }.map { $0.id })
        if !waiting.subtracting(lastWaitingIds).isEmpty { minimized = false; if presented { present() } }
        lastWaitingIds = waiting

        let shouldShow = isEnabled() && (!sessions.isEmpty || keepVisible)
        if shouldShow && !presented { present() }
        if !shouldShow && presented { dismiss() }
        if presented { barView.needsDisplay = true }

        statusItem.button?.appearsDisabled = !isEnabled()
    }

    func present() {
        dfrShowCloseBox(false)
        if minimized {
            NSTouchBar.minimizeSystemModalTouchBar(touchBar)
        } else {
            // placement 1 = take the full width (hides the Control Strip)
            NSTouchBar.presentSystemModalTouchBar(touchBar, placement: 1, systemTrayItemIdentifier: trayId)
        }
        dfrSetPresence(trayId.rawValue, true)
        presented = true
    }

    func dismiss() {
        NSTouchBar.dismissSystemModalTouchBar(touchBar)
        dfrSetPresence(trayId.rawValue, false)
        presented = false
        minimized = false
    }

    @objc func restore() {
        minimized = false
        present()
    }

    func handleTap(_ zone: String) {
        switch zone {
        case "icon":
            minimized = true
            NSTouchBar.minimizeSystemModalTouchBar(touchBar)
        case "next":
            guard barView.sessions.count > 1 else { return }
            let next = (barView.index + 1) % barView.sessions.count
            pinnedId = barView.sessions[next].id
            pinnedUntil = Date().timeIntervalSince1970 + 60
            tick()
        case "terminal":
            if let s = barView.current { activateTerminal(s.term) }
        case "pill":
            guard let s = barView.current else { return }
            let now = Date().timeIntervalSince1970
            if s.needsYou { activateTerminal(s.term) }
            else if s.active { barView.interruptUntil = barView.interruptUntil > now ? 0 : now + 8 }
            else { barView.replyUntil = barView.replyUntil > now ? 0 : now + 20 }
            barView.needsDisplay = true
        default:
            if zone.hasPrefix("act:") { handleAction(String(zone.dropFirst(4))) }
        }
    }

    // MARK: answering Claude from the Touch Bar

    enum Keys { case digit(Int), esc, enter, text(String) }

    var returnToPrevious: Bool {
        get { defaults.object(forKey: "returnToPrevious") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "returnToPrevious") }
    }

    func handleAction(_ a: String) {
        guard let s = barView.current else { return }
        let v = barView
        v.flashAction = a; v.flashUntil = Date().timeIntervalSince1970 + 0.35
        let answered = "\(s.id)|\(s.updated)"
        if a == "close" { v.replyUntil = 0; v.interruptUntil = 0; return }
        if a == "term" { activateTerminal(s.term); return }
        if a.hasPrefix("d:") {
            let k = String(a.dropFirst(2))
            send(s, k == "esc" ? .esc : .digit(Int(k) ?? 1)) { v.answeredKey = answered }
        } else if a.hasPrefix("q:") {
            let n = Int(a.dropFirst(2)) ?? 1
            send(s, .digit(n)) {
                v.qIndex += 1
                if s.questions.count <= 1 { v.answeredKey = answered }
            }
        } else if a == "qsubmit" {
            send(s, .enter) { v.answeredKey = answered }
        } else if a == "k:esc" {
            send(s, .esc) { v.interruptUntil = 0 }
        } else if a.hasPrefix("t:") {
            send(s, .text(String(a.dropFirst(2)))) { v.replyUntil = 0 }
        }
    }

    func postKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    /// Focus the session's terminal, press the keys, then (optionally) hop back to the previous app.
    func send(_ s: Session, _ keys: Keys, done: @escaping () -> Void) {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        tlog("send \(keys) term=\(s.term) axTrusted=\(AXIsProcessTrusted())")
        guard AXIsProcessTrustedWithOptions(opts) else {
            barView.showNotice("Allow Claude Touch Bar in System Settings › Privacy › Accessibility, then tap again")
            return
        }
        guard let app = terminalApp(s.term) else { barView.showNotice("Couldn't find the terminal app"); return }
        let prev = NSWorkspace.shared.frontmostApplication
        let wasFront = prev?.processIdentifier == app.processIdentifier
        app.activate(options: [.activateIgnoringOtherApps])
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasFront ? 0.05 : 0.4)) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
                tlog("abort: frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
                self.barView.showNotice("Terminal didn't come to the front — nothing was sent"); return
            }
            var delay = 0.0
            switch keys {
            case .digit(let n):
                let codes: [CGKeyCode] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]  // 0-9 (same on US & German)
                self.postKey(codes[max(0, min(9, n))])
            case .esc: self.postKey(53)
            case .enter: self.postKey(36)
            case .text(let t):
                // paste (layout-independent), press Return, then restore the clipboard
                let pb = NSPasteboard.general
                let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
                    item.types.compactMap { ty in item.data(forType: ty).map { (ty, $0) } }
                }
                pb.clearContents(); pb.setString(t, forType: .string)
                self.postKey(9, flags: .maskCommand)  // ⌘V
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.postKey(36) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    pb.clearContents()
                    let items: [NSPasteboardItem] = saved.map { pairs in
                        let it = NSPasteboardItem(); for (ty, d) in pairs { it.setData(d, forType: ty) }; return it
                    }
                    if !items.isEmpty { pb.writeObjects(items) }
                }
                delay = 0.4
            }
            tlog("sent \(keys) to \(app.bundleIdentifier ?? "?")")
            done()
            self.barView.needsDisplay = true
            if self.returnToPrevious && !wasFront, let prev = prev {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.35) { prev.activate(options: []) }
            }
        }
    }

    func activateTerminal(_ term: String) {
        terminalApp(term)?.activate(options: [.activateIgnoringOtherApps])
    }

    func terminalApp(_ term: String) -> NSRunningApplication? {
        let map = ["Apple_Terminal": "com.apple.Terminal", "iTerm.app": "com.googlecode.iterm2",
                   "vscode": "com.microsoft.VSCode", "WarpTerminal": "dev.warp.Warp-Stable",
                   "ghostty": "com.mitchellh.ghostty", "WezTerm": "com.github.wez.wezterm",
                   "Hyper": "co.zeit.hyper", "cursor": "com.todesktop.230313mzl4w4u92"]
        let candidates = [map[term] ?? term, "com.apple.Terminal", "com.googlecode.iterm2", "com.anthropic.claudefordesktop"]
        for id in candidates where !id.isEmpty {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { return app }
        }
        return nil
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let sessions = barView.sessions
        let header = NSMenuItem(title: "Claude Touch Bar", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if sessions.isEmpty {
            let i = NSMenuItem(title: "No active Claude Code session", action: nil, keyEquivalent: ""); i.isEnabled = false
            menu.addItem(i)
        }
        for s in sessions {
            let i = NSMenuItem(title: "\(s.project) — \(s.activity.isEmpty ? s.state : s.activity) · ctx \(fmtTokens(s.ctx))",
                               action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        menu.addItem(.separator())
        add(menu, "Show on Touch Bar", #selector(toggleEnabled), isEnabled(), "e")
        add(menu, "Keep Visible When No Session", #selector(toggleKeep), keepVisible, "")
        add(menu, "Show Other Sessions Badge", #selector(toggleBadge), showSessionBadge, "")
        add(menu, "Return to Previous App After Answering", #selector(toggleReturn), returnToPrevious, "")
        if !AXIsProcessTrusted() {
            add(menu, "⚠ Grant Accessibility (needed for buttons)…", #selector(openAX), false, "")
        }
        add(menu, "Open at Login", #selector(toggleLogin), FileManager.default.fileExists(atPath: launchAgent.path), "")
        menu.addItem(.separator())
        add(menu, "Quit Claude Touch Bar", #selector(quit), false, "q")
    }

    private func add(_ m: NSMenu, _ t: String, _ sel: Selector, _ on: Bool, _ key: String) {
        let i = NSMenuItem(title: t, action: sel, keyEquivalent: key)
        i.target = self; i.state = on ? .on : .off
        m.addItem(i)
    }

    @objc func toggleEnabled() { setEnabled(!isEnabled()); tick() }
    @objc func toggleBadge() { showSessionBadge.toggle(); barView.needsDisplay = true }
    @objc func toggleReturn() { returnToPrevious.toggle() }
    @objc func openAX() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc func toggleKeep() { keepVisible.toggle(); tick() }
    @objc func toggleLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: launchAgent.path) { try? fm.removeItem(at: launchAgent); return }
        let exe = Bundle.main.executablePath ?? ""
        let plist: [String: Any] = ["Label": "com.claude.touchbar", "ProgramArguments": [exe],
                                    "RunAtLoad": true, "ProcessType": "Interactive"]
        try? fm.createDirectory(at: launchAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
        (plist as NSDictionary).write(to: launchAgent, atomically: true)
    }
    @objc func quit() { dismiss(); NSTouchBarItem.removeSystemTrayItem(trayItem); NSApp.terminate(nil) }

    func applicationWillTerminate(_ n: Notification) {
        if presented { dismiss() }
    }
}

// MARK: - main

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.setActivationPolicy(.accessory)
signal(SIGTERM) { _ in DispatchQueue.main.async { controller.quit() } }
app.run()
