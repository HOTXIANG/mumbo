import Combine
import Foundation

public enum MumboPTTHotkeyOption: Int, CaseIterable, Identifiable, Codable, Sendable {
    case space = 49
    case returnKey = 36
    case tab = 48
    case leftShift = 56
    case rightShift = 60
    case leftOption = 58
    case rightOption = 61
    case leftControl = 59
    case rightControl = 62
    case leftCommand = 55
    case rightCommand = 54

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .space: return "Space"
        case .returnKey: return "Return"
        case .tab: return "Tab"
        case .leftShift: return "Left Shift"
        case .rightShift: return "Right Shift"
        case .leftOption: return "Left Option"
        case .rightOption: return "Right Option"
        case .leftControl: return "Left Control"
        case .rightControl: return "Right Control"
        case .leftCommand: return "Left Command"
        case .rightCommand: return "Right Command"
        }
    }
}

public enum MumboColorSchemeOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

@MainActor
public final class MumboPreferencesStore: ObservableObject {
    private enum Keys {
        static let colorSchemeOption = "mumbo.prefs.colorSchemeOption"
        static let pttHotkeyCode = "mumbo.prefs.pttHotkeyCode"
        static let vadLowerThreshold = "mumbo.prefs.vadLowerThreshold"
        static let vadUpperThreshold = "mumbo.prefs.vadUpperThreshold"
        static let voiceProcessingEnabled = "mumbo.prefs.voiceProcessingEnabled"
        static let pluginHostBufferFrames = "mumbo.prefs.pluginHostBufferFrames"
        static let showPTTButton = "mumbo.prefs.showPTTButton"
        static let transmitMode = "mumbo.prefs.transmitMode"
    }

    private let userDefaults: UserDefaults

    @Published public var colorSchemeOption: MumboColorSchemeOption {
        didSet { userDefaults.set(colorSchemeOption.rawValue, forKey: Keys.colorSchemeOption) }
    }

    @Published public var pttHotkeyCode: Int {
        didSet { userDefaults.set(pttHotkeyCode, forKey: Keys.pttHotkeyCode) }
    }

    @Published public var vadLowerThreshold: Float {
        didSet {
            let clamped = min(max(0.0, vadLowerThreshold), 0.95)
            if clamped != vadLowerThreshold { vadLowerThreshold = clamped; return }
            if vadUpperThreshold < clamped { vadUpperThreshold = clamped }
            userDefaults.set(clamped, forKey: Keys.vadLowerThreshold)
        }
    }

    @Published public var vadUpperThreshold: Float {
        didSet {
            let clamped = min(max(vadLowerThreshold, vadUpperThreshold), 1.0)
            if clamped != vadUpperThreshold { vadUpperThreshold = clamped; return }
            userDefaults.set(clamped, forKey: Keys.vadUpperThreshold)
        }
    }

    @Published public var voiceProcessingEnabled: Bool {
        didSet { userDefaults.set(voiceProcessingEnabled, forKey: Keys.voiceProcessingEnabled) }
    }

    @Published public var pluginHostBufferFrames: Int {
        didSet {
            let clamped = min(max(128, pluginHostBufferFrames), 2048)
            if clamped != pluginHostBufferFrames { pluginHostBufferFrames = clamped; return }
            userDefaults.set(clamped, forKey: Keys.pluginHostBufferFrames)
        }
    }

    @Published public var showPTTButton: Bool {
        didSet { userDefaults.set(showPTTButton, forKey: Keys.showPTTButton) }
    }

    @Published public var transmitMode: MumboTransmitMode {
        didSet { userDefaults.set(transmitMode.rawValue, forKey: Keys.transmitMode) }
    }

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults

        self.colorSchemeOption = userDefaults.string(forKey: Keys.colorSchemeOption)
            .flatMap(MumboColorSchemeOption.init(rawValue:)) ?? .system

        let savedHotkey = userDefaults.object(forKey: Keys.pttHotkeyCode) as? Int
        self.pttHotkeyCode = savedHotkey ?? MumboPTTHotkeyOption.space.rawValue

        let savedLower = userDefaults.object(forKey: Keys.vadLowerThreshold) as? Float ?? 0.08
        let savedUpper = userDefaults.object(forKey: Keys.vadUpperThreshold) as? Float ?? 0.25
        let clampedLower = min(max(0.0, savedLower), 0.95)
        self.vadLowerThreshold = clampedLower
        self.vadUpperThreshold = min(max(clampedLower, savedUpper), 1.0)

        self.voiceProcessingEnabled = userDefaults.object(forKey: Keys.voiceProcessingEnabled) as? Bool ?? true

        let savedFrames = userDefaults.object(forKey: Keys.pluginHostBufferFrames) as? Int ?? 480
        self.pluginHostBufferFrames = min(max(128, savedFrames), 2048)

        self.showPTTButton = userDefaults.object(forKey: Keys.showPTTButton) as? Bool ?? false
        self.transmitMode = userDefaults.string(forKey: Keys.transmitMode)
            .flatMap(MumboTransmitMode.init(rawValue:)) ?? .vad
    }
}
