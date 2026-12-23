import Cocoa
import SwiftUI
import ApplicationServices
import CoreAudio
import Darwin
import Security
import ServiceManagement
import MediaPlayer
import OSLog
#if canImport(Sparkle)
import Sparkle
#endif

// Explicit offline UI inspection mode. Normal launches are unaffected. Release
// screenshots use an isolated config/defaults suite and never real credentials.
private let offlinePreview = ProcessInfo.processInfo.environment["JUST_ALOUD_OFFLINE_PREVIEW"] == "1"

// Temporary opt-in input diagnostics: never record selected text or credentials.
private let creditsLog = Logger(subsystem: "space.exlumina.justaloud", category: "credits")
private let inputDiagnostics = CommandLine.arguments.contains("--diagnose-input")
private func inputDiagnostic(_ message: String) {
    guard inputDiagnostics else { return }
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("just-aloud-input-diagnostic.log")
    let line = "\(Date()) \(message)\n"
    if !FileManager.default.fileExists(atPath: path) {
        FileManager.default.createFile(atPath: path, contents: nil,
                                      attributes: [.posixPermissions: 0o600])
    }
    guard let file = FileHandle(forWritingAtPath: path) else { return }
    defer { try? file.close() }
    if let size = try? file.seekToEnd(), size >= 128 * 1024 {
        try? file.truncate(atOffset: 0)
        try? file.seek(toOffset: 0)
    }
    try? file.write(contentsOf: Data(line.utf8))
}

// MARK: - Config paths

private let configDir: String = {
    if let override = ProcessInfo.processInfo.environment["JUST_ALOUD_CONFIG_DIR"],
       !override.isEmpty { return override }
    return (NSHomeDirectory() as NSString).appendingPathComponent(".config/just-aloud")
}()
private let configPath = (configDir as NSString).appendingPathComponent("config")
private let speakPath: String = {
    if let bundled = Bundle.main.path(forResource: "just-aloud", ofType: nil) { return bundled }
    let userInstall = (NSHomeDirectory() as NSString)
        .appendingPathComponent(".local/bin/just-aloud")
    if FileManager.default.isExecutableFile(atPath: userInstall) { return userInstall }
    return Bundle.main.path(forResource: "just-aloud", ofType: nil) ?? userInstall
}()
private let playbackRuntimeDir: String = {
    #if TESTING
    if let directory = ProcessInfo.processInfo.environment["JUST_ALOUD_TEST_RUNTIME_DIR"],
       !directory.isEmpty { return directory }
    #endif
    if offlinePreview {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("just-aloud-preview-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory.path
    }
    return NSTemporaryDirectory()
}()
private let audioControlPath = (playbackRuntimeDir as NSString)
    .appendingPathComponent("just_aloud_audio_control")
private let speechPIDPath = (playbackRuntimeDir as NSString)
    .appendingPathComponent("just_aloud_tts.pid")
private let playbackStatePath = (playbackRuntimeDir as NSString)
    .appendingPathComponent("just_aloud_audio_state")
private let statusItemAutosaveName = "JustAloudMenuBar"
private let welcomeCompletionKey = "welcomeCompleted"
private let welcomeDefaults: UserDefaults = {
    if let suite = ProcessInfo.processInfo.environment["JUST_ALOUD_DEFAULTS_SUITE"],
       !suite.isEmpty,
       let isolatedDefaults = UserDefaults(suiteName: suite) {
        return isolatedDefaults
    }
    return .standard
}()

private let customProviderRoot = URL(fileURLWithPath: configDir, isDirectory: true)
    .appendingPathComponent("providers", isDirectory: true)

private func validProviderID(_ id: String) -> Bool {
    let bytes = Array(id.utf8)
    guard (1...48).contains(bytes.count), let first = bytes.first else { return false }
    let alphanumeric: (UInt8) -> Bool = { (97...122).contains($0) || (48...57).contains($0) }
    return alphanumeric(first) && bytes.allSatisfy { alphanumeric($0) || $0 == 45 }
}

// MARK: - Config model

struct Config {
    // Backend selection
    var ttsBackend:         String = "auto"          // "auto", "elevenlabs", or "local"
    var fallbackEngine = "macos"
    var speechLanguage = "auto"
    var macOSSpeed = 1.0
    var customProviderID = ""
    var customSpeed = 1.0
    var backendsInstalled:  String = "elevenlabs"   // "elevenlabs", "local", or "both"

    // ElevenLabs settings
    var voiceId:         String = "pFZP5JQG7iQjIQuC4Bku"
    var customVoiceIds:  [String] = []
    var customVoiceNames: [String: String] = [:]
    var modelId:         String = "eleven_flash_v2_5"
    var stability:       Double = 0.5
    var similarityBoost: Double = 0.75
    var style:           Double = 0.0
    var useSpeakerBoost: Bool   = true

    // Local TTS settings
    var localVoice:      String = "bf_lily"
    var localSpeed:      Double = 1.0

    // ElevenLabs speed (shared name kept for config compat)
    var speed:           Double = 1.0

    // Pitch-preserving local playback multiplier. The effective cloud speed is
    // SPEED × PLAYBACK_SPEED and is exposed as one native slider.
    var playbackSpeed:   Double = 1.0

    // Inter-sentence pause in real elapsed milliseconds at every speech speed
    var sentencePause:   Int    = 400

    static func load(from path: String = configPath) -> Config {
        var c = Config()
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return c }
        for line in raw.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let eqRange = line.range(of: "=") else { continue }
            let key = String(line[line.startIndex..<eqRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            var value = String(line[eqRange.upperBound...])
                .trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) ||
               (value.hasPrefix("'")  && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            switch key {
            case "FALLBACK_ENGINE":
                if ["macos", "kokoro", "none"].contains(value) { c.fallbackEngine = value }
            case "SPEECH_LANGUAGE":
                if ["auto", "en", "de"].contains(value) { c.speechLanguage = value }
            case "CUSTOM_PROVIDER_ID":
                if validProviderID(value) { c.customProviderID = value }
            case "CUSTOM_SPEED":
                if let speed = Double(value), speed.isFinite { c.customSpeed = min(max(speed, 0.5), 3.0) }
            case "MACOS_SPEED":
                if let speed = Double(value), speed.isFinite { c.macOSSpeed = min(max(speed, 0.5), 2.0) }
            case "TTS_BACKEND":          c.ttsBackend        = value
            case "TTS_BACKENDS_INSTALLED":c.backendsInstalled = value
            case "VOICE_ID":             c.voiceId            = value
            case "CUSTOM_VOICE_IDS":
                c.customVoiceIds = value.split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            case "CUSTOM_VOICE_NAMES_B64":
                for entry in value.split(separator: ",") {
                    guard let separator = entry.firstIndex(of: ":") else { continue }
                    let id = String(entry[..<separator])
                    let encodedName = String(entry[entry.index(after: separator)...])
                    guard !id.isEmpty,
                          let data = Data(base64Encoded: encodedName),
                          let name = String(data: data, encoding: .utf8),
                          !name.isEmpty else { continue }
                    c.customVoiceNames[id] = name
                }
            case "MODEL_ID":             c.modelId            = value
            case "STABILITY":            c.stability          = Double(value) ?? c.stability
            case "SIMILARITY_BOOST":     c.similarityBoost    = Double(value) ?? c.similarityBoost
            case "STYLE":                c.style              = Double(value) ?? c.style
            case "USE_SPEAKER_BOOST":    c.useSpeakerBoost    = value == "true" || value == "1"
            case "SPEED":                c.speed              = Double(value) ?? c.speed
            case "PLAYBACK_SPEED":       c.playbackSpeed      = Double(value) ?? c.playbackSpeed
            case "LOCAL_VOICE":          c.localVoice         = value
            case "LOCAL_SPEED":          c.localSpeed         = Double(value) ?? c.localSpeed
            case "SENTENCE_PAUSE":       c.sentencePause      = min(max(Int(value) ?? c.sentencePause, 0), sentencePauseMaximum)
            default: break
            }
        }
        if !c.voiceId.isEmpty,
           !knownVoices.contains(where: { $0.id == c.voiceId }),
           !c.customVoiceIds.contains(c.voiceId) {
            c.customVoiceIds.append(c.voiceId)
        }
        var seen = Set<String>()
        c.customVoiceIds = c.customVoiceIds.filter { seen.insert($0).inserted }
        c.customVoiceNames = c.customVoiceNames.filter { c.customVoiceIds.contains($0.key) }
        return c
    }

    func save() {
        try? FileManager.default.createDirectory(
            atPath: configDir, withIntermediateDirectories: true, attributes: nil)
        let encodedVoiceNames = customVoiceIds.compactMap { id -> String? in
            guard let name = customVoiceNames[id], !name.isEmpty else { return nil }
            return "\(id):\(Data(name.utf8).base64EncodedString())"
        }.joined(separator: ",")
        let lines = [
            "TTS_BACKEND=\"\(ttsBackend)\"",
            "CUSTOM_PROVIDER_ID=\"\(customProviderID)\"",
            "CUSTOM_SPEED=\"\(String(format: "%.2f", customSpeed))\"",
            "FALLBACK_ENGINE=\"\(fallbackEngine)\"",
            "SPEECH_LANGUAGE=\"\(speechLanguage)\"",
            "MACOS_SPEED=\"\(String(format: "%.2f", macOSSpeed))\"",
            "TTS_BACKENDS_INSTALLED=\"\(backendsInstalled)\"",
            "VOICE_ID=\"\(voiceId)\"",
            "CUSTOM_VOICE_IDS=\"\(customVoiceIds.joined(separator: ","))\"",
            "CUSTOM_VOICE_NAMES_B64=\"\(encodedVoiceNames)\"",
            "MODEL_ID=\"\(modelId)\"",
            "STABILITY=\"\(String(format: "%.2f", stability))\"",
            "SIMILARITY_BOOST=\"\(String(format: "%.2f", similarityBoost))\"",
            "STYLE=\"\(String(format: "%.2f", style))\"",
            "USE_SPEAKER_BOOST=\"\(useSpeakerBoost ? "true" : "false")\"",
            "SPEED=\"\(String(format: "%.2f", speed))\"",
            "PLAYBACK_SPEED=\"\(String(format: "%.2f", playbackSpeed))\"",
            "LOCAL_VOICE=\"\(localVoice)\"",
            "LOCAL_SPEED=\"\(String(format: "%.2f", localSpeed))\"",
            "SENTENCE_PAUSE=\"\(sentencePause)\"",
        ]
        try? (lines.joined(separator: "\n") + "\n")
            .write(toFile: configPath, atomically: true, encoding: .utf8)
    }
}

// MARK: - Static data

// Public preset voices preserved from the stable upstream Speak11 release.
private let knownVoices: [(name: String, id: String)] = [
    ("Lily — British, raspy",      "pFZP5JQG7iQjIQuC4Bku"),
    ("Alice — British, confident", "Xb7hH8MSUJpSbSDYk0k2"),
    ("Rachel — calm",              "21m00Tcm4TlvDq8ikWAM"),
    ("Adam — deep",                "pNInz6obpgDQGcFmaJgB"),
    ("Domi — strong",              "AZnzlk1XvdvUeBnXmlld"),
    ("Josh — young, deep",         "TxGEqnHWrfWFTfGW9XjX"),
    ("Sam — raspy",                "yoZ06aMxZJJ28mfd3POQ"),
]

// Kokoro voices (curated English subset)
private let kokoroVoices: [(name: String, id: String)] = [
    ("Lily — British, bright", "bf_lily"),
    ("Heart — warm",           "af_heart"),
    ("Bella — soft",           "af_bella"),
    ("Nova — confident",       "af_nova"),
    ("Sarah — gentle",         "af_sarah"),
    ("Sky — bright",           "af_sky"),
    ("Adam — deep",            "am_adam"),
    ("Echo — clear",           "am_echo"),
    ("Eric — steady",          "am_eric"),
    ("Michael — warm",         "am_michael"),
    ("Emma — British, warm",   "bf_emma"),
    ("George — British, deep", "bm_george"),
]

private let knownModels: [(name: String, id: String)] = [
    ("v3 — best quality",         "eleven_v3"),
    ("Flash v2.5 — fastest",      "eleven_flash_v2_5"),
    ("Turbo v2.5 — fast, ½ cost", "eleven_turbo_v2_5"),
    ("Multilingual v2 — 29 langs","eleven_multilingual_v2"),
]

// ElevenLabs synthesis accepts up to 1.2×. Faster effective speeds use the
// pitch-preserving AVAudioUnitTimePitch stage in just-aloud-audio.
private let minEffectiveSpeed = 0.7
private let maxEffectiveSpeed = 3.0
private let speedStep = 0.05

// Kokoro accepts a wider speed range
private let sentencePauseMaximum = 1_000
private let sentencePauseSliderStep = 10.0

// MARK: - CoreAudio mute check (in-process, microseconds)

private func getDefaultOutputDevice() -> AudioDeviceID? {
    var deviceID: AudioDeviceID = kAudioObjectUnknown
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(AudioObjectID(kAudioObjectSystemObject), &address) else { return nil }
    let err = AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
    )
    return (err == noErr && deviceID != kAudioObjectUnknown) ? deviceID : nil
}

func isOutputMuted() -> Bool {
    guard let deviceID = getDefaultOutputDevice() else { return false }
    var muted: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(deviceID, &address) else { return false }
    let err = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
    return err == noErr && muted == 1
}

func unmuteOutput() {
    guard let deviceID = getDefaultOutputDevice() else { return }
    var muted: UInt32 = 0
    let size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    guard AudioObjectHasProperty(deviceID, &address) else { return }
    AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &muted)
}

// MARK: - Native keyboard trigger

private struct PlaybackShortcut: Codable, Equatable {
    static let editableModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    static let standard = PlaybackShortcut(keyCode: 44, modifierBits: (CGEventFlags.maskAlternate.union(.maskShift)).rawValue,
                                           label: "⌥⇧/", usesRightShift: true)
    static let defaultsKey = "playbackShortcut"
    let keyCode: Int64
    let modifierBits: UInt64
    let label: String
    let usesRightShift: Bool

    static func load() -> Self {
        guard let data = welcomeDefaults.data(forKey: defaultsKey),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return standard }
        return value
    }

    init(keyCode: Int64, modifierBits: UInt64, label: String, usesRightShift: Bool = false) {
        self.keyCode = keyCode
        self.modifierBits = modifierBits
        self.label = label
        self.usesRightShift = usesRightShift
    }

    init?(event: NSEvent) {
        guard event.type == .keyDown, !event.isARepeat, event.keyCode != 53 else { return nil }
        let flags = event.modifierFlags
        let modifiers: [(NSEvent.ModifierFlags, CGEventFlags, String)] = [
            (.control, .maskControl, "⌃"), (.option, .maskAlternate, "⌥"),
            (.shift, .maskShift, "⇧"), (.command, .maskCommand, "⌘")
        ]
        var bits: CGEventFlags = []
        var title = ""
        for (flag, mask, symbol) in modifiers where flags.contains(flag) {
            bits.insert(mask)
            title += symbol
        }
        let names: [UInt16: String] = [
            36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 76: "Enter",
            115: "Home", 116: "Page Up", 117: "Forward Delete", 119: "End", 121: "Page Down",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
            105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17",
            79: "F18", 80: "F19", 90: "F20"
        ]
        let character = event.charactersIgnoringModifiers?.uppercased() ?? ""
        let key = names[event.keyCode] ?? (character.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) && !(0xE000...0xF8FF).contains($0.value)
        } && !character.isEmpty ? character : "Key \(event.keyCode)")
        self.init(keyCode: Int64(event.keyCode), modifierBits: bits.rawValue, label: title + key)
    }

    func matches(code: Int64, flags: CGEventFlags) -> Bool {
        keyCode == code && modifierBits == flags.intersection(Self.editableModifiers).rawValue
    }
}

private enum ShortcutPressCount: Int {
    case single = 1, double, hold
}

private struct DoublePressSequence {
    private var firstPress: TimeInterval?
    private static let interval: TimeInterval = 0.4

    mutating func reset() { firstPress = nil }

    mutating func register(at time: TimeInterval) -> Bool {
        if let firstPress, time >= firstPress, time - firstPress <= Self.interval {
            reset()
            return true
        }
        firstPress = time
        return false
    }
}

// Module-level tap reference so the C callback can re-enable it after a timeout.
private var globalTap: CFMachPort?
// Weak ref so the C callback can update the menu bar icon.
private weak var appDelegateRef: AppDelegate?

// Observe without consuming Shift, so typing and selection retain native behavior.
private enum RightShiftAction: Equatable { case start, togglePlayback, beginHold, endHold }
private struct RightShiftTap {
    private var pressedAt: TimeInterval?
    private var doubleTap = DoublePressSequence()
    private var holding = false
    private let holdLimit: TimeInterval = 0.5
    var holdDeadline: TimeInterval? { holding ? nil : pressedAt.map { $0 + holdLimit } }
    private let tapLimit: TimeInterval = 0.35

    @discardableResult mutating func reset() -> RightShiftAction? {
        let action: RightShiftAction? = holding ? .endHold : nil
        pressedAt = nil
        doubleTap.reset()
        holding = false
        return action
    }
    mutating func beginHold(time: TimeInterval) -> Bool {
        guard !holding, let deadline = holdDeadline, time >= deadline else { return false }
        holding = true
        doubleTap.reset()
        return true
    }

    mutating func update(type: CGEventType, code: Int64, flags: CGEventFlags,
                         time: TimeInterval, active: Bool,
                         startPressCount: ShortcutPressCount = .double) -> RightShiftAction? {
        if active { doubleTap.reset() }
        let modifiers = flags.intersection([.maskAlternate, .maskShift, .maskControl, .maskCommand, .maskSecondaryFn])
        if [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel].contains(type) {
            return reset()
        }
        guard type == .flagsChanged else { return nil }
        guard code == 60 else { return reset() }
        // NX_DEVICERSHIFTKEYMASK distinguishes right-down from a release with
        // Left Shift still held. Aggregate maskShift alone cannot do that.
        if flags.rawValue & 0x4 != 0 && flags.rawValue & 0x2 == 0 && modifiers == [.maskShift] {
            if pressedAt == nil { pressedAt = time }
            return nil
        }
        if holding { return reset() }
        guard modifiers.isEmpty, let down = pressedAt,
              time >= down, time - down <= tapLimit else { reset(); return nil }
        pressedAt = nil
        if active { return .togglePlayback }
        if startPressCount == .single { return .start }
        return doubleTap.register(at: time) ? .start : nil
    }
}
private struct RecordedShortcutHold {
    private var held = false
    private var consumesKeyUp = false

    mutating func reset() -> RightShiftAction? {
        consumesKeyUp = false
        return endHold()
    }

    private mutating func endHold() -> RightShiftAction? {
        guard held else { return nil }
        held = false
        return .endHold
    }

    mutating func update(type: CGEventType, code: Int64, flags: CGEventFlags,
                         autorepeat: Bool, shortcut: PlaybackShortcut) -> (consume: Bool, action: RightShiftAction?) {
        if type == .keyUp && code == shortcut.keyCode && consumesKeyUp {
            consumesKeyUp = false
            return (true, endHold())
        }
        if type == .keyDown && code == shortcut.keyCode {
            // Consume the release and repeats even if modifiers were released first.
            if consumesKeyUp { return (true, nil) }
            guard shortcut.matches(code: code, flags: flags) else { return (false, nil) }
            guard !autorepeat else { return (true, nil) }
            consumesKeyUp = true
            held = true
            return (true, .beginHold)
        }
        if type == .flagsChanged && !shortcut.matches(code: shortcut.keyCode, flags: flags) {
            return (false, endHold())
        }
        if [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel].contains(type) {
            return (false, endHold())
        }
        return (false, nil)
    }
}

private var rightShiftTap = RightShiftTap()
private var recordedDoublePress = DoublePressSequence()
private var recordedShortcutHold = RecordedShortcutHold()
private let justAloudCopyEventTag: Int64 = 0x4A41434F5059

private let hotkeyCallback: CGEventTapCallBack = { _, type, event, _ in
    // If the tap was disabled (e.g. callback was too slow), re-enable it.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        appDelegateRef?.resetShortcutGestures()
        if let tap = globalTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passRetained(event)
    }

    if event.getIntegerValueField(.eventSourceUserData) == justAloudCopyEventTag { return Unmanaged.passRetained(event) }
    if type == .leftMouseDown && event.getIntegerValueField(.mouseEventClickState) >= 2 {
        appDelegateRef?.invalidateSelectionSession()
    }
    guard let delegate = appDelegateRef, !delegate.recordingShortcut else {
        return Unmanaged.passRetained(event)
    }
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let autorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    if !delegate.playbackShortcut.usesRightShift && delegate.recordedShortcutPressCount == .hold {
        let result = recordedShortcutHold.update(type: type, code: keyCode, flags: event.flags,
                                                 autorepeat: autorepeat, shortcut: delegate.playbackShortcut)
        if let action = result.action { delegate.handleRightShift(action) }
        return result.consume ? nil : Unmanaged.passRetained(event)
    }
    let eventTime = Double(event.timestamp) / 1_000_000_000
    if delegate.playbackShortcut.usesRightShift,
       let action = rightShiftTap.update(type: type, code: keyCode, flags: event.flags,
                                         time: eventTime, active: delegate.hasShiftPlaybackSession,
                                         startPressCount: delegate.rightShiftPressCount) {
        // The tap is installed on the main run loop, as are playback controls.
        delegate.handleRightShift(action)
    }
    delegate.scheduleRightShiftHold()
    if [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel].contains(type) {
        recordedDoublePress.reset()
    }
    guard type == .keyDown else { return Unmanaged.passRetained(event) }
    guard delegate.playbackShortcut.matches(code: keyCode, flags: event.flags) else {
        recordedDoublePress.reset()
        return Unmanaged.passRetained(event)
    }
    guard !autorepeat else { return nil }
    if !delegate.playbackShortcut.usesRightShift && delegate.recordedShortcutPressCount == .double {
        guard recordedDoublePress.register(at: eventTime) else { return nil }
    }

    // Queue AppKit work on the main thread without blocking the event tap.
    DispatchQueue.main.async {
        appDelegateRef?.handleHotkey()
    }
    return nil  // consume the keystroke
}

// MARK: - App delegate

private enum PlaybackMenuLayout {
    static let width: CGFloat = 280
    static let contentInset: CGFloat = 18
    static let trackInset: CGFloat = 40
    static let trackWidth: CGFloat = 198
    static let footerInset: CGFloat = 14
    static let footerHeight: CGFloat = 30
    static let controlHeight: CGFloat = 66
    static let titleFrame = NSRect(x: contentInset, y: 40, width: 150, height: 18)
    static let trackFrame = NSRect(x: trackInset, y: 12, width: trackWidth, height: 22)
    // AppKit's recessed buttons and label fields have different content insets.
    // These frames align the painted values to the same trailing edge and baseline.
    static let valueFrame = NSRect(x: 170, y: 36, width: 90, height: 24)
    static let valueTextFrame = NSRect(x: valueFrame.minX, y: valueFrame.minY + 0.5,
                                       width: width - contentInset - valueFrame.minX, height: 18)
    static let titleFont = NSFont.menuFont(ofSize: 13)
    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let scaleFont = NSFont.menuFont(ofSize: 10)
    static let usageDetailHeight: CGFloat = 18
}

private final class MenuPlaybackSlider: NSSlider {
    override class var cellClass: AnyClass? {
        get { MenuPlaybackSliderCell.self }
        set { super.cellClass = newValue }
    }
}

private final class MenuPlaybackSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        super.drawBar(inside: rect, flipped: flipped)
        guard isEnabled, doubleValue > minValue else { return }

        // AppKit can render native menu slider tint in graphite.
        let height = min(rect.height, 6)
        let track = NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        let knob = knobRect(flipped: flipped)
        let edge = min(max(knob.midX, track.minX), track.maxX)
        let rightToLeft = controlView?.userInterfaceLayoutDirection == .rightToLeft
        let fill = NSRect(x: rightToLeft ? edge : track.minX, y: track.minY,
                          width: rightToLeft ? track.maxX - edge : edge - track.minX, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2).addClip()
        NSColor.systemBlue.setFill()
        fill.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

private final class MenuFooterButton: NSButton {
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var isPointerInside = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshPointerPresence()
    }

    override func updateTrackingAreas() {
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        super.updateTrackingAreas()
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
        refreshPointerPresence()
    }

    override func mouseEntered(with event: NSEvent) { refreshPointerPresence() }
    override func mouseExited(with event: NSEvent) { refreshPointerPresence() }

    private func refreshPointerPresence() {
        guard let window else { setPointerInside(false); return }
        let screenRect = window.convertToScreen(convert(bounds, to: nil))
        setPointerInside(screenRect.contains(NSEvent.mouseLocation))
    }

    func setPointerInside(_ inside: Bool) {
        isPointerInside = inside
        contentTintColor = inside ? .labelColor : .secondaryLabelColor
        needsDisplay = true
    }
}

private final class VoiceSubmenuRow: NSView, NSMenuDelegate {
    private let titleLabel = NSTextField(labelWithString: "Voice")
    private let chevron = NSImageView()
    private weak var submenu: NSMenu?
    private var directionTimer: Timer?
    private var highlighted = false
    private(set) var opensLeft = false

    init(submenu: NSMenu) {
        self.submenu = submenu
        super.init(frame: NSRect(x: 0, y: 0, width: PlaybackMenuLayout.width, height: 26))
        autoresizingMask = [.width]
        titleLabel.font = PlaybackMenuLayout.titleFont
        titleLabel.frame = NSRect(x: 14, y: 4, width: 220, height: 18)
        addSubview(titleLabel)
        chevron.frame = NSRect(x: PlaybackMenuLayout.width - 28, y: 5, width: 16, height: 16)
        chevron.autoresizingMask = [.minXMargin]
        chevron.imageScaling = .scaleProportionallyDown
        addSubview(chevron)
        setAccessibilityElement(false)
        updateArrow()
        setHighlighted(false)
        submenu.delegate = self
    }

    required init?(coder: NSCoder) { nil }

    // Leave submenu tracking and selection to NSMenu itself.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshDirection(useOpenSubmenu: false)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if highlighted {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
    }

    func setHighlighted(_ highlighted: Bool) {
        self.highlighted = highlighted
        let tint: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        titleLabel.textColor = tint
        chevron.contentTintColor = tint
        needsDisplay = true
    }

    static func shouldOpenLeft(parent: NSRect, submenuWidth: CGFloat, display: NSRect,
                               prefersLeft: Bool = false) -> Bool {
        let leftSpace = max(0, parent.minX - display.minX)
        let rightSpace = max(0, display.maxX - parent.maxX)
        if prefersLeft { return leftSpace >= submenuWidth || leftSpace > rightSpace }
        return rightSpace < submenuWidth && leftSpace > rightSpace
    }

    private func updateArrow() {
        let image = NSImage(systemSymbolName: opensLeft ? "chevron.left" : "chevron.right",
                            accessibilityDescription: nil)
        chevron.image = image?.withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
    }

    @discardableResult
    private func refreshDirection(useOpenSubmenu: Bool) -> Bool {
        guard let window, let screen = window.screen, let submenu else { return false }
        let parent = window.convertToScreen(convert(bounds, to: nil))
        let openWindow = useOpenSubmenu
            ? submenu.items.compactMap { $0.view?.window }.first(where: { $0 !== window && $0.isVisible })
            : nil
        let actualDirection = openWindow.map { $0.frame.midX < window.frame.midX }
        let estimatedWidth = max(submenu.size.width, submenu.items.compactMap { $0.view?.frame.width }.max() ?? 0)
        let left = actualDirection ?? Self.shouldOpenLeft(parent: parent, submenuWidth: estimatedWidth,
            display: screen.visibleFrame, prefersLeft: userInterfaceLayoutDirection == .rightToLeft)
        if left != opensLeft {
            opensLeft = left
            updateArrow()
        }
        return actualDirection != nil
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshDirection(useOpenSubmenu: false)
        directionTimer?.invalidate()
        // AppKit positions the submenu after this callback. Its native item
        // views let us confirm the side once the menu has a window.
        guard menu.items.contains(where: { $0.view != nil }) else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.refreshDirection(useOpenSubmenu: true) { timer.invalidate() }
        }
        directionTimer = timer
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    func menuDidClose(_ menu: NSMenu) {
        directionTimer?.invalidate()
        directionTimer = nil
        refreshDirection(useOpenSubmenu: false)
    }
}

private final class MenuUsageMeter: NSView {
    var fractionUsed: Double = 0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.quaternaryLabelColor.setFill()
        track.fill()

        let width = bounds.width * fractionUsed
        guard width > 0 else { return }
        let fill = NSRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
        let fillRadius = min(radius, width / 2)
        NSColor.systemBlue.setFill()
        NSBezierPath(roundedRect: fill, xRadius: fillRadius, yRadius: radius).fill()
    }
}

// ElevenLabs retains the legacy character_* field names for subscription usage.
// This read-only response is deliberately independent of the synthesis pipeline.
private struct CreditUsageResponse: Decodable {
    let used: Int
    let limit: Int?
    let nextReset: Date?
    enum CodingKeys: String, CodingKey {
        case used = "character_count"
        case limit = "character_limit"
        case nextReset = "next_character_count_reset_unix"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        used = try values.decode(Int.self, forKey: .used)
        limit = try values.decodeIfPresent(Int.self, forKey: .limit)
        if let epoch = try? values.decode(Double.self, forKey: .nextReset), epoch.isFinite, epoch > 0 {
            nextReset = Date(timeIntervalSince1970: epoch)
        } else {
            nextReset = nil
        }
        guard used >= 0, limit.map({ $0 >= 0 }) ?? true else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Negative credit usage or allowance"))
        }
    }

    static func remaining(used: Int, limit: Int) -> Int { max(0, limit - used) }

    static func fractionRemaining(used: Int, limit: Int?) -> Double? {
        guard let limit, limit > 0 else { return nil }
        return Double(remaining(used: used, limit: limit)) / Double(limit)
    }

    static func fractionUsed(used: Int, limit: Int?) -> Double? {
        guard let limit, limit > 0 else { return nil }
        return min(1, Double(used) / Double(limit))
    }

    static func remainingSummary(used: Int, limit: Int?) -> String? {
        if let limit, used > limit { return "Over limit" }
        return fractionRemaining(used: used, limit: limit).map { "\(Int(($0 * 100).rounded()))% left" }
    }

    static let displayNumber = IntegerFormatStyle<Int>.number.locale(Locale(identifier: "en_US"))

    static func title(used: Int, limit: Int?, stale: Bool) -> String {
        let balance = limit.map { "\(remaining(used: used, limit: $0).formatted(displayNumber)) Credits Left" }
            ?? "Allowance unavailable"
        return balance + (stale ? " · Last known" : "")
    }

}

private struct SettingsCreditUsage: Equatable {
    var used: Int?
    var limit: Int?
    var fetchedAt: Date?
    var nextReset: Date?
    var status = "Credits unavailable"
    var refreshing = false
    var stale = false

    var remaining: Int? {
        guard let used, let limit else { return nil }
        return CreditUsageResponse.remaining(used: used, limit: limit)
    }
}

#if TESTING
private final class CreditUsageStubProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var pending: [CreditUsageStubProtocol] = []
    private static var requests: [URLRequest] = []
    static var recordedRequests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }; return requests
    }
    static var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }; return pending.count
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.requests.append(request)
        Self.pending.append(self)
    }
    override func stopLoading() {
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.pending.removeAll { $0 === self }
    }
    static func finish(status: Int = 200, json: String = "", error: Error? = nil) {
        lock.lock()
        let task = pending.removeFirst()
        lock.unlock()
        if let error {
            task.client?.urlProtocol(task, didFailWithError: error)
        } else {
            let response = HTTPURLResponse(url: task.request.url!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: nil)!
            task.client?.urlProtocol(task, didReceive: response, cacheStoragePolicy: .notAllowed)
            task.client?.urlProtocol(task, didLoad: Data(json.utf8))
            task.client?.urlProtocolDidFinishLoading(task)
        }
    }
}
#endif

// The existing direct-swiftc entry point stays intact. Settings has its own
// presentation model and view types; AppDelegate retains persistence/services.
private final class VoiceActionButton: NSButton {
    var voiceId = ""
}

private struct SettingsOption: Identifiable, Equatable {
    let id: String
    let title: String
    var isCustom = false
}

private enum SettingsPane: Hashable { case speech, voices, keyboard, general }

private struct SettingsSnapshot: Equatable {
    var engine = "elevenlabs"
    var model = "eleven_flash_v2_5"
    var voice = ""
    var voices: [SettingsOption] = []
    var localVoices: [SettingsOption] = []
    var localVoice = ""
    var language = "auto"
    var fallbackEngine = "macos"
    var kokoroInstalled = false
    var providers: [SettingsOption] = []
    var provider = ""
    var speed = 1.0
    var stability = 0.5
    var similarity = 0.75
    var sentencePause = 400.0
    var loginEnabled = false
    var loginNeedsApproval = false
    var shortcutLabel = ""
    var shortcutIsDefault = true
    var keyboardAccess = false
}

private final class SettingsPresentation: ObservableObject {
    @Published var values = SettingsSnapshot()
    @Published var pane = SettingsPane.speech
    @Published var aboutRequest = 0
    @Published var providerRequest = 0
    @Published var creditUsage = SettingsCreditUsage()
    @Published var shortcutPressCount: ShortcutPressCount = .double
    var setShortcutPressCount: (ShortcutPressCount) -> Void = { _ in }
    var select: (String, String) -> Void = { _, _ in }
    var manageKey: () -> Void = {}
    var refreshCredits: () -> Void = {}
    var toggleLogin: () -> Void = {}
    var changeShortcut: () -> Void = {}
    var resetShortcut: () -> Void = {}
    var addVoice: (String) -> String? = { _ in nil }
    var copyVoice: (String) -> Void = { _ in }
    var removeVoice: (String) -> Void = { _ in }
    var testFallback: () -> Void = {}
    var openKeyboardAccess: () -> Void = {}
    var restartApp: () -> Void = {}
    #if canImport(Sparkle)
    var checkForUpdates: () -> Void = {}
    #endif
    var openWelcome: () -> Void = {}
    var importSpeak11: () -> Void = {}
    var openProviderFolder: () -> Void = {}
    var openProviderKit: () -> Void = {}
    var writeProviderPrompt: () -> Bool = { false }
    @Published private(set) var providerPromptCopied = false
    private var providerPromptFeedbackTimer: Timer?

    func copyProviderPrompt() {
        resetProviderPromptFeedback()
        guard writeProviderPrompt() else { return }
        providerPromptCopied = true
        let timer = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
            self?.resetProviderPromptFeedback()
        }
        providerPromptFeedbackTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func resetProviderPromptFeedback() {
        providerPromptFeedbackTimer?.invalidate()
        providerPromptFeedbackTimer = nil
        if providerPromptCopied { providerPromptCopied = false }
    }

    func binding<Value>(_ key: WritableKeyPath<SettingsSnapshot, Value>, action: String) -> Binding<Value> {
        Binding(get: { self.values[keyPath: key] }, set: { value in
            self.select(action, String(describing: value))
        })
    }
}

private struct SettingsValueSlider: View {
    let title: String
    let detail: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let display: String

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 12) {
                Slider(value: Binding(get: { value }, set: { proposed in
                    value = min(max((proposed / step).rounded() * step, range.lowerBound), range.upperBound)
                }), in: range)
                    .labelsHidden()
                    .frame(minWidth: 130, idealWidth: 180, maxWidth: 230)
                    .accessibilityLabel(title)
                    .accessibilityValue(display)
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: value = min(value + step, range.upperBound)
                        case .decrement: value = max(value - step, range.lowerBound)
                        @unknown default: break
                        }
                    }
                Text(display)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 62, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .help(detail)
    }

}

private struct JustAloudSettingsView: View {
    @ObservedObject var presentation: SettingsPresentation
    @State private var customVoiceID = ""
    @State private var customVoiceError: String?
    private var local: Bool { ["local", "macos", "custom"].contains(presentation.values.engine) }

    var body: some View {
        TabView(selection: $presentation.pane) {
            speechSettings
                .tabItem { Label("Speech", systemImage: "waveform") }
                .tag(SettingsPane.speech)
            voiceSettings
                .tabItem { Label("Voices", systemImage: "person.wave.2") }
                .tag(SettingsPane.voices)
            keyboardSettings
                .tabItem { Label("Keyboard", systemImage: "keyboard") }
                .tag(SettingsPane.keyboard)
            generalSettings
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsPane.general)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var speechSettings: some View {
        ScrollViewReader { proxy in
            speechForm
                .onAppear {
                    if presentation.providerRequest > 0 {
                        DispatchQueue.main.async { proxy.scrollTo("provider-guide", anchor: .top) }
                    }
                }
                .onChange(of: presentation.providerRequest) { _ in
                    proxy.scrollTo("provider-guide", anchor: .top)
                }
        }
    }

    private var speechForm: some View {
        Form {
            Section("Speech") {
                Picker("Engine", selection: presentation.binding(\.engine, action: "engine")) {
                    Text("Automatic").tag("auto")
                    Text("ElevenLabs").tag("elevenlabs")
                    Text("macOS").tag("macos")
                    Text("Kokoro").tag("local")
                    if !presentation.values.providers.isEmpty || presentation.values.engine == "custom" {
                        Text("Custom").tag("custom")
                    }
                }
                .pickerStyle(.segmented)
                Picker("Language", selection: presentation.binding(\.language, action: "language")) {
                    Text("Automatic").tag("auto")
                    Text("English").tag("en")
                    Text("German").tag("de").disabled(presentation.values.engine == "local")
                }
                .pickerStyle(.segmented)
            }
            if presentation.values.engine == "custom" {
                Section("Provider") {
                    if !presentation.values.providers.isEmpty {
                        Picker("Installed provider", selection: presentation.binding(\.provider, action: "provider")) {
                            ForEach(presentation.values.providers) { provider in Text(provider.title).tag(provider.id) }
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                        .accessibilityLabel("Custom speech provider")
                    }
                    if !presentation.values.providers.contains(where: { $0.id == presentation.values.provider }) {
                        Text("The selected adapter is unavailable. Choose an installed provider.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            providerGuide.id("provider-guide")
            Section("Playback") {
                SettingsValueSlider(title: "Speed", detail: "Adjust playback speed without changing pitch.",
                    value: presentation.binding(\.speed, action: "speed"),
                    range: presentation.values.engine == "custom" ? 0.5...3.0 : local ? 0.5...2.0 : 0.7...3.0,
                    step: 0.05, display: String(format: "%.2f×", presentation.values.speed))
                SettingsValueSlider(title: "Sentence pause", detail: "Time between sentences.",
                    value: presentation.binding(\.sentencePause, action: "pause"),
                    range: 0...Double(sentencePauseMaximum), step: sentencePauseSliderStep,
                    display: String(format: "%.0f ms", presentation.values.sentencePause))
            }
            fallbackSettings
            if !local {
                Section("ElevenLabs model") {
                    Picker("Model", selection: presentation.binding(\.model, action: "model")) {
                        ForEach(knownModels, id: \.id) { model in
                            Text(model.name).tag(model.id)
                                .disabled(presentation.values.language != "auto" && model.id == "eleven_multilingual_v2")
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .accessibilityLabel("ElevenLabs model")
                    if presentation.values.language != "auto" {
                        Text("Multilingual v2 requires Automatic language.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Voice tuning") {
                    if presentation.values.model == "eleven_v3" {
                        Picker("Stability", selection: presentation.binding(\.stability, action: "stability")) {
                            Text("Creative").tag(0.0)
                            Text("Natural").tag(0.5)
                            Text("Robust").tag(1.0)
                        }
                        .pickerStyle(.segmented)
                    } else {
                        SettingsValueSlider(title: "Stability", detail: "Lower is more expressive.",
                            value: presentation.binding(\.stability, action: "stability"), range: 0...1,
                            step: 0.01, display: String(format: "%.2f", presentation.values.stability))
                        SettingsValueSlider(title: "Similarity", detail: "Match the original voice.",
                            value: presentation.binding(\.similarity, action: "similarity"), range: 0...1,
                            step: 0.01, display: String(format: "%.2f", presentation.values.similarity))
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var providerGuide: some View {
        Section("Add a Speech Engine") {
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 12) {
                    GridRow {
                        providerStep(1, "Paste the setup prompt", "Copy it into your coding agent.")
                        providerStep(2, "Choose an engine", "Tell the agent which provider and voice you want.")
                    }
                    GridRow {
                        providerStep(3, "Install the adapter", "Have the agent build and test it with the Provider Kit.")
                        providerStep(4, "Connect your account", "Save the API key in the provider’s credential store. Then select Custom.")
                    }
                }
                HStack(spacing: 8) {
                    Button(action: presentation.copyProviderPrompt) {
                        Label(presentation.providerPromptCopied ? "Copied" : "Copy Setup Prompt",
                              systemImage: presentation.providerPromptCopied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Provider Kit", action: presentation.openProviderKit)
                        .buttonStyle(.bordered)
                    Button("Provider Folder", action: presentation.openProviderFolder)
                        .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func providerStep(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number.formatted())
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .frame(width: 20, height: 20)
                .background(.quaternary, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var voiceSettings: some View {
        Form {
            if !local {
                Section("Add custom voice") {
                    HStack {
                        TextField("ElevenLabs Voice ID", text: $customVoiceID)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(saveCustomVoice)
                        Button("Add", action: saveCustomVoice)
                            .disabled(customVoiceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let customVoiceError {
                        Text(customVoiceError).font(.caption).foregroundStyle(.red)
                    }
                }
                Section("ElevenLabs voices") {
                    ForEach(presentation.values.voices) { voice in
                        voiceRow(voice, selected: presentation.values.voice, action: "voice")
                    }
                }
            }
            if presentation.values.engine == "local" ||
                (presentation.values.engine == "auto" && presentation.values.kokoroInstalled) {
                Section("Kokoro voices") {
                    ForEach(presentation.values.localVoices) { voice in
                        voiceRow(voice, selected: presentation.values.localVoice, action: "localVoice")
                    }
                }
            }
            if presentation.values.engine == "custom" {
                Section("Custom provider") {
                    Text("The selected provider configures its voice.")
                }
            }
            if presentation.values.engine == "macos" ||
                (presentation.values.engine == "auto" && presentation.values.fallbackEngine == "macos") {
                Section("macOS voice") {
                    Text("Uses an installed macOS voice for the language selected in Speech.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func saveCustomVoice() {
        customVoiceError = presentation.addVoice(customVoiceID)
        if customVoiceError == nil { customVoiceID = "" }
    }

    private func voiceRow(_ voice: SettingsOption, selected: String, action: String) -> some View {
        HStack(spacing: 12) {
            Button {
                presentation.select(action, voice.id)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: selected == voice.id ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected == voice.id ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    Text(voice.title)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected == voice.id ? .isSelected : [])
            if voice.isCustom {
                Button { presentation.copyVoice(voice.id) } label: {
                    Image(systemName: "doc.on.doc").accessibilityLabel("Copy voice ID")
                }
                .buttonStyle(.borderless)
                .help("Copy voice ID")
                Button { presentation.removeVoice(voice.id) } label: {
                    Image(systemName: "minus.circle").accessibilityLabel("Remove \(voice.title)")
                }
                .buttonStyle(.borderless)
                .help("Remove custom voice")
            }
        }
    }

    private var fallbackSettings: some View {
        Section {
            Picker("Fallback engine", selection: presentation.binding(\.fallbackEngine, action: "fallback")) {
                Text("macOS voices").tag("macos")
                Text(presentation.values.kokoroInstalled ? "Kokoro" : "Kokoro (setup required)")
                    .tag("kokoro")
                    .disabled(!presentation.values.kokoroInstalled)
                Text("None").tag("none")
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityLabel("Offline fallback")
            if #available(macOS 26.0, *) {
                Button("Test offline voice", action: presentation.testFallback)
                    .buttonStyle(.glass)
                    .disabled(!canTestFallback)
            } else {
                Button("Test offline voice", action: presentation.testFallback)
                    .disabled(!canTestFallback)
            }
        } header: {
            Text("Offline fallback")
        } footer: {
            Text("Automatic uses this engine when ElevenLabs is unavailable. macOS voices work without a separate model download.")
        }
    }


    private var canTestFallback: Bool {
        presentation.values.fallbackEngine == "macos" ||
            (presentation.values.fallbackEngine == "kokoro" && presentation.values.kokoroInstalled)
    }

    private var keyboardSettings: some View {
        Form {
            Section {
                LabeledContent("Read selected text") {
                    Text(presentation.values.shortcutLabel).monospaced()
                }
                Picker(presentation.values.shortcutIsDefault ? "Right Shift to start" : "Activation",
                       selection: Binding(get: { presentation.shortcutPressCount },
                                          set: presentation.setShortcutPressCount)) {
                    Text(presentation.values.shortcutIsDefault ? "Single tap" : "Single press")
                        .tag(ShortcutPressCount.single)
                    Text(presentation.values.shortcutIsDefault ? "Double tap" : "Double press")
                        .tag(ShortcutPressCount.double)
                    if !presentation.values.shortcutIsDefault {
                        Text("Hold").tag(ShortcutPressCount.hold)
                    }
                }
                .pickerStyle(.segmented)
                if presentation.values.shortcutIsDefault {
                    LabeledContent("Hold Right Shift", value: "Read until released")
                } else if presentation.shortcutPressCount == .hold {
                    LabeledContent("Release shortcut", value: "Stop reading")
                }
                HStack {
                    if #available(macOS 26.0, *) {
                        Button("Change shortcut…", action: presentation.changeShortcut)
                            .buttonStyle(.glass)
                    } else {
                        Button("Change shortcut…", action: presentation.changeShortcut)
                    }
                    if !presentation.values.shortcutIsDefault {
                        Button("Restore default", action: presentation.resetShortcut)
                    }
                }
            } header: {
                Text("Keyboard shortcut")
            } footer: {
                if presentation.values.shortcutIsDefault {
                    Text("During playback, tap Right Shift once to pause or resume.")
                }
            }
            Section {
                LabeledContent("Accessibility", value: presentation.values.keyboardAccess ? "Enabled" : "Required")
                if !presentation.values.keyboardAccess {
                    Button("Open Accessibility Settings", action: presentation.openKeyboardAccess)
                }
            } footer: {
                Text("macOS requires Accessibility access for shortcuts that work in other apps.")
            }
        }
        .formStyle(.grouped)
    }

    private var generalSettings: some View {
        ScrollViewReader { proxy in
            generalForm
                .onAppear {
                    if presentation.aboutRequest > 0 {
                        DispatchQueue.main.async { proxy.scrollTo("about", anchor: .bottom) }
                    }
                }
                .onChange(of: presentation.aboutRequest) { _ in
                    proxy.scrollTo("about", anchor: .bottom)
                }
                .task(id: presentation.pane) {
                    guard presentation.pane == .general else { return }
                    while !Task.isCancelled {
                        await MainActor.run { presentation.refreshCredits() }
                        do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                        catch { return }
                    }
                }
        }
    }

    private var generalForm: some View {
        Form {
            Section("Startup") {
                HStack(spacing: 12) {
                    Button(action: presentation.openWelcome) {
                        Text("Welcome & Setup…")
                            .frame(maxWidth: .infinity)
                    }
                    Button(action: presentation.importSpeak11) {
                        Text("Import Speak11 Settings…")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                Toggle("Open at Login", isOn: Binding(
                    get: { presentation.values.loginEnabled },
                    set: { _ in presentation.toggleLogin() }))
                if presentation.values.loginNeedsApproval {
                    Button("Review login approval", action: presentation.toggleLogin)
                }
            }
            Section("ElevenLabs") {
                settingsCreditUsage
                LabeledContent("API key") {
                    Button("Manage…", action: presentation.manageKey)
                }
            }
            Section("Recordings") {
                Text("Temporary audio expires one hour after playback or when you quit. Use Download to keep a copy.")
                    .foregroundStyle(.secondary)
            }
            Section("Application") {
                HStack(alignment: .center, spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Just Aloud").fontWeight(.medium)
                        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                            Text("Version \(version)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 16)
                    HStack(spacing: 10) {
                        Button(action: presentation.restartApp) {
                            Label("Restart", systemImage: "arrow.clockwise")
                        }
                        .accessibilityLabel("Restart Just Aloud")
                        Button { NSApp.terminate(nil) } label: {
                            Label("Quit", systemImage: "power")
                        }
                        .accessibilityLabel("Quit Just Aloud")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            }
            #if canImport(Sparkle)
            Section("Software Updates") {
                Button("Check for Updates…", action: presentation.checkForUpdates)
                    .disabled(offlinePreview)
            }
            #endif
            Section("About") {
                LabeledContent("Copyright") {
                    Text("© 2026 Kian Konrad").textSelection(.enabled)
                }
                LabeledContent("Based on") {
                    Text("Speak11 by Stefano Martiniani").textSelection(.enabled)
                }
                LabeledContent("Project") {
                    HStack(spacing: 12) {
                        Link("Source Code", destination: URL(string: "https://github.com/Kian-hdr/just-aloud")!)
                        Link("License", destination: URL(string: "https://raw.githubusercontent.com/Kian-hdr/just-aloud/main/LICENSE")!)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .id("about")
        }
        .formStyle(.grouped)
    }

    private var settingsCreditUsage: some View {
        let usage = presentation.creditUsage
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Credit usage").font(.headline)
                Spacer()
                if let used = usage.used, let summary = CreditUsageResponse.remainingSummary(used: used, limit: usage.limit) {
                    Text(summary).font(.callout.weight(.medium)).monospacedDigit()
                }
            }
            if let used = usage.used {
                if let fraction = CreditUsageResponse.fractionUsed(used: used, limit: usage.limit) {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.large)
                        .accessibilityLabel("Credits used")
                }
                HStack(spacing: 16) {
                    creditMetric("Used", amount: used)
                    creditMetric("Remaining", amount: usage.remaining)
                    creditMetric("Allowance", amount: usage.limit)
                }
                HStack {
                    if let nextReset = usage.nextReset {
                        Text("Resets \(nextReset.formatted(date: .abbreviated, time: .shortened))")
                    }
                    Spacer()
                    if let fetchedAt = usage.fetchedAt {
                        let time = fetchedAt.formatted(date: usage.stale ? .abbreviated : .omitted, time: .shortened)
                        Text(usage.stale ? "Last verified \(time)" : "Updated \(time)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text(usage.status).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func creditMetric(_ title: String, amount: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(amount?.formatted(CreditUsageResponse.displayNumber) ?? "—")
                .font(.headline.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }


}

private enum WelcomeEngine: String, CaseIterable, Identifiable {
    case elevenLabs, macOS, custom

    var id: Self { self }

    var title: String {
        switch self {
        case .elevenLabs: "ElevenLabs"
        case .macOS: "macOS"
        case .custom: "Custom"
        }
    }
}

private struct JustAloudWelcomeView: View {
    private enum Step: Int, CaseIterable {
        case engine, accessibility, ready

        var title: String {
            switch self {
            case .engine: "Choose a speech engine"
            case .accessibility: "Allow Accessibility"
            case .ready: "Ready to listen"
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var step = Step.engine
    @State private var engine: WelcomeEngine = .elevenLabs
    @State private var engineIsReady = false
    @State private var accessibilityGranted = false

    let icon: NSImage
    let engineReady: (WelcomeEngine) -> Bool
    let useEngine: (WelcomeEngine) -> Void
    let hasAccessibility: () -> Bool
    let openAccessibility: () -> Void
    let configureElevenLabs: () -> Void
    let addSpeechEngine: () -> Void
    let finish: () -> Void

    private var welcomeIcon: NSImage {
        let name = colorScheme == .dark ? "WelcomeIconDark" : "WelcomeIconLight"
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return icon }
        return image
    }

    var body: some View {
        if #available(macOS 14.0, *) {
            tutorial.buttonBorderShape(.capsule)
        } else {
            tutorial
        }
    }

    private var tutorial: some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 14) {
                        Image(nsImage: welcomeIcon)
                            .resizable()
                            .frame(width: 76, height: 76)
                            .accessibilityHidden(true)
                        Text("Step \(step.rawValue + 1) of \(Step.allCases.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(step.title)
                            .font(.largeTitle.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        instructions
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 384)
                    .frame(maxWidth: .infinity, minHeight: max(0, viewport.size.height - 40))
                    .padding(.horizontal, 26)
                    .padding(.vertical, 20)
                }
            }

            Divider()
            HStack {
                if let previous = Step(rawValue: step.rawValue - 1) {
                    Button("Back") { step = previous }
                }
                Spacer()
                if let next = Step(rawValue: step.rawValue + 1) {
                    Button {
                        if step == .engine { useEngine(engine) }
                        step = next
                        refreshRequirements()
                    } label: {
                        Text("Next").frame(minWidth: 132)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(step == .engine ? !engineIsReady : !accessibilityGranted)
                } else {
                    Button(action: finish) {
                        Text("Start Using Just Aloud").frame(minWidth: 208)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!accessibilityGranted)
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 14)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .onAppear(perform: refreshRequirements)
        .onChange(of: engine) { _ in refreshRequirements() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            refreshRequirements()
        }
    }

    @ViewBuilder private var instructions: some View {
        switch step {
        case .engine:
            Picker("Speech engine", selection: $engine) {
                ForEach(WelcomeEngine.allCases) { choice in Text(choice.title).tag(choice) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch engine {
            case .elevenLabs:
                Text("Enter your API key to use the default cloud voices.")
                if !engineIsReady {
                    setupButton("Set Up API Key…", action: configureElevenLabs)
                }
                Text(engineIsReady ? "API key connected." : "An API key is required for ElevenLabs.")
                    .foregroundStyle(.secondary)
            case .macOS:
                Text("Use voices already on your Mac. An API key is optional for on-device speech.")
                    .foregroundStyle(.secondary)
            case .custom:
                Text("Add your provider with the Provider Kit, then select it in Speech settings.")
                setupButton("Add an Engine…", action: addSpeechEngine)
                Text(engineIsReady ? "Custom engine selected." : "Choose an installed adapter to continue.")
                    .foregroundStyle(.secondary)
            }
        case .accessibility:
            Text("Accessibility is required to read text selected in other apps.")
            if !accessibilityGranted {
                setupButton("Open Accessibility Settings…", prominent: true, action: openAccessibility)
                Text("Turn on Just Aloud. If it’s missing, click + and add it from Applications.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("Accessibility allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
        case .ready:
            Text("Select some text, then double-tap Right Shift to hear it.")
            Text("Find speed, voices, and playback controls in the menu bar.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func setupButton(_ title: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        let button = Button {
            action()
            refreshRequirements()
        } label: {
            Text(title).frame(minWidth: 208)
        }
        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button
        }
    }

    private func refreshRequirements() {
        if step == .engine { engineIsReady = engineReady(engine) }
        accessibilityGranted = hasAccessibility()
    }
}

@objc final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    #if canImport(Sparkle)
    private var updaterController: SPUStandardUpdaterController?

    @objc private func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }
    #endif
    fileprivate var playbackShortcut = PlaybackShortcut.load()
    fileprivate var rightShiftPressCount = ShortcutPressCount(
        rawValue: welcomeDefaults.integer(forKey: "rightShiftStartPressCount")) ?? .double
    fileprivate var recordedShortcutPressCount = ShortcutPressCount(
        rawValue: welcomeDefaults.integer(forKey: "recordedShortcutPressCount")) ?? .single
    fileprivate var recordingShortcut = false
    private var config         = Config.load()
    private var accessTimer: Timer?
    private var animTimer:   Timer?
    private var animPhase:   Double = 0
    private var indicatorMode = "idle"
    private var playbackMonitorTimer: Timer?
    private var recordingTimer: Timer?
    private let recordingRoot = URL(fileURLWithPath: playbackRuntimeDir)
        .appendingPathComponent("just-aloud-recordings", isDirectory: true)
    private let recordingRetention: TimeInterval = 60 * 60
    private var latestRecording: URL?
    private var currentRecording: URL?
    private var queuedDownload: URL?
    private var exportingRecording: URL?
    private var exportProcess: Process?
    private var isQuitting = false
    private weak var downloadButton: NSButton?
    private var downloadPopover: NSPopover?
    private var lastDownloadedFile: URL?

    // Respeak state — synchronized via speakLock
    private var speakGeneration = 0
    private var currentSpeakProcess: Process?
    private var isSpeakingFlag = false
    private var isPlaybackPaused = false
    private weak var playPauseButton: NSButton?
    private var playbackButtons: [NSButton] = []
    private var respeakTimer: Timer?
    private let speakLock = NSLock()

    // Credits cache (fetched from ElevenLabs API)
    private var cachedCredits: (used: Int, limit: Int?, fetchedAt: Date)?
    private var cachedCreditReset: Date?
    private var creditsRefreshFailed = false
    private var creditsFailureLabel: String?
    private var creditsTask: URLSessionDataTask?
    private var creditsRefreshPending = false
    private var creditsRequestID = 0
    private var creditsKeyInUse: String?
    private var creditsSession = URLSession(configuration: .ephemeral)
    private var creditObservedRecording: URL?
    private var creditObservedSpeechActive = false
    #if TESTING
    // Test builds never read a real credential for usage checks.
    private var testCreditsAPIKey: String?
    private var testVoicePasteboard: NSPasteboard?
    #endif
    private var voiceNameFetchesInFlight = Set<String>()
    private var voiceNameFetchFailures = Set<String>()
    private var welcomeWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var settingsPresentation: SettingsPresentation?
    private var cloudVoiceIndicators: [String: NSImageView] = [:]
    private var cloudVoiceNameLabels: [String: NSTextField] = [:]
    private var cloudVoiceSelectionButtons: [VoiceActionButton] = []

    // TTS daemon process (managed mode — started by this app)
    private var ttsDaemonProcess: Process?

    private func idleMenuBarImage() -> NSImage {
        if let image = NSImage(
            systemSymbolName: "waveform",
            accessibilityDescription: "Just Aloud") {
            let configured = image.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)) ?? image
            configured.isTemplate = true
            return configured
        }
        if let path = Bundle.main.path(forResource: "menu-bar-template", ofType: "svg"),
           let image = NSImage(contentsOfFile: path) {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            image.accessibilityDescription = "Just Aloud"
            return image
        }
        return NSImage()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = statusItemAutosaveName
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.image = idleMenuBarImage()
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.alphaValue = 1
            button.isHidden = false
            button.toolTip = "Just Aloud"
            button.setAccessibilityLabel("Just Aloud menu")
            if button.image?.isValid != true {
                button.title = "JA"
            }
        }
        appDelegateRef = self
        #if canImport(Sparkle)
        if !offlinePreview {
            updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        }
        #endif
        installStandardEditMenu()
        installHotkey()
        installMediaCommands()
        if !offlinePreview && !AXIsProcessTrusted() { startAccessibilityPolling() }
        loadStoredAPIKey()
        rebuildMenu()
        let showWelcome = shouldShowWelcomeOnLaunch
        updateTTSDaemon()
        let monitor = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.refreshPlaybackIndicator()
        }
        playbackMonitorTimer = monitor
        RunLoop.main.add(monitor, forMode: .common)
        refreshPlaybackIndicator()
        refreshRecordings()
        let recordings = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshRecordings()
        }
        recordingTimer = recordings
        RunLoop.main.add(recordings, forMode: .common)
        if ProcessInfo.processInfo.environment["JUST_ALOUD_SHOW_SETTINGS"] == "1" {
            DispatchQueue.main.async { [weak self] in self?.showSettings() }
        } else if showWelcome {
            DispatchQueue.main.async { [weak self] in self?.showWelcome() }
        } else if ProcessInfo.processInfo.environment["JUST_ALOUD_SHOW_ABOUT"] == "1" {
            DispatchQueue.main.async { [weak self] in self?.showAbout() }
        }
    }

    private var shouldShowWelcomeOnLaunch: Bool {
        let environment = ProcessInfo.processInfo.environment
        if environment["JUST_ALOUD_SKIP_WELCOME"] == "1" { return false }
        if environment["JUST_ALOUD_FORCE_WELCOME"] == "1" { return true }
        return !welcomeDefaults.bool(forKey: welcomeCompletionKey)
    }

    // Opening the app again from Finder should reveal its controls, not appear
    // to do nothing just because this is a menu-bar-only application.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if settingsWindow?.isMiniaturized == true {
            showSettings()
        } else if !flag {
            showPlaybackControls()
        }
        return true
    }

    private func installStandardEditMenu() {
        let mainMenu = NSMenu()
        let applicationRoot = NSMenuItem(title: "Just Aloud", action: nil, keyEquivalent: "")
        let applicationMenu = NSMenu(title: "Just Aloud")
        for (title, action) in [("About Just Aloud", #selector(showAbout)),
                                ("Welcome & Setup…", #selector(showWelcome)),
                                ("Show Playback Controls", #selector(showPlaybackControls))] {
            let command = NSMenuItem(title: title, action: action, keyEquivalent: "")
            command.target = self
            applicationMenu.addItem(command)
        }
        #if canImport(Sparkle)
        if let updaterController {
            let update = NSMenuItem(title: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
            update.target = updaterController
            applicationMenu.addItem(update)
        }
        #endif
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(settingsMenuItem())
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(NSMenuItem(title: "Quit Just Aloud",
            action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        applicationRoot.submenu = applicationMenu
        mainMenu.addItem(applicationRoot)
        let editRoot = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        let undo = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        undo.target = nil
        editMenu.addItem(undo)
        editMenu.addItem(.separator())
        for (title, action, key) in [
            ("Cut", #selector(NSText.cut(_:)), "x"),
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a")
        ] {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
            menuItem.target = nil
            editMenu.addItem(menuItem)
        }
        editRoot.submenu = editMenu
        mainMenu.addItem(editRoot)
        NSApp.mainMenu = mainMenu
    }

    @objc private func showPlaybackControls() {
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in self?.statusItem.button?.performClick(nil) }
    }

    private func restartApplication() {
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", """
            attempts=0
            while kill -0 "$1" 2>/dev/null; do
                [ "$attempts" -lt 150 ] || exit 1
                attempts=$((attempts + 1))
                sleep 0.1
            done
            exec /usr/bin/open "$2"
            """, "just-aloud-restart", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        do {
            try launcher.run()
            NSApp.terminate(nil)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t restart Just Aloud"
            alert.informativeText = "Quit the app and open it again from Applications."
            if let settingsWindow { alert.beginSheetModal(for: settingsWindow) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        creditsTask?.cancel()
        recordingTimer?.invalidate()
        if let exportProcess, exportProcess.isRunning { exportProcess.terminate() }
        accessTimer?.invalidate()
        playbackMonitorTimer?.invalidate()
        clearNowPlaying()
        killCurrentProcess()
        stopTTSDaemon()
        terminateExternalSpeech()
        // Only this application's private temporary recordings, never Downloads.
        if (try? recordingRoot.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true {
            try? FileManager.default.removeItem(at: recordingRoot)
        }
        if offlinePreview { try? FileManager.default.removeItem(atPath: playbackRuntimeDir) }
    }

    // Re-read config every time the menu opens so we pick up changes from
    // speak.sh (e.g. when the 429 handler installs local TTS and updates the
    // config file).
    func menuWillOpen(_ menu: NSMenu) {
        let fresh = Config.load()
        if fresh.backendsInstalled != config.backendsInstalled ||
           fresh.ttsBackend != config.ttsBackend {
            config = fresh
            rebuildMenu()
            updateTTSDaemon()
        }
        updateMediaControls()
        refreshVoiceNames()
        fetchCredits()
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        if let voice = menu.item(withTitle: "Voice"), let row = voice.view as? VoiceSubmenuRow {
            row.setHighlighted(item === voice)
        }
    }

    func setSpeaking(_ active: Bool) {
        let requestedMode = active ? (isPlaybackPaused ? "paused" : "playing") : "idle"
        guard requestedMode != indicatorMode else {
            updateMediaControls()
            return
        }
        indicatorMode = requestedMode
        // Always stop any existing animation first (prevents leaked timers
        // when the hotkey fires while a previous speak.sh is still running).
        animTimer?.invalidate()
        animTimer = nil

        if active && isPlaybackPaused {
            statusItem.button?.image = NSImage(
                systemSymbolName: "pause.fill", accessibilityDescription: "Just Aloud paused")
        } else if active {
            animPhase = 0
            statusItem.button?.image = waveformFrame(phase: 0)
            animTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.animPhase += 0.5
                self.statusItem.button?.image = self.waveformFrame(phase: self.animPhase)
            }
        } else {
            isPlaybackPaused = false
            statusItem.button?.image = idleMenuBarImage()
        }
        updateMediaControls()
    }

    private func refreshPlaybackIndicator() {
        let speechActive = isSpeechActive
        observeSpeechActivityForCredits(speechActive)
        defer { updateNowPlaying(active: speechActive) }
        guard speechActive,
              let rawState = try? String(contentsOfFile: playbackStatePath, encoding: .utf8) else {
            isPlaybackPaused = false
            setSpeaking(false)
            return
        }
        switch rawState.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "playing":
            isPlaybackPaused = false
            setSpeaking(true)
        case "paused":
            isPlaybackPaused = true
            setSpeaking(true)
        default:
            isPlaybackPaused = false
            setSpeaking(false)
        }
    }

    private func waveformFrame(phase: Double) -> NSImage {
        let w: CGFloat = 18, h: CGFloat = 18
        let barCount   = 5
        let barWidth:  CGFloat = 2
        let gap:       CGFloat = 1.5
        let totalW     = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * gap
        let startX     = (w - totalW) / 2

        let img = NSImage(size: NSSize(width: w, height: h))
        img.lockFocus()
        for i in 0..<barCount {
            let t = phase + Double(i) * 0.8
            let norm = (sin(t) + 1) / 2          // 0…1
            let minH: CGFloat = 3
            let maxH: CGFloat = 14
            let barH = minH + CGFloat(norm) * (maxH - minH)
            let x = startX + CGFloat(i) * (barWidth + gap)
            let y = (h - barH) / 2
            let rect = NSRect(x: x, y: y, width: barWidth, height: barH)
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
        }
        img.unlockFocus()
        img.isTemplate = true
        return img
    }

    // MARK: - Hotkey

    private var selectionRefreshPending = false
    private var shortcutStartPending = false
    private var shortcutStartGeneration = 0
    private var shiftHoldTimer: Timer?
    private var shiftHoldActive = false
    private var shiftHoldOwnsSession = false
    private var shiftHeldSessionIdentity: String?
    private var speechSessionIdentity: String {
        speakLock.lock()
        let managed = isSpeakingFlag
        let generation = speakGeneration
        speakLock.unlock()
        if managed { return "managed:\(generation)" }
        return "external:\(generation):" + ((try? String(contentsOfFile: speechPIDPath, encoding: .utf8)) ?? "")
    }
    fileprivate func scheduleRightShiftHold() {
        shiftHoldTimer?.invalidate(); shiftHoldTimer = nil
        guard let deadline = rightShiftTap.holdDeadline else { return }
        let timer = Timer(timeInterval: max(0.001, deadline - ProcessInfo.processInfo.systemUptime), repeats: false) { [weak self] _ in
            guard let self else { return }
            self.shiftHoldTimer = nil
            if rightShiftTap.beginHold(time: ProcessInfo.processInfo.systemUptime) {
                self.handleRightShift(.beginHold)
            }
        }
        shiftHoldTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    fileprivate func invalidateSelectionSession() {
        selectionRefreshPending = true
        shortcutStartGeneration += 1
        shortcutStartPending = false
    }
    fileprivate var hasShiftPlaybackSession: Bool {
        shortcutStartPending || (!selectionRefreshPending && isSpeechActive)
    }

    fileprivate func handleRightShift(_ action: RightShiftAction) {
        guard !offlinePreview else { return }
        switch action {
        case .start:
            guard !hasShiftPlaybackSession else { return }
            handleHotkey(replaceSelection: selectionRefreshPending)
        case .togglePlayback:
            // Only Just Aloud's private audio helper; never send a system media key.
            guard !shortcutStartPending else { return }
            _ = handleMediaCommand("toggle")
        case .beginHold:
            guard !shortcutStartPending, !shiftHoldActive else { return }
            shiftHoldActive = true
            shiftHoldOwnsSession = selectionRefreshPending || !isSpeechActive
            if shiftHoldOwnsSession {
                handleHotkey(whileShiftHeld: true, replaceSelection: selectionRefreshPending)
            } else {
                shiftHeldSessionIdentity = speechSessionIdentity
                _ = handleMediaCommand("play")
            }
        case .endHold:
            guard shiftHoldActive else { return }
            shiftHoldActive = false
            let owns = shiftHoldOwnsSession
            shiftHoldOwnsSession = false
            let identity = shiftHeldSessionIdentity
            shiftHeldSessionIdentity = nil
            if owns && shortcutStartPending {
                shortcutStartGeneration += 1
                shortcutStartPending = false
            }
            guard let identity, isSpeechActive, identity == speechSessionIdentity else { return }
            if owns { stopSpeaking(includeExternal: false) } else { _ = handleMediaCommand("pause") }
        }
    }

    // Poll only while a shortcut is pending. Most apps publish copied text well
    // before the old fixed 200 ms delay; allow slower apps up to 600 ms.
    private func waitForCopiedText(since changeCount: Int, request: Int,
                                   deadline: TimeInterval, pasteboard: NSPasteboard = .general,
                                   completion: @escaping (String?) -> Void) {
        guard shortcutStartGeneration == request else { return }
        let textReady = pasteboard.changeCount != changeCount &&
            pasteboard.canReadObject(forClasses: [NSString.self], options: nil)
        if textReady {
            let text = pasteboard.string(forType: .string)
            completion(text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 })
            return
        }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            completion(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.waitForCopiedText(since: changeCount, request: request, deadline: deadline,
                                    pasteboard: pasteboard, completion: completion)
        }
    }

    private func waitForStoppedSpeech(request: Int, deadline: TimeInterval,
                                       completion: @escaping () -> Void) {
        guard shortcutStartGeneration == request else { return }
        if !isSpeechActive || ProcessInfo.processInfo.systemUptime >= deadline {
            completion()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            self?.waitForStoppedSpeech(request: request, deadline: deadline, completion: completion)
        }
    }

    func handleHotkey(whileShiftHeld: Bool = false, replaceSelection: Bool = false) {
        inputDiagnostic("read shortcut fired")
        guard !offlinePreview, !shortcutStartPending else { return }
        speakLock.lock()
        let speaking = isSpeakingFlag
        speakLock.unlock()

        if speaking && !replaceSelection {
            stopSpeaking()
        } else {
            if replaceSelection {
                stopSpeaking(includeExternal: true)
                if whileShiftHeld {
                    shiftHoldActive = true
                    shiftHoldOwnsSession = true
                }
            }
            selectionRefreshPending = false
            shortcutStartPending = true
            shortcutStartGeneration += 1
            let request = shortcutStartGeneration
            let originalSession = speechSessionIdentity
            let originalGeneration = speakGeneration
            #if TESTING
            let copyPasteboard = shortcutTestPasteboard ?? NSPasteboard.general
            #else
            let copyPasteboard = NSPasteboard.general
            #endif
            let copiedTextChangeCount = copyPasteboard.changeCount
            let copyDeadline = ProcessInfo.processInfo.systemUptime + 0.6
            // Simulate ⌘C directly via CGEvent so the settings app's own
            // Accessibility grant is used.
            let src = CGEventSource(stateID: .hidSystemState)
            let cDown = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: true)
            cDown?.setIntegerValueField(.eventSourceUserData, value: justAloudCopyEventTag)
            cDown?.flags = .maskCommand
            let cUp   = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: false)
            cUp?.setIntegerValueField(.eventSourceUserData, value: justAloudCopyEventTag)
            cUp?.flags = .maskCommand
            #if TESTING
            if speechUIProbe == nil {
                cDown?.post(tap: .cgAnnotatedSessionEventTap)
                cUp?.post(tap: .cgAnnotatedSessionEventTap)
            }
            #else
            cDown?.post(tap: .cgAnnotatedSessionEventTap)
            cUp?.post(tap: .cgAnnotatedSessionEventTap)
            #endif
            #if TESTING
            shortcutCopyProbe?()
            #endif
            // Capture fresh text once; never fall back to an older clipboard value.
            waitForCopiedText(since: copiedTextChangeCount, request: request,
                              deadline: copyDeadline, pasteboard: copyPasteboard) { [weak self] copiedText in
                guard let self, self.shortcutStartGeneration == request else { return }
                guard let copiedText else { self.shortcutStartPending = false; return }
                let launch = {
                    // Keep guards through shutdown and the nested mute dialog.
                    defer { if self.shortcutStartGeneration == request { self.shortcutStartPending = false } }
                    let launched = self.runSpeak(withText: copiedText, startGuard: {
                        self.shortcutStartGeneration == request &&
                            (!replaceSelection || (!self.isSpeechActive && self.speakGeneration == originalGeneration)) &&
                            (!whileShiftHeld || (self.shiftHoldActive && !self.isSpeechActive &&
                                (replaceSelection || self.speechSessionIdentity == originalSession)))
                    })
                    if launched && whileShiftHeld && self.shortcutStartGeneration == request && self.shiftHoldActive && self.isSpeechActive {
                        self.shiftHeldSessionIdentity = self.speechSessionIdentity
                    }
                }
                if replaceSelection {
                    // The old shell may need a moment to remove its PID file.
                    self.waitForStoppedSpeech(request: request,
                        deadline: ProcessInfo.processInfo.systemUptime + 1, completion: launch)
                } else { launch() }
            }
        }
    }

    private func installHotkey() {
        guard !offlinePreview else { return }
        inputDiagnostic("Accessibility trusted=\(AXIsProcessTrusted())")
        guard AXIsProcessTrusted() else { return }
        guard globalTap == nil else { return }  // already installed

        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let tap  = CGEvent.tapCreate(
            tap:              .cgSessionEventTap,
            place:            .headInsertEventTap,
            options:          .defaultTap,
            eventsOfInterest: mask,
            callback:         hotkeyCallback,
            userInfo:         nil)
        guard let tap = tap else { inputDiagnostic("event tap creation failed"); return }
        inputDiagnostic("event tap installed")

        globalTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    // Observe grants made directly in System Settings, without prompting.
    private func startAccessibilityPolling() {
        guard accessTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard AXIsProcessTrusted() else { return }
            t.invalidate()
            self.accessTimer = nil
            self.installHotkey()
            self.rebuildMenu()
        }
        accessTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func requestAccessibility() {
        guard !AXIsProcessTrusted() else {
            installHotkey()
            rebuildMenu()
            return
        }
        // The user controls the grant in System Settings. The app only polls.
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        startAccessibilityPolling()
    }

    private var openAtLoginState: NSControl.StateValue {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .on
        case .requiresApproval:
            return .mixed
        default:
            return .off
        }
    }

    @objc private func toggleOpenAtLogin() {
        do {
            switch SMAppService.mainApp.status {
            case .enabled:
                try SMAppService.mainApp.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t Update Open at Login"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
        rebuildMenu()
    }

    // MARK: - Speak process management

    #if TESTING
    private var speechUIProbe: (() -> Void)?
    private var shortcutCopyProbe: (() -> Void)?
    private var shortcutTestPasteboard: NSPasteboard?
    #endif

    @discardableResult func runSpeak(withText text: String? = nil, startGuard: (() -> Bool)? = nil, engineOverride: String? = nil) -> Bool {
        // The mute warning and playback UI are AppKit operations. Preserve this
        // boundary for every caller, including future background shortcuts.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.runSpeak(withText: text, startGuard: startGuard, engineOverride: engineOverride)
            }
            return false
        }
        guard startGuard?() ?? true else { return false }
        #if TESTING
        if let speechUIProbe { speechUIProbe(); return true }
        #endif
        inputDiagnostic("speech launch requested")
        // In-process mute check via CoreAudio (microseconds, no fork).
        if isOutputMuted() {
            let alert = NSAlert()
            alert.messageText = "Your Mac is muted."
            alert.addButton(withTitle: "Unmute & Play")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            if alert.runModal() == .alertFirstButtonReturn {
                unmuteOutput()
            } else {
                return false
            }
        }

        guard startGuard?() ?? true else { return false }
        speakLock.lock()
        speakGeneration += 1
        let gen = speakGeneration
        isSpeakingFlag = true
        speakLock.unlock()
        let engine = engineOverride ?? config.ttsBackend
        let apiKey = engine == "auto" || engine == "elevenlabs" ? readAPIKey() : nil

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/bash")
            task.arguments    = [speakPath]
            var environment = ProcessInfo.processInfo.environment
            environment["JUST_ALOUD_MUTE_CHECKED"] = "1"
            environment.removeValue(forKey: "ELEVENLABS_API_KEY")
            var credentialFile: URL?
            if let apiKey {
                let temp = URL(fileURLWithPath: environment["TMPDIR"] ?? "/tmp", isDirectory: true)
                let file = temp.appendingPathComponent("just-aloud-key." + UUID().uuidString)
                if FileManager.default.createFile(atPath: file.path, contents: Data((apiKey + "\n").utf8),
                                                   attributes: [.posixPermissions: 0o600]) {
                    credentialFile = file
                }
            }
            defer { if let credentialFile { try? FileManager.default.removeItem(at: credentialFile) } }
            // An explicit empty path is a managed launch with no cloud key.
            // It must not cause the shell to run an interactive Keychain lookup.
            environment["JUST_ALOUD_MANAGED_KEY_FILE"] = credentialFile?.path ?? ""
            if let engineOverride {
                environment["TTS_BACKEND"] = engineOverride
                environment["JUST_ALOUD_DISABLE_RECORDING"] = "1"
                environment["HF_HUB_OFFLINE"] = "1"
                environment["TRANSFORMERS_OFFLINE"] = "1"
            }
            task.environment = environment

            // A file-backed snapshot cannot block on pipe capacity before the
            // child starts, even for an entire selected document. Unlink after
            // opening so private text leaves no named temporary artifact.
            var textInput: FileHandle?
            if let text = text {
                let path = (playbackRuntimeDir as NSString).appendingPathComponent("selection-" + UUID().uuidString)
                guard FileManager.default.createFile(atPath: path, contents: text.data(using: .utf8),
                    attributes: [.posixPermissions: 0o600]) else {
                    DispatchQueue.main.async { if self.speakGeneration == gen { self.stopSpeaking() } }
                    return
                }
                textInput = FileHandle(forReadingAtPath: path)
                try? FileManager.default.removeItem(atPath: path)
                guard let textInput else {
                    DispatchQueue.main.async { if self.speakGeneration == gen { self.stopSpeaking() } }
                    return
                }
                task.standardInput = textInput
            } else {
                task.standardInput = FileHandle.nullDevice
            }
            defer { try? textInput?.close() }

            // Serialize launch with cancellation so a released hold cannot launch late.
            speakLock.lock()
            guard speakGeneration == gen else { speakLock.unlock(); return }
            currentSpeakProcess = task
            do { try task.run(); speakLock.unlock() } catch {
                currentSpeakProcess = nil
                if speakGeneration == gen { isSpeakingFlag = false }
                speakLock.unlock()
                DispatchQueue.main.async {
                    self.speakLock.lock()
                    let current = self.speakGeneration
                    self.speakLock.unlock()
                    if current == gen { self.setSpeaking(false) }
                }
                return
            }

            task.waitUntilExit()
            inputDiagnostic("speech process exit=\(task.terminationStatus)")

            speakLock.lock()
            if currentSpeakProcess === task { currentSpeakProcess = nil }
            let currentGen = speakGeneration
            if currentGen == gen { isSpeakingFlag = false }
            speakLock.unlock()

            DispatchQueue.main.async {
                if currentGen == gen { self.setSpeaking(false) }
                self.fetchCredits(afterGeneration: true)
            }
        }
        return true
    }

    func killCurrentProcess() {
        speakLock.lock()
        speakGeneration += 1
        let process = currentSpeakProcess
        currentSpeakProcess = nil  // prevent duplicate kill attempts
        speakLock.unlock()

        guard let process = process, process.isRunning else { return }
        let pid = process.processIdentifier

        // Kill child processes first (afplay, curl, python3).
        // bash 3.2 defers SIGTERM while a foreground child is running,
        // so we kill children first to let bash process the signal.
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-P", String(pid)]
        try? pkill.run()
        pkill.waitUntilExit()

        process.terminate()
    }

    // MARK: - TTS daemon lifecycle

    private var needsDaemon: Bool {
        let b = config.ttsBackend
        return (b == "local" || (b == "auto" && config.fallbackEngine == "kokoro")) && isLocalInstalled
    }

    private var venvPythonPath: String {
        (NSHomeDirectory() as NSString)
            .appendingPathComponent(".local/share/just-aloud/venv/bin/python3")
    }

    private var ttsServerPath: String {
        ((speakPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("just-aloud-tts-server.py")
    }

    private func startTTSDaemon() {
        guard needsDaemon else { return }
        if let existing = ttsDaemonProcess, existing.isRunning { return }

        let python = venvPythonPath
        let server = ttsServerPath

        guard FileManager.default.isExecutableFile(atPath: python),
              FileManager.default.fileExists(atPath: server) else { return }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: python)
        task.arguments = [server, "--managed"]
        task.environment = ProcessInfo.processInfo.environment.merging(
            ["HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1"]) { _, offline in offline }
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            ttsDaemonProcess = task
        } catch {
            // Daemon failed to start — speak.sh will fall back to direct invocation
        }
    }

    private func stopTTSDaemon() {
        guard let process = ttsDaemonProcess, process.isRunning else {
            ttsDaemonProcess = nil
            return
        }
        process.terminate()  // sends SIGTERM → daemon cleans up and exits
        ttsDaemonProcess = nil
    }

    private func updateTTSDaemon() {
        guard !offlinePreview else { return }
        if needsDaemon {
            startTTSDaemon()
        } else {
            stopTTSDaemon()
        }
    }

    private func stopSpeaking(includeExternal: Bool = true) {
        shortcutStartGeneration += 1
        shortcutStartPending = false
        shiftHoldActive = false
        shiftHoldOwnsSession = false
        shiftHeldSessionIdentity = nil
        if includeExternal { try? FileManager.default.removeItem(atPath: audioControlPath) }
        killCurrentProcess()
        if includeExternal { terminateExternalSpeech() }
        speakLock.lock()
        isSpeakingFlag = false
        speakLock.unlock()
        DispatchQueue.main.async {
            if includeExternal {
                self.setSpeaking(false)
                self.updateNowPlaying(active: false)
            } else {
                self.refreshPlaybackIndicator()
            }
        }
    }

    private func sendAudioControl(_ command: String) {
        try? (command + "\n").write(
            toFile: audioControlPath, atomically: true, encoding: .utf8)
    }

    // Native remote commands work while another app is foreground, including
    // the keyboard play/pause key. Publish metadata only for an active request.
    private var mediaCommandTargets: [(MPRemoteCommand, Any)] = []
    private var nowPlayingMode: String?

    private func installMediaCommands() {
        guard !offlinePreview, mediaCommandTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        for (command, action) in [(center.togglePlayPauseCommand, "toggle"),
                                   (center.pauseCommand, "pause"),
                                   (center.playCommand, "play"),
                                   (center.stopCommand, "stop")] {
            command.isEnabled = true
            let target = command.addTarget { [weak self] _ in
                let handle = { self?.handleMediaCommand(action) ?? .commandFailed }
                return Thread.isMainThread ? handle() : DispatchQueue.main.sync(execute: handle)
            }
            mediaCommandTargets.append((command, target))
        }
    }

    private func handleMediaCommand(_ action: String) -> MPRemoteCommandHandlerStatus {
        inputDiagnostic("media command=\(action) speechActive=\(isSpeechActive)")
        guard isSpeechActive else { return .noSuchContent }
        switch action {
        case "toggle": setPlaybackPaused(!isPlaybackPaused)
        case "pause": setPlaybackPaused(true)
        case "play": setPlaybackPaused(false)
        case "stop": stopSpeaking()
        default: return .commandFailed
        }
        return .success
    }

    private func updateNowPlaying(active: Bool) {
        let mode = active ? (isPlaybackPaused ? "paused" : "playing") : "idle"
        guard nowPlayingMode != mode else { return }
        nowPlayingMode = mode
        let center = MPNowPlayingInfoCenter.default()
        if active {
            center.nowPlayingInfo = [MPMediaItemPropertyTitle: "Voice playback",
                                     MPMediaItemPropertyArtist: "Just Aloud",
                                     MPNowPlayingInfoPropertyPlaybackRate: isPlaybackPaused ? 0.0 : 1.0,
                                     MPNowPlayingInfoPropertyIsLiveStream: true]
            center.playbackState = isPlaybackPaused ? .paused : .playing
        } else {
            center.playbackState = .stopped
            center.nowPlayingInfo = nil
        }
    }

    #if TESTING
    func testSpeechUIThread() {
        var completed = false
        speechUIProbe = {
            precondition(Thread.isMainThread, "Speech UI must run on main")
            // Construct the same AppKit object that crashed in the mute path.
            _ = NSAlert()
            completed = true
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in runSpeak() }
        let deadline = Date().addingTimeInterval(5)
        while !completed && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(completed, "Background speech request must reach main")
        speechUIProbe = nil
        print("PASS: background speech request constructs AppKit alert on main without synthesis")
    }

    func testMediaCommands() throws {
        testSpeechUIThread()
        func check(_ value: Bool, _ label: String) {
            if !value { fatalError("FAIL: " + label) }
            print("PASS: " + label)
        }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let clipboardRequest = shortcutStartGeneration
        let clipboardBaseline = clipboard.changeCount
        var clipboardReady = false
        let clipboardStart = ProcessInfo.processInfo.systemUptime
        waitForCopiedText(since: clipboardBaseline, request: clipboardRequest,
                          deadline: clipboardStart + 1, pasteboard: clipboard) { clipboardReady = $0 == "Selected text" }
        check(!clipboardReady, "unchanged clipboard waits for copy")
        clipboard.clearContents()
        clipboard.setString("Selected text", forType: .string)
        let clipboardTestDeadline = Date().addingTimeInterval(0.15)
        while !clipboardReady && Date() < clipboardTestDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        check(clipboardReady && ProcessInfo.processInfo.systemUptime - clipboardStart < 0.2,
              "copied text starts before old fixed delay")
        var expiredClipboardReady = false
        waitForCopiedText(since: clipboard.changeCount, request: clipboardRequest,
                          deadline: 0, pasteboard: clipboard) { expiredClipboardReady = $0 != nil }
        check(!expiredClipboardReady, "copy timeout rejects stale clipboard text")
        var cancelledClipboardReady = false
        waitForCopiedText(since: clipboard.changeCount, request: clipboardRequest - 1,
                          deadline: 0, pasteboard: clipboard) { _ in cancelledClipboardReady = true }
        check(!cancelledClipboardReady, "cancelled copy cannot start playback")
        let selectedTextPath = (playbackRuntimeDir as NSString).appendingPathComponent("just_aloud_text")
        let selectedStatusPath = (playbackRuntimeDir as NSString).appendingPathComponent("just_aloud_status")
        let earlierText = "Earlier 👋🏽 sentence. "
        let pendingText = "Current sentence still arriving. Following sentence."
        try (earlierText + pendingText).write(toFile: selectedTextPath, atomically: true, encoding: .utf8)
        try "0\n0.01\n\(earlierText.unicodeScalars.count)\n31\npcm-stream\n".write(
            toFile: selectedStatusPath, atomically: true, encoding: .utf8)
        check(calculateRemainingText() == pendingText, "streaming respeak retains unread current sentence and Unicode offset")
        try "0\n0\n0\n31\npcm-stream\n".write(
            toFile: selectedStatusPath, atomically: true, encoding: .utf8)
        check(calculateRemainingText() == earlierText + pendingText, "unknown stream duration never skips selected text")
        try? FileManager.default.removeItem(atPath: selectedTextPath)
        try? FileManager.default.removeItem(atPath: selectedStatusPath)
        var tap = RightShiftTap()
        let rightDown = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x4)
        func event(_ type: CGEventType, _ code: Int64, _ flags: CGEventFlags,
                   _ time: TimeInterval, active: Bool = false) -> RightShiftAction? {
            tap.update(type: type, code: code, flags: flags, time: time, active: active)
        }
        func shiftTap(_ time: TimeInterval, active: Bool = false, held: TimeInterval = 0.05) -> RightShiftAction? {
            _ = event(.flagsChanged, 60, rightDown, time, active: active)
            return event(.flagsChanged, 60, [], time + held, active: active)
        }
        check(shiftTap(1) == nil, "idle single Right Shift does nothing")
        check(shiftTap(1.2) == .start, "idle double Right Shift starts once")
        check(shiftTap(1.3, active: true) == .togglePlayback, "active single Right Shift toggles playback")
        check(shiftTap(1.5, active: true) == .togglePlayback, "next active tap toggles back without restart")
        tap.reset()
        _ = tap.update(type: .flagsChanged, code: 60, flags: rightDown, time: 1.6,
                       active: false, startPressCount: .single)
        check(tap.update(type: .flagsChanged, code: 60, flags: [], time: 1.65,
                         active: false, startPressCount: .single) == .start,
              "selected single Right Shift tap starts on release")
        var shortcutPresses = DoublePressSequence()
        check(!shortcutPresses.register(at: 1) && shortcutPresses.register(at: 1.2)
            && !shortcutPresses.register(at: 1.3), "recorded double press fires once per pair")
        check(!shortcutPresses.register(at: 2), "recorded double press expires")
        shortcutPresses.reset()
        check(!shortcutPresses.register(at: 2.1), "reset cancels pending recorded press")
        var recordedHold = RecordedShortcutHold()
        let customShortcut = PlaybackShortcut(keyCode: 105, modifierBits: CGEventFlags.maskControl.rawValue, label: "⌃F13")
        func recordedEvent(_ type: CGEventType, _ code: Int64 = 105, _ flags: CGEventFlags = .maskControl,
                           autorepeat: Bool = false) -> (consume: Bool, action: RightShiftAction?) {
            recordedHold.update(type: type, code: code, flags: flags, autorepeat: autorepeat, shortcut: customShortcut)
        }
        var recorded = recordedEvent(.keyDown, autorepeat: true)
        check(recorded.consume && recorded.action == nil, "autorepeat cannot start a recorded hold")
        recorded = recordedEvent(.keyDown)
        check(recorded.consume && recorded.action == .beginHold, "recorded hold starts on key down")
        recorded = recordedEvent(.keyDown, autorepeat: true)
        check(recorded.consume && recorded.action == nil, "autorepeat cannot restart a recorded hold")
        recorded = recordedEvent(.keyUp, 105, [])
        check(recorded.consume && recorded.action == .endHold, "recorded key release ends hold after modifiers change")
        check(recordedEvent(.keyUp).action == nil, "duplicate key up cannot stop another session")
        _ = recordedEvent(.keyDown)
        recorded = recordedEvent(.flagsChanged, 59, [])
        check(!recorded.consume && recorded.action == .endHold, "releasing a required modifier ends the recorded hold")
        recorded = recordedEvent(.keyUp, 105, [])
        check(recorded.consume && recorded.action == nil, "key up after chord cancellation is consumed once")
        _ = recordedEvent(.keyDown)
        recorded = recordedEvent(.keyDown, 53, [])
        check(!recorded.consume && recorded.action == .endHold, "Escape cancels a recorded hold and reaches the front app")
        _ = recordedEvent(.keyUp, 105, [])
        _ = recordedEvent(.keyDown)
        check(recordedHold.reset() == .endHold && recordedHold.reset() == nil,
              "reset cancels a recorded hold once")
        tap.reset()
        check(shiftTap(2) == nil && shiftTap(3) == nil, "expired double tap does not start")
        tap.reset()
        check(shiftTap(4, held: 0.6) == nil && shiftTap(4.7) == nil, "held Shift is not a tap")
        for type in [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel] {
            tap.reset()
            _ = shiftTap(5)
            _ = event(.flagsChanged, 60, rightDown, 5.1)
            _ = event(type, 0, rightDown, 5.12)
            check(event(.flagsChanged, 60, [], 5.15) == nil && shiftTap(5.2) == nil,
                  "typing/mouse/scroll cancels both current and first tap: \(type.rawValue)")
        }
        tap.reset()
        _ = event(.flagsChanged, 56, .maskShift, 6)
        check(event(.flagsChanged, 56, [], 6.05) == nil, "Left Shift does nothing")
        _ = event(.flagsChanged, 60, rightDown, 6.1)
        _ = event(.flagsChanged, 56, rightDown, 6.12)
        check(event(.flagsChanged, 60, .maskShift, 6.15) == nil,
              "releasing Right Shift with Left Shift held does nothing")
        tap.reset()
        _ = shiftTap(7)
        _ = event(.flagsChanged, 55, .maskCommand, 7.1)
        _ = event(.flagsChanged, 55, [], 7.12)
        check(shiftTap(7.2) == nil, "another modifier cancels idle pair")
        tap.reset()
        _ = shiftTap(8)
        _ = event(.keyDown, 8, .maskCommand, 8.1)
        check(shiftTap(8.2) == nil, "synthetic copy cancels idle pair")
        tap.reset()
        _ = shiftTap(9)
        tap.reset()
        check(shiftTap(9.2) == nil, "tap reset discards pending first tap")
        tap.reset()
        _ = shiftTap(10)
        _ = shiftTap(10.2, active: true)
        check(shiftTap(10.3) == nil, "session transition clears idle pair")
        // Right Option/AltGr are now entirely ordinary modifiers.
        tap.reset()
        _ = event(.flagsChanged, 61, .maskAlternate, 11)
        check(event(.flagsChanged, 61, [], 11.1) == nil, "Right Option no longer starts speech")
        tap.reset()
        _ = event(.flagsChanged, 60, rightDown, 12)
        check(!tap.beginHold(time: 12.49), "hold waits for half-second threshold")
        check(tap.beginHold(time: 12.5), "half-second hold begins reading")
        check(!tap.beginHold(time: 12.6), "held key starts only once")
        check(event(.flagsChanged, 60, [], 12.7) == .endHold, "release ends hold without tap")
        tap.reset()
        _ = event(.flagsChanged, 60, rightDown, 13)
        _ = event(.keyDown, 0, rightDown, 13.1)
        check(!tap.beginHold(time: 13.6), "typing before threshold prevents hold")
        tap.reset()
        _ = event(.flagsChanged, 60, CGEventFlags(rawValue: rightDown.rawValue | 0x2), 13.7)
        check(!tap.beginHold(time: 14.2), "both Shift keys together cannot begin hold")

        _ = event(.flagsChanged, 60, rightDown, 14)
        _ = tap.beginHold(time: 14.5)
        check(event(.keyDown, 0, rightDown, 14.6) == .endHold, "typing during hold ends momentary reading")
        _ = event(.flagsChanged, 60, rightDown, 15)
        _ = tap.beginHold(time: 15.5)
        check(tap.reset() == .endHold, "tap disable/reset releases held playback")
        check(handleMediaCommand("toggle") == .noSuchContent, "idle media key does not start speech")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        isSpeakingFlag = true
        check(handleMediaCommand("pause") == .success, "pause accepted for active speech")
        check(try String(contentsOfFile: audioControlPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "pause", "pause routed to audio helper")
        _ = handleMediaCommand("pause")
        check(isPlaybackPaused, "repeated pause remains paused")
        _ = handleMediaCommand("play")
        check(!isPlaybackPaused, "play resumes speech")
        check(try String(contentsOfFile: audioControlPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "play", "resume routed to audio helper")
        handleRightShift(.togglePlayback)
        check(isPlaybackPaused && isSpeakingFlag, "Right Shift pauses without stopping speech")
        handleRightShift(.togglePlayback)
        check(!isPlaybackPaused && isSpeakingFlag, "Right Shift resumes same speech")
        shortcutStartPending = true
        handleRightShift(.togglePlayback)
        check(!isPlaybackPaused, "tap during clipboard start window does not pause or restart")
        handleRightShift(.start)
        check(shortcutStartPending, "pending start rejects duplicate launch")
        shortcutStartPending = false
        setPlaybackPaused(true)
        handleRightShift(.beginHold)
        check(!isPlaybackPaused && isSpeakingFlag, "hold resumes existing speech")
        handleRightShift(.endHold)
        check(isPlaybackPaused && isSpeakingFlag, "release pauses existing speech without stopping")
        handleRightShift(.beginHold)
        speakGeneration += 1 // Another request replaced the held session.
        handleRightShift(.endHold)
        check(!isPlaybackPaused && isSpeakingFlag, "release leaves replacement session alone")
        isSpeakingFlag = false
        var launches = 0
        speechUIProbe = { launches += 1; self.speakGeneration += 1; self.isSpeakingFlag = true }
        handleRightShift(.beginHold)
        check(shortcutStartPending, "hold schedules selected-text reading")
        handleRightShift(.endHold)
        let cancelledDeadline = Date().addingTimeInterval(0.25)
        while Date() < cancelledDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(launches == 0 && !shortcutStartPending && !isSpeakingFlag,
              "release before clipboard delay prevents late launch")
        handleRightShift(.beginHold)
        isSpeakingFlag = true; speakGeneration += 1 // Unrelated launch during clipboard delay.
        let replacedDeadline = Date().addingTimeInterval(0.25)
        while Date() < replacedDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(launches == 0 && isSpeakingFlag, "pending hold does not overwrite a new request")
        handleRightShift(.endHold)
        check(isSpeakingFlag, "cancelled hold release preserves new request")
        isSpeakingFlag = false

        // A new double-click must make an old session ineligible for resume.
        isSpeakingFlag = true
        invalidateSelectionSession()
        check(!hasShiftPlaybackSession, "new selection invalidates old Shift playback session")
        isSpeakingFlag = false
        selectionRefreshPending = false
        shortcutTestPasteboard = clipboard
        shortcutCopyProbe = {
            clipboard.clearContents()
            clipboard.setString("Fresh selection", forType: .string)
        }
        isSpeakingFlag = true
        invalidateSelectionSession()
        handleRightShift(.start)
        check(launches == 1 && isSpeakingFlag && !selectionRefreshPending,
              "new selection starts fresh speech instead of resuming old speech")
        invalidateSelectionSession()
        handleRightShift(.beginHold)
        check(launches == 2 && isSpeakingFlag && shiftHoldActive && shiftHoldOwnsSession,
              "hold on new selection replaces old speech and retains hold ownership")
        handleRightShift(.endHold)
        check(!isSpeakingFlag, "release stops fresh selection owned by replacement hold")
        isSpeakingFlag = false
        launches = 0
        // Exercise the real timer with synthetic gesture state, without posting keys or synthesis.
        let now = ProcessInfo.processInfo.systemUptime
        _ = rightShiftTap.update(type: .flagsChanged, code: 60, flags: rightDown, time: now, active: false)
        scheduleRightShiftHold()
        let holdDeadline = Date().addingTimeInterval(0.85)
        while launches == 0 && Date() < holdDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(launches == 1 && isSpeakingFlag, "hold timer launches reading once while pressed")
        if let action = rightShiftTap.reset() { handleRightShift(action) }
        scheduleRightShiftHold()
        check(!isSpeakingFlag && !shiftHoldActive, "release stops session owned by hold")
        speechUIProbe = nil
        shortcutCopyProbe = nil
        shortcutTestPasteboard = nil
        runSpeak(startGuard: { false })
        check(!isSpeakingFlag, "cancelled launch guard never starts speech")
        isSpeakingFlag = false
        updateNowPlaying(active: false)
        check(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil, "finished speech releases Now Playing")
    }
    #endif

    private func clearNowPlaying() {
        updateNowPlaying(active: false)
        for (command, target) in mediaCommandTargets { command.removeTarget(target) }
        mediaCommandTargets.removeAll()
    }

    private func setPlaybackPaused(_ paused: Bool) {
        guard isSpeechActive else { return }
        isPlaybackPaused = paused
        sendAudioControl(paused ? "pause" : "play")
        setSpeaking(true)
        updateNowPlaying(active: true)
    }

    @objc private func togglePlaybackPause() {
        guard isSpeechActive else { return }
        setPlaybackPaused(!isPlaybackPaused)
    }

    @objc private func seekBackward() { sendAudioControl("seek:-10") }
    @objc private func seekForward()  { sendAudioControl("seek:10") }
    @objc private func stopPlayback() { stopSpeaking() }

    private var isSpeechActive: Bool {
        speakLock.lock()
        let managed = isSpeakingFlag
        speakLock.unlock()
        if managed { return true }
        guard let rawPID = try? String(contentsOfFile: speechPIDPath, encoding: .utf8),
              let pid = Int32(rawPID.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else { return false }
        return Darwin.kill(pid, 0) == 0
    }

    private func terminateExternalSpeech() {
        guard let rawPID = try? String(contentsOfFile: speechPIDPath, encoding: .utf8),
              let pid = Int32(rawPID.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else { return }
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-p", String(pid), "-o", "command="]
        let output = Pipe()
        ps.standardOutput = output
        ps.standardError = FileHandle.nullDevice
        do { try ps.run() } catch { return }
        ps.waitUntilExit()
        let command = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard command.contains("just-aloud") else { return }
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-P", String(pid)]
        try? pkill.run()
        pkill.waitUntilExit()
        Darwin.kill(pid, SIGTERM)
    }

    private func mediaButton(symbol: String, pointSize: CGFloat, label: String, action: Selector) -> NSButton {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(configuration) ?? NSImage()
        let button = NSButton(image: image, target: self, action: action)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 36),
            button.heightAnchor.constraint(equalToConstant: 36)
        ])
        return button
    }

    private func buildMediaControlsItem() -> NSMenuItem {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 52))
        let back = mediaButton(symbol: "gobackward.10", pointSize: 18, label: "Back 10 seconds", action: #selector(seekBackward))
        let playPause = mediaButton(symbol: isPlaybackPaused ? "play.circle.fill" : "pause.circle.fill", pointSize: 25, label: isPlaybackPaused ? "Resume" : "Pause", action: #selector(togglePlaybackPause))
        let forward = mediaButton(symbol: "goforward.10", pointSize: 18, label: "Forward 10 seconds", action: #selector(seekForward))
        let stop = mediaButton(symbol: "stop.fill", pointSize: 15, label: "Stop", action: #selector(stopPlayback))
        playPauseButton = playPause
        playbackButtons = [stop, back, playPause, forward]
        let download = mediaButton(symbol: "arrow.down.to.line", pointSize: 18,
                                   label: "Download recording", action: #selector(downloadRecording))
        downloadButton = download
        let stack = NSStackView(views: playbackButtons + [download])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        let menuItem = NSMenuItem()
        menuItem.view = container
        updateMediaControls()
        return menuItem
    }

    private func updateMediaControls() {
        playbackButtons.forEach { $0.isEnabled = isSpeechActive }
        downloadButton?.isEnabled = exportProcess == nil && queuedDownload == nil &&
            (currentRecording != nil || latestRecording != nil)
        downloadButton?.toolTip = exportProcess != nil ? "Saving recording…" :
            queuedDownload != nil ? "Download queued until generation finishes" :
            "Download the complete recording to Downloads without using more credits"
        let symbol = isPlaybackPaused ? "play.circle.fill" : "pause.circle.fill"
        let label = isPlaybackPaused ? "Resume" : "Pause"
        let configuration = NSImage.SymbolConfiguration(pointSize: 25, weight: .medium)
        playPauseButton?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(configuration)
        playPauseButton?.toolTip = label
        playPauseButton?.setAccessibilityLabel(label)
    }

    // MARK: - Retained recordings and explicit offline downloads

    private func refreshRecordings() {
        guard !isQuitting else { return }
        let fm = FileManager.default
        guard (try? recordingRoot.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
        else { return }
        let folders = (try? fm.contentsOfDirectory(at: recordingRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        let sessions = folders.filter {
            $0.lastPathComponent.hasPrefix("recording.") &&
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
            (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
        }
        let name = (try? String(contentsOf: recordingRoot.appendingPathComponent("current"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let activeSession = isSpeechActive ? sessions.first { $0.lastPathComponent == name } : nil
        let cutoff = Date().addingTimeInterval(-recordingRetention)
        let completedWithDate = sessions.compactMap { session -> (url: URL, modified: Date)? in
            let marker = session.appendingPathComponent("complete")
            guard let modified = try? marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { return nil }
            return (session, modified)
        }
        let available = completedWithDate.filter {
            $0.modified > cutoff || $0.url == activeSession || $0.url == queuedDownload || $0.url == exportingRecording
        }
        let completed = Set(available.map(\.url))
        let allCompleted = Set(completedWithDate.map(\.url))
        latestRecording = available.max { $0.modified < $1.modified }?.url
        observeCompletedRecordingForCredits(latestRecording)
        currentRecording = sessions.first { session in session.lastPathComponent == name && (
            session == activeSession || completed.contains(session) || (
                // A new producer may publish the folder just before we can see its PID.
                !allCompleted.contains(session) &&
                ((try? session.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > cutoff
            ))
        }
        if let requested = queuedDownload {
            if completed.contains(requested) {
                queuedDownload = nil
                exportRecording(requested)
            } else if !sessions.contains(requested) || (requested != activeSession &&
                ((try? fm.attributesOfItem(atPath: requested.path)[.modificationDate]) as? Date ?? .distantPast) <= cutoff) {
                queuedDownload = nil
                showDownloadNotice("Recording was not completed. No download was saved.")
            }
        }
        // Retain just the latest complete recording and anything still in use.
        for old in allCompleted
        where old != latestRecording && old != activeSession && old != exportingRecording {
            try? fm.removeItem(at: old)
        }
        for abandoned in sessions where abandoned != activeSession && abandoned != queuedDownload &&
                !allCompleted.contains(abandoned) {
            if let modified = try? abandoned.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified <= cutoff {
                try? fm.removeItem(at: abandoned)
            }
        }
        if exportProcess == nil {
            for output in folders where output.lastPathComponent.hasPrefix("export-") && output.pathExtension == "wav" {
                if let modified = try? output.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   modified <= cutoff {
                    try? fm.removeItem(at: output)
                }
            }
        }
        updateMediaControls()
    }

    @objc private func downloadRecording() {
        guard exportProcess == nil, queuedDownload == nil else { return }
        refreshRecordings()
        guard let recording = currentRecording ?? latestRecording else { return }
        if FileManager.default.fileExists(atPath: recording.appendingPathComponent("complete").path) {
            exportRecording(recording)
        } else {
            queuedDownload = recording
            updateMediaControls()
            showDownloadNotice("Download queued. It will save when the full recording has been generated.")
        }
    }

    private func exportRecording(_ recording: URL) {
        guard !isQuitting, exportProcess == nil else { return }
        var helper = Bundle.main.path(forResource: "just-aloud-audio", ofType: nil) ??
            ((speakPath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("just-aloud-audio")
        #if TESTING
        helper = ProcessInfo.processInfo.environment["JUST_ALOUD_TEST_EXPORT_HELPER"] ?? helper
        #endif
        let output = recordingRoot.appendingPathComponent("export-\(UUID().uuidString).wav")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = ["export-recording", recording.path, output.path]
        process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory()]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        exportingRecording = recording
        exportProcess = process
        do { try process.run() } catch {
            exportProcess = nil
            exportingRecording = nil
            showDownloadNotice("Could not export the recording. Your original audio is still available.")
            return
        }
        updateMediaControls()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            process.waitUntilExit()
            DispatchQueue.main.async {
                guard let self, !self.isQuitting else { return }
                self.exportProcess = nil
                self.exportingRecording = nil
                defer {
                    try? FileManager.default.removeItem(at: output)
                    self.updateMediaControls()
                }
                guard process.terminationStatus == 0 else {
                    self.showDownloadNotice("Could not export the full recording. Your original audio is still available.")
                    return
                }
                do {
                    var downloads = try FileManager.default.url(for: .downloadsDirectory,
                        in: .userDomainMask, appropriateFor: nil, create: true)
                    #if TESTING
                    if let path = ProcessInfo.processInfo.environment["JUST_ALOUD_TEST_DOWNLOADS"] {
                        downloads = URL(fileURLWithPath: path)
                    }
                    #endif
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
                    let name = "Just Aloud \(formatter.string(from: Date())) \(UUID().uuidString.prefix(8)).wav"
                    let destination = downloads.appendingPathComponent(name)
                    // Exclusive move: never overwrite an existing user download.
                    try FileManager.default.moveItem(at: output, to: destination)
                    self.lastDownloadedFile = destination
                    self.showDownloadNotice("Recording saved to Downloads.", reveal: true)
                } catch {
                    self.showDownloadNotice("Could not save to Downloads. Check folder access and free disk space, then try again.")
                }
            }
        }
    }

    private func makeDownloadNoticeController(_ message: String, reveal: Bool) -> NSViewController {
        let controller = NSViewController()
        let width: CGFloat = 280
        let padding: CGFloat = 16
        let contentWidth = width - 2 * padding
        let actionHeight: CGFloat = 32
        let spacing: CGFloat = 12
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 13)
        label.preferredMaxLayoutWidth = contentWidth
        let measuredHeight = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: contentWidth,
                                                                    height: 1_000)).height ?? 18
        let labelHeight = max(18, ceil(measuredHeight))
        let height = 2 * padding + labelHeight + (reveal ? actionHeight + spacing : 0)
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        label.frame = NSRect(x: padding, y: height - padding - labelHeight,
                             width: contentWidth, height: labelHeight)
        controller.view.addSubview(label)
        if reveal {
            let revealButton = NSButton(title: "Show in Finder", target: self, action: #selector(revealDownload))
            revealButton.frame = NSRect(x: padding, y: padding, width: contentWidth, height: actionHeight)
            revealButton.bezelStyle = .rounded
            revealButton.controlSize = .large
            revealButton.font = .systemFont(ofSize: 13, weight: .medium)
            revealButton.alignment = .center
            controller.view.addSubview(revealButton)
        }
        return controller
    }

    private func showDownloadNotice(_ message: String, reveal: Bool = false) {
        guard let button = statusItem?.button else { return }
        statusItem.menu?.cancelTracking()
        downloadPopover?.close()
        let controller = makeDownloadNoticeController(message, reveal: reveal)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.contentSize = controller.view.bounds.size
        downloadPopover = popover
        DispatchQueue.main.async {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak popover] in popover?.close() }
    }

    @objc private func revealDownload() {
        if let url = lastDownloadedFile { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        downloadPopover?.close()
    }

    #if TESTING
    func testRecordingLifecycle() throws {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        guard let testRoot = env["JUST_ALOUD_TEST_RUNTIME_DIR"],
              let downloadPath = env["JUST_ALOUD_TEST_DOWNLOADS"],
              let fixture = env["JUST_ALOUD_TEST_AUDIO"] else { fatalError("Isolated test paths required") }
        precondition(downloadPath.hasPrefix(testRoot + "/"))
        precondition(configDir.hasPrefix(testRoot + "/"))
        precondition(!fm.fileExists(atPath: speechPIDPath))
        let downloads = URL(fileURLWithPath: downloadPath)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        try fm.createDirectory(at: recordingRoot, withIntermediateDirectories: true)
        func session(_ name: String, complete: Bool) throws -> URL {
            let folder = recordingRoot.appendingPathComponent("recording." + name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try fm.copyItem(at: URL(fileURLWithPath: fixture), to: folder.appendingPathComponent("chunk-1.audio"))
            try "chunk-1.audio\t0\t1\n".write(to: folder.appendingPathComponent("manifest.tsv"), atomically: true, encoding: .utf8)
            try "".write(to: folder.appendingPathComponent(complete ? "complete" : "pending"), atomically: true, encoding: .utf8)
            try folder.lastPathComponent.write(to: recordingRoot.appendingPathComponent("current"), atomically: true, encoding: .utf8)
            return try fm.contentsOfDirectory(at: recordingRoot, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent == folder.lastPathComponent }!
        }
        var checks = 0
        func check(_ condition: Bool) {
            precondition(condition, "Recording lifecycle check \(checks + 1)")
            checks += 1
        }
        let notice = makeDownloadNoticeController("Recording saved to Downloads.", reveal: true).view
        let noticeLabel = notice.subviews.compactMap { $0 as? NSTextField }.first!
        let finderButton = notice.subviews.compactMap { $0 as? NSButton }.first!
        check(finderButton.frame.minX == noticeLabel.frame.minX &&
              finderButton.frame.width == noticeLabel.frame.width &&
              finderButton.frame.midX == notice.bounds.midX)
        check(finderButton.frame.height == 32 && finderButton.action == #selector(revealDownload))
        check(noticeLabel.frame.minY - finderButton.frame.maxY == 12 && noticeLabel.frame.height < 44)
        let errorNotice = makeDownloadNoticeController(
            "Could not save to Downloads. Check folder access and free disk space, then try again.", reveal: false).view
        let errorLabel = errorNotice.subviews.compactMap { $0 as? NSTextField }.first!
        check(errorNotice.subviews.compactMap { $0 as? NSButton }.isEmpty &&
              errorLabel.frame.height > noticeLabel.frame.height &&
              errorLabel.frame.minY == 16 && errorNotice.bounds.height - errorLabel.frame.maxY == 16)
        func waitForExport() {
            let deadline = Date().addingTimeInterval(30)
            while exportProcess != nil && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            check(exportProcess == nil)
        }
        let old = try session("old", complete: true)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10)], ofItemAtPath: old.appendingPathComponent("complete").path)
        refreshRecordings()
        check(latestRecording == old)
        let pending = try session("pending", complete: false)
        refreshRecordings()
        check(latestRecording == old && currentRecording == pending)
        check(try fm.contentsOfDirectory(atPath: downloadPath).isEmpty)
        downloadRecording()
        check(queuedDownload == pending && exportProcess == nil)
        check(fm.fileExists(atPath: old.path))
        try "".write(to: pending.appendingPathComponent("complete"), atomically: true, encoding: .utf8)
        refreshRecordings()
        check(queuedDownload == nil)
        waitForExport()
        check(try fm.contentsOfDirectory(atPath: downloadPath).count == 1)
        check(!fm.fileExists(atPath: old.path) && latestRecording == pending)
        let failed = try session("failed", complete: false)
        refreshRecordings()
        downloadRecording()
        try fm.removeItem(at: failed)
        refreshRecordings()
        check(queuedDownload == nil && latestRecording == pending)
        check(try fm.contentsOfDirectory(atPath: downloadPath).count == 1)
        downloadRecording()
        waitForExport()
        check(try fm.contentsOfDirectory(atPath: downloadPath).count == 2)
        let queuedOrphan = try session("queued-orphan", complete: false)
        refreshRecordings()
        downloadRecording()
        check(queuedDownload == queuedOrphan)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3601)], ofItemAtPath: queuedOrphan.path)
        refreshRecordings()
        check(queuedDownload == nil && !fm.fileExists(atPath: queuedOrphan.path))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3601)],
                             ofItemAtPath: pending.appendingPathComponent("complete").path)
        let abandoned = try session("abandoned", complete: false)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3601)], ofItemAtPath: abandoned.path)
        refreshRecordings()
        check(latestRecording == nil && currentRecording == nil)
        check(!fm.fileExists(atPath: pending.path) && !fm.fileExists(atPath: abandoned.path))
        check(try fm.contentsOfDirectory(atPath: downloadPath).count == 2)
        applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        check(!fm.fileExists(atPath: recordingRoot.path))
        check(try fm.contentsOfDirectory(atPath: downloadPath).count == 2)
        print("PASS: \(checks) recording retention, queued download, repeat download, failure, and quit checks")
    }
    #endif

    func calculateRemainingText() -> String? {
        let tmpDir = playbackRuntimeDir
        let textPath = (tmpDir as NSString).appendingPathComponent("just_aloud_text")
        let statusPath = (tmpDir as NSString).appendingPathComponent("just_aloud_status")

        guard let text = try? String(contentsOfFile: textPath, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }

        guard let statusStr = try? String(contentsOfFile: statusPath, encoding: .utf8) else {
            return text  // no status file (still generating) → restart from beginning
        }

        let lines = statusStr.components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        // A received-so-far audio duration is not the sentence total. Voice or
        // speed changes must replay the current sentence rather than skip words
        // whose audio has not arrived. Records use Unicode scalar offsets.
        if lines.count >= 5, lines[4] == "pcm-stream",
           let offset = Int(lines[2]), offset >= 0, offset < text.unicodeScalars.count {
            let index = text.unicodeScalars.index(text.unicodeScalars.startIndex, offsetBy: offset)
            return String(text.unicodeScalars[index...])
        }
        guard lines.count >= 2,
              let startTime = TimeInterval(lines[0]),
              let duration = TimeInterval(lines[1]),
              duration > 0 else {
            return text  // invalid status → restart from beginning
        }

        let elapsed = Date().timeIntervalSince1970 - startTime
        let ratio = min(max(elapsed / duration, 0), 1)

        // For short texts, restart from beginning
        if text.count < 100 { return text }

        // Use per-sentence offset from 4-line STATUS_FILE when available
        let approxCharPos: Int
        if lines.count >= 4,
           let charOffset = Int(lines[2]),
           let sentenceLen = Int(lines[3]),
           sentenceLen > 0 {
            approxCharPos = charOffset + Int(Double(sentenceLen) * ratio)
        } else {
            approxCharPos = Int(Double(text.count) * ratio)
        }

        // Near the end of the full text — restart from beginning
        if approxCharPos >= text.count - 50 { return text }

        // Find the nearest sentence boundary at or after approxCharPos
        let searchStart = max(0, approxCharPos - 20)
        let startIdx = text.index(text.startIndex, offsetBy: min(searchStart, text.count))
        let searchStr = String(text[startIdx...])

        // Look for sentence boundaries: .!? followed by whitespace, or newline
        var bestOffset: Int? = nil
        let chars = Array(searchStr.unicodeScalars)
        for i in 0..<chars.count {
            let absPos = searchStart + i
            guard absPos >= approxCharPos else { continue }
            if i > 0 && (chars[i-1] == "." || chars[i-1] == "!" || chars[i-1] == "?") &&
               (chars[i] == " " || chars[i] == "\n" || chars[i] == "\t") {
                bestOffset = absPos
                break
            }
            if chars[i] == "\n" && i + 1 < chars.count {
                bestOffset = absPos + 1
                break
            }
            // Don't search too far — 200 chars max
            if absPos - approxCharPos > 200 {
                bestOffset = approxCharPos
                break
            }
        }

        let resumePos = bestOffset ?? approxCharPos
        guard resumePos < text.count else { return text }
        let resumeIdx = text.index(text.startIndex, offsetBy: resumePos)
        let remaining = String(text[resumeIdx...]).trimmingCharacters(in: .whitespaces)
        return remaining.isEmpty ? text : remaining
    }

    func respeak() {
        let remainingText = calculateRemainingText()
        killCurrentProcess()
        // Brief delay to let the old process clean up
        Thread.sleep(forTimeInterval: 0.05)
        runSpeak(withText: remainingText)
    }

    func scheduleRespeak() {
        speakLock.lock()
        let speaking = isSpeakingFlag
        speakLock.unlock()
        guard speaking else { return }

        DispatchQueue.main.async { [self] in
            respeakTimer?.invalidate()
            respeakTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                DispatchQueue.global(qos: .userInitiated).async {
                    self?.respeak()
                }
            }
        }
    }

    // MARK: - Keychain helpers

    private var cachedAPIKey: String?
    private var apiKeyReadToken: UUID?

    private func readAPIKey() -> String? { cachedAPIKey }

    private func loadStoredAPIKey() {
        guard !offlinePreview else { return }
        resolveAPIKeyInBackground { Self.loadKeychainAPIKeyWithoutInteraction() }
    }

    @discardableResult
    private func resolveAPIKeyInBackground(_ lookup: @escaping () -> String?) -> Bool {
        guard apiKeyReadToken == nil else { return false }
        let token = UUID()
        apiKeyReadToken = token
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let key = lookup()
            DispatchQueue.main.async {
                guard let self, !self.isQuitting, self.apiKeyReadToken == token else { return }
                self.cachedAPIKey = key
                self.refreshVoiceNames(force: true)
                self.fetchCredits()
            }
        }
        return true
    }

    private static func loadKeychainAPIKeyWithoutInteraction() -> String? {
        // The existing credential lives in the file-based login Keychain.
        // The legacy interaction setting covers that store's ACL dialogs.
        var interactionWasAllowed: DarwinBoolean = false
        guard SecKeychainGetUserInteractionAllowed(&interactionWasAllowed) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return nil }
        defer { SecKeychainSetUserInteractionAllowed(interactionWasAllowed.boolValue) }
        guard let data = copyKeychainData(account: "just-aloud", service: "just-aloud-api-key",
                                         interactive: false),
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return nil }
        return key
    }

    private func updateCachedAPIKey(_ key: String?) {
        apiKeyReadToken = UUID()
        cachedAPIKey = key
        resetCreditsForCredentialChange()
        fetchCredits()
    }

    @discardableResult
    private func saveAPIKey(_ key: String) -> Bool {
        guard saveKeychainData(Data(key.utf8), account: "just-aloud", service: "just-aloud-api-key") else {
            return false
        }
        updateCachedAPIKey(key)
        return true
    }

    private func deleteAPIKey() {
        guard !offlinePreview else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "just-aloud",
            kSecAttrService as String: "just-aloud-api-key",
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { updateCachedAPIKey(nil) }
    }

    private func keychainData(account: String, service: String) -> Data? {
        guard !offlinePreview else { return nil }
        return Self.copyKeychainData(account: account, service: service, interactive: true)
    }

    private static func copyKeychainData(account: String, service: String, interactive: Bool) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if !interactive { query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail }
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private func saveKeychainData(_ data: Data, account: String, service: String) -> Bool {
        guard !offlinePreview else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    // MARK: - Menu

    private weak var creditsMenuItem: NSMenuItem?
    private weak var creditsStatusLabel: NSTextField?
    private weak var creditsMeter: MenuUsageMeter?
    private weak var creditsPercentage: NSTextField?
    private var creditsScaleLabels: [NSTextField] = []

    private func rebuildMenu() {
        if let statusItem { statusItem.menu = buildPlaybackMenu() }
        refreshSettingsPresentation()
    }

    private func buildPlaybackMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        menu.addItem(buildMediaControlsItem())
        menu.addItem(.separator())

        if config.ttsBackend == "local" || config.ttsBackend == "auto" || config.ttsBackend == "elevenlabs" {
            let submenu = NSMenu()
            let voiceItems = config.ttsBackend == "local" ? buildLocalVoiceItems() : buildVoiceItems()
            voiceItems.forEach { submenu.addItem($0) }
            submenu.addItem(.separator())
            let manage = NSMenuItem(title: "Manage Voices…", action: #selector(showVoiceSettings), keyEquivalent: "")
            manage.target = self
            submenu.addItem(manage)
            let voices = NSMenuItem(title: "Voice", action: nil, keyEquivalent: "")
            voices.submenu = submenu
            voices.view = VoiceSubmenuRow(submenu: submenu)
            menu.addItem(voices)
        }
        if !["local", "macos", "custom"].contains(config.ttsBackend) {
            menu.addItem(buildElSpeedSliderItem())
        }

        // Playback-level setting shared by all backends. The selected value is
        // real elapsed silence and does not shrink at faster playback speeds.
        menu.addItem(buildSentencePauseSliderItem())

        menu.addItem(buildCreditsStatusItem())
        menu.addItem(.separator())
        menu.addItem(buildPlaybackFooter())

        let settings = settingsMenuItem()
        let quit = NSMenuItem(title: "Quit Just Aloud", action: #selector(quitFromPlaybackMenu), keyEquivalent: "q")
        quit.target = self
        for command in [settings, quit] {
            command.isHidden = true
            command.allowsKeyEquivalentWhenHidden = true
            menu.addItem(command)
        }
        return menu
    }

    private func buildPlaybackFooter() -> NSMenuItem {
        let item = NSMenuItem()
        item.tag = 1_000
        let footer = NSView(frame: NSRect(x: 0, y: 0, width: PlaybackMenuLayout.width,
                                         height: PlaybackMenuLayout.footerHeight))
        let settings = MenuFooterButton(title: "Settings", target: self, action: #selector(showSettings))
        let gear = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settings.image = gear?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        settings.imagePosition = .imageLeading
        settings.toolTip = "Settings (⌘,)"
        let quit = MenuFooterButton(title: "Quit", target: self, action: #selector(quitFromPlaybackMenu))
        let power = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        quit.image = power?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        quit.imagePosition = .imageTrailing
        quit.toolTip = "Quit Just Aloud (⌘Q)"
        quit.setAccessibilityLabel("Quit Just Aloud")
        for button in [settings, quit] {
            button.bezelStyle = .recessed
            button.isBordered = false
            button.showsBorderOnlyWhileMouseInside = false
            button.controlSize = .small
            button.font = PlaybackMenuLayout.titleFont
            button.image?.isTemplate = true
            (button.cell as? NSButtonCell)?.highlightsBy = [.changeGrayCellMask]
            button.setPointerInside(false)
            button.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(button)
        }
        NSLayoutConstraint.activate([
            settings.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: PlaybackMenuLayout.footerInset),
            settings.centerYAnchor.constraint(equalTo: footer.centerYAnchor, constant: -1),
            settings.heightAnchor.constraint(greaterThanOrEqualToConstant: 22),
            quit.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -PlaybackMenuLayout.footerInset),
            quit.centerYAnchor.constraint(equalTo: footer.centerYAnchor, constant: -1),
            quit.heightAnchor.constraint(greaterThanOrEqualToConstant: 22),
        ])
        item.view = footer
        return item
    }

    @objc private func quitFromPlaybackMenu() {
        statusItem?.menu?.cancelTracking()
        NSApp.terminate(nil)
    }

    // MARK: - Single-window settings

    private func settingsMenuItem() -> NSMenuItem {
        let command = NSMenuItem(title: "Settings", action: #selector(showSettings), keyEquivalent: ",")
        command.target = self
        return command
    }

    @objc private func showVoiceSettings() {
        showSettings()
        settingsPresentation?.pane = .voices
    }

    @objc private func showSettings() {
        statusItem?.menu?.cancelTracking()
        let window: NSWindow
        if let existing = settingsWindow {
            window = existing
        } else {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 590, height: 580),
                                styleMask: [.titled, .closable, .miniaturizable, .resizable, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.becomesKeyOnlyIfNeeded = false
            panel.hidesOnDeactivate = false
            panel.standardWindowButton(.zoomButton)?.isEnabled = false
            window = panel
            window.title = "Just Aloud Settings"
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.contentMinSize = NSSize(width: 580, height: 420)
            window.delegate = self
            // A menu-bar Settings panel belongs to the Space that invoked it.
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            settingsWindow = window
        }
        rebuildSettingsContent()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? window.screen ?? NSScreen.main
        let bounds = settingsSizeLimits(for: window, on: screen)
        window.minSize = bounds.minimum
        window.maxSize = bounds.maximum
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.isVisible || !window.isOnActiveSpace {
            window.orderOut(nil)
            var frame = window.frame
            frame.size = constrainedSettingsSize(frame.size, limits: bounds)
            if let visible = screen?.visibleFrame {
                frame.origin = NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
            }
            window.setFrame(frame, display: false)
        }

        // Raise the panel even when another app owns the active Space.
        // Keeping the app inactive avoids switching to its previously assigned Space.
        window.level = .floating
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    private func installedProviders() -> [SettingsOption] {
        let fileManager = FileManager.default
        let linkKeys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        func owned(_ url: URL, directory: Bool) -> Bool {
            guard let values = try? url.resourceValues(forKeys: linkKeys), values.isSymbolicLink == false,
                  (directory ? values.isDirectory : values.isRegularFile) == true,
                  let owner = (try? fileManager.attributesOfItem(atPath: url.path)[.ownerAccountID]) as? NSNumber
            else { return false }
            return owner.uint32Value == getuid()
        }
        guard owned(customProviderRoot, directory: true),
              let directories = try? fileManager.contentsOfDirectory(at: customProviderRoot,
                  includingPropertiesForKeys: Array(linkKeys), options: .skipsHiddenFiles)
        else { return [] }
        return directories.compactMap { directory -> SettingsOption? in
            let id = directory.lastPathComponent
            let launcher = directory.appendingPathComponent("synthesize")
            guard validProviderID(id), owned(directory, directory: true),
                  owned(launcher, directory: false), fileManager.isExecutableFile(atPath: launcher.path)
            else { return nil }
            let nameFile = directory.appendingPathComponent("name.txt")
            let name: String?
            if owned(nameFile, directory: false),
               let size = (try? fileManager.attributesOfItem(atPath: nameFile.path)[.size]) as? NSNumber,
               size.intValue <= 256 {
                name = try? String(contentsOf: nameFile, encoding: .utf8)
            } else {
                name = nil
            }
            let title = name?.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first
            return SettingsOption(id: id, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? id)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func openProviderFolder() {
        do {
            try FileManager.default.createDirectory(at: customProviderRoot, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(customProviderRoot)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t open the provider folder"
            alert.informativeText = error.localizedDescription
            if let settingsWindow { alert.beginSheetModal(for: settingsWindow) }
        }
    }

    private func openProviderKit() {
        if let kit = Bundle.main.resourceURL?.appendingPathComponent("Provider_Kit"),
           FileManager.default.fileExists(atPath: kit.path) {
            NSWorkspace.shared.open(kit)
        }
    }

    private func copyProviderPrompt() -> Bool {
        guard let kit = Bundle.main.resourceURL?.appendingPathComponent("Provider_Kit"),
              let template = try? String(contentsOf: kit.appendingPathComponent("AGENT_PROMPT.txt"), encoding: .utf8)
        else { return false }
        let prompt = template.replacingOccurrences(of: "@PROVIDER_KIT_PATH@", with: kit.path)
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(prompt, forType: .string)
    }

    private func refreshSettingsPresentation() {
        guard let presentation = settingsPresentation else { return }
        let pressCount = playbackShortcut.usesRightShift ? rightShiftPressCount : recordedShortcutPressCount
        if presentation.shortcutPressCount != pressCount { presentation.shortcutPressCount = pressCount }
        var voices = knownVoices.map { SettingsOption(id: $0.id, title: $0.name) }
        for id in config.customVoiceIds where !voices.contains(where: { $0.id == id }) {
            voices.append(SettingsOption(id: id, title: config.customVoiceNames[id] ?? id, isCustom: true))
        }
        let localVoices = kokoroVoices.map { SettingsOption(id: $0.id, title: $0.name) }
        let local = config.ttsBackend == "local"
        let voice = local ? config.localVoice : config.voiceId
        let speed: Double
        switch config.ttsBackend {
        case "local": speed = config.localSpeed
        case "macos": speed = config.macOSSpeed
        case "custom": speed = config.customSpeed
        default: speed = config.speed * config.playbackSpeed
        }
        let snapshot = SettingsSnapshot(engine: config.ttsBackend, model: config.modelId,
            voice: voice, voices: local ? localVoices : voices, localVoices: localVoices,
            localVoice: config.localVoice, language: config.speechLanguage, fallbackEngine: config.fallbackEngine,
            kokoroInstalled: isLocalInstalled, providers: installedProviders(), provider: config.customProviderID, speed: speed,
            stability: config.modelId == "eleven_v3" ? (config.stability * 2).rounded() / 2 : config.stability,
            similarity: config.similarityBoost, sentencePause: Double(config.sentencePause),
            loginEnabled: openAtLoginState == .on, loginNeedsApproval: openAtLoginState == .mixed,
            shortcutLabel: playbackShortcut.label, shortcutIsDefault: playbackShortcut.usesRightShift,
            keyboardAccess: AXIsProcessTrusted())
        if presentation.values != snapshot { presentation.values = snapshot }
    }

    private func rebuildSettingsContent() {
        guard let window = settingsWindow else { return }
        if settingsPresentation == nil {
            let presentation = SettingsPresentation()
            presentation.select = { [weak self] name, value in self?.applySettingsSelection(name, value: value) }
            presentation.manageKey = { [weak self] in self?.manageAPIKey() }
            presentation.refreshCredits = { [weak self] in
                guard let self, self.settingsWindow?.isVisible == true,
                      self.settingsWindow?.isMiniaturized == false,
                      self.settingsWindow?.isOnActiveSpace == true else { return }
                self.fetchCredits()
            }
            presentation.changeShortcut = { [weak self] in self?.recordPlaybackShortcut() }
            presentation.setShortcutPressCount = { [weak self] count in self?.setShortcutPressCount(count) }
            presentation.resetShortcut = { [weak self] in self?.restoreDefaultShortcuts() }
            presentation.addVoice = { [weak self] id in self?.addCustomVoice(id) }
            presentation.copyVoice = { [weak self] id in self?.copyCustomVoiceID(id) }
            presentation.removeVoice = { [weak self] id in self?.removeCustomVoice(id) }
            presentation.testFallback = { [weak self] in self?.testOfflineVoice() }
            presentation.openKeyboardAccess = { [weak self] in self?.requestAccessibility() }
            presentation.restartApp = { [weak self] in self?.restartApplication() }
            #if canImport(Sparkle)
            presentation.checkForUpdates = { [weak self] in self?.checkForUpdates() }
            #endif
            presentation.openWelcome = { [weak self] in self?.showWelcome() }
            presentation.importSpeak11 = { [weak self] in self?.migrateFromSpeak11() }
            presentation.openProviderFolder = { [weak self] in self?.openProviderFolder() }
            presentation.openProviderKit = { [weak self] in self?.openProviderKit() }
            presentation.writeProviderPrompt = { [weak self] in self?.copyProviderPrompt() ?? false }
            presentation.toggleLogin = { [weak self] in
                self?.toggleOpenAtLogin()
                self?.refreshSettingsPresentation()
            }
            settingsPresentation = presentation
            let hosting = NSHostingView(rootView: JustAloudSettingsView(presentation: presentation))
            // The window owns sizing; the Form scrolls instead of extending beyond its bounds.
            hosting.sizingOptions = []
            hosting.autoresizingMask = [.width, .height]
            window.contentView = hosting
        }
        refreshSettingsPresentation()
        renderCreditsStatus()
    }

    private func setShortcutPressCount(_ count: ShortcutPressCount) {
        guard !playbackShortcut.usesRightShift || count != .hold else { return }
        resetShortcutGestures()
        if playbackShortcut.usesRightShift {
            rightShiftPressCount = count
            welcomeDefaults.set(count.rawValue, forKey: "rightShiftStartPressCount")
        } else {
            recordedShortcutPressCount = count
            welcomeDefaults.set(count.rawValue, forKey: "recordedShortcutPressCount")
        }
        refreshSettingsPresentation()
    }

    private func restoreDefaultShortcuts() {
        rightShiftPressCount = .double
        recordedShortcutPressCount = .single
        welcomeDefaults.removeObject(forKey: "rightShiftStartPressCount")
        welcomeDefaults.removeObject(forKey: "recordedShortcutPressCount")
        setPlaybackShortcut(.standard)
    }

    fileprivate func resetShortcutGestures() {
        if let action = rightShiftTap.reset() { handleRightShift(action) }
        if let action = recordedShortcutHold.reset() { handleRightShift(action) }
        recordedDoublePress.reset()
        scheduleRightShiftHold()
    }

    private func setPlaybackShortcut(_ shortcut: PlaybackShortcut) {
        resetShortcutGestures()
        playbackShortcut = shortcut
        if shortcut == .standard {
            welcomeDefaults.removeObject(forKey: PlaybackShortcut.defaultsKey)
        } else if let data = try? JSONEncoder().encode(shortcut) {
            welcomeDefaults.set(data, forKey: PlaybackShortcut.defaultsKey)
        }
        refreshSettingsPresentation()
    }

    private func recordPlaybackShortcut() {
        guard let window = settingsWindow else { return }
        let alert = NSAlert()
        alert.messageText = "Record a keyboard shortcut"
        alert.informativeText = "Press a key or key combination. A single key will be reserved for Just Aloud system-wide. Press Escape to cancel."
        alert.addButton(withTitle: "Save").isEnabled = false
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1B}"
        var selection: PlaybackShortcut?
        resetShortcutGestures()
        recordingShortcut = true
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === alert.window else { return event }
            if event.keyCode == 53 { return event }
            if event.keyCode == 36 && event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
               selection != nil { return event }
            guard let shortcut = PlaybackShortcut(event: event) else { return nil }
            selection = shortcut
            alert.informativeText = "Recorded \(shortcut.label). Select Save to use this shortcut."
            alert.buttons.first?.isEnabled = true
            return nil
        }
        alert.beginSheetModal(for: window) { [weak self] result in
            if let monitor { NSEvent.removeMonitor(monitor) }
            guard let self else { return }
            self.recordingShortcut = false
            if result == .alertFirstButtonReturn, let selection { self.setPlaybackShortcut(selection) }
        }
    }

    private func applySettingsSelection(_ name: String, value: String) {
        let selection = NSMenuItem()
        selection.representedObject = value
        switch name {
        case "engine": pickBackend(selection)
        case "model": pickModel(selection)
        case "provider":
            guard config.ttsBackend == "custom", installedProviders().contains(where: { $0.id == value }) else { return }
            config.customProviderID = value
            config.save()
            scheduleRespeak()
        case "localVoice":
            guard kokoroVoices.contains(where: { $0.id == value }) else { return }
            pickLocalVoice(selection)
        case "language":
            guard ["auto", "en", "de"].contains(value), value != "de" || config.ttsBackend != "local" else { return }
            config.speechLanguage = value
            if value != "auto", config.modelId == "eleven_multilingual_v2" {
                config.modelId = "eleven_flash_v2_5"
            }
            config.save()
            scheduleRespeak()
        case "fallback":
            guard ["macos", "kokoro", "none"].contains(value), value != "kokoro" || isLocalInstalled else { return }
            config.fallbackEngine = value
            config.save()
            updateTTSDaemon()
        case "voice":
            guard settingsPresentation?.values.voices.contains(where: { $0.id == value }) == true else { return }
            if config.ttsBackend == "local" { pickLocalVoice(selection) }
            else { selectCloudVoice(value) }
        case "speed":
            if config.ttsBackend == "local" { pickLocalSpeed(selection) }
            else if config.ttsBackend == "custom", let speed = Double(value) {
                config.customSpeed = min(max(speed, 0.5), 3)
                config.save()
                scheduleRespeak()
            }
            else if config.ttsBackend == "macos", let speed = Double(value) {
                config.macOSSpeed = min(max(speed, 0.5), 2)
                config.save()
                scheduleRespeak()
            }
            else if let speed = Double(value) { setEffectiveSpeed(speed); rebuildMenu() }
        case "stability": pickStability(selection)
        case "similarity": pickSimilarity(selection)
        case "pause":
            if let pause = Double(value) { setSentencePause(Int(pause)); rebuildMenu() }
        default: return
        }
        // Also restore the real value after a cancelled engine setup dialog.
        refreshSettingsPresentation()
    }

    private func buildCreditsStatusItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Credits", action: nil, keyEquivalent: "")
        item.tag = 999
        item.isEnabled = false
        let detailHeight = PlaybackMenuLayout.usageDetailHeight
        let view = NSView(frame: NSRect(x: 0, y: 0, width: PlaybackMenuLayout.width,
                                       height: PlaybackMenuLayout.controlHeight + detailHeight))
        let contentWidth = PlaybackMenuLayout.width - 2 * PlaybackMenuLayout.contentInset

        let heading = NSTextField(labelWithString: "ElevenLabs usage")
        heading.font = PlaybackMenuLayout.titleFont
        heading.frame = PlaybackMenuLayout.titleFrame.offsetBy(dx: 0, dy: detailHeight)
        view.addSubview(heading)

        let percentage = NSTextField(labelWithString: "")
        percentage.font = PlaybackMenuLayout.valueFont
        percentage.alignment = .right
        percentage.frame = PlaybackMenuLayout.valueTextFrame.offsetBy(dx: 0, dy: detailHeight)
        percentage.setAccessibilityElement(false)
        view.addSubview(percentage)

        let track = PlaybackMenuLayout.trackFrame.offsetBy(dx: 0, dy: detailHeight)
        let meter = MenuUsageMeter(frame: NSRect(x: track.minX, y: track.midY - 3,
                                                width: track.width, height: 6))
        meter.setAccessibilityElement(false)
        view.addSubview(meter)
        creditsScaleLabels = addPlaybackScaleLabels(to: view, low: "0%", high: "100%", offset: detailHeight)
        creditsScaleLabels.forEach { $0.setAccessibilityElement(false) }

        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: PlaybackMenuLayout.contentInset, y: 8, width: contentWidth, height: 16)
        label.font = PlaybackMenuLayout.scaleFont
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.autoresizingMask = [.width]
        view.addSubview(label)
        item.view = view
        creditsMenuItem = item
        creditsStatusLabel = label
        creditsMeter = meter
        creditsPercentage = percentage
        renderCreditsStatus()
        return item
    }

    // MARK: Menu builders

    private func buildVoiceItems() -> [NSMenuItem] {
        cloudVoiceIndicators.removeAll()
        cloudVoiceNameLabels.removeAll()
        cloudVoiceSelectionButtons.removeAll()
        var items = knownVoices.map { voice in
            defaultVoiceItem(id: voice.id, name: voice.name, on: voice.id == config.voiceId)
        }
        items.append(contentsOf: config.customVoiceIds.map { id in
            customVoiceItem(id: id, name: config.customVoiceNames[id], on: id == config.voiceId)
        })
        return items
    }

    private func defaultVoiceItem(id: String, name: String, on: Bool) -> NSMenuItem {
        let menuItem = NSMenuItem()
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 344, height: 28))

        let indicator = NSImageView(frame: NSRect(x: 16, y: 7, width: 14, height: 14))
        indicator.image = voiceRadioImage(active: on)
        indicator.imageScaling = .scaleProportionallyDown
        row.addSubview(indicator)
        cloudVoiceIndicators[id] = indicator

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.frame = NSRect(x: 38, y: 5, width: 286, height: 18)
        nameLabel.font = NSFont.menuFont(ofSize: 13)
        nameLabel.textColor = on ? .systemBlue : .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        row.addSubview(nameLabel)
        cloudVoiceNameLabels[id] = nameLabel

        let selectButton = VoiceActionButton(frame: NSRect(x: 10, y: 0, width: 324, height: 28))
        selectButton.voiceId = id
        selectButton.target = self
        selectButton.action = #selector(pickCloudVoice(_:))
        selectButton.isBordered = false
        selectButton.title = ""
        selectButton.toolTip = "Use \(name)"
        selectButton.setAccessibilityLabel("\(on ? "Active" : "Inactive") voice \(name)")
        row.addSubview(selectButton)
        cloudVoiceSelectionButtons.append(selectButton)

        menuItem.view = row
        return menuItem
    }

    private func customVoiceItem(id: String, name: String?, on: Bool) -> NSMenuItem {
        let menuItem = NSMenuItem()
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 344, height: 28))

        let displayName: String
        if let name, !name.isEmpty {
            displayName = name
        } else if voiceNameFetchesInFlight.contains(id) {
            displayName = "Fetching voice name…"
        } else {
            displayName = "Voice name unavailable"
        }
        let indicator = NSImageView(frame: NSRect(x: 16, y: 7, width: 14, height: 14))
        indicator.image = voiceRadioImage(active: on)
        indicator.imageScaling = .scaleProportionallyDown
        row.addSubview(indicator)
        cloudVoiceIndicators[id] = indicator

        let nameLabel = NSTextField(labelWithString: displayName)
        nameLabel.frame = NSRect(x: 38, y: 5, width: 238, height: 18)
        nameLabel.font = NSFont.menuFont(ofSize: 13)
        nameLabel.textColor = on ? .systemBlue : .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.toolTip = displayName
        row.addSubview(nameLabel)
        cloudVoiceNameLabels[id] = nameLabel

        let selectButton = VoiceActionButton(frame: NSRect(x: 10, y: 0, width: 266, height: 28))
        selectButton.voiceId = id
        selectButton.target = self
        selectButton.action = #selector(pickCloudVoice(_:))
        selectButton.isBordered = false
        selectButton.title = ""
        selectButton.toolTip = "Use \(displayName)"
        selectButton.setAccessibilityLabel(
            "\(on ? "Active" : "Inactive") voice \(displayName), ID \(id)")
        row.addSubview(selectButton)
        cloudVoiceSelectionButtons.append(selectButton)

        let copyButton = VoiceActionButton(frame: NSRect(x: 280, y: 2, width: 24, height: 24))
        copyButton.voiceId = id
        copyButton.target = self
        copyButton.action = #selector(copyVoiceFromMenu(_:))
        copyButton.isBordered = false
        copyButton.contentTintColor = .secondaryLabelColor
        copyButton.title = ""
        copyButton.image = NSImage(
            systemSymbolName: "doc.on.doc",
            accessibilityDescription: "Copy voice ID")
        copyButton.imagePosition = .imageOnly
        copyButton.toolTip = "Copy ID for \(displayName)"
        copyButton.setAccessibilityLabel("Copy ID for \(displayName)")
        row.addSubview(copyButton)

        let removeButton = VoiceActionButton(frame: NSRect(x: 308, y: 2, width: 20, height: 24))
        removeButton.voiceId = id
        removeButton.target = self
        removeButton.action = #selector(removeVoiceFromMenu(_:))
        removeButton.isBordered = false
        removeButton.image = NSImage(
            systemSymbolName: "xmark.circle.fill",
            accessibilityDescription: "Remove custom voice")
        removeButton.imagePosition = .imageOnly
        removeButton.contentTintColor = .tertiaryLabelColor
        removeButton.toolTip = "Remove \(displayName)"
        removeButton.setAccessibilityLabel("Remove voice \(displayName)")
        row.addSubview(removeButton)

        menuItem.view = row
        return menuItem
    }

    private func buildLocalVoiceItems() -> [NSMenuItem] {
        kokoroVoices.map { v in
            let item = NSMenuItem(title: v.name, action: #selector(pickLocalVoice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = v.id
            item.state = v.id == config.localVoice ? .on : .off
            if item.state == .on {
                item.attributedTitle = NSAttributedString(
                    string: v.name, attributes: [.foregroundColor: NSColor.systemBlue])
            }
            return item
        }
    }

    private func voiceRadioImage(active: Bool) -> NSImage? {
        let size = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        let color = NSImage.SymbolConfiguration(
            paletteColors: active ? [.black, .systemBlue] : [.secondaryLabelColor])
        let image = NSImage(
            systemSymbolName: active ? "checkmark.circle.fill" : "circle",
            accessibilityDescription: active ? "Active" : "Inactive")?
            .withSymbolConfiguration(size.applying(color))
        image?.isTemplate = false
        return image
    }

    private func buildElSpeedSliderItem() -> NSMenuItem {
        let menuItem = NSMenuItem()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: PlaybackMenuLayout.width,
                                       height: PlaybackMenuLayout.controlHeight))
        let effectiveSpeed = min(max(config.speed * config.playbackSpeed,
                                     minEffectiveSpeed), maxEffectiveSpeed)

        let valueLabel = NSTextField(labelWithString:
            "Speed  \(String(format: "%.2f", effectiveSpeed))×")
        valueLabel.frame = PlaybackMenuLayout.titleFrame
        valueLabel.font = PlaybackMenuLayout.titleFont
        valueLabel.tag = 4101
        view.addSubview(valueLabel)

        let reset = NSButton(title: "Reset", target: self, action: #selector(resetSpeed(_:)))
        reset.frame = PlaybackMenuLayout.valueFrame
        reset.autoresizingMask = [.minXMargin]
        reset.bezelStyle = .recessed
        reset.isBordered = false
        reset.contentTintColor = .labelColor
        reset.font = PlaybackMenuLayout.valueFont
        reset.alignment = .right
        view.addSubview(reset)

        let slider = MenuPlaybackSlider(value: effectiveSpeed,
                              minValue: minEffectiveSpeed,
                              maxValue: maxEffectiveSpeed,
                              target: self,
                              action: #selector(speedSliderChanged(_:)))
        slider.frame = PlaybackMenuLayout.trackFrame
        slider.autoresizingMask = [.width]
        slider.isContinuous = true
        slider.altIncrementValue = speedStep
        slider.setAccessibilityLabel("Just Aloud playback speed")
        slider.setAccessibilityValueDescription(String(format: "%.2f times", effectiveSpeed))
        view.addSubview(slider)

        addPlaybackScaleLabels(to: view, low: "0.7×", high: "3×")

        menuItem.view = view
        return menuItem
    }

    private func buildSentencePauseSliderItem() -> NSMenuItem {
        let menuItem = NSMenuItem()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: PlaybackMenuLayout.width,
                                       height: PlaybackMenuLayout.controlHeight))
        let value = min(max(config.sentencePause, 0), sentencePauseMaximum)

        let title = NSTextField(labelWithString: "Sentence Pause")
        title.frame = PlaybackMenuLayout.titleFrame
        title.font = PlaybackMenuLayout.titleFont
        view.addSubview(title)

        let valueButton = NSButton(title: "\(value) ms", target: self,
                                   action: #selector(editSentencePause))
        valueButton.frame = PlaybackMenuLayout.valueFrame
        valueButton.autoresizingMask = [.minXMargin]
        valueButton.bezelStyle = .recessed
        valueButton.isBordered = false
        valueButton.contentTintColor = .labelColor
        valueButton.font = PlaybackMenuLayout.valueFont
        valueButton.alignment = .right
        valueButton.tag = 4201
        valueButton.toolTip = "Enter an exact sentence pause in milliseconds"
        valueButton.setAccessibilityLabel("Enter exact sentence pause")
        valueButton.setAccessibilityValueDescription("\(value) milliseconds")
        view.addSubview(valueButton)

        let slider = MenuPlaybackSlider(value: Double(value), minValue: 0, maxValue: Double(sentencePauseMaximum),
                              target: self, action: #selector(sentencePauseSliderChanged(_:)))
        slider.frame = PlaybackMenuLayout.trackFrame
        slider.autoresizingMask = [.width]
        slider.isContinuous = true
        slider.altIncrementValue = sentencePauseSliderStep
        slider.setAccessibilityLabel("Sentence pause")
        slider.setAccessibilityValueDescription("\(value) milliseconds")
        view.addSubview(slider)

        addPlaybackScaleLabels(to: view, low: "0 s", high: "1 s")
        menuItem.view = view
        return menuItem
    }

    @discardableResult
    private func addPlaybackScaleLabels(to view: NSView, low: String, high: String,
                                        offset: CGFloat = 0) -> [NSTextField] {
        return [(low, 9.0, 34.0), (high, 242.0, 30.0)].map { (text, x, width) in
            let endpoint = NSTextField(labelWithString: text)
            endpoint.frame = NSRect(x: x, y: 14 + offset, width: width, height: 16)
            if x > 100 { endpoint.autoresizingMask = [.minXMargin] }
            endpoint.font = PlaybackMenuLayout.scaleFont
            endpoint.textColor = .secondaryLabelColor
            view.addSubview(endpoint)
            return endpoint
        }
    }

    #if TESTING
    func testCreditUsage() {
        precondition(ProcessInfo.processInfo.environment["JUST_ALOUD_CONFIG_DIR"] != nil)
        precondition(ProcessInfo.processInfo.environment["JUST_ALOUD_TEST_RUNTIME_DIR"] != nil)
        var checks = 0
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message); checks += 1
        }
        func waitFor(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            check(condition(), "asynchronous credit request completed")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CreditUsageStubProtocol.self]
        creditsSession = URLSession(configuration: configuration)
        let menu = buildPlaybackMenu()
        check(menu.indexOfItem(withTag: 999) + 2 == menu.indexOfItem(withTag: 1_000), "status above the playback footer")
        check(creditsStatusLabel?.stringValue == "Credits unavailable", "empty status persists")
        check(creditsScaleLabels.allSatisfy(\.isHidden), "unavailable usage hides the percentage scale")
        fetchCredits()
        check(CreditUsageStubProtocol.recordedRequests.isEmpty, "missing key never sends requests")
        testCreditsAPIKey = "unit-test-credential"
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        fetchCredits()
        check(CreditUsageStubProtocol.recordedRequests.count == 1, "overlapping opens coalesce")
        check(creditsStatusLabel?.stringValue == "Checking credits…", "first refresh has a loading state")
        CreditUsageStubProtocol.finish(json: #"{"character_count":12450,"character_limit":30000,"next_character_count_reset_unix":1800000000}"#)
        waitFor { creditsTask == nil }
        check(creditsStatusLabel?.stringValue == "17,550 Credits Left", "exact remaining credits")
        check(creditsMeter?.fractionUsed == 0.415 && creditsMeter?.isHidden == false, "meter fills with credits used")
        check(creditsPercentage?.stringValue == "59% left", "readable remaining percentage")
        let creditsView = creditsMenuItem!.view!
        let creditsHeading = creditsView.subviews.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "ElevenLabs usage" }!
        let sliders = menu.items.compactMap { $0.view }
            .flatMap { $0.subviews.compactMap { $0 as? MenuPlaybackSlider } }
        let pauseRow = menu.items[menu.indexOfItem(withTag: 999) - 1].view!
        let pauseHeading = pauseRow.subviews.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "Sentence Pause" }!
        let pauseValue = pauseRow.subviews.compactMap { $0 as? NSButton }.first!
        let detailHeight = PlaybackMenuLayout.usageDetailHeight
        check(sliders.count == 2 && sliders.allSatisfy {
            $0.frame.minX == creditsMeter!.frame.minX && $0.frame.width == creditsMeter!.frame.width &&
            $0.frame.midY + detailHeight == creditsMeter!.frame.midY
        }, "usage meter shares both playback slider track guides and row rhythm")
        check(creditsView.frame.height == pauseRow.frame.height + detailHeight &&
              creditsView.frame.maxY - creditsHeading.frame.maxY >= 8 &&
              creditsStatusLabel!.frame.minY >= 8, "usage section has balanced outer padding")
        check(creditsHeading.frame.minY - creditsMeter!.frame.maxY >= 8 &&
              creditsMeter!.frame.minY - creditsStatusLabel!.frame.maxY >= 8,
              "usage heading, meter and remaining balance have consistent vertical gaps")
        check(creditsHeading.font == pauseHeading.font &&
              creditsHeading.frame == pauseHeading.frame.offsetBy(dx: 0, dy: detailHeight),
              "usage heading shares the selector title typography and geometry")
        let speedRow = menu.items[menu.indexOfItem(withTag: 999) - 2].view!
        let reset = speedRow.subviews.compactMap { $0 as? NSButton }.first!
        check(creditsPercentage!.font == pauseValue.font && reset.font == pauseValue.font &&
              creditsPercentage!.alignment == .right && pauseValue.alignment == .right && reset.alignment == .right &&
              reset.frame == pauseValue.frame &&
              creditsPercentage!.frame.maxX == PlaybackMenuLayout.width - PlaybackMenuLayout.contentInset &&
              creditsPercentage!.frame == PlaybackMenuLayout.valueTextFrame.offsetBy(dx: 0, dy: detailHeight),
              "right-hand values share type, trailing alignment and vertical position")
        check(creditsScaleLabels.map(\.stringValue) == ["0%", "100%"] &&
              creditsScaleLabels.allSatisfy { !$0.isHidden && $0.font == PlaybackMenuLayout.scaleFont },
              "usage scale uses the controls' endpoint treatment")
        check(creditsHeading.frame.minX == creditsStatusLabel!.frame.minX &&
              creditsStatusLabel!.font == PlaybackMenuLayout.scaleFont,
              "remaining allowance is aligned secondary control text")
        settingsPresentation = SettingsPresentation()
        renderCreditsStatus()
        check(settingsPresentation?.creditUsage.used == 12450 &&
              settingsPresentation?.creditUsage.remaining == 17550 &&
              settingsPresentation?.creditUsage.limit == 30000, "expanded Settings receives the same live balance")
        check(settingsPresentation?.creditUsage.nextReset == Date(timeIntervalSince1970: 1800000000),
              "expanded Settings shows the provider reset date")
        check(CreditUsageResponse.fractionRemaining(used: 0, limit: 100) == 1 &&
              CreditUsageResponse.fractionRemaining(used: 100, limit: 100) == 0 &&
              CreditUsageResponse.fractionRemaining(used: 125, limit: 100) == 0, "remaining usage decreases to zero without underflow")
        check(CreditUsageResponse.fractionUsed(used: 0, limit: 100) == 0 &&
              CreditUsageResponse.fractionUsed(used: 100, limit: 100) == 1 &&
              CreditUsageResponse.fractionUsed(used: 125, limit: 100) == 1,
              "usage progress fills toward the limit without overflow")
        check(CreditUsageResponse.remainingSummary(used: 0, limit: 100) == "100% left" &&
              CreditUsageResponse.remainingSummary(used: 100, limit: 100) == "0% left" &&
              CreditUsageResponse.remainingSummary(used: 125, limit: 100) == "Over limit",
              "remaining percentage clearly handles empty and over-limit accounts")
        check(!creditsRefreshFailed, "success clears stale state")
        let cachedAt = cachedCredits!.fetchedAt
        fetchCredits()
        check(creditsStatusLabel?.stringValue == "17,550 Credits Left", "cache shown synchronously")
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        check(CreditUsageStubProtocol.recordedRequests.count == 2, "fresh cache still refreshes on next open")
        CreditUsageStubProtocol.finish(status: 503)
        waitFor { creditsTask == nil }
        check(creditsStatusLabel?.stringValue == "17,550 Credits Left", "failed refresh keeps a clean balance caption")
        check(creditsStatusLabel?.toolTip?.contains("Last known") == true &&
              creditsStatusLabel?.accessibilityLabel()?.contains("Last known") == true &&
              settingsPresentation?.creditUsage.stale == true, "freshness remains available in details")
        check(cachedCredits?.fetchedAt == cachedAt, "failure preserves last successful timestamp")
        for json in ["broken", #"{"character_count":-1,"character_limit":100}"#,
                     #"{"character_count":true,"character_limit":100}"#,
                     #"{"character_count":1,"character_limit":-10}"#,
                     #"{"character_limit":100}"#] {
            fetchCredits()
            waitFor { CreditUsageStubProtocol.pendingCount == 1 }
            CreditUsageStubProtocol.finish(json: json)
            waitFor { creditsTask == nil }
            check(cachedCredits?.used == 12450 && creditsRefreshFailed, "invalid payload preserves cache")
        }
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        CreditUsageStubProtocol.finish(error: URLError(.timedOut))
        waitFor { creditsTask == nil }
        check(cachedCredits?.used == 12450 && creditsRefreshFailed, "timeout retains stale cache")
        for (json, expected) in [
            (#"{"character_count":0,"character_limit":0}"#, "0 Credits Left"),
            (#"{"character_count":50}"#, "Allowance unavailable"),
            (#"{"character_count":50,"character_limit":null}"#, "Allowance unavailable"),
            (#"{"character_count":125,"character_limit":100}"#, "0 Credits Left"),
            (#"{"character_count":1,"character_limit":3}"#, "2 Credits Left")
        ] {
            fetchCredits()
            waitFor { CreditUsageStubProtocol.pendingCount == 1 }
            CreditUsageStubProtocol.finish(json: json)
            waitFor { creditsTask == nil }
            check(creditsStatusLabel?.stringValue == expected, "allowance and rounding edge case")
            check(!creditsRefreshFailed, "recovery clears stale state")
        }
        cachedCredits = (used: 12450, limit: 30000, fetchedAt: Date().addingTimeInterval(-61))
        renderCreditsStatus()
        check(!creditsStatusLabel!.stringValue.contains("Last known") &&
              creditsStatusLabel!.toolTip?.contains("Last known") == true, "aged cache is identified in details")
        let countBeforeGeneration = CreditUsageStubProtocol.recordedRequests.count
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        let completed = URL(fileURLWithPath: playbackRuntimeDir).appendingPathComponent("completed-fixture")
        observeCompletedRecordingForCredits(completed)
        observeCompletedRecordingForCredits(completed)
        check(creditsRefreshPending, "completion queues a post-generation refresh")
        CreditUsageStubProtocol.finish(json: #"{"character_count":20,"character_limit":100}"#)
        waitFor { CreditUsageStubProtocol.recordedRequests.count == countBeforeGeneration + 2 && CreditUsageStubProtocol.pendingCount == 1 }
        CreditUsageStubProtocol.finish(json: #"{"character_count":30,"character_limit":100}"#)
        waitFor { creditsTask == nil }
        check(cachedCredits?.used == 30, "post-generation balance wins")
        observeCompletedRecordingForCredits(completed)
        check(creditsTask == nil, "same completion never refetches")
        observeSpeechActivityForCredits(true)
        observeSpeechActivityForCredits(true) // Speech remains active while paused.
        check(creditsTask == nil, "pause or repeated activity never refreshes usage")
        observeSpeechActivityForCredits(false)
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        CreditUsageStubProtocol.finish(status: 429)
        waitFor { creditsTask == nil }
        check(cachedCredits?.used == 30 && creditsRefreshFailed, "partial generation and rate limiting retain balance")
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        resetCreditsForCredentialChange()
        waitFor { CreditUsageStubProtocol.pendingCount == 0 }
        check(cachedCredits == nil && creditsStatusLabel?.stringValue == "Credits unavailable", "credential change cancels old account balance")
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        CreditUsageStubProtocol.finish(status: 401)
        waitFor { creditsTask == nil }
        check(creditsStatusLabel?.stringValue == "Credit access denied", "permission failure is actionable")
        cachedCredits = (used: 80, limit: 100, fetchedAt: Date())
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        testCreditsAPIKey = nil
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 0 }
        check(cachedCredits == nil && creditsTask == nil,
              "missing credential cancels pending request and clears the account")
        testCreditsAPIKey = "different-test-credential"
        fetchCredits()
        waitFor { CreditUsageStubProtocol.pendingCount == 1 }
        check(cachedCredits == nil, "different account cannot display previous balance")
        CreditUsageStubProtocol.finish(json: #"{"character_count":10,"character_limit":100}"#)
        waitFor { creditsTask == nil }
        check(cachedCredits?.used == 10 && !creditsRefreshFailed, "new credential uses only new balance")
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                cachedCredits = (used: 999999999, limit: 999999999, fetchedAt: Date())
                creditsRefreshFailed = true
                renderCreditsStatus()
                let label = creditsStatusLabel!
                let measured = (label.stringValue as NSString).size(withAttributes: [.font: label.font!]).width
                check(measured <= label.frame.width, "compact balance and stale state fit on one line")
                check(creditsMenuItem?.view?.frame.width == 280, "credit status never widens the popover")
                check(creditsMenuItem?.title == "Credits", "native menu title cannot widen the popover")
                check(label.textColor == .secondaryLabelColor && label.font == PlaybackMenuLayout.scaleFont,
                      "remaining balance uses smaller secondary text")
                check(creditsMeter!.frame.minY - label.frame.maxY >= 6, "balance has space below the meter")
                check(!label.isEditable && !label.isSelectable, "read-only status")
                check(label.accessibilityLabel()?.contains("999,999,999") == true, "accessible exact balance")
                check(label.toolTip?.contains("999,999,999") == true, "hover reveals exact balance")
            }
        }
        check(!CreditUsageResponse.title(used: Int.max, limit: 1, stale: false).contains("inf"), "large balance avoids overflow")
        for (used, limit) in [(5_410_242, 33_098_807), (Int.max, 1), (1, Int.max), (Int.max, Int.max)] {
            for stale in [false, true] {
                cachedCredits = (used: used, limit: limit, fetchedAt: Date())
                creditsRefreshFailed = stale
                renderCreditsStatus()
                let label = creditsStatusLabel!
                check(label.frame.width == 244, "extreme balances do not widen the menu")
                check(label.accessibilityLabel()?.contains(CreditUsageResponse.title(used: used, limit: limit, stale: stale)) == true,
                      "compact visual balance retains exact accessible values")
                check(creditsMeter?.isHidden == false, "positive allowance has a visual meter")
            }
        }
        for request in CreditUsageStubProtocol.recordedRequests {
            check(request.httpMethod == "GET" && request.httpBody == nil && request.httpBodyStream == nil,
                  "usage request cannot synthesize speech")
            check(request.url?.absoluteString == "https://api.elevenlabs.io/v1/user/subscription", "only the usage endpoint requested")
            check(request.cachePolicy == .reloadIgnoringLocalCacheData, "background refresh bypasses HTTP cache")
        }
        check(!FileManager.default.fileExists(atPath: speechPIDPath), "usage checks did not launch speech")
        print("PASS: \(checks) credit usage, refresh, stale-state, generation, and read-only request checks")
        creditsSession.invalidateAndCancel()
    }

    func testMenuLayout() {
        precondition(ProcessInfo.processInfo.environment["JUST_ALOUD_CONFIG_DIR"] != nil)
        precondition(ProcessInfo.processInfo.environment["JUST_ALOUD_TEST_RUNTIME_DIR"] != nil)
        var checks = 0
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            checks += 1
        }
        installStandardEditMenu()
        check(NSApp.mainMenu?.items.map(\.title) == ["Just Aloud", "Edit"], "standard app and Edit menus")
        let appCommands = NSApp.mainMenu!.items[0].submenu!
        check(appCommands.items.contains { $0.title == "Show Playback Controls" }, "playback controls can be reopened")
        check(appCommands.items.contains { $0.keyEquivalent == "q" && $0.action == #selector(NSApplication.terminate(_:)) }, "standard clean Quit shortcut")
        for backend in ["elevenlabs", "local", "auto"] {
            config.ttsBackend = backend
            config.backendsInstalled = "both"
            config.modelId = "eleven_multilingual_v2"
            config.stability = 0.35
            config.similarityBoost = 0.65
            config.style = 0.25
            config.useSpeakerBoost = false
            config.save()
            let before = try! Data(contentsOf: URL(fileURLWithPath: configPath))
            cachedCredits = nil
            creditsFailureLabel = nil
            let menu = buildPlaybackMenu()
            let voice = menu.item(withTitle: "Voice")
            check(voice?.submenu != nil && voice?.view is VoiceSubmenuRow,
                  "Voice retains its native submenu with an adaptive indicator")
            let display = NSRect(x: 0, y: 0, width: 1440, height: 900)
            check(VoiceSubmenuRow.shouldOpenLeft(parent: NSRect(x: 1100, y: 500, width: 280, height: 26),
                                               submenuWidth: 344, display: display),
                  "Voice indicator points left when the submenu cannot fit on the right")
            check(!VoiceSubmenuRow.shouldOpenLeft(parent: NSRect(x: 100, y: 500, width: 280, height: 26),
                                                submenuWidth: 344, display: display),
                  "Voice indicator points right when the submenu fits")
            let settingsCommand = menu.item(withTitle: "Settings")!
            check(settingsCommand.submenu == nil && settingsCommand.action == #selector(showSettings), "Settings opens a window directly")
            check(settingsCommand.keyEquivalent == "," && settingsCommand.isHidden && settingsCommand.allowsKeyEquivalentWhenHidden,
                  "Settings shortcut works without a separate visible row")
            let footer = menu.item(withTag: 1_000)?.view
            let actions = footer?.subviews.compactMap { $0 as? NSButton }
            check(actions?.map(\.title) == ["Settings", "Quit"], "shared playback footer contains both actions")
            check(footer?.frame.height == 30, "playback footer stays compact in one row")
            footer?.layoutSubtreeIfNeeded()
            let settingsButton = actions!.first!
            let quitButton = actions!.last!
            check(abs(settingsButton.frame.minX - 14) <= 1 && abs(quitButton.frame.maxX - 266) <= 1,
                  "footer actions have matching outer insets")
            check(abs(settingsButton.frame.midY - quitButton.frame.midY) <= 1 &&
                  settingsButton.frame.maxY <= footer!.bounds.maxY &&
                  quitButton.frame.maxY <= footer!.bounds.maxY,
                  "footer actions are vertically balanced within the row")
            check(actions!.allSatisfy { !$0.isBordered && !$0.showsBorderOnlyWhileMouseInside },
                  "footer actions have no gray hover card")
            for button in actions!.compactMap({ $0 as? MenuFooterButton }) {
                button.setPointerInside(true)
                check(button.isPointerInside && button.contentTintColor == .labelColor,
                      "footer hover emphasizes only the label and icon")
                button.setPointerInside(false)
                check(!button.isPointerInside && button.contentTintColor == .secondaryLabelColor,
                      "footer rest uses subdued text and icons")
            }
            check(actions?.first?.image != nil && actions?.first?.action == #selector(showSettings), "gear opens Settings")
            check(actions?.last?.image != nil && actions?.last?.imagePosition == .imageTrailing &&
                  actions?.last?.action == #selector(quitFromPlaybackMenu), "Quit uses a trailing icon")
            check(menu.item(withTitle: "About Just Aloud") == nil, "About lives in General Settings")
            for title in ["Speech Engine", "Backend", "Model", "Stability", "Similarity", "API Key…", "Open at Login"] {
                check(menu.item(withTitle: title) == nil, "configuration not at root: \(title)")
            }
            check(menu.items.first?.view?.frame.size == NSSize(width: 280, height: 52), "media dimensions preserved")
            let mediaRow = menu.items.first!.view!
            mediaRow.layoutSubtreeIfNeeded()
            let mediaStack = mediaRow.subviews.compactMap { $0 as? NSStackView }.first!
            let mediaButtons = mediaStack.arrangedSubviews.compactMap { $0 as? NSButton }
            check(mediaButtons.map(\.action) == [#selector(stopPlayback), #selector(seekBackward),
                                               #selector(togglePlaybackPause), #selector(seekForward),
                                               #selector(downloadRecording)], "media player action order")
            let centers = mediaButtons.map { mediaRow.convert($0.bounds, from: $0).midX }
            check(abs(centers[2] - mediaRow.bounds.midX) <= 1, "play/pause is centered in the menu")
            check(abs(centers[0] + centers[4] - 2 * centers[2]) <= 1 &&
                  abs(centers[1] + centers[3] - 2 * centers[2]) <= 1,
                  "outer actions and seek controls are symmetric around play/pause")
            check(menu.items.compactMap(\.view).contains { $0.viewWithTag(4201) != nil }, "pause slider remains at root")
            check(menu.indexOfItem(withTag: 999) + 2 == menu.indexOfItem(withTag: 1_000), "credits above the playback footer")
            check(menu.item(withTag: 999)?.isHidden == false, "credit status always visible")
            let quitCommand = menu.item(withTitle: "Quit Just Aloud")
            check(quitCommand?.keyEquivalent == "q" && quitCommand?.isHidden == true
                    && quitCommand?.allowsKeyEquivalentWhenHidden == true, "Quit shortcut works without a separate visible row")
            check(before == (try! Data(contentsOf: URL(fileURLWithPath: configPath))), "building menu never changes preferences")
            if backend == "local" {
                fetchCredits()
                check(creditsStatusLabel?.stringValue == "API key needed", "no balance remains visible in local mode")
            } else {
                check(creditsStatusLabel?.stringValue == "Credits unavailable", "unknown credits retain stable placeholder")
                cachedCredits = (used: 25, limit: 100, fetchedAt: Date())
                creditsRefreshFailed = false
                renderCreditsStatus()
                check(menu.item(withTag: 999)?.title == "Credits", "main status does not change native menu width")
                check(creditsStatusLabel?.stringValue == "75 Credits Left", "visible status label updates")
                cachedCredits = (used: 40, limit: 100, fetchedAt: Date())
                let reopened = buildPlaybackMenu()
                check(reopened.item(withTag: 999)?.title == "Credits" && creditsStatusLabel?.stringValue == "60 Credits Left", "cached credits survive rebuild")
            }
        }
        let savedVoiceConfig = config
        let defaultID = knownVoices.first!.id
        let customID = "fixture-voice-id"
        config.voiceId = defaultID
        config.customVoiceIds = [customID]
        config.customVoiceNames = [customID: "Example Voice"]
        let voiceItems = buildVoiceItems()
        check(cloudVoiceNameLabels[defaultID]?.textColor == .systemBlue &&
              cloudVoiceNameLabels[customID]?.textColor == .labelColor,
              "selected voice title uses blue and other titles use the default color")
        config.voiceId = customID
        updateCloudVoiceSelectionIndicators()
        check(cloudVoiceNameLabels[defaultID]?.textColor == .labelColor &&
              cloudVoiceNameLabels[customID]?.textColor == .systemBlue,
              "changing voice immediately updates both titles and indicators")
        let copyButton = voiceItems.last!.view!.subviews.compactMap { $0 as? VoiceActionButton }
            .first { $0.action == #selector(copyVoiceFromMenu(_:)) }!
        let originalImage = copyButton.image
        let pasteboard = NSPasteboard.withUniqueName()
        testVoicePasteboard = pasteboard
        copyVoiceFromMenu(copyButton)
        check(pasteboard.string(forType: .string) == customID && copyButton.image === originalImage,
              "copying a voice ID preserves the copy icon")
        copyVoiceFromMenu(copyButton)
        check(pasteboard.string(forType: .string) == customID && copyButton.image === originalImage,
              "repeated copying preserves the copy control")
        testVoicePasteboard = nil
        pasteboard.releaseGlobally()
        config = savedVoiceConfig

        settingsWindow = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 590, height: 580),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        for backend in ["elevenlabs", "local"] {
            config.ttsBackend = backend
            config.modelId = "eleven_multilingual_v2"
            config.stability = 0.35
            config.similarityBoost = 0.65
            rebuildSettingsContent()
            let hosting = settingsWindow!.contentView!
            check(hosting is NSHostingView<JustAloudSettingsView>, "native SwiftUI settings form")
            check(settingsPresentation!.values.engine == backend, "current engine is represented")
            check(settingsPresentation!.values.stability == 0.35, "exact saved stability is represented")
            check(settingsPresentation!.values.similarity == 0.65, "exact saved similarity is represented")
            check(!settingsPresentation!.values.voices.isEmpty, "voice choices are available")
            let choice = settingsPresentation!.values.voices.first { $0.id != settingsPresentation!.values.voice }!
            settingsPresentation!.select("voice", choice.id)
            check(settingsPresentation!.values.voice == choice.id, "Settings selection updates the active voice")
            let saved = Config.load()
            check((backend == "local" ? saved.localVoice : saved.voiceId) == choice.id, "Settings voice survives reload")
            rebuildSettingsContent()
            check(settingsWindow!.contentView === hosting, "settings host remains stable across updates")
        }
        config.ttsBackend = "auto"
        config.modelId = "eleven_multilingual_v2"
        rebuildSettingsContent()
        settingsPresentation!.select("language", "de")
        check(settingsPresentation!.values.language == "de" && Config.load().speechLanguage == "de",
              "manual language is visible and persists for the speech helper")
        check(Config.load().modelId == "eleven_flash_v2_5", "manual language selects a compatible model")
        settingsPresentation!.select("fallback", "macos")
        check(Config.load().fallbackEngine == "macos", "offline engine persists for the speech helper")
        check(settingsPresentation!.addVoice("bad voice id") != nil, "invalid custom voice has an inline error")
        check(settingsPresentation!.addVoice("  Offline_Test-Voice  ") == nil &&
              Config.load().customVoiceIds.contains("Offline_Test-Voice"), "valid custom voice saves from Settings")
        check(settingsPresentation!.values.voice == "Offline_Test-Voice", "new custom voice is immediately selected")
        let provider = customProviderRoot.appendingPathComponent("fixture-speaker", isDirectory: true)
        try! FileManager.default.createDirectory(at: provider, withIntermediateDirectories: true)
        let launcher = provider.appendingPathComponent("synthesize")
        check(FileManager.default.createFile(atPath: launcher.path, contents: Data(), attributes: [.posixPermissions: 0o700]),
              "create a test-only provider executable")
        try! "Fixture Speaker".write(to: provider.appendingPathComponent("name.txt"), atomically: true, encoding: .utf8)
        refreshSettingsPresentation()
        check(settingsPresentation!.values.providers.first?.title == "Fixture Speaker", "owned provider is discovered in Settings")
        settingsPresentation!.select("engine", "custom")
        check(Config.load().ttsBackend == "custom" && Config.load().customProviderID == "fixture-speaker",
              "custom provider is used only after explicit selection")
        let settingsPanel = settingsWindow!
        let minimum = windowWillResize(settingsPanel, to: NSSize(width: 20, height: 20))
        let maximum = windowWillResize(settingsPanel, to: NSSize(width: 2000, height: 2000))
        check(minimum.width >= 580 && minimum.height >= 420, "settings cannot collapse to the title bar")
        check(maximum.width <= 680, "settings width remains bounded")
        if let screen = settingsPanel.screen ?? NSScreen.main {
            check(maximum.height == screen.visibleFrame.height, "settings can use the full visible height")
        }
        let bindingModel = SettingsPresentation()
        bindingModel.writeProviderPrompt = { true }
        bindingModel.copyProviderPrompt()
        check(bindingModel.providerPromptCopied, "successful copy displays immediate feedback")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2.1))
        check(!bindingModel.providerPromptCopied, "copy feedback expires automatically")
        bindingModel.writeProviderPrompt = { false }
        bindingModel.copyProviderPrompt()
        check(!bindingModel.providerPromptCopied, "failed copy leaves the prompt label unchanged")
        settingsPresentation!.writeProviderPrompt = { true }
        settingsPresentation!.copyProviderPrompt()
        settingsPanel.level = .floating
        windowWillClose(Notification(name: NSWindow.willCloseNotification, object: settingsPanel))
        check(!settingsPresentation!.providerPromptCopied, "closing Settings clears copy feedback")
        check(settingsPanel.level == .normal, "closing Settings resets window stacking")
        settingsPanel.level = .floating
        windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: settingsPanel))
        check(settingsPanel.level == .normal, "leaving Settings resets window stacking")
        var changedField = ""
        var changedValue = ""
        bindingModel.select = { changedField = $0; changedValue = $1 }
        bindingModel.binding(\.stability, action: "stability").wrappedValue = 0.43
        check(changedField == "stability" && changedValue == "0.43", "slider forwards exact value to app persistence")
        check(bindingModel.values.stability == 0.5, "unaccepted edits do not replace authoritative settings")
        let shortcut = PlaybackShortcut(keyCode: 105, modifierBits: CGEventFlags.maskControl.rawValue, label: "⌃F13")
        check(shortcut.matches(code: 105, flags: [.maskControl, .maskAlphaShift]), "shortcut ignores Caps Lock state")
        check(!shortcut.matches(code: 105, flags: .maskAlternate), "shortcut requires the recorded modifiers")
        let encodedShortcut = try! JSONEncoder().encode(shortcut)
        check((try! JSONDecoder().decode(PlaybackShortcut.self, from: encodedShortcut)) == shortcut, "shortcut round-trips")
        check(PlaybackShortcut.standard.matches(code: 44, flags: [.maskShift, .maskAlternate])
            && PlaybackShortcut.standard.usesRightShift, "legacy keyboard triggers remain the default")
        settingsWindow = nil
        settingsPresentation = nil
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: name)!
            appearance.performAsCurrentDrawingAppearance {
                for item in [buildElSpeedSliderItem(), buildSentencePauseSliderItem()] {
                    check(item.view?.frame.size == NSSize(width: 280, height: 66), "slider dimensions preserved")
                    let slider = item.view!.subviews.compactMap { $0 as? NSSlider }.first!
                    check(slider.isEnabled && slider.isContinuous, "native slider operable")
                    check(slider.cell is MenuPlaybackSliderCell, "menu slider draws the blue track with a native cell")
                    check(slider.accessibilityLabel()?.isEmpty == false, "slider accessibility label")
                    let action = item.view!.subviews.compactMap { $0 as? NSButton }.first!
                    check(action.isEnabled && action.contentTintColor == .labelColor, "adaptive readable action")
                }
            }
        }
        print("PASS: \(checks) menu layout checks")
    }

    func testSentencePauseSlider() {
        // This test must never touch the user's config or active audio queue.
        let env = ProcessInfo.processInfo.environment
        precondition(env["JUST_ALOUD_CONFIG_DIR"] != nil)
        precondition(env["JUST_ALOUD_TEST_RUNTIME_DIR"] != nil)
        let sandbox = URL(fileURLWithPath: env["JUST_ALOUD_TEST_RUNTIME_DIR"]!).resolvingSymlinksInPath().path
        precondition(URL(fileURLWithPath: playbackRuntimeDir).resolvingSymlinksInPath().path == sandbox)
        precondition(URL(fileURLWithPath: configDir).resolvingSymlinksInPath().path.hasPrefix(sandbox + "/"))
        precondition(!FileManager.default.fileExists(atPath: speechPIDPath))
        let menuItem = buildSentencePauseSliderItem()
        let view = menuItem.view!
        let slider = view.subviews.compactMap { $0 as? NSSlider }.first!
        let valueButton = view.viewWithTag(4201) as! NSButton
        var checks = 0
        func check(_ condition: Bool) { precondition(condition); checks += 1 }
        check(slider.minValue == 0 && slider.maxValue == 1_000)
        check(slider.isContinuous)
        check(valueButton.action == #selector(editSentencePause))
        for (raw, expected) in [(0.0, 0), (10.0, 10), (20.0, 20), (30.0, 30), (40.0, 40),
                                (49.0, 50), (250.0, 250), (400.0, 400), (990.0, 990), (1000.0, 1000), (5000.0, 1000)] {
            slider.doubleValue = raw
            check(slider.sendAction(slider.action, to: slider.target))
            check(config.sentencePause == expected)
            check(Config.load().sentencePause == expected)
            check(valueButton.title == "\(expected) ms")
            check(menuItem.view === view && slider.superview === view)
        }
        setSentencePause(333)
        check(Config.load().sentencePause == 333)
        let reopened = buildSentencePauseSliderItem().view!
        check(reopened.subviews.compactMap { $0 as? NSSlider }.first!.intValue == 333)
        // Exercise live delivery using this isolated queue, never the real one.
        speakLock.lock()
        isSpeakingFlag = true
        speakLock.unlock()
        setSentencePause(750)
        check((try? String(contentsOfFile: audioControlPath, encoding: .utf8)) == "sentence-pause:750\n")
        speakLock.lock()
        isSpeakingFlag = false
        speakLock.unlock()
        print("PASS: \(checks) sentence-pause slider checks")
    }
    #endif

    // MARK: Helpers

    // MARK: Backend setup helpers

    private var isAppleSilicon: Bool {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }.hasPrefix("arm64")
    }

    private var isLocalInstalled: Bool {
        config.backendsInstalled == "local" || config.backendsInstalled == "both"
    }

    private var installLocalPath: String {
        ((speakPath as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("just-aloud-install-local")
    }

    /// Show "Install Local TTS" dialog. Returns true if user clicked Install.
    private func offerLocalInstall(skipLabel: String = "Cancel") -> Bool {
        guard isAppleSilicon else {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Apple Silicon Required"
            a.informativeText = "Local TTS (Kokoro) requires an Apple Silicon Mac (M1 or later)."
            a.alertStyle = .warning
            a.addButton(withTitle: "OK")
            a.runModal()
            return false
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Install Local TTS"
        alert.informativeText = "This will install mlx-audio and download the Kokoro voice model (~350 MB)."
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: skipLabel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Run install-local.sh in background. On success, reload config, set
    /// desiredBackend (because install-local.sh forces TTS_BACKEND="local"),
    /// and rebuild the menu.
    private func runInstallLocal(desiredBackend: String, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/bash")
            task.arguments = [installLocalPath]
            task.standardOutput = FileHandle.nullDevice
            task.standardError  = FileHandle.nullDevice
            do { try task.run() } catch {
                DispatchQueue.main.async { completion(false) }
                return
            }
            task.waitUntilExit()
            let success = task.terminationStatus == 0
            DispatchQueue.main.async { [self] in
                if success {
                    config = Config.load()
                    config.ttsBackend = desiredBackend
                    config.save()
                    rebuildMenu()
                }
                completion(success)
            }
        }
    }

    private func showInstallResult(success: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        if success {
            a.messageText = "Local TTS Installed"
            a.informativeText = "mlx-audio and the Kokoro model are ready."
        } else {
            a.messageText = "Installation Failed"
            a.informativeText = "Could not install local TTS.\n\nAn internet connection is required for the first install.\nPlease check your connection and try again."
            a.alertStyle = .warning
        }
        a.addButton(withTitle: "OK")
        a.runModal()
    }

    // MARK: Actions

    @objc private func pickBackend(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }

        if id == "elevenlabs" {
            // ElevenLabs requires an API key
            if readAPIKey() == nil {
                if !showAPIKeyDialog(forBackendSwitch: true) { return }
            }
        } else if id == "local" {
            // The supported Kokoro voice pack is English.
            if config.speechLanguage == "de" { config.speechLanguage = "auto" }
            // Local requires mlx-audio installed
            if !isLocalInstalled {
                if !offerLocalInstall(skipLabel: "Cancel") { return }
                // User accepted — install in background, switch now
                config.ttsBackend = id
                config.save()
                rebuildMenu()
                scheduleRespeak()
                runInstallLocal(desiredBackend: id) { [weak self] ok in
                    self?.showInstallResult(success: ok)
                    self?.updateTTSDaemon()
                }
                return
            }
        } else if id == "auto" {
            // The built-in macOS fallback works without a key or model setup.
            let hasKey = readAPIKey() != nil
            if !hasKey && config.fallbackEngine == "none" {
                config.fallbackEngine = "macos"
            }
        } else if id == "custom" {
            let providers = installedProviders()
            guard let provider = providers.first(where: { $0.id == config.customProviderID }) ?? providers.first else { return }
            config.customProviderID = provider.id
        } else if id != "macos" {
            return
        }

        config.ttsBackend = id
        config.save()
        rebuildMenu()
        scheduleRespeak()
        updateTTSDaemon()
    }

    private func testOfflineVoice() {
        guard !isSpeechActive else {
            let alert = NSAlert()
            alert.messageText = "Playback is active"
            alert.informativeText = "Finish the current playback before testing the offline voice."
            if let settingsWindow { alert.beginSheetModal(for: settingsWindow) }
            return
        }
        let engine = config.fallbackEngine == "kokoro" ? "local" : "macos"
        let sample = config.speechLanguage == "de"
            ? "Just Aloud liest diesen Text offline vor."
            : "Just Aloud is reading this text offline."
        _ = runSpeak(withText: sample, engineOverride: engine)
    }

    private func selectCloudVoice(_ id: String) {
        guard !id.isEmpty, id != config.voiceId else { return }
        config.voiceId = id
        config.save()
        updateCloudVoiceSelectionIndicators()
        refreshSettingsPresentation()
        scheduleRespeak()
    }

    @objc private func pickCloudVoice(_ sender: VoiceActionButton) {
        selectCloudVoice(sender.voiceId)
    }

    @objc private func copyVoiceFromMenu(_ sender: VoiceActionButton) {
        copyCustomVoiceID(sender.voiceId)
    }

    @objc private func removeVoiceFromMenu(_ sender: VoiceActionButton) {
        statusItem?.menu?.cancelTracking()
        removeCustomVoice(sender.voiceId)
    }

    private func updateCloudVoiceSelectionIndicators() {
        for (id, indicator) in cloudVoiceIndicators {
            let active = id == config.voiceId
            indicator.image = voiceRadioImage(active: active)
            cloudVoiceNameLabels[id]?.textColor = active ? .systemBlue : .labelColor
        }
        for button in cloudVoiceSelectionButtons {
            let active = button.voiceId == config.voiceId
            let name = cloudVoiceNameLabels[button.voiceId]?.stringValue ?? ""
            let identifier = config.customVoiceIds.contains(button.voiceId) ? ", ID \(button.voiceId)" : ""
            button.setAccessibilityLabel(
                "\(active ? "Active" : "Inactive") voice \(name)\(identifier)")
        }
    }

    private func copyCustomVoiceID(_ id: String) {
        #if TESTING
        let pasteboard = testVoicePasteboard ?? .general
        #else
        let pasteboard = NSPasteboard.general
        #endif
        pasteboard.clearContents()
        pasteboard.setString(id, forType: .string)
    }

    @objc private func pickLocalVoice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        config.localVoice = id
        config.save()
        rebuildMenu()
        scheduleRespeak()
    }

    // Resolve the invoking display before activation can switch Spaces or screens.
    private func runCurrentSpaceAlert(_ alert: NSAlert, on screen: NSScreen?, activateApp: Bool = true) -> NSApplication.ModalResponse {
        alert.layout()
        let window = alert.window
        if !activateApp {
            // A key panel can edit text without activating windows on another Space.
            window.styleMask.insert(.nonactivatingPanel)
            if let panel = window as? NSPanel {
                panel.hidesOnDeactivate = false
                panel.becomesKeyOnlyIfNeeded = false
            }
        }
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .canJoinAllApplications]
        window.isRestorable = false
        if let visible = screen?.visibleFrame {
            var frame = window.frame
            frame.origin = NSPoint(x: visible.midX - frame.width / 2,
                                   y: visible.midY - frame.height / 2)
            window.setFrame(frame, display: false)
        }
        // Place the panel on the current Space before activating the menu-bar app.
        window.makeKeyAndOrderFront(nil)
        if activateApp { NSApp.activate(ignoringOtherApps: true) }
        return alert.runModal()
    }

    private func addCustomVoice(_ input: String) -> String? {
        let id = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard !id.isEmpty, id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return "Enter an ElevenLabs voice ID using letters, numbers, hyphens, or underscores."
        }
        if !knownVoices.contains(where: { $0.id == id }), !config.customVoiceIds.contains(id) {
            config.customVoiceIds.append(id)
        }
        config.voiceId = id
        config.save()
        voiceNameFetchFailures.remove(id)
        refreshVoiceNames()
        rebuildMenu()
        scheduleRespeak()
        return nil
    }

    private func removeCustomVoice(_ id: String) {
        guard config.customVoiceIds.contains(id) else { return }
        let wasActive = config.voiceId == id
        config.customVoiceIds.removeAll { $0 == id }
        config.customVoiceNames.removeValue(forKey: id)
        voiceNameFetchFailures.remove(id)
        if wasActive { config.voiceId = knownVoices.first?.id ?? "" }
        config.save()
        rebuildMenu()
        if wasActive && !config.voiceId.isEmpty { scheduleRespeak() }
    }

    @objc private func pickModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, knownModels.contains(where: { $0.id == id }),
              id != "eleven_multilingual_v2" || config.speechLanguage == "auto" else { return }
        config.modelId = id
        config.save()
        rebuildMenu()
        scheduleRespeak()
    }

    private func setEffectiveSpeed(_ rawValue: Double) {
        let bounded = min(max(rawValue, minEffectiveSpeed), maxEffectiveSpeed)
        let value = (bounded / speedStep).rounded() * speedStep
        config.speed = min(value, 1.2)
        config.playbackSpeed = value / config.speed
        config.save()
        refreshSettingsPresentation()
    }

    @objc private func speedSliderChanged(_ sender: NSSlider) {
        setEffectiveSpeed(sender.doubleValue)
        let effectiveSpeed = config.speed * config.playbackSpeed
        sender.doubleValue = effectiveSpeed
        sender.setAccessibilityValueDescription(String(format: "%.2f times", effectiveSpeed))
        if let label = sender.superview?.viewWithTag(4101) as? NSTextField {
            label.stringValue = "Speed  \(String(format: "%.2f", effectiveSpeed))×"
        }
    }

    @objc private func resetSpeed(_ sender: NSButton) {
        setEffectiveSpeed(1.0)
        guard let view = sender.superview,
              let slider = view.subviews.compactMap({ $0 as? NSSlider }).first else { return }
        slider.doubleValue = 1.0
        slider.setAccessibilityValueDescription("1.00 times")
        if let label = view.viewWithTag(4101) as? NSTextField {
            label.stringValue = "Speed  1.00×"
        }
    }

    @objc private func pickLocalSpeed(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String,
              let val = Double(str) else { return }
        config.localSpeed = val
        config.save()
        rebuildMenu()
        scheduleRespeak()
    }

    private func setSentencePause(_ value: Int) {
        let bounded = min(max(value, 0), sentencePauseMaximum)
        guard config.sentencePause != bounded else { return }
        config.sentencePause = bounded
        config.save()
        refreshSettingsPresentation()
        if isSpeechActive {
            sendAudioControl("sentence-pause:\(bounded)")
        }
    }

    @objc private func sentencePauseSliderChanged(_ sender: NSSlider) {
        let value = Int((sender.doubleValue / sentencePauseSliderStep).rounded()
                        * sentencePauseSliderStep)
        setSentencePause(value)
        sender.doubleValue = Double(config.sentencePause)
        sender.setAccessibilityValueDescription("\(config.sentencePause) milliseconds")
        if let button = sender.superview?.viewWithTag(4201) as? NSButton {
            button.title = "\(config.sentencePause) ms"
            button.setAccessibilityValueDescription("\(config.sentencePause) milliseconds")
        }
        // Keep the native tracking view alive while dragging; no menu rebuild.
    }

    @objc private func editSentencePause() {
        statusItem.menu?.cancelTracking()
        NSApp.setActivationPolicy(.regular)
        defer { NSApp.setActivationPolicy(.accessory) }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Sentence Pause"
        alert.informativeText = "Milliseconds of actual silence between sentences. Enter a value from 0 to 1000."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        field.stringValue = String(config.sentencePause)
        field.placeholderString = "e.g. 400"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let value = Int(text), (0...sentencePauseMaximum).contains(value) else {
            let error = NSAlert()
            error.messageText = "Invalid Sentence Pause"
            error.informativeText = "Enter a whole number from 0 to 1000 milliseconds."
            error.alertStyle = .warning
            error.runModal()
            return
        }
        setSentencePause(value)
        rebuildMenu()
    }

    @objc private func pickStability(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String,
              let val = Double(str) else { return }
        config.stability = val
        config.save()
        rebuildMenu()
        scheduleRespeak()
    }

    @objc private func pickSimilarity(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String,
              let val = Double(str) else { return }
        config.similarityBoost = val
        config.save()
        rebuildMenu()
        scheduleRespeak()
    }

    // MARK: - ElevenLabs voice names

    private func refreshVoiceNames(force: Bool = false) {
        guard let key = readAPIKey(), !key.isEmpty else { return }
        for id in config.customVoiceIds {
            guard !voiceNameFetchesInFlight.contains(id),
                  force || config.customVoiceNames[id] == nil else { continue }
            voiceNameFetchesInFlight.insert(id)
            voiceNameFetchFailures.remove(id)
            fetchVoiceName(id: id, apiKey: key)
        }
    }

    private func fetchVoiceName(id: String, apiKey: String) {
        guard let url = URL(string: "https://api.elevenlabs.io/v1/voices/\(id)") else {
            voiceNameFetchesInFlight.remove(id)
            voiceNameFetchFailures.insert(id)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 10

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let name: String? = {
                guard let data, error == nil,
                      let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let value = json["name"] as? String else { return nil }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }()

            DispatchQueue.main.async {
                guard let self else { return }
                self.voiceNameFetchesInFlight.remove(id)
                guard self.config.customVoiceIds.contains(id) else { return }
                if let name {
                    self.config.customVoiceNames[id] = name
                    self.voiceNameFetchFailures.remove(id)
                    self.config.save()
                } else {
                    self.voiceNameFetchFailures.insert(id)
                }
                self.rebuildMenu()
            }
        }.resume()
    }

    // MARK: - Credits Display

    private func resetCreditsForCredentialChange() {
        creditsRequestID += 1
        creditsTask?.cancel()
        creditsTask = nil
        creditsRefreshPending = false
        creditsKeyInUse = nil
        cachedCredits = nil
        cachedCreditReset = nil
        creditsRefreshFailed = false
        creditsFailureLabel = nil
        renderCreditsStatus()
    }

    private func fetchCredits(afterGeneration: Bool = false) {
        precondition(Thread.isMainThread)
        guard !isQuitting else { return }
        // Show the session cache immediately, but always refresh on menu open.
        renderCreditsStatus()
        #if TESTING
        let key = testCreditsAPIKey
        #else
        let key = readAPIKey()
        #endif
        guard let key, !key.isEmpty else {
            resetCreditsForCredentialChange()
            creditsFailureLabel = "API key needed"
            renderCreditsStatus()
            return
        }
        if let previousKey = creditsKeyInUse, previousKey != key {
            resetCreditsForCredentialChange()
        }
        creditsKeyInUse = key
        if creditsTask != nil {
            // A pre-generation request may report an older balance. Follow it
            // with one new GET if generation ends while that request is running.
            creditsRefreshPending = creditsRefreshPending || afterGeneration
            return
        }
        creditsRequestID += 1
        let requestID = creditsRequestID
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/user/subscription")!)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        creditsTask = creditsSession.dataTask(with: request) { [weak self] data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            creditsLog.info("Subscription refresh HTTP \(statusCode ?? 0, privacy: .public)")
            let usage: CreditUsageResponse?
            if error == nil, let data,
               statusCode == 200 {
                usage = try? JSONDecoder().decode(CreditUsageResponse.self, from: data)
            } else {
                usage = nil
            }
            // Neither cached state nor AppKit views are mutated on the URLSession queue.
            DispatchQueue.main.async {
                guard let self, !self.isQuitting, self.creditsRequestID == requestID else { return }
                self.creditsTask = nil
                if let usage {
                    self.cachedCredits = (used: usage.used, limit: usage.limit, fetchedAt: Date())
                    self.cachedCreditReset = usage.nextReset
                    self.creditsRefreshFailed = false
                    self.creditsFailureLabel = nil
                } else {
                    self.creditsRefreshFailed = true
                    switch statusCode {
                    case 401, 403:
                        self.creditsFailureLabel = "Credit access denied"
                    case 429:
                        self.creditsFailureLabel = "Credit refresh rate limited"
                    default:
                        self.creditsFailureLabel = "Credits unavailable"
                    }
                }
                self.renderCreditsStatus()
                if self.creditsRefreshPending {
                    self.creditsRefreshPending = false
                    self.fetchCredits()
                }
            }
        }
        creditsTask?.resume()
        renderCreditsStatus()
    }

    private func observeCompletedRecordingForCredits(_ recording: URL?) {
        guard let recording, recording != creditObservedRecording else { return }
        creditObservedRecording = recording
        // The complete marker is written after generation, before playback ends.
        fetchCredits(afterGeneration: true)
    }

    private func observeSpeechActivityForCredits(_ active: Bool) {
        let finished = creditObservedSpeechActive && !active
        creditObservedSpeechActive = active
        // Also covers external CLI runs and failed/partial requests that consumed
        // credits but never produced a complete recording. Pause is still active.
        if finished { fetchCredits(afterGeneration: true) }
    }

    private func renderCreditsStatus() {
        let stale = cachedCredits.map { creditsRefreshFailed || Date().timeIntervalSince($0.fetchedAt) >= 60 } ?? false
        let status = creditsTask == nil ? (creditsFailureLabel ?? "Credits unavailable") : "Checking credits…"
        if let presentation = settingsPresentation {
            let usage = SettingsCreditUsage(used: cachedCredits?.used, limit: cachedCredits?.limit,
                fetchedAt: cachedCredits?.fetchedAt, nextReset: cachedCreditReset, status: status,
                refreshing: creditsTask != nil, stale: stale)
            if usage != presentation.creditUsage { presentation.creditUsage = usage }
        }
        guard let label = creditsStatusLabel, let meter = creditsMeter else { return }
        let title: String
        let visibleTitle: String
        let detail: String
        let tooltip: String
        var fractionUsed: Double?
        var usageSummary = ""
        if let cached = cachedCredits {
            title = CreditUsageResponse.title(used: cached.used, limit: cached.limit, stale: stale)
            visibleTitle = CreditUsageResponse.title(used: cached.used, limit: cached.limit, stale: false)
            fractionUsed = CreditUsageResponse.fractionUsed(used: cached.used, limit: cached.limit)
            usageSummary = CreditUsageResponse.remainingSummary(used: cached.used, limit: cached.limit) ?? ""
            let used = cached.used.formatted(CreditUsageResponse.displayNumber)
            let limit = cached.limit?.formatted(CreditUsageResponse.displayNumber)
            detail = limit.map { "\(used) of \($0) credits used" } ?? "\(used) credits used"
            let timestamp = cached.fetchedAt.formatted(date: .abbreviated, time: .shortened)
            tooltip = "\(title)\n\(detail). Updated \(timestamp)."
        } else {
            title = status
            visibleTitle = status
            detail = ""
            tooltip = creditsFailureLabel == "Credit access denied"
                ? "Check whether the ElevenLabs API key can read subscription usage."
                : title
        }
        meter.isHidden = fractionUsed == nil
        meter.fractionUsed = fractionUsed ?? 0
        creditsScaleLabels.forEach { $0.isHidden = fractionUsed == nil }
        let statusY = fractionUsed == nil
            ? PlaybackMenuLayout.trackFrame.midY + PlaybackMenuLayout.usageDetailHeight - label.frame.height / 2
            : 8
        label.setFrameOrigin(NSPoint(x: label.frame.minX, y: statusY))
        creditsPercentage?.stringValue = usageSummary
        label.stringValue = visibleTitle
        if (visibleTitle as NSString).size(withAttributes: [.font: label.font!]).width > label.frame.width,
           let cached = cachedCredits, let limit = cached.limit {
            let compact = IntegerFormatStyle<Int>.number.notation(.compactName)
            label.stringValue = "\(CreditUsageResponse.remaining(used: cached.used, limit: limit).formatted(compact)) Credits Left"
        }
        label.toolTip = tooltip
        label.setAccessibilityLabel(["ElevenLabs usage", title, detail].filter { !$0.isEmpty }.joined(separator: ", "))
        creditsMenuItem?.view?.toolTip = tooltip
    }

    // MARK: - About and safe migration

    private var versionString: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        return "Version \(version)"
    }

    @objc private func showWelcome() {
        if let welcomeWindow {
            if !welcomeWindow.isVisible { welcomeWindow.contentView = makeWelcomeContent() }
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            welcomeWindow.makeKeyAndOrderFront(nil)
            return
        }

        NSApp.setActivationPolicy(.regular)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let available = screen?.visibleFrame.size ?? NSSize(width: 520, height: 520)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: min(520, available.width), height: min(426, available.height - 32)),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.title = "Welcome to Just Aloud"
        // Production inherits the system appearance, including changes while open.
        if offlinePreview {
            switch ProcessInfo.processInfo.environment["JUST_ALOUD_UI_APPEARANCE"] {
            case "light": window.appearance = NSAppearance(named: .aqua)
            case "dark": window.appearance = NSAppearance(named: .darkAqua)
            default: break
            }
        }
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed
        window.contentView = makeWelcomeContent()
        window.center()
        welcomeWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWelcomeContent() -> NSView {
        let hosting = NSHostingView(rootView: JustAloudWelcomeView(
            icon: NSApp.applicationIconImage,
            engineReady: { [weak self] engine in self?.welcomeEngineReady(engine) ?? false },
            useEngine: { [weak self] engine in self?.useWelcomeEngine(engine) },
            hasAccessibility: { AXIsProcessTrusted() },
            openAccessibility: { [weak self] in self?.welcomeRequestAccessibility() },
            configureElevenLabs: { [weak self] in self?.welcomeConfigureAPIKey() },
            addSpeechEngine: { [weak self] in self?.welcomeAddSpeechEngine() },
            finish: { [weak self] in self?.finishWelcome() }
        ))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        return hosting
    }

    private func welcomeEngineReady(_ engine: WelcomeEngine) -> Bool {
        switch engine {
        case .elevenLabs: readAPIKey() != nil
        case .macOS: true
        case .custom:
            config.ttsBackend == "custom" && installedProviders().contains { $0.id == config.customProviderID }
        }
    }

    private func useWelcomeEngine(_ engine: WelcomeEngine) {
        guard welcomeEngineReady(engine), engine != .custom else { return }
        config.ttsBackend = engine == .elevenLabs ? "auto" : "macos"
        config.save()
        updateTTSDaemon()
        rebuildMenu()
    }

    private func welcomeAddSpeechEngine() {
        showSettings()
        settingsPresentation?.pane = .speech
        settingsPresentation?.providerRequest += 1
    }

    @objc private func welcomeConfigureAPIKey() {
        _ = showAPIKeyDialog(forBackendSwitch: false, optional: true)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        welcomeWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func welcomeRequestAccessibility() {
        requestAccessibility()
        NSApp.activate(ignoringOtherApps: true)
        welcomeWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func finishWelcome() {
        welcomeDefaults.set(true, forKey: welcomeCompletionKey)
        welcomeDefaults.synchronize()
        welcomeWindow?.close()
    }

    @objc private func showAbout() {
        showSettings()
        settingsPresentation?.pane = .general
        settingsPresentation?.aboutRequest += 1
    }

    @objc private func openSourceRepository() {
        NSWorkspace.shared.open(URL(string: "https://github.com/Kian-hdr/just-aloud")!)
    }

    private func settingsSizeLimits(for window: NSWindow, on screen: NSScreen?) -> (minimum: NSSize, maximum: NSSize) {
        let minFrame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 580, height: 420)).size
        let defaultMaximum = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 680, height: 680)).size
        let available = (screen ?? NSScreen.main)?.visibleFrame.size ?? defaultMaximum
        let maximum = NSSize(width: min(defaultMaximum.width, available.width), height: available.height)
        return (NSSize(width: min(minFrame.width, maximum.width), height: min(minFrame.height, maximum.height)), maximum)
    }

    private func constrainedSettingsSize(_ size: NSSize, limits: (minimum: NSSize, maximum: NSSize)) -> NSSize {
        NSSize(width: min(max(size.width, limits.minimum.width), limits.maximum.width),
               height: min(max(size.height, limits.minimum.height), limits.maximum.height))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender === settingsWindow else { return frameSize }
        return constrainedSettingsSize(frameSize, limits: settingsSizeLimits(for: sender, on: sender.screen))
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        var frame = window.frame
        let constrained = windowWillResize(window, to: frame.size)
        guard frame.size != constrained else { return }
        frame.origin.y = frame.maxY - constrained.height
        frame.size = constrained
        window.setFrame(frame, display: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === settingsWindow {
            window.level = .normal
        }
    }

    func windowWillMiniaturize(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === settingsWindow {
            window.level = .normal
            settingsPresentation?.resetProviderPromptFeedback()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow else { return }
        if closingWindow === settingsWindow {
            closingWindow.level = .normal
            settingsPresentation?.resetProviderPromptFeedback()
        }
        if closingWindow === welcomeWindow { NSApp.setActivationPolicy(.accessory) }
    }

    private func openBundledDocument(_ name: String, extension ext: String? = "md", fallbackURL: String) {
        if let path = Bundle.main.path(forResource: name, ofType: ext) {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        } else if let url = URL(string: fallbackURL) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openSoftwareLicense() {
        openBundledDocument("LICENSE", extension: nil,
                            fallbackURL: "https://github.com/Kian-hdr/just-aloud/blob/main/LICENSE")
    }

    @objc private func openAttribution() {
        openBundledDocument("ATTRIBUTION", fallbackURL: "https://github.com/Kian-hdr/just-aloud/blob/main/ATTRIBUTION.md")
    }

    @objc private func openThirdPartyLicenses() {
        openBundledDocument("THIRD_PARTY_NOTICES", fallbackURL: "https://github.com/Kian-hdr/just-aloud/blob/main/THIRD_PARTY_NOTICES.md")
    }

    @objc private func copyVersionInformation() {
        let value = "Just Aloud \(versionString) • macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc private func migrateFromSpeak11() {
        struct MigrationSource {
            let label: String
            let configPath: String
            let keychainAccount: String
            let keychainService: String
        }
        let home = NSHomeDirectory() as NSString
        let candidates = [
            MigrationSource(
                label: "Speak11 Enhanced",
                configPath: home.appendingPathComponent(".config/speak11-enhanced/config"),
                keychainAccount: "speak11-enhanced",
                keychainService: "speak11-enhanced-api-key"),
            MigrationSource(
                label: "Speak11",
                configPath: home.appendingPathComponent(".config/speak11/config"),
                keychainAccount: "speak11",
                keychainService: "speak11-api-key"),
        ]
        guard let source = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.configPath) ||
            keychainData(account: $0.keychainAccount, service: $0.keychainService) != nil
        }) else {
            let alert = NSAlert()
            alert.messageText = "No Speak11 settings found"
            alert.informativeText = "The original installation was not changed."
            alert.runModal()
            return
        }

        let confirmation = NSAlert()
        confirmation.messageText = "Migrate from \(source.label)?"
        confirmation.informativeText =
            "This copies compatible settings and the ElevenLabs credential into Just Aloud. " +
            "It does not reveal the key, modify the original Keychain item, or uninstall the original app."
        confirmation.addButton(withTitle: "Migrate")
        confirmation.addButton(withTitle: "Cancel")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }

        if FileManager.default.fileExists(atPath: source.configPath) {
            config = Config.load(from: source.configPath)
            config.save()
        }
        if let keyData = keychainData(account: source.keychainAccount, service: source.keychainService),
           let key = String(data: keyData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty, !saveAPIKey(key) {
            let alert = NSAlert()
            alert.messageText = "Couldn’t Save the Imported API Key"
            alert.informativeText = "Your speech settings were copied. You can enter the key in Just Aloud Settings."
            alert.runModal()
        }
        refreshVoiceNames(force: true)
        rebuildMenu()
        updateTTSDaemon()

        let result = NSAlert()
        result.messageText = "Migration complete"
        result.informativeText = "Just Aloud now has a private copy. \(source.label) remains installed and unchanged."
        result.runModal()
    }

    // MARK: - API Key Management

    @objc private func manageAPIKey() {
        showAPIKeyDialog(forBackendSwitch: false)
    }

    /// Validate an API key by calling /v1/user/subscription.
    /// Returns nil on success, or an error message on failure.
    private func validateAPIKey(_ key: String) -> String? {
        guard !offlinePreview else { return "Network access is disabled in offline UI preview." }
        guard let url = URL(string: "https://api.elevenlabs.io/v1/user/subscription") else {
            return "Could not build request URL."
        }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 10

        var result: String? = "Could not reach ElevenLabs. Check your internet connection."
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { sem.signal() }
            if error != nil {
                result = "Could not reach ElevenLabs. Check your internet connection."
                return
            }
            guard let http = response as? HTTPURLResponse else {
                result = "Unexpected response from ElevenLabs."
                return
            }
            switch http.statusCode {
            case 200:
                result = nil
            case 401:
                result = "Invalid API key. Check that you copied the full key."
            case 403:
                result = "This key is missing required permissions.\nEnable Text-to-Speech and User Read at elevenlabs.io."
            default:
                result = "ElevenLabs returned HTTP \(http.statusCode). Try again later."
            }
        }.resume()
        sem.wait()
        return result
    }

    @discardableResult
    private func showAPIKeyDialog(forBackendSwitch: Bool, optional: Bool = false) -> Bool {
        let invokingScreen = NSScreen.screens.first {
            NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        } ?? NSScreen.main
        statusItem?.menu?.cancelTracking()
        let existingKey = readAPIKey()

        let skipTitle = optional ? "Skip" : "Cancel"
        let baseMessage: String
        let baseInfo: String
        if optional {
            baseMessage = "Add ElevenLabs API Key"
            baseInfo = "Add your API key for cloud TTS.\nThe key needs Text-to-Speech and User Read permissions.\n\nWithout a key, Auto mode will use local TTS only."
        } else if forBackendSwitch {
            baseMessage = "ElevenLabs API Key Required"
            baseInfo = "Enter your ElevenLabs API key to use the cloud backend.\nThe key needs Text-to-Speech and User Read permissions."
        } else {
            baseMessage = "ElevenLabs API Key"
            baseInfo = "Enter or update your ElevenLabs API key.\nThe key needs Text-to-Speech and User Read permissions."
        }

        var errorMessage: String? = nil

        while true {
            let alert = NSAlert()
            alert.messageText = baseMessage
            if let err = errorMessage {
                alert.informativeText = err + "\n\n" + baseInfo
                alert.icon = NSImage(named: NSImage.cautionName)
            } else {
                alert.informativeText = baseInfo
            }
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: skipTitle)
            if !forBackendSwitch && !optional && existingKey != nil && errorMessage == nil {
                alert.addButton(withTitle: "Remove")
            }

            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
            if errorMessage == nil, let key = existingKey {
                if key.count > 8 {
                    let start = key.prefix(4)
                    let end = key.suffix(4)
                    field.placeholderString = "\(start)\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\(end)"
                } else {
                    field.placeholderString = "Current key set"
                }
            } else {
                field.placeholderString = "Paste your API key here"
            }
            alert.accessoryView = field
            alert.window.initialFirstResponder = field

            let response = runCurrentSpaceAlert(alert, on: invokingScreen)

            if response == .alertFirstButtonReturn {
                let val = field.stringValue.trimmingCharacters(in: .whitespaces)
                if val.isEmpty {
                    if existingKey != nil { return true }
                    errorMessage = "No key entered."
                    continue
                }
                if let err = validateAPIKey(val) {
                    errorMessage = err
                    continue
                }
                guard saveAPIKey(val) else {
                    errorMessage = "Couldn’t save the key to macOS Keychain."
                    continue
                }
                return true
            } else if response == .alertThirdButtonReturn {
                deleteAPIKey()
                return false
            }
            return false
        }
    }
}

// MARK: - Entry point

#if TESTING
if CommandLine.arguments.contains("--test-media-commands") {
    _ = NSApplication.shared
    try AppDelegate().testMediaCommands()
    exit(0)
}
if CommandLine.arguments.contains("--test-credit-usage") {
    _ = NSApplication.shared
    AppDelegate().testCreditUsage()
    exit(0)
}
if CommandLine.arguments.contains("--test-menu-layout") {
    _ = NSApplication.shared
    AppDelegate().testMenuLayout()
    exit(0)
}
if CommandLine.arguments.contains("--test-recording-lifecycle") {
    _ = NSApplication.shared
    try AppDelegate().testRecordingLifecycle()
    exit(0)
}
if CommandLine.arguments.contains("--test-sentence-pause-slider") {
    _ = NSApplication.shared
    AppDelegate().testSentencePauseSlider()
    exit(0)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--inspect-config" {
    let inspected = Config.load(from: CommandLine.arguments[2])
    print("backend=\(inspected.ttsBackend)")
    print("custom_voice_count=\(inspected.customVoiceIds.count)")
    print("named_voice_count=\(inspected.customVoiceNames.count)")
    print("has_active_voice=\(!inspected.voiceId.isEmpty)")
    exit(0)
}
if CommandLine.arguments.count >= 3,
   CommandLine.arguments[1] == "--inspect-welcome-state",
   let isolatedDefaults = UserDefaults(suiteName: CommandLine.arguments[2]) {
    if CommandLine.arguments.count == 4,
       CommandLine.arguments[3] == "complete" {
        isolatedDefaults.set(true, forKey: welcomeCompletionKey)
        isolatedDefaults.synchronize()
    }
    print("should_show=\(!isolatedDefaults.bool(forKey: welcomeCompletionKey))")
    print("domain=\(CommandLine.arguments[2])")
    exit(0)
}
#endif

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
