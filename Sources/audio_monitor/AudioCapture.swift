import CoreAudio
import Foundation
import Synchronization

enum CaptureSource: String, CaseIterable {
    case ableton = "Ableton Live"
    case system = "All System Audio"
}

struct CoreAudioError: Error, CustomStringConvertible {
    let what: String
    let status: OSStatus
    var description: String { "\(what) failed (\(status))" }
}

/// Captures audio with a Core Audio process tap (macOS 14.2+, bundle-ID taps macOS 26).
/// In Ableton mode we tap only Ableton's process — not the default output device, which is what
/// misbehaves on Tahoe for other meters.
final class AudioCapture {
    static let abletonBundleID = "com.ableton.live"

    let ring: RingBuffer
    let loudness: LoudnessMeter
    let recorder: TakeRecorder
    var source: CaptureSource = .ableton
    private(set) var sampleRate: Double = 48_000
    private(set) var status = "Idle"
    /// Debug: tap format and the buffer layout seen in the IO proc.
    private(set) var formatDescription = "-"
    let lastLayout = Atomic<Int>(0) // buffers * 10000 + channels of last buffer * 100 + channels of the one before
    /// Called on the main queue whenever status or sample rate changed.
    var onChange: (() -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tappedProcesses: Set<AudioObjectID> = []
    private var listenersInstalled = false
    private let ioBufferFrames: UInt32 = 256 // ~5 ms at 48 kHz

    init(ring: RingBuffer, loudness: LoudnessMeter, recorder: TakeRecorder) {
        self.ring = ring
        self.loudness = loudness
        self.recorder = recorder
    }

    /// True while the IO proc is running (audio is arriving or can arrive).
    var isCapturing: Bool { ioProcID != nil }

    deinit { stop() }

    func start() {
        stop()
        installListeners()
        do {
            try startTap()
        } catch {
            status = "Error: \(error)"
            stop()
        }
        onChange?()
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let p = ioProcID {
                AudioDeviceStop(aggregateID, p)
                AudioDeviceDestroyIOProcID(aggregateID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        tappedProcesses = []
    }

    // MARK: - Tap setup

    private func startTap() throws {
        let description: CATapDescription
        switch source {
        case .ableton:
            let procs = Self.processObjects(bundlePrefix: Self.abletonBundleID)
            guard !procs.isEmpty else {
                status = "Waiting for Ableton Live…"
                return
            }
            tappedProcesses = Set(procs)
            description = CATapDescription(stereoMixdownOfProcesses: procs)
            description.bundleIDs = [Self.abletonBundleID]
            description.isProcessRestoreEnabled = true
        case .system:
            let own = Self.processObject(pid: getpid()).map { [$0] } ?? []
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: own)
        }
        description.uuid = UUID()
        description.name = "audio_monitor Tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "Creating process tap")
        tapID = tap

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "audio_monitor",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &agg), "Creating aggregate device")
        aggregateID = agg

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = Self.address(kAudioTapPropertyFormat)
        try check(AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &format), "Reading tap format")
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48_000
        formatDescription = "\(format.mChannelsPerFrame)ch " +
            ((format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 ? "non-interleaved" : "interleaved") +
            " \(Int(format.mSampleRate))Hz"

        // Small IO buffer = low latency. The IO proc does almost nothing, so this is cheap.
        var frames = ioBufferFrames
        addr = Self.address(kAudioDevicePropertyBufferFrameSize)
        AudioObjectSetPropertyData(agg, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)

        loudness.configure(sampleRate: sampleRate) // IO proc not running yet → safe

        let ring = self.ring, loudness = self.loudness, recorder = self.recorder
        unowned(unsafe) let owner = self // outlives the IO proc (stop() runs before deinit)
        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, agg, nil) { _, input, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let n = abl.count
            owner.lastLayout.store(n * 10000 + (n > 0 ? Int(abl[n - 1].mNumberChannels) * 100 : 0)
                         + (n > 1 ? Int(abl[n - 2].mNumberChannels) : 0), ordering: .relaxed)
            guard let stereo = StereoInput(abl) else { return }
            ring.write(stereo)
            loudness.process(stereo)
            recorder.process(stereo)
        }, "Creating IO proc")
        ioProcID = procID
        try check(AudioDeviceStart(agg, procID), "Starting capture")

        let rate = sampleRate >= 1000 ? "\(Int(sampleRate / 1000)) kHz" : ""
        status = "Capturing \(source.rawValue) · \(rate)"
    }

    // MARK: - Listeners (Ableton starting/quitting, output device changes)

    private func installListeners() {
        guard !listenersInstalled else { return }
        listenersInstalled = true
        let system = AudioObjectID(kAudioObjectSystemObject)

        var procList = Self.address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(system, &procList, .main) { [weak self] _, _ in
            guard let self, self.source == .ableton else { return }
            let now = Set(Self.processObjects(bundlePrefix: Self.abletonBundleID))
            if now != self.tappedProcesses { self.start() }
        }

        var defaultOut = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(system, &defaultOut, .main) { [weak self] _, _ in
            self?.start()
        }
    }

    // MARK: - Core Audio helpers

    private func check(_ status: OSStatus, _ what: String) throws {
        if status != noErr { throw CoreAudioError(what: what, status: status) }
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func processObjects(bundlePrefix: String) -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { bundleID(of: $0)?.hasPrefix(bundlePrefix) == true }
    }

    static func bundleID(of process: AudioObjectID) -> String? {
        var addr = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func processObject(pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return st == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func defaultOutputDeviceUID() throws -> String {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device)
        if st != noErr { throw CoreAudioError(what: "Reading default output device", status: st) }

        addr = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        st = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &uid)
        guard st == noErr, let uid else { throw CoreAudioError(what: "Reading output device UID", status: st) }
        return uid.takeRetainedValue() as String
    }
}
