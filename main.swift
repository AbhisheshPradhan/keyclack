// KeyClack — makes your Mac keyboard sound like a mechanical keyboard.
// Menu bar app: listens for key presses system-wide and plays a click per key down/up.
// Build with ./build.sh (needs Xcode Command Line Tools: `xcode-select --install`).

import Cocoa
import AVFoundation
import CoreAudio
import ServiceManagement

// MARK: - Key categories (each gets its own sound)

enum KeyKind: CaseIterable {
    case normal, space, enter, backspace, modifier

    /// File-name prefix in a switch folder, e.g. "space-down.mp3". Modifiers use the normal key sound.
    var prefix: String {
        switch self {
        case .normal, .modifier: return "key"
        case .space: return "space"
        case .enter: return "enter"
        case .backspace: return "backspace"
        }
    }
}

/// Mouse buttons, each with its own press sound in `Resources/sounds/mouse/<pack>/<file>-down.wav`.
enum MouseButton: CaseIterable {
    case left, right, other

    var file: String {
        switch self {
        case .left: return "left"
        case .right: return "right"
        case .other: return "other"
        }
    }
}

// MARK: - Switches

/// A switch sound pack, bundled into the app at `Resources/sounds/<id>/`.
struct Switch {
    let id: String
    let name: String   // e.g. "Holy Panda"
    let type: String   // e.g. "Tactile Premium"

    static let all: [Switch] = [
        Switch(id: "alpaca", name: "Alpaca", type: "Smooth Linear"),
        Switch(id: "bluealps", name: "Blue Alps", type: "Vintage Clicky"),
        Switch(id: "boxnavy", name: "Box Navy", type: "Heavy Clicky"),
        Switch(id: "mxblack", name: "Cherry MX Black", type: "Classic Linear"),
        Switch(id: "mxblue", name: "Cherry MX Blue", type: "Standard Clicky"),
        Switch(id: "mxbrown", name: "Cherry MX Brown", type: "Light Tactile"),
        Switch(id: "blackink", name: "Gateron Black Ink", type: "Deep Linear"),
        Switch(id: "redink", name: "Gateron Red Ink", type: "Light Linear"),
        Switch(id: "hayyoth", name: "Hayyoth's Keyboard", type: "Creamy Clicky"),
        Switch(id: "holypanda", name: "Holy Panda", type: "Tactile Premium"),
        Switch(id: "cream", name: "NK Cream", type: "Buttery Linear"),
        Switch(id: "topre", name: "Topre", type: "Premium Rubber Dome"),
        Switch(id: "turquoise", name: "Turquoise Tealios", type: "Premium Linear"),
        Switch(id: "rainy75", name: "WOB Rainy 75 PRO", type: "Kailh Cocoa"),
    ]

    static let defaultID = "holypanda"
}

/// A mouse sound pack, bundled into the app at `Resources/sounds/mouse/<id>/`.
struct MousePack {
    let id: String
    let name: String

    static let all: [MousePack] = [
        MousePack(id: "asmr", name: "ASMR Mouse"),
        MousePack(id: "hayyoth", name: "Hayyoth's Mouse"),
    ]

    static let defaultID = "asmr"
}

// MARK: - Audio

/// A group of players (so fast sounds overlap instead of cutting off), all feeding one mixer that
/// holds the group's slider level.
private final class PlayerPool {
    /// Volume is set here only when the slider moves, never per sound: a mixer slides to a new
    /// volume over a few ms, and a click peaks before that, so a per-sound change would come
    /// too late (the first sounds after a start played near full volume).
    let bus = AVAudioMixerNode()
    var players: [AVAudioPlayerNode] = []
    var pitches: [AVAudioUnitVarispeed] = []   // one per player
    /// One per player, for a small loudness wobble only. A player's own `volume` only works when it
    /// feeds a mixer directly, and ours feeds a varispeed, so it's set on a mixer after it instead.
    var levels: [AVAudioMixerNode] = []
    var next = 0
}

final class SoundEngine {
    private var engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var keyPool = PlayerPool()
    private var mousePool = PlayerPool()
    private var downSounds: [KeyKind: [AVAudioPCMBuffer]] = [:]
    private var upSounds: [KeyKind: [AVAudioPCMBuffer]] = [:]
    private var mouseSounds: [MouseButton: AVAudioPCMBuffer] = [:]
    private var configObserver: NSObjectProtocol?
    private var pendingRebuild: DispatchWorkItem?

    /// A running engine processes silence non-stop (~5–7% CPU), so after a minute without sound
    /// it's switched off. The next sound, or wake(), builds a fresh one for the current output.
    private var asleep = false
    /// System uptime of the last sound or wake. Uptime, not Date(), so a clock change can't
    /// stop the engine from sleeping.
    private var lastActive = ProcessInfo.processInfo.systemUptime
    private let sleepAfter: TimeInterval = 60
    /// Called when the engine goes to sleep, so the app can listen for mouse movement to wake it.
    var onSleep: (() -> Void)?

    /// Slider positions (0…1), applied to each pool's mixer.
    var keyVolume: Float = 0.6 { didSet { keyPool.bus.outputVolume = gain(keyVolume) } }
    var mouseVolume: Float = 0.6 { didSet { mousePool.bus.outputVolume = gain(mouseVolume) } }

    /// Loudness is heard logarithmically, so a linear slider sounds full-volume over most of its
    /// range. A cubic curve spreads the audible change evenly (half-way ≈ −18 dB).
    private func gain(_ level: Float) -> Float { level * level * level }

    /// The switch currently playing; setting it loads that switch's sounds.
    var switchID = "" {
        didSet { if switchID != oldValue { loadSwitch(switchID) } }
    }

    /// The mouse pack currently playing; setting it loads that pack's sounds.
    var mouseID = "" {
        didSet { if mouseID != oldValue { loadMouse(mouseID) } }
    }

    init() {
        buildEngine()

        // When the default output changes (headphones, Bluetooth, a monitor), build a fresh
        // engine for the new device. Restarting the old one can stay silent with no error.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) {
            [weak self] _, _ in self?.scheduleRebuild()
        }

        // .common so the check also runs while the menu is open.
        let idleCheck = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, !self.asleep, ProcessInfo.processInfo.systemUptime - self.lastActive > self.sleepAfter else { return }
            self.sleep()
        }
        RunLoop.main.add(idleCheck, forMode: .common)
    }

    private func sleep() {
        pendingRebuild?.cancel()
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.stop()
        asleep = true
        onSleep?()
    }

    /// Builds a fresh engine if asleep. Called on any sound, and on mouse movement or scrolling.
    func wake() {
        lastActive = ProcessInfo.processInfo.systemUptime
        guard asleep else { return }
        asleep = false
        buildEngine()
    }

    /// Creates the engine with a pool of players for keys and one for the mouse.
    private func buildEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine.stop()
        engine = AVAudioEngine()
        keyPool = makePool(players: 12, volume: keyVolume)
        mousePool = makePool(players: 4, volume: mouseVolume)   // a click is ~0.1 s, so few overlap
        // The device's format changed under us (e.g. Bluetooth switching modes).
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.scheduleRebuild() }
        start()
    }

    private func makePool(players count: Int, volume: Float) -> PlayerPool {
        let pool = PlayerPool()
        engine.attach(pool.bus)
        connect(pool.bus, to: engine.mainMixerNode)
        pool.bus.outputVolume = gain(volume)
        for _ in 0..<count {
            let p = AVAudioPlayerNode()
            let v = AVAudioUnitVarispeed()
            let m = AVAudioMixerNode()
            engine.attach(p)
            engine.attach(v)
            engine.attach(m)
            connect(p, to: v)
            connect(v, to: m)
            connect(m, to: pool.bus)
            pool.players.append(p)
            pool.pitches.append(v)
            pool.levels.append(m)
        }
        return pool
    }

    /// macOS 27 replaced connect() with the throwing connectNode(); keep connect() for older macOS.
    private func connect(_ a: AVAudioNode, to b: AVAudioNode) {
        if #available(macOS 27.0, *) {
            try? engine.connectNode(a, to: b, format: format)
        } else {
            engine.connect(a, to: b, format: format)
        }
    }

    /// Device switches arrive as a burst of events; rebuild once things settle.
    private func scheduleRebuild() {
        pendingRebuild?.cancel()
        // While asleep there's nothing to rebuild; waking builds for whatever output is current.
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.asleep else { return }
            self.buildEngine()
        }
        pendingRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func start() {
        if !engine.isRunning {
            do { try engine.start() } catch { NSLog("KeyClack: audio engine failed to start: \(error)") }
        }
        (keyPool.players + mousePool.players).forEach { startPlayer($0) }
    }

    /// macOS 27 replaced play() with the throwing playAudio(); keep play() for older macOS.
    private func startPlayer(_ p: AVAudioPlayerNode) {
        guard engine.isRunning else { return }   // playing on a stopped engine crashes
        if #available(macOS 27.0, *) {
            try? p.playAudio()
        } else {
            p.play()
        }
    }

    /// Each key always uses the same recorded variant (picked by its key code), like a real
    /// keyboard where a key sounds the same every press and different keys sound different.
    func play(_ kind: KeyKind, isDown: Bool, keyCode: UInt16 = 0) {
        guard isDown else { return }   // key-up sounds clash with key-down; files kept, not played
        let set = isDown ? downSounds : upSounds
        guard let variants = set[kind], !variants.isEmpty else { return }
        play(variants[Int(keyCode) % variants.count], mouse: false)
    }

    func play(_ button: MouseButton) {
        guard let buffer = mouseSounds[button] else { return }
        play(buffer, mouse: true)
    }

    private func play(_ buffer: AVAudioPCMBuffer, mouse: Bool) {
        wake()
        if !engine.isRunning { start() }
        guard engine.isRunning else { return }
        let pool = mouse ? mousePool : keyPool   // after wake(), which can rebuild the pools
        let i = pool.next
        pool.next = (i + 1) % pool.players.count
        let p = pool.players[i]
        // A tiny pitch and loudness wobble, so repeated keys don't sound robotic without
        // sounding like a different key. The wobble stays near 1, so the mixer's slide to it
        // is too small to hear.
        pool.pitches[i].rate = .random(in: 0.99...1.01)
        pool.levels[i].outputVolume = .random(in: 0.93...1.0)
        p.scheduleBuffer(buffer, at: nil, options: .interrupts)
        if !p.isPlaying { startPlayer(p) }
    }

    // MARK: Loading

    /// Reads a switch folder: key-down.mp3, key-down-2.mp3 … (random variants), key-up.mp3,
    /// and optional space/enter/backspace-down/up.mp3. Missing special keys use the key sounds.
    /// WAV works too, for sounds cut from a longer recording (re-encoding to mp3 adds a delay).
    private func loadSwitch(_ id: String) {
        guard let folder = Bundle.main.resourceURL?
            .appendingPathComponent("sounds/\(id)", isDirectory: true) else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var sounds: [String: [AVAudioPCMBuffer]] = [:]
        for url in files where ["mp3", "wav"].contains(url.pathExtension.lowercased()) {
            // "key-down-2" → "key-down"
            let key = url.deletingPathExtension().lastPathComponent.split(separator: "-").prefix(2).joined(separator: "-")
            if let buf = loadFile(url) { sounds[key, default: []].append(buf) }
        }
        normalize(sounds.values.flatMap { $0 })
        for kind in KeyKind.allCases {
            downSounds[kind] = sounds["\(kind.prefix)-down"] ?? sounds["key-down"] ?? []
            upSounds[kind] = sounds["\(kind.prefix)-up"] ?? sounds["key-up"] ?? []
        }
    }

    /// Reads `sounds/mouse/<id>/<button>-down.wav`, cut so it starts right at the click.
    /// A missing button falls back to the left click.
    private func loadMouse(_ id: String) {
        guard let folder = Bundle.main.resourceURL?
            .appendingPathComponent("sounds/mouse/\(id)", isDirectory: true) else { return }
        mouseSounds = [:]
        for button in MouseButton.allCases {
            if let buf = loadFile(folder.appendingPathComponent("\(button.file)-down.wav")) { mouseSounds[button] = buf }
        }
        normalize(Array(mouseSounds.values))
        for button in MouseButton.allCases where mouseSounds[button] == nil {
            mouseSounds[button] = mouseSounds[.left]
        }
    }

    /// The recordings peak well below full scale (−7 to −29 dB), and the mixer can't go above 1.0,
    /// so scale a switch's buffers together until its loudest sample sits just under clipping.
    /// One gain for the whole switch keeps space/enter/key-up balanced against key-down.
    private func normalize(_ buffers: [AVAudioPCMBuffer]) {
        let target: Float = 0.95
        var peak: Float = 0
        for buf in buffers {
            guard let data = buf.floatChannelData?[0] else { continue }
            for i in 0..<Int(buf.frameLength) { peak = max(peak, abs(data[i])) }
        }
        guard peak > 0, peak < target else { return }
        let gain = target / peak
        for buf in buffers {
            guard let data = buf.floatChannelData?[0] else { continue }
            for i in 0..<Int(buf.frameLength) { data[i] *= gain }
        }
    }

    /// Loads an audio file and converts it to the engine's format (44.1 kHz mono float).
    private func loadFile(_ url: URL) -> AVAudioPCMBuffer? {
        guard let file = try? AVAudioFile(forReading: url),
              let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                         frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: src)) != nil else { return nil }
        if src.format == format { return src }

        guard let converter = AVAudioConverter(from: src.format, to: format) else { return nil }
        let ratio = format.sampleRate / src.format.sampleRate
        let capacity = AVAudioFrameCount(Double(src.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return src
        }
        return error == nil ? out : nil
    }
}

// MARK: - Menu slider

/// NSSlider's own drag handling misbehaves inside a status-bar menu: the knob isn't redrawn while
/// the menu is open, and it stops following the cursor once the cursor leaves the slider's row.
/// This tracks the drag itself: the knob follows the cursor's x until the button is released.
final class MenuSlider: NSSlider {
    private var animation: Timer?

    /// Slides the knob to a value set from code (e.g. mute/unmute), redrawing it while the menu is open.
    func show(_ value: Double) {
        animation?.invalidate()
        let from = doubleValue
        guard abs(from - value) > 0.0001 else { return }
        let start = CACurrentMediaTime()
        let duration = 0.35
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            let t = min((CACurrentMediaTime() - start) / duration, 1)
            let eased = 1 - pow(1 - t, 3)   // ease-out: fast start, gentle stop
            self.doubleValue = from + (value - from) * eased
            self.redraw()
            if t >= 1 { timer.invalidate() }
        }
        // .common so it also runs while the menu is open (the run loop is in event-tracking mode then).
        RunLoop.main.add(timer, forMode: .common)
        animation = timer
    }

    override func mouseDown(with event: NSEvent) {
        animation?.invalidate()   // a drag takes over from an unfinished slide
        guard isEnabled, let window, let cell = cell as? NSSliderCell else {
            return super.mouseDown(with: event)
        }
        // Grabbing the knob keeps it under the cursor where it was grabbed; clicking the track
        // jumps the knob's centre to the click, like a normal slider.
        let knob = cell.knobRect(flipped: isFlipped)
        let start = convert(event.locationInWindow, from: nil)
        let grabOffset = knob.contains(start) ? start.x - knob.midX : 0

        var current = event
        while true {
            let x = convert(current.locationInWindow, from: nil).x - grabOffset
            setValue(at: x, cell: cell)
            if current.type == .leftMouseUp { break }
            guard let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else { break }
            current = next
        }
    }

    /// Maps an x position (in the slider's coordinates) to a value, then redraws and sends the action.
    private func setValue(at x: CGFloat, cell: NSSliderCell) {
        let track = cell.trackRect
        let knobWidth = cell.knobRect(flipped: isFlipped).width
        let usable = max(track.width - knobWidth, 1)
        let fraction = min(max((x - track.minX - knobWidth / 2) / usable, 0), 1)
        doubleValue = minValue + Double(fraction) * (maxValue - minValue)
        redraw()
        sendAction(action, to: target)
    }

    /// The knob is placed by layout; inside an open menu that doesn't happen on its own.
    private func redraw() {
        needsLayout = true
        layoutSubtreeIfNeeded()
        display()
        CATransaction.flush()
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let sound = SoundEngine()
    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!
    private var switchItem: NSMenuItem!
    private var switchItems: [NSMenuItem] = []
    private var mousePackItem: NSMenuItem!
    private var mousePackItems: [NSMenuItem] = []
    private var keyMuteButton: NSButton!
    private var mouseMuteButton: NSButton!
    private var keySlider: MenuSlider!
    private var mouseSlider: MenuSlider!
    private var loginSwitch: NSSwitch!
    /// Left/right padding of the custom rows, matching where item titles start without a checkmark column.
    private let rowInset: CGFloat = 14
    private var accessItem: NSMenuItem!
    private var monitorsInstalled = false
    private var trustTimer: Timer?
    /// Listens for mouse activity only while the audio engine sleeps; removed on the first event.
    /// (Mouse movement fires constantly, so it isn't watched while awake.)
    private var wakeMonitor: Any?

    /// Keyboard sounds muted.
    private var muted: Bool {
        get { defaults.bool(forKey: "muted") }
        set { defaults.set(newValue, forKey: "muted") }
    }

    /// Mouse sounds on, unless muted in the menu.
    private var mouseClicks: Bool {
        get { defaults.object(forKey: "mouseClicks") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "mouseClicks") }
    }

    /// A saved slider position, kept within 0…1 so a bad value can't make clicks louder than full.
    private func savedVolume(_ key: String) -> Float {
        let value = defaults.object(forKey: key) as? Float ?? 0.6
        return value.isFinite ? min(max(value, 0), 1) : 0.6
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        sound.onSleep = { [weak self] in self?.listenForWake() }
        sound.keyVolume = savedVolume("volume")
        sound.mouseVolume = savedVolume("mouseVolume")
        if sound.keyVolume == 0 { muted = true }        // level 0 is always muted
        if sound.mouseVolume == 0 { mouseClicks = false }
        let saved = defaults.string(forKey: "switch")
        sound.switchID = Switch.all.contains { $0.id == saved } ? saved! : Switch.defaultID
        let savedMouse = defaults.string(forKey: "mousePack")
        sound.mouseID = MousePack.all.contains { $0.id == savedMouse } ? savedMouse! : MousePack.defaultID
        buildMenu()
        ensureAccessibilityThenListen()
    }

    // MARK: Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()

        menu.addItem(sectionLabel("Keyboard"))
        let (keyVolumeItem, keyMute, keyVolumeSlider) = volumeRow(
            muted ? 0 : sound.keyVolume, mute: #selector(toggleMute), change: #selector(keyVolumeChanged(_:)))
        keyMuteButton = keyMute
        keySlider = keyVolumeSlider
        menu.addItem(keyVolumeItem)
        // Shows the current switch; hovering or clicking it opens the full list.
        let switchMenu = NSMenu()
        for sw in Switch.all {
            let item = NSMenuItem(title: "\(sw.name) — \(sw.type)", action: #selector(selectSwitch(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sw.id
            switchMenu.addItem(item)
            switchItems.append(item)
        }
        switchItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        switchItem.submenu = switchMenu
        menu.addItem(switchItem)

        menu.addItem(.separator())
        menu.addItem(sectionLabel("Mouse"))
        let (mouseVolumeItem, mouseMute, mouseVolumeSlider) = volumeRow(
            mouseClicks ? sound.mouseVolume : 0, mute: #selector(toggleMouse), change: #selector(mouseVolumeChanged(_:)))
        mouseMuteButton = mouseMute
        mouseSlider = mouseVolumeSlider
        menu.addItem(mouseVolumeItem)
        let mousePackMenu = NSMenu()
        for pack in MousePack.all {
            let item = NSMenuItem(title: pack.name, action: #selector(selectMousePack(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pack.id
            mousePackMenu.addItem(item)
            mousePackItems.append(item)
        }
        mousePackItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        mousePackItem.submenu = mousePackMenu
        menu.addItem(mousePackItem)

        menu.addItem(.separator())
        let (loginItem, loginToggle) = toggleRow("Launch at Login", action: #selector(toggleLogin))
        loginSwitch = loginToggle
        menu.addItem(loginItem)
        accessItem = NSMenuItem(title: "Grant Accessibility Access…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessItem.target = self
        menu.addItem(accessItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit KeyClack", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        menu.showsStateColumn = false   // no checkmarks here, so titles sit flush left
        menu.delegate = self
        statusItem.menu = menu
        refreshMenu()
    }

    /// Re-read state that can change outside the app (Login Items, Accessibility) each time the menu opens.
    func menuWillOpen(_ menu: NSMenu) { refreshMenu() }

    /// A greyed-out heading above a group of items.
    private func sectionLabel(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// A title with an on/off switch on the right, like the Wi-Fi and Bluetooth menus.
    private func toggleRow(_ title: String, action: Selector) -> (NSMenuItem, NSSwitch) {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        view.autoresizingMask = [.width]

        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        label.sizeToFit()
        label.frame.origin = NSPoint(x: rowInset, y: (28 - label.frame.height) / 2)
        view.addSubview(label)

        let toggle = NSSwitch()
        toggle.controlSize = .small
        toggle.target = self
        toggle.action = action
        toggle.sizeToFit()
        toggle.frame.origin = NSPoint(x: 220 - rowInset - toggle.frame.width,
                                      y: (28 - toggle.frame.height) / 2)
        toggle.autoresizingMask = [.minXMargin]   // stays pinned to the right edge
        view.addSubview(toggle)

        let item = NSMenuItem()
        item.view = view
        return (item, toggle)
    }

    /// Speaker button (mute) + volume slider on one row, lined up with the menu's titles.
    /// The row stretches with the menu's width.
    private func volumeRow(_ value: Float, mute: Selector, change: Selector) -> (NSMenuItem, NSButton, MenuSlider) {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        view.autoresizingMask = [.width]

        let muteButton = NSButton(image: NSImage(), target: self, action: mute)
        muteButton.isBordered = false
        muteButton.imagePosition = .imageOnly
        muteButton.frame = NSRect(x: rowInset, y: 4, width: 22, height: 20)
        view.addSubview(muteButton)

        let slider = MenuSlider(value: Double(value), minValue: 0, maxValue: 1,
                              target: self, action: change)
        let sliderX = rowInset + 28
        slider.frame = NSRect(x: sliderX, y: 4, width: 220 - sliderX - rowInset, height: 20)
        slider.autoresizingMask = [.width]
        slider.isContinuous = true
        view.addSubview(slider)

        let item = NSMenuItem()
        item.view = view
        return (item, muteButton, slider)
    }

    private func speakerImage(on: Bool) -> NSImage? {
        NSImage(systemSymbolName: on ? "speaker.wave.2.fill" : "speaker.slash.fill",
                accessibilityDescription: on ? "Mute" : "Unmute")
    }

    private func refreshMenu() {
        let trusted = AXIsProcessTrusted()
        let symbol = trusted ? "keyboard" : "exclamationmark.triangle"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "KeyClack")
        image?.isTemplate = true   // follows the menu bar's light/dark colour
        statusItem.button?.image = image
        statusItem.button?.appearsDisabled = muted && !mouseClicks   // dimmed while fully silent
        keyMuteButton.image = speakerImage(on: !muted)
        mouseMuteButton.image = speakerImage(on: mouseClicks)
        // Muted shows as zero; unmuted shows the remembered level.
        keySlider.show(muted ? 0 : Double(sound.keyVolume))
        mouseSlider.show(mouseClicks ? Double(sound.mouseVolume) : 0)
        switchItem.title = Switch.all.first { $0.id == sound.switchID }?.name ?? ""
        for item in switchItems {
            item.state = item.representedObject as? String == sound.switchID ? .on : .off
        }
        mousePackItem.title = MousePack.all.first { $0.id == sound.mouseID }?.name ?? ""
        for item in mousePackItems {
            item.state = item.representedObject as? String == sound.mouseID ? .on : .off
        }
        loginSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
        accessItem.isHidden = trusted
    }

    /// Dragging sets the level; level 0 is muted and anything above it is unmuted. The mute button
    /// is separate: it keeps the level and only shows the slider at zero.
    @objc private func keyVolumeChanged(_ sender: NSSlider) {
        sound.keyVolume = sender.floatValue
        defaults.set(sound.keyVolume, forKey: "volume")
        if muted != (sound.keyVolume == 0) { muted = sound.keyVolume == 0; refreshMenu() }
        // Preview the new level once the knob is released, not on every drag step.
        if !muted, NSApp.currentEvent?.type == .leftMouseUp { sound.play(.normal, isDown: true) }
    }

    @objc private func mouseVolumeChanged(_ sender: NSSlider) {
        sound.mouseVolume = sender.floatValue
        defaults.set(sound.mouseVolume, forKey: "mouseVolume")
        if mouseClicks != (sound.mouseVolume > 0) { mouseClicks = sound.mouseVolume > 0; refreshMenu() }
        if mouseClicks, NSApp.currentEvent?.type == .leftMouseUp { sound.play(.left) }
    }

    @objc private func selectSwitch(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        sound.switchID = id
        defaults.set(id, forKey: "switch")
        refreshMenu()
        if !muted { sound.play(.normal, isDown: true) }   // preview the new switch
    }

    @objc private func selectMousePack(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        sound.mouseID = id
        defaults.set(id, forKey: "mousePack")
        refreshMenu()
        if mouseClicks { sound.play(.left) }   // preview the new pack
    }

    /// At level 0 there's nothing to unmute to, so the button does nothing.
    @objc private func toggleMute() {
        guard sound.keyVolume > 0 else { return }
        muted.toggle()
        refreshMenu()
        if !muted { sound.play(.normal, isDown: true) }   // a click to confirm sound is back
    }

    @objc private func toggleMouse() {
        guard sound.mouseVolume > 0 else { return }
        mouseClicks.toggle()
        refreshMenu()
        if mouseClicks { sound.play(.left) }   // a click to confirm sound is back
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSSound.beep()
            NSLog("KeyClack: launch at login failed: \(error)")
        }
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()   // the user has to approve it there
        }
        refreshMenu()
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Keyboard listening

    /// Global key monitoring needs Accessibility permission. Prompt once, then keep watching it:
    /// install the monitors when it's granted, and update the menu bar icon if it's granted or revoked later.
    private func ensureAccessibilityThenListen() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        var wasTrusted = AXIsProcessTrustedWithOptions(options)
        if wasTrusted { installMonitors() }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let trusted = AXIsProcessTrusted()
            guard trusted != wasTrusted else { return }
            wasTrusted = trusted
            if trusted { self.installMonitors() }
            self.refreshMenu()
        }
    }

    private func installMonitors() {
        guard !monitorsInstalled else { return }
        monitorsInstalled = true
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
        // Keys typed in other apps
        NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] e in self?.handle(e) }
        // Keys typed while this app is focused (e.g. menu open)
        NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in
            self?.handle(e)
            return e
        }
        // Clicks in other apps (clicks inside KeyClack's own menu stay silent). Press only: the
        // release sound (sounds/mouse/*-up.wav, kept but not played) collided with fast clicks.
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] e in
            guard let self, self.mouseClicks else { return }
            switch e.type {
            case .leftMouseDown: self.sound.play(.left)
            case .rightMouseDown: self.sound.play(.right)
            default: self.sound.play(.other)
            }
        }
    }

    /// Wakes the audio engine on the first mouse move, scroll or click after it went to sleep,
    /// so it's usually running again before the next key press.
    private func listenForWake() {
        // With keyboard and mouse both muted nothing will play; unmuting plays a click, which wakes it.
        guard wakeMonitor == nil, !muted || mouseClicks else { return }
        wakeMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .scrollWheel, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            guard let self else { return }
            self.sound.wake()
            if let monitor = self.wakeMonitor { NSEvent.removeMonitor(monitor) }
            self.wakeMonitor = nil
        }
    }

    private func handle(_ e: NSEvent) {
        guard !muted else { return }
        switch e.type {
        case .keyDown:
            if !e.isARepeat { sound.play(kind(for: e.keyCode), isDown: true, keyCode: e.keyCode) }  // real keys don't repeat-click
        case .keyUp:
            sound.play(kind(for: e.keyCode), isDown: false, keyCode: e.keyCode)
        case .flagsChanged:
            if e.keyCode == 57 { sound.play(.modifier, isDown: true, keyCode: e.keyCode); return }  // Caps Lock only reports toggles
            guard let isDown = modifierIsDown(e) else { return }
            sound.play(.modifier, isDown: isDown, keyCode: e.keyCode)
        default:
            break
        }
    }

    private func kind(for keyCode: UInt16) -> KeyKind {
        switch keyCode {
        case 49: return .space
        case 36, 76: return .enter          // Return, keypad Enter
        case 51, 117: return .backspace     // Delete, forward Delete
        default: return .normal
        }
    }

    /// Whether this exact modifier key went down. The generic flag stays set while the other side's
    /// key (e.g. both Shifts) is still held, so left/right keys check their own device bit.
    private func modifierIsDown(_ e: NSEvent) -> Bool? {
        let deviceMask: UInt
        switch e.keyCode {
        case 56: deviceMask = 0x02      // left shift
        case 60: deviceMask = 0x04      // right shift
        case 59: deviceMask = 0x01      // left control
        case 62: deviceMask = 0x2000    // right control
        case 58: deviceMask = 0x20      // left option
        case 61: deviceMask = 0x40      // right option
        case 55: deviceMask = 0x08      // left command
        case 54: deviceMask = 0x10      // right command
        case 63: return e.modifierFlags.contains(.function)
        default: return nil
        }
        return e.modifierFlags.rawValue & deviceMask != 0
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
