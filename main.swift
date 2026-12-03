import AppKit

// Must come first: older macOS aborts if a status item is created before the app is initialized.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let maxLen = 40
let helper = Bundle.main.path(forResource: "helper", ofType: "dylib")!
let artPath = NSTemporaryDirectory() + "nowplaying-art"

// One status item: art + title on the left, play/pause and skip icons on the right.
// macOS may split separate items around the notch, so everything lives in one item.
let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
let btnW: CGFloat = 22
// Icons are only drawn. The status button receives every click (see Actions.clicked).
class IconView: NSButton { override func hitTest(_ p: NSPoint) -> NSView? { nil } }
class LabelView: NSImageView { override func hitTest(_ p: NSPoint) -> NSView? { nil } }
let playButton = IconView()
let skipButton = IconView()
let label = LabelView()
var lastArt: NSImage?
var last: (text: String, playing: Bool, art: NSImage?, bundle: String, elapsed: Double, duration: Double, ts: Double)?
var collapsed = UserDefaults.standard.bool(forKey: "collapsed")
let pad: CGFloat = 8

// MediaRemote command ids
let cmdPlay = 0, cmdPause = 1, cmdNext = 4, cmdPrev = 5
var isPlaying = false
var dragging = false
var holdPlayingUntil = Date()  // after a toggle, ignore polled play state while the player catches up
var generation = 0  // bumped on every command so older, in-flight polls are ignored

// Run the helper inside /usr/bin/perl, which Apple allows to call MediaRemote.
func runHelper(_ env: [String: String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    p.arguments = ["-e", "use DynaLoader; DynaLoader::dl_load_file(\"\(helper)\",0); sleep 3"]
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    guard (try? p.run()) != nil else { return "" }
    // helper exits the process itself once it is done
    return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

func fetch() -> (text: String, playing: Bool, art: NSImage?, bundle: String, elapsed: Double, duration: Double, ts: Double)? {
    try? FileManager.default.removeItem(atPath: artPath)
    let lines = runHelper(["NP_ART": artPath]).components(separatedBy: "\n")
    guard lines.count >= 7, !lines[0].isEmpty else { return nil }
    var text = lines[1].isEmpty ? lines[0] : "\(lines[1]) – \(lines[0])"
    if text.count > maxLen { text = String(text.prefix(maxLen - 1)) + "…" }
    let art = lines.contains("art") ? NSImage(contentsOfFile: artPath) : nil
    art?.size = NSSize(width: 18, height: 18)
    return (text, lines[2] == "1", art, lines[3], Double(lines[4]) ?? 0, Double(lines[5]) ?? 0, Double(lines[6]) ?? 0)
}

func symbol(_ name: String) -> NSImage? {
    let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    img?.isTemplate = true
    return img
}

// Menu item title with an inline symbol (item.image does not render here)
func titled(_ sym: String, _ text: String) -> NSAttributedString {
    let a = NSTextAttachment()
    a.image = symbol(sym)
    let out = NSMutableAttributedString(attachment: a)
    out.append(NSAttributedString(string: "  " + text))
    return out
}

func layout() {
    let show = last != nil
    playButton.isHidden = !show
    skipButton.isHidden = !show
    label.isHidden = !show || collapsed
    guard let r = last else { item.button?.image = nil; item.length = NSStatusItem.variableLength; return }
    // Text is drawn as a template image so the system dims it like the icons
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuBarFont(ofSize: 0), .foregroundColor: NSColor.black]
    let size = (r.text as NSString).size(withAttributes: attrs)
    let img = NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { _ in
        (r.text as NSString).draw(at: .zero, withAttributes: attrs)
        return true
    }
    img.isTemplate = true
    label.image = img
    label.frame.size = img.size
    // layout: pad, art, gap, label, gap, play, skip, pad
    var x = pad
    x += 22
    label.frame.origin = NSPoint(x: x, y: (22 - label.frame.height) / 2)
    if !collapsed { x += ceil(label.frame.width) + 6 }
    playButton.frame.origin.x = x
    skipButton.frame.origin.x = x + btnW
    item.length = x + 2 * btnW + pad
    // The art is the button's own image (full width, art drawn at the left) so the system
    // dims it with the rest of the item. Subviews are not dimmed.
    let art = lastArt
    item.button?.image = NSImage(size: NSSize(width: item.length, height: 22), flipped: false) { _ in
        let rect = NSRect(x: pad, y: 2, width: 18, height: 18)
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).addClip()
        if let art { art.draw(in: rect) } else { NSColor.gray.withAlphaComponent(0.5).setFill(); rect.fill() }
        return true
    }
}

func collapseTitle() -> NSAttributedString {
    collapsed ? titled("arrow.up.left.and.arrow.down.right", "Expand") : titled("arrow.down.right.and.arrow.up.left", "Collapse")
}

func updateOpenItem() {
    let url = last.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundle) }
    let name = url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    openMenuItem.attributedTitle = titled("arrow.up.forward.app", name.map { "Open \($0)" } ?? "Open player")
    openMenuItem.isEnabled = url != nil
}

// Live position: the elapsed value was recorded at `ts`, and keeps advancing while playing.
func position() -> Double {
    guard let l = last else { return 0 }
    let p = l.elapsed + (isPlaying ? Date().timeIntervalSince1970 - l.ts : 0)
    return min(max(p, 0), l.duration)
}

func fmt(_ t: Double) -> String {
    let s = t.isFinite ? Int(min(max(t, 0), 359_999)) : 0  // Int(nan/inf) traps
    return String(format: "%d:%02d", s / 60, s % 60)
}

func refreshProgress() {
    let d = last?.duration ?? 0
    let ok = d.isFinite && d > 0
    progressSlider.isEnabled = ok
    guard ok, !dragging, let l = last else { return }
    progressSlider.maxValue = l.duration
    progressSlider.doubleValue = position()
    elapsedLabel.stringValue = fmt(position())
    durationLabel.stringValue = fmt(l.duration)
}

func seek(_ t: Double) {
    generation += 1
    last?.elapsed = t
    last?.ts = Date().timeIntervalSince1970
    DispatchQueue.global().async {
        _ = runHelper(["NP_SEEK": String(t)])
        DispatchQueue.main.async { update() }
    }
}

func update() {
    let gen = generation
    DispatchQueue.global().async {
        let r = fetch()
        DispatchQueue.main.async {
            if gen != generation { return }
            if Date() >= holdPlayingUntil { isPlaying = r?.playing == true }
            playButton.image = symbol(isPlaying ? "pause.fill" : "play.fill")
            last = r
            updateOpenItem()
            refreshProgress()
            if let art = r?.art { lastArt = art }
            layout()
        }
    }
}

func send(_ cmd: Int) {
    generation += 1
    DispatchQueue.global().async {
        _ = runHelper(["NP_CMD": String(cmd)])
        DispatchQueue.main.async {
            update()
            // track info can lag behind a skip, so check once more
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { update() }
        }
    }
}

let mainMenu = NSMenu()

class Actions: NSObject, NSMenuDelegate {
    var timer: Timer?
    // The timer runs in .common mode so it keeps firing while the menu is open.
    func menuWillOpen(_ menu: NSMenu) {
        update()
        var n = 0
        timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            n += 1
            if n % 4 == 0 { update() }
            refreshProgress()
        }
        RunLoop.main.add(timer!, forMode: .common)
        refreshProgress()
    }
    func menuDidClose(_ menu: NSMenu) { timer?.invalidate(); dragging = false }
    @objc func sliderMoved() {
        let t = progressSlider.doubleValue
        elapsedLabel.stringValue = fmt(t)
        dragging = true
        if NSApp.currentEvent?.type == .leftMouseUp { dragging = false; seek(t) }
    }
    @objc func toggle() {
        // rebase the position so it stops (or resumes) advancing from now
        let now = position()  // read before writing: position() reads `last`
        last?.elapsed = now
        last?.ts = Date().timeIntervalSince1970
        // flip the icon right away, the poll confirms it later
        let cmd = isPlaying ? cmdPause : cmdPlay
        isPlaying.toggle()
        holdPlayingUntil = Date().addingTimeInterval(2)
        playButton.image = symbol(isPlaying ? "pause.fill" : "play.fill")
        send(cmd)
    }
    @objc func next() { send(cmdNext) }
    @objc func prev() { send(cmdPrev) }
    @objc func openPlayer() {
        guard let b = last?.bundle, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
    @objc func collapse() {
        collapsed.toggle()
        UserDefaults.standard.set(collapsed, forKey: "collapsed")
        collapseMenuItem.attributedTitle = collapseTitle()
        layout()
    }
    // Route by cursor position: right-most icon skips, next one toggles, the rest opens the menu.
    @objc func clicked() {
        let b = item.button!
        let x = b.convert(b.window!.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil).x
        if !skipButton.isHidden && x >= skipButton.frame.minX { next() }
        else if !playButton.isHidden && x >= playButton.frame.minX { toggle() }
        else { mainMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 5), in: b) }
    }
}
let actions = Actions()

for (b, name) in [(playButton, "play.fill"), (skipButton, "forward.fill")] {
    b.image = symbol(name)
    b.isBordered = false
    b.imagePosition = .imageOnly
    b.frame = NSRect(x: 0, y: 0, width: btnW, height: 22)
    b.isHidden = true
    item.button!.addSubview(b)
}
label.isHidden = true
item.button?.imagePosition = .imageOnly
item.button?.imageScaling = .scaleNone
item.button!.addSubview(label)
item.button?.target = actions
item.button?.action = #selector(Actions.clicked)

mainMenu.delegate = actions
mainMenu.autoenablesItems = false
// Progress row: slider on top, elapsed / duration below
let progressSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: actions, action: #selector(Actions.sliderMoved))
progressSlider.isContinuous = true
progressSlider.controlSize = .small
progressSlider.isEnabled = false
let elapsedLabel = NSTextField(labelWithString: "0:00")
let durationLabel = NSTextField(labelWithString: "0:00")
for l in [elapsedLabel, durationLabel] {
    l.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    l.textColor = .secondaryLabelColor
}
durationLabel.alignment = .right
let progressView = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 38))
progressSlider.frame = NSRect(x: 14, y: 17, width: 212, height: 16)
elapsedLabel.frame = NSRect(x: 14, y: 3, width: 60, height: 13)
durationLabel.frame = NSRect(x: 166, y: 3, width: 60, height: 13)
for v in [progressSlider, elapsedLabel, durationLabel] as [NSView] { progressView.addSubview(v) }
let progressItem = NSMenuItem()
progressItem.view = progressView
mainMenu.addItem(progressItem)
mainMenu.addItem(.separator())
let prevMenuItem = mainMenu.addItem(withTitle: "Previous", action: #selector(Actions.prev), keyEquivalent: "")
prevMenuItem.target = actions
prevMenuItem.attributedTitle = titled("backward.fill", "Previous")
let openMenuItem = mainMenu.addItem(withTitle: "", action: #selector(Actions.openPlayer), keyEquivalent: "")
openMenuItem.target = actions
openMenuItem.attributedTitle = titled("arrow.up.forward.app", "Open player")
openMenuItem.isEnabled = false
let collapseMenuItem = mainMenu.addItem(withTitle: "", action: #selector(Actions.collapse), keyEquivalent: "")
collapseMenuItem.target = actions
collapseMenuItem.attributedTitle = collapseTitle()
mainMenu.addItem(.separator())
let quit = mainMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
quit.attributedTitle = titled("xmark", "Quit")

Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in update() }
update()
app.run()
