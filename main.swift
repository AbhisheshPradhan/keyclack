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
        Switch(id: "holypanda", name: "Holy Panda", type: "Tactile Premium"),
        Switch(id: "cream", name: "NK Cream", type: "Buttery Linear"),
        Switch(id: "topre", name: "Topre", type: "Premium Rubber Dome"),
        Switch(id: "turquoise", name: "Turquoise Tealios", type: "Premium Linear"),
    ]

    static let defaultID = "holypanda"
}

// MARK: - Audio

final class SoundEngine {
    private var engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var players: [AVAudioPlayerNode] = []
    private var pitches: [AVAudioUnitVarispeed] = []   // one per player
    private var nextPlayer = 0
    private var downSounds: [KeyKind: [AVAudioPCMBuffer]] = [:]
    private var upSounds: [KeyKind: [AVAudioPCMBuffer]] = [:]
    private var configObserver: NSObjectProtocol?
    private var pendingRebuild: DispatchWorkItem?

    /// Slider position (0…1). Kept here as well as on the mixer, so a rebuilt engine starts at the same level.
    private var level: Float = 0.6
    var volume: Float {
        get { level }
        set { level = newValue; engine.mainMixerNode.outputVolume = gain }
    }
    /// Loudness is heard logarithmically, so a linear slider sounds full-volume over most of its
    /// range. A cubic curve spreads the audible change evenly (half-way ≈ −18 dB).
    private var gain: Float { level * level * level }

    /// The switch currently playing; setting it loads that switch's sounds.
    var switchID = "" {
        didSet { if switchID != oldValue { loadSwitch(switchID) } }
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
    }

    /// Creates the engine and a pool of players (so fast typing overlaps instead of cutting off).
    private func buildEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine.stop()
        engine = AVAudioEngine()
        players = []
        pitches = []
        for _ in 0..<12 {
            let p = AVAudioPlayerNode()
            let v = AVAudioUnitVarispeed()
            engine.attach(p)
            engine.attach(v)
            connect(p, to: v)
            connect(v, to: engine.mainMixerNode)
            players.append(p)
            pitches.append(v)
        }
        nextPlayer = 0
        engine.mainMixerNode.outputVolume = gain
        // The device's format changed under us (e.g. Bluetooth switching modes).
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.scheduleRebuild() }
        start()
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
        let work = DispatchWorkItem { [weak self] in self?.buildEngine() }
        pendingRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func start() {
        if !engine.isRunning {
            do { try engine.start() } catch { NSLog("KeyClack: audio engine failed to start: \(error)") }
        }
        players.forEach { startPlayer($0) }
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

    func play(_ kind: KeyKind, isDown: Bool) {
        let set = isDown ? downSounds : upSounds
        guard let buffer = set[kind]?.randomElement() else { return }
        if !engine.isRunning { start() }
        guard engine.isRunning else { return }
        let p = players[nextPlayer]
        // A slightly different pitch and loudness each time, so repeated keys don't sound robotic.
        pitches[nextPlayer].rate = .random(in: 0.97...1.03)
        p.volume = .random(in: 0.85...1.0)
        nextPlayer = (nextPlayer + 1) % players.count
        p.scheduleBuffer(buffer, at: nil, options: .interrupts)
        if !p.isPlaying { startPlayer(p) }
    }

    // MARK: Loading

    /// Reads a switch folder: key-down.mp3, key-down-2.mp3 … (random variants), key-up.mp3,
    /// and optional space/enter/backspace-down/up.mp3. Missing special keys use the key sounds.
    private func loadSwitch(_ id: String) {
        guard let folder = Bundle.main.resourceURL?
            .appendingPathComponent("sounds/\(id)", isDirectory: true) else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var sounds: [String: [AVAudioPCMBuffer]] = [:]
        for url in files where url.pathExtension.lowercased() == "mp3" {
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

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let sound = SoundEngine()
    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!
    private var switchItem: NSMenuItem!
    private var switchItems: [NSMenuItem] = []
    private var muteButton: NSButton!
    private var loginSwitch: NSSwitch!
    /// Left/right padding of the custom rows, matching where item titles start without a checkmark column.
    private let rowInset: CGFloat = 14
    private var accessItem: NSMenuItem!
    private var monitorsInstalled = false
    private var trustTimer: Timer?

    private var muted: Bool {
        get { defaults.bool(forKey: "muted") }
        set { defaults.set(newValue, forKey: "muted") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        sound.volume = defaults.object(forKey: "volume") as? Float ?? 0.6
        let saved = defaults.string(forKey: "switch")
        sound.switchID = Switch.all.contains { $0.id == saved } ? saved! : Switch.defaultID
        buildMenu()
        ensureAccessibilityThenListen()
    }

    // MARK: Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()

        menu.addItem(sectionLabel("Volume"))
        menu.addItem(volumeSliderItem())

        menu.addItem(.separator())
        // Shows the current switch; hovering or clicking it opens the full list.
        menu.addItem(sectionLabel("Switch"))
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
        menu.addItem(loginSwitchItem())
        accessItem = NSMenuItem(title: "Grant Accessibility Access…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessItem.target = self
        menu.addItem(accessItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit KeyClack", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        menu.showsStateColumn = false   // no checkmarks here, so titles sit flush left
        statusItem.menu = menu
        refreshMenu()
    }

    /// A greyed-out heading above a group of items.
    private func sectionLabel(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// Speaker button (mute) + volume slider on one row, lined up with the menu's titles.
    /// The row stretches with the menu's width.
    /// "Launch at Login" with an on/off switch on the right, like the Wi-Fi and Bluetooth menus.
    private func loginSwitchItem() -> NSMenuItem {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        view.autoresizingMask = [.width]

        let label = NSTextField(labelWithString: "Launch at Login")
        label.font = .menuFont(ofSize: 0)
        label.sizeToFit()
        label.frame.origin = NSPoint(x: rowInset, y: (28 - label.frame.height) / 2)
        view.addSubview(label)

        loginSwitch = NSSwitch()
        loginSwitch.controlSize = .small
        loginSwitch.target = self
        loginSwitch.action = #selector(toggleLogin)
        loginSwitch.sizeToFit()
        loginSwitch.frame.origin = NSPoint(x: 220 - rowInset - loginSwitch.frame.width,
                                           y: (28 - loginSwitch.frame.height) / 2)
        loginSwitch.autoresizingMask = [.minXMargin]   // stays pinned to the right edge
        view.addSubview(loginSwitch)

        let item = NSMenuItem()
        item.view = view
        return item
    }

    private func volumeSliderItem() -> NSMenuItem {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        view.autoresizingMask = [.width]

        muteButton = NSButton(image: NSImage(), target: self, action: #selector(toggleMute))
        muteButton.isBordered = false
        muteButton.imagePosition = .imageOnly
        muteButton.toolTip = "Mute (⌃⌥⌘M)"
        muteButton.frame = NSRect(x: rowInset, y: 4, width: 22, height: 20)
        view.addSubview(muteButton)

        let slider = NSSlider(value: Double(sound.volume), minValue: 0, maxValue: 1,
                              target: self, action: #selector(volumeChanged(_:)))
        let sliderX = rowInset + 28
        slider.frame = NSRect(x: sliderX, y: 4, width: 220 - sliderX - rowInset, height: 20)
        slider.autoresizingMask = [.width]
        slider.isContinuous = true
        view.addSubview(slider)

        let item = NSMenuItem()
        item.view = view
        return item
    }

    private func refreshMenu() {
        let trusted = AXIsProcessTrusted()
        let symbol = trusted ? "keyboard" : "exclamationmark.triangle"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "KeyClack")
        image?.isTemplate = true   // follows the menu bar's light/dark colour
        statusItem.button?.image = image
        statusItem.button?.appearsDisabled = muted   // dimmed while muted
        muteButton.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                   accessibilityDescription: muted ? "Unmute" : "Mute")
        switchItem.title = Switch.all.first { $0.id == sound.switchID }?.name ?? ""
        for item in switchItems {
            item.state = item.representedObject as? String == sound.switchID ? .on : .off
        }
        loginSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
        accessItem.isHidden = trusted
    }

    @objc private func volumeChanged(_ sender: NSSlider) {
        sound.volume = sender.floatValue
        defaults.set(sound.volume, forKey: "volume")
        // Preview the new level once the knob is released, not on every drag step.
        if NSApp.currentEvent?.type == .leftMouseUp { sound.play(.normal, isDown: true) }
    }

    @objc private func selectSwitch(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        sound.switchID = id
        defaults.set(id, forKey: "switch")
        refreshMenu()
        sound.play(.normal, isDown: true)   // preview the new switch
    }

    @objc private func toggleMute() {
        muted.toggle()
        refreshMenu()
        if !muted { sound.play(.normal, isDown: true) }   // a click to confirm sound is back
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch { NSSound.beep() }
        refreshMenu()
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Keyboard listening

    /// Global key monitoring needs Accessibility permission. Prompt once, then poll until granted.
    private func ensureAccessibilityThenListen() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            installMonitors()
            return
        }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self, AXIsProcessTrusted() else { return }
            timer.invalidate()
            self.installMonitors()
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
        // (the mute shortcut is swallowed here so it isn't also passed on while KeyClack is active)
        NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in
            self?.handle(e)
            return self?.isMuteShortcut(e) == true ? nil : e
        }
    }

    /// ⌃⌥⌘M
    private func isMuteShortcut(_ e: NSEvent) -> Bool {
        e.type == .keyDown && e.keyCode == 46
            && e.modifierFlags.intersection([.shift, .control, .option, .command]) == [.control, .option, .command]
    }

    private func handle(_ e: NSEvent) {
        if isMuteShortcut(e) {
            if !e.isARepeat { toggleMute() }
            return
        }
        guard !muted else { return }
        switch e.type {
        case .keyDown:
            if !e.isARepeat { sound.play(kind(for: e.keyCode), isDown: true) }  // real keys don't repeat-click
        case .keyUp:
            sound.play(kind(for: e.keyCode), isDown: false)
        case .flagsChanged:
            if e.keyCode == 57 { sound.play(.modifier, isDown: true); return }  // Caps Lock only reports toggles
            guard let flag = modifierFlag(for: e.keyCode) else { return }
            sound.play(.modifier, isDown: e.modifierFlags.contains(flag))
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

    private func modifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 56, 60: return .shift
        case 59, 62: return .control
        case 58, 61: return .option
        case 55, 54: return .command
        case 63: return .function
        default: return nil
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
