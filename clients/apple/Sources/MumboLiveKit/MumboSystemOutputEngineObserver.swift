import AVFoundation
import Foundation
import LiveKit
import MumboCore
#if os(macOS)
import AudioToolbox
import CoreAudio

/// Shared CoreAudio query and AUHAL channel-map helpers used by both
/// `MumboSystemOutputEngineObserver` (LiveKit voice playout) and
/// `MumboLocalSidetonePlayer` (local `MON` sidetone playback).
enum MumboSystemOutputRouter {
    static func queryDefaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    static func queryDeviceID(forUID targetUID: String) -> AudioDeviceID? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return nil
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return nil
        }

        for deviceID in deviceIDs {
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uidRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &uidRef) == noErr,
                  let uid = uidRef?.takeRetainedValue() as String?,
                  uid == targetUID else {
                continue
            }
            return deviceID
        }
        return nil
    }

    /// Resolves the effective output `AudioDeviceID` for an optional selected UID,
    /// falling back to the system default output device when unset or unavailable.
    static func queryEffectiveOutputDeviceID(preferredUID: String?) -> AudioDeviceID? {
        if let preferredUID,
           !MumboAudioDevice.isSystemDefaultSelection(preferredUID),
           let matched = queryDeviceID(forUID: preferredUID),
           queryDeviceOutputChannelCount(deviceID: matched) > 0 {
            return matched
        }
        return queryDefaultOutputDeviceID()
    }

    static func queryDeviceOutputChannelCount(deviceID: AudioDeviceID) -> Int {
        var streamAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamAddress, 0, nil, &streamSize) == noErr,
              streamSize > 0 else {
            return 0
        }
        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(streamSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &streamAddress, 0, nil, &streamSize, rawBuffer) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(rawBuffer.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func queryPreferredStereoChannelsOneBased(deviceID: AudioDeviceID) -> (left: UInt32, right: UInt32)? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelsForStereo,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var stereoPair: [UInt32] = [0, 0]
        var size = UInt32(MemoryLayout<UInt32>.size * 2)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &stereoPair) == noErr,
              size >= UInt32(MemoryLayout<UInt32>.size * 2) else {
            return nil
        }
        return (left: stereoPair[0], right: stereoPair[1])
    }

    static func queryPreferredChannelLabels(deviceID: AudioDeviceID) -> [MumboOutputChannelLabel]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelLayout,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioChannelLayout>.size) else {
            return nil
        }
        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioChannelLayout>.alignment
        )
        defer { rawBuffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawBuffer) == noErr else {
            return nil
        }
        return extractChannelLabels(from: rawBuffer, byteCount: Int(dataSize))
    }

    private static func extractChannelDescriptions(
        from rawBuffer: UnsafeMutableRawPointer,
        byteCount: Int
    ) -> [MumboOutputChannelLabel]? {
        guard let descOffset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions),
              byteCount >= descOffset else {
            return nil
        }
        let layout = rawBuffer.assumingMemoryBound(to: AudioChannelLayout.self).pointee
        guard layout.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions else {
            return nil
        }
        let count = Int(layout.mNumberChannelDescriptions)
        guard count > 0 else { return nil }
        let requiredBytes = descOffset + count * MemoryLayout<AudioChannelDescription>.stride
        guard byteCount >= requiredBytes else { return nil }
        let descriptions = rawBuffer.advanced(by: descOffset).assumingMemoryBound(to: AudioChannelDescription.self)
        var labels: [MumboOutputChannelLabel] = []
        labels.reserveCapacity(count)
        for idx in 0..<count {
            labels.append(MumboOutputChannelLabel.fromCoreAudioLabel(descriptions[idx].mChannelLabel))
        }
        return labels
    }

    private static func extractChannelLabels(
        from rawBuffer: UnsafeMutableRawPointer,
        byteCount: Int
    ) -> [MumboOutputChannelLabel]? {
        guard let descOffset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions),
              byteCount >= descOffset else {
            return nil
        }
        let layout = rawBuffer.assumingMemoryBound(to: AudioChannelLayout.self).pointee
        if layout.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions {
            return extractChannelDescriptions(from: rawBuffer, byteCount: byteCount)
        }

        if layout.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap {
            var bitmap = layout.mChannelBitmap
            var expandedSize: UInt32 = 0
            let sizeStatus = AudioFormatGetPropertyInfo(
                kAudioFormatProperty_ChannelLayoutForBitmap,
                UInt32(MemoryLayout<AudioChannelBitmap>.size),
                &bitmap,
                &expandedSize
            )
            guard sizeStatus == noErr, expandedSize >= UInt32(MemoryLayout<AudioChannelLayout>.size) else {
                return nil
            }
            let expandedBuffer = UnsafeMutableRawPointer.allocate(
                byteCount: Int(expandedSize),
                alignment: MemoryLayout<AudioChannelLayout>.alignment
            )
            defer { expandedBuffer.deallocate() }
            let getStatus = AudioFormatGetProperty(
                kAudioFormatProperty_ChannelLayoutForBitmap,
                UInt32(MemoryLayout<AudioChannelBitmap>.size),
                &bitmap,
                &expandedSize,
                expandedBuffer
            )
            guard getStatus == noErr else { return nil }
            return extractChannelDescriptions(from: expandedBuffer, byteCount: Int(expandedSize))
        }

        var tag = layout.mChannelLayoutTag
        var expandedSize: UInt32 = 0
        let sizeStatus = AudioFormatGetPropertyInfo(
            kAudioFormatProperty_ChannelLayoutForTag,
            UInt32(MemoryLayout<AudioChannelLayoutTag>.size),
            &tag,
            &expandedSize
        )
        guard sizeStatus == noErr, expandedSize >= UInt32(MemoryLayout<AudioChannelLayout>.size) else {
            return nil
        }
        let expandedBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(expandedSize),
            alignment: MemoryLayout<AudioChannelLayout>.alignment
        )
        defer { expandedBuffer.deallocate() }
        let getStatus = AudioFormatGetProperty(
            kAudioFormatProperty_ChannelLayoutForTag,
            UInt32(MemoryLayout<AudioChannelLayoutTag>.size),
            &tag,
            &expandedSize,
            expandedBuffer
        )
        guard getStatus == noErr else { return nil }
        return extractChannelDescriptions(from: expandedBuffer, byteCount: Int(expandedSize))
    }

    static func queryOutputLayout(deviceID: AudioDeviceID) -> MumboOutputDeviceLayoutDescriptor? {
        let hwChannels = queryDeviceOutputChannelCount(deviceID: deviceID)
        guard hwChannels > 0 else { return nil }
        let labels = queryPreferredChannelLabels(deviceID: deviceID)
        let stereo = queryPreferredStereoChannelsOneBased(deviceID: deviceID)
        return MumboOutputDeviceLayoutDescriptor(
            hardwareOutputChannels: hwChannels,
            preferredChannelLabels: labels,
            preferredStereoChannelsOneBased: stereo
        )
    }

    @discardableResult
    static func applyOutputDevice(_ deviceID: AudioDeviceID, to audioUnit: AudioUnit) -> OSStatus {
        var mutableDeviceID = deviceID
        return AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &mutableDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }

    /// Applies the planned `kAudioOutputUnitProperty_ChannelMap` on `kAudioUnitScope_Input`, element `0`.
    /// Returns `true` when a custom map was applied, or `false` when CoreAudio's default mapping is active
    /// (resetting any prior custom map when `resetIfNil` is `true`).
    @discardableResult
    static func applyChannelMap(
        to audioUnit: AudioUnit,
        deviceID: AudioDeviceID,
        inputChannelCount: Int,
        resetIfNil: Bool
    ) -> Bool {
        guard let layout = queryOutputLayout(deviceID: deviceID),
              let channelMap = MumboOutputChannelMapPlanner.planChannelMap(
                layout: layout,
                inputChannelCount: max(1, inputChannelCount)
              ) else {
            if resetIfNil {
                _ = AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_ChannelMap,
                    kAudioUnitScope_Input,
                    0,
                    nil,
                    0
                )
            }
            return false
        }

        let status = channelMap.withUnsafeBufferPointer { buffer -> OSStatus in
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_ChannelMap,
                kAudioUnitScope_Input,
                0,
                buffer.baseAddress,
                UInt32(buffer.count * MemoryLayout<Int32>.size)
            )
        }
        return status == noErr
    }
}
#endif

/// LiveKit `AudioEngineObserver` that maps LiveKit's raw AUHAL `AVAudioEngine.outputNode`
/// to the selected/default macOS output device's Audio MIDI Setup speaker channel layout.
///
/// Active on macOS only (clean no-op on iOS). Obeys Mumbo's Strict Audio Lifecycle Rule:
/// only touches `AudioManager.shared` inside `attach(...)` / `detach()` during active audio.
public final class MumboSystemOutputEngineObserver: AudioEngineObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var _next: (any AudioEngineObserver)?
    private var _onLayoutChanged: (@Sendable () -> Void)?

    #if os(macOS)
    private struct RegisteredListener {
        let objectID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private let listenerQueue = DispatchQueue(label: "com.mumbo.systemOutput.listeners", qos: .utility)
    private weak var _activeEngine: AVAudioEngine?
    private var _isAttached: Bool = false
    private var _selectedOutputDeviceUID: String?
    private var _observedDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var _lastConfiguredDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var _lastInputChannelCount: Int = 2
    private var _hasAppliedCustomChannelMap: Bool = false
    private var _defaultDeviceListener: RegisteredListener?
    private var _deviceListeners: [RegisteredListener] = []
    #endif

    public var next: (any AudioEngineObserver)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _next
        }
        set {
            lock.lock()
            _next = newValue
            lock.unlock()
        }
    }

    /// Optional callback invoked off the audio thread whenever the OS default output device
    /// or its Audio MIDI Setup channel layout changes.
    public var onLayoutChanged: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onLayoutChanged
        }
        set {
            lock.lock()
            _onLayoutChanged = newValue
            lock.unlock()
        }
    }

    public init() {}

    deinit {
        #if os(macOS)
        // Remove CoreAudio listeners cleanly without touching AudioManager.shared in deinit.
        let listeners = takeAllListenersLocked()
        for listener in listeners {
            var address = listener.address
            _ = AudioObjectRemovePropertyListenerBlock(
                listener.objectID,
                &address,
                listenerQueue,
                listener.block
            )
        }
        #endif
    }

    /// Registers this observer ahead of `AudioManager.shared.mixer` strictly when entering
    /// active audio (voice connect or local monitor start).
    public func attach(selectedOutputDeviceUID: String?) {
        #if os(macOS)
        let normalized = Self.normalizeUID(selectedOutputDeviceUID)
        lock.lock()
        _selectedOutputDeviceUID = normalized
        if _isAttached {
            lock.unlock()
            refreshOutputRouting(notifyLayoutChanged: false)
            return
        }
        _isAttached = true
        lock.unlock()

        AudioManager.shared.set(engineObservers: [self, AudioManager.shared.mixer])
        installDefaultDeviceListenerIfNeeded()
        refreshOutputRouting(notifyLayoutChanged: false)
        #endif
    }

    /// Removes CoreAudio listeners and restores `AudioManager.shared`'s default macOS observer chain.
    public func detach() {
        #if os(macOS)
        detachInternal()
        #endif
    }

    /// Safe teardown helper for `deinit` paths: never touches `AudioManager.shared` if idle.
    public func detachIfAttached() {
        #if os(macOS)
        lock.lock()
        let attached = _isAttached
        lock.unlock()
        guard attached else { return }
        detachInternal()
        #endif
    }

    /// Updates the explicitly selected output device UID (or `nil` to follow System Default)
    /// and immediately re-evaluates output routing when attached.
    public func updateSelectedOutputDeviceUID(_ uid: String?) {
        #if os(macOS)
        let normalized = Self.normalizeUID(uid)
        lock.lock()
        _selectedOutputDeviceUID = normalized
        let attached = _isAttached
        lock.unlock()

        guard attached else { return }
        refreshOutputRouting(notifyLayoutChanged: false)
        #endif
    }

    /// Re-queries the effective output device & layout and re-applies the channel map if attached.
    public func refreshOutputRouting(notifyLayoutChanged: Bool = false) {
        #if os(macOS)
        lock.lock()
        guard _isAttached else {
            lock.unlock()
            return
        }
        let selectedUID = _selectedOutputDeviceUID
        let engine = _activeEngine
        let lastInputChannels = _lastInputChannelCount
        let prevDeviceID = _lastConfiguredDeviceID
        let hadCustomMap = _hasAppliedCustomChannelMap
        let layoutCallback = notifyLayoutChanged ? _onLayoutChanged : nil
        lock.unlock()

        guard let effectiveDeviceID = MumboSystemOutputRouter.queryEffectiveOutputDeviceID(
            preferredUID: selectedUID
        ) else {
            retargetDeviceListeners(to: AudioDeviceID(kAudioObjectUnknown))
            layoutCallback?()
            return
        }

        retargetDeviceListeners(to: effectiveDeviceID)

        if let engine, let outputUnit = engine.outputNode.audioUnit {
            let inputChannels = Self.resolveInputChannelCount(
                for: engine,
                fallback: lastInputChannels
            )
            let resetIfNil = hadCustomMap || (prevDeviceID != AudioDeviceID(kAudioObjectUnknown) && prevDeviceID != effectiveDeviceID)
            let appliedCustom = MumboSystemOutputRouter.applyChannelMap(
                to: outputUnit,
                deviceID: effectiveDeviceID,
                inputChannelCount: inputChannels,
                resetIfNil: resetIfNil
            )
            lock.lock()
            if _isAttached {
                _lastConfiguredDeviceID = effectiveDeviceID
                _hasAppliedCustomChannelMap = appliedCustom
                _lastInputChannelCount = inputChannels
            }
            lock.unlock()
        }

        layoutCallback?()
        #endif
    }

    public func engineWillConnectOutput(
        _ engine: AVAudioEngine,
        src: AVAudioNode,
        dst: AVAudioNode?,
        format: AVAudioFormat,
        context: [AnyHashable: Any]
    ) -> Int {
        #if os(macOS)
        let connectsToOutput = (dst == nil || dst === engine.outputNode)
        let rawInputChannels = connectsToOutput
            ? Int(format.channelCount)
            : Int(engine.outputNode.inputFormat(forBus: 0).channelCount)
        let inputChannels = rawInputChannels > 0 ? rawInputChannels : max(1, Int(format.channelCount))

        lock.lock()
        _activeEngine = engine
        _lastInputChannelCount = inputChannels
        let selectedUID = _selectedOutputDeviceUID
        let hadCustomMap = _hasAppliedCustomChannelMap
        let prevDeviceID = _lastConfiguredDeviceID
        let attached = _isAttached
        lock.unlock()

        if attached,
           let deviceID = MumboSystemOutputRouter.queryEffectiveOutputDeviceID(preferredUID: selectedUID),
           let outputUnit = engine.outputNode.audioUnit {
            retargetDeviceListeners(to: deviceID)
            let resetIfNil = hadCustomMap || (prevDeviceID != AudioDeviceID(kAudioObjectUnknown) && prevDeviceID != deviceID)
            let appliedCustom = MumboSystemOutputRouter.applyChannelMap(
                to: outputUnit,
                deviceID: deviceID,
                inputChannelCount: inputChannels,
                resetIfNil: resetIfNil
            )
            lock.lock()
            if _isAttached {
                _lastConfiguredDeviceID = deviceID
                _hasAppliedCustomChannelMap = appliedCustom
            }
            lock.unlock()
        }
        #endif

        return next?.engineWillConnectOutput(engine, src: src, dst: dst, format: format, context: context) ?? 0
    }

    public func engineWillStart(
        _ engine: AVAudioEngine,
        isPlayoutEnabled: Bool,
        isRecordingEnabled: Bool
    ) -> Int {
        #if os(macOS)
        lock.lock()
        _activeEngine = engine
        let selectedUID = _selectedOutputDeviceUID
        let fallbackInputChannels = _lastInputChannelCount
        let hadCustomMap = _hasAppliedCustomChannelMap
        let prevDeviceID = _lastConfiguredDeviceID
        let attached = _isAttached
        lock.unlock()

        if attached, isPlayoutEnabled,
           let deviceID = MumboSystemOutputRouter.queryEffectiveOutputDeviceID(preferredUID: selectedUID),
           let outputUnit = engine.outputNode.audioUnit {
            retargetDeviceListeners(to: deviceID)
            let inputChannels = Self.resolveInputChannelCount(
                for: engine,
                fallback: fallbackInputChannels
            )
            let resetIfNil = hadCustomMap || (prevDeviceID != AudioDeviceID(kAudioObjectUnknown) && prevDeviceID != deviceID)
            let appliedCustom = MumboSystemOutputRouter.applyChannelMap(
                to: outputUnit,
                deviceID: deviceID,
                inputChannelCount: inputChannels,
                resetIfNil: resetIfNil
            )
            lock.lock()
            if _isAttached {
                _lastConfiguredDeviceID = deviceID
                _hasAppliedCustomChannelMap = appliedCustom
                _lastInputChannelCount = inputChannels
            }
            lock.unlock()
        }
        #endif

        return next?.engineWillStart(engine, isPlayoutEnabled: isPlayoutEnabled, isRecordingEnabled: isRecordingEnabled) ?? 0
    }

    public func engineWillRelease(_ engine: AVAudioEngine) -> Int {
        #if os(macOS)
        lock.lock()
        if _activeEngine === engine {
            _activeEngine = nil
            _hasAppliedCustomChannelMap = false
            _lastConfiguredDeviceID = AudioDeviceID(kAudioObjectUnknown)
        }
        lock.unlock()
        #endif
        return next?.engineWillRelease(engine) ?? 0
    }

    #if os(macOS)
    private func detachInternal() {
        lock.lock()
        guard _isAttached else {
            lock.unlock()
            return
        }
        _isAttached = false
        _activeEngine = nil
        _hasAppliedCustomChannelMap = false
        _lastConfiguredDeviceID = AudioDeviceID(kAudioObjectUnknown)
        let listeners = takeAllListenersLocked()
        lock.unlock()

        removeListeners(listeners)
        AudioManager.shared.set(engineObservers: [AudioManager.shared.mixer])
        next = nil
    }

    private func installDefaultDeviceListenerIfNeeded() {
        lock.lock()
        guard _isAttached, _defaultDeviceListener == nil else {
            lock.unlock()
            return
        }
        lock.unlock()

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshOutputRouting(notifyLayoutChanged: true)
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        guard status == noErr else { return }

        let registered = RegisteredListener(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            address: address,
            block: block
        )
        lock.lock()
        if _isAttached && _defaultDeviceListener == nil {
            _defaultDeviceListener = registered
            lock.unlock()
        } else {
            lock.unlock()
            removeListeners([registered])
        }
    }

    private func retargetDeviceListeners(to deviceID: AudioDeviceID) {
        lock.lock()
        guard _isAttached else {
            let stale = _deviceListeners
            _deviceListeners.removeAll()
            _observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
            lock.unlock()
            removeListeners(stale)
            return
        }
        if _observedDeviceID == deviceID {
            lock.unlock()
            return
        }
        let previousListeners = _deviceListeners
        _deviceListeners.removeAll()
        _observedDeviceID = deviceID
        lock.unlock()

        removeListeners(previousListeners)

        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return }

        let selectors: [AudioObjectPropertySelector] = [
            kAudioDevicePropertyPreferredChannelLayout,
            kAudioDevicePropertyPreferredChannelsForStereo
        ]
        var installed: [RegisteredListener] = []
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.refreshOutputRouting(notifyLayoutChanged: true)
            }
            let status = AudioObjectAddPropertyListenerBlock(
                deviceID,
                &address,
                listenerQueue,
                block
            )
            if status == noErr {
                installed.append(RegisteredListener(objectID: deviceID, address: address, block: block))
            }
        }

        lock.lock()
        if _isAttached && _observedDeviceID == deviceID {
            _deviceListeners = installed
            lock.unlock()
        } else {
            lock.unlock()
            removeListeners(installed)
        }
    }

    private func takeAllListenersLocked() -> [RegisteredListener] {
        var all: [RegisteredListener] = []
        if let def = _defaultDeviceListener {
            all.append(def)
            _defaultDeviceListener = nil
        }
        if !_deviceListeners.isEmpty {
            all.append(contentsOf: _deviceListeners)
            _deviceListeners.removeAll()
        }
        _observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
        return all
    }

    private func removeListeners(_ listeners: [RegisteredListener]) {
        for listener in listeners {
            var address = listener.address
            _ = AudioObjectRemovePropertyListenerBlock(
                listener.objectID,
                &address,
                listenerQueue,
                listener.block
            )
        }
    }

    private static func resolveInputChannelCount(for engine: AVAudioEngine, fallback: Int) -> Int {
        let count = Int(engine.outputNode.inputFormat(forBus: 0).channelCount)
        if count > 0 {
            return count
        }
        return max(1, fallback)
    }

    private static func normalizeUID(_ uid: String?) -> String? {
        guard let uid, !MumboAudioDevice.isSystemDefaultSelection(uid) else {
            return nil
        }
        return uid
    }
    #endif
}
