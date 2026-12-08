import AVFoundation
import CoreAudio
import Foundation
import OpenIslandSystemAudioAtomics
import os

/// Core Audio process tap + aggregate device for system output (macOS 14.4+).
final class SystemOutputCapture: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.mitama.island", category: "earshot")
    static let defaultMaxIOFrames = 16_384
    /// Mic tap `bufferSize` in `AmbientListenSession`; the ring must always be able to satisfy one block.
    static let micBlockFrames = 4096
    private static let maxSampleRate: Double = 384_000
    private static let ringSeconds: Double = 0.75
    private static let ringTargetSeconds: Double = 0.2

    let maxIOFrames: Int
    private let stateLock = NSLock()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapASBD = AudioStreamBasicDescription()
    private var outputPropertyListener: AudioObjectPropertyListenerBlock?

    // Allocated once for the object's lifetime and freed in deinit only, so the IOProc and
    // the mic tap never see freed memory. start()/stop() never free or swap these.
    let ring: SystemAudioFloatRing
    private let ioTapASBD: UnsafeMutablePointer<AudioStreamBasicDescription>
    private let scratchMono: UnsafeMutablePointer<Float>
    private let scratchMix: UnsafeMutablePointer<Float>

    // Only read by `ingest` while the IOProc runs; reassigned in start() before
    // AudioDeviceStart, after the previous IOProc has been stopped.
    private var converter: AVAudioConverter?
    private var sourcePCMBuffer: AVAudioPCMBuffer?
    private var convertedPCMBuffer: AVAudioPCMBuffer?

    private let mixingEnabled = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    private let loggedMixOversize = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    private let loggedIngestOversize = UnsafeMutablePointer<Bool>.allocate(capacity: 1)

    init(maxIOFrames: Int = SystemOutputCapture.defaultMaxIOFrames) {
        self.maxIOFrames = max(1, maxIOFrames)
        let ringMax = max(3 * self.maxIOFrames, Int(Self.maxSampleRate * Self.ringSeconds))
        ring = SystemAudioFloatRing(maxCapacity: ringMax)
        ioTapASBD = .allocate(capacity: 1)
        ioTapASBD.initialize(to: AudioStreamBasicDescription())
        scratchMono = .allocate(capacity: self.maxIOFrames)
        scratchMono.initialize(repeating: 0, count: self.maxIOFrames)
        scratchMix = .allocate(capacity: self.maxIOFrames)
        scratchMix.initialize(repeating: 0, count: self.maxIOFrames)
        sa_atomic_bool_init(mixingEnabled, false)
        sa_atomic_bool_init(loggedMixOversize, false)
        sa_atomic_bool_init(loggedIngestOversize, false)
        configureRing(sampleRate: 48_000)
    }

    deinit {
        ioTapASBD.deinitialize(count: 1)
        ioTapASBD.deallocate()
        scratchMono.deinitialize(count: maxIOFrames)
        scratchMono.deallocate()
        scratchMix.deinitialize(count: maxIOFrames)
        scratchMix.deallocate()
        mixingEnabled.deallocate()
        loggedMixOversize.deallocate()
        loggedIngestOversize.deallocate()
    }

    /// Capacity >= 3 IO blocks and 0.75 s; target fill >= one mic block. Idle only.
    @discardableResult
    func configureRing(sampleRate: Double) -> Bool {
        guard sampleRate > 0, sampleRate <= Self.maxSampleRate else { return false }
        let capacity = max(3 * maxIOFrames, Int(sampleRate * Self.ringSeconds))
        let target = min(capacity, max(Self.micBlockFrames, Int(sampleRate * Self.ringTargetSeconds)))
        ring.configure(capacity: capacity, targetFill: target)
        return true
    }

    var didLogMixOversize: Bool { sa_atomic_bool_load(loggedMixOversize) }

    var isActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return aggregateID != kAudioObjectUnknown
    }

    func shouldMix() -> Bool {
        sa_atomic_bool_load(mixingEnabled)
    }

    func setMixingEnabled(_ enabled: Bool) {
        sa_atomic_bool_store(mixingEnabled, enabled)
    }

    /// Builds the aggregate-device tap entry used after `AudioHardwareCreateProcessTap`.
    static func aggregateTapEntry(subTapUID: String) -> [String: Any] {
        [
            kAudioSubTapUIDKey: subTapUID,
            kAudioSubTapDriftCompensationKey: true,
        ]
    }

    static func aggregateDeviceDescription(name: String, deviceUID: String, subTapUID: String) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: deviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [] as [Any],
            kAudioAggregateDeviceTapListKey: [aggregateTapEntry(subTapUID: subTapUID)],
        ]
    }

    static func destroy(tapID: AudioObjectID, aggregateID: AudioObjectID) {
        guard #available(macOS 14.2, *) else { return }
        performDestroy(tapID: tapID, aggregateID: aggregateID) { id in
            _ = AudioHardwareDestroyAggregateDevice(id)
        } destroyTap: { id in
            _ = AudioHardwareDestroyProcessTap(id)
        }
    }

    static func excludedProcessObjects() -> [AudioObjectID] {
        guard let own = translatePIDToProcessObject(pid: getpid()) else { return [] }
        return [own]
    }

    static func translatePIDToProcessObject(pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processObject = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var inputPID = pid
        let status = withUnsafePointer(to: &inputPID) { pidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                pidPointer,
                &size,
                &processObject
            )
        }
        guard status == noErr, processObject != kAudioObjectUnknown else { return nil }
        return processObject
    }

    static func tapStreamDescription(tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        guard tapID != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, asbd.mSampleRate > 0 else { return nil }
        return asbd
    }

    /// Aggregate device is torn down before the process tap.
    static func performDestroy(
        tapID: AudioObjectID,
        aggregateID: AudioObjectID,
        destroyAggregate: (AudioObjectID) -> Void,
        destroyTap: (AudioObjectID) -> Void
    ) {
        if aggregateID != kAudioObjectUnknown {
            destroyAggregate(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            destroyTap(tapID)
        }
    }

    func start(
        targetFormat: AVAudioFormat,
        onDefaultOutputChanged: @escaping @Sendable () -> Void
    ) -> Bool {
        guard #available(macOS 14.4, *) else { return false }
        let wasMixing = shouldMix()
        // Mic tap must stop pulling before the previous capture is torn down.
        setMixingEnabled(false)
        stop()
        defer { setMixingEnabled(wasMixing) }

        guard configureRing(sampleRate: targetFormat.sampleRate) else {
            Self.logger.notice("system output tap unavailable (sample rate); microphone only")
            return false
        }

        let excluded = Self.excludedProcessObjects()
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        description.name = "Mitama Island earshot system mix"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &newTapID)
        guard tapStatus == noErr else {
            Self.logger.notice("system output tap unavailable (create tap status=\(tapStatus, privacy: .public)); microphone only")
            return false
        }

        guard let tapASBD = Self.tapStreamDescription(tapID: newTapID) else {
            AudioHardwareDestroyProcessTap(newTapID)
            Self.logger.notice("system output tap unavailable (tap format); microphone only")
            return false
        }

        let aggregateUID = "com.mitama.island.earshot.\(UUID().uuidString)"
        let aggregateDescription = Self.aggregateDeviceDescription(
            name: "Mitama Island earshot system audio",
            deviceUID: aggregateUID,
            subTapUID: description.uuid.uuidString
        )

        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary,
            &newAggregateID
        )
        guard aggregateStatus == noErr else {
            AudioHardwareDestroyProcessTap(newTapID)
            Self.logger.notice("system output tap unavailable (aggregate status=\(aggregateStatus, privacy: .public)); microphone only")
            return false
        }

        guard let monoSource = SystemAudioConverterHelper.monoFloat32Format(sampleRate: tapASBD.mSampleRate) else {
            Self.destroy(tapID: newTapID, aggregateID: newAggregateID)
            Self.logger.notice("system output tap unavailable (buffer prep); microphone only")
            return false
        }

        var newConverter: AVAudioConverter?
        var newSourceBuffer: AVAudioPCMBuffer?
        var newConvertedBuffer: AVAudioPCMBuffer?
        let needsConvert = monoSource.sampleRate != targetFormat.sampleRate
            || monoSource.channelCount != targetFormat.channelCount
        if needsConvert {
            newConverter = AVAudioConverter(from: monoSource, to: targetFormat)
            newSourceBuffer = AVAudioPCMBuffer(
                pcmFormat: monoSource,
                frameCapacity: AVAudioFrameCount(maxIOFrames)
            )
            let outCapacity = AVAudioFrameCount(
                Double(maxIOFrames) * targetFormat.sampleRate / monoSource.sampleRate + 2
            )
            newConvertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity)
            guard newConverter != nil, newSourceBuffer != nil, newConvertedBuffer != nil else {
                Self.destroy(tapID: newTapID, aggregateID: newAggregateID)
                Self.logger.notice("system output tap unavailable (converter); microphone only")
                return false
            }
        }

        // The previous IOProc has been stopped by `stop()` above, so these are not read concurrently.
        stateLock.lock()
        self.tapASBD = tapASBD
        ioTapASBD.pointee = tapASBD
        converter = newConverter
        sourcePCMBuffer = newSourceBuffer
        convertedPCMBuffer = newConvertedBuffer
        sa_atomic_bool_store(loggedMixOversize, false)
        sa_atomic_bool_store(loggedIngestOversize, false)
        ring.reset()
        self.tapID = newTapID
        self.aggregateID = newAggregateID
        stateLock.unlock()

        installOutputDeviceListener(onDefaultOutputChanged: onDefaultOutputChanged)

        var newIOProcID: AudioDeviceIOProcID?
        let capture = self
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
            &newIOProcID, newAggregateID, nil
        ) { _, inputData, _, _, _ in
            capture.ingest(bufferList: inputData)
        }
        guard ioStatus == noErr, let newIOProcID else {
            stop()
            Self.logger.notice("system output tap unavailable (IO proc); microphone only")
            return false
        }

        let startStatus = AudioDeviceStart(newAggregateID, newIOProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(newAggregateID, newIOProcID)
            stop()
            Self.logger.notice("system output tap unavailable (device start); microphone only")
            return false
        }

        stateLock.lock()
        self.ioProcID = newIOProcID
        stateLock.unlock()

        Self.logger.notice(
            "system output tap active rate=\(tapASBD.mSampleRate, privacy: .public) ch=\(tapASBD.mChannelsPerFrame, privacy: .public)"
        )
        return true
    }

    /// Callers with a live mic tap must `setMixingEnabled(false)` first.
    /// The IOProc is stopped and destroyed before anything is reset; no buffer is freed here.
    func stop() {
        removeOutputDeviceListener()

        stateLock.lock()
        let aggregate = aggregateID
        let proc = ioProcID
        let tap = tapID
        ioProcID = nil
        aggregateID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
        stateLock.unlock()

        if aggregate != kAudioObjectUnknown, let proc {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        Self.destroy(tapID: tap, aggregateID: aggregate)

        // IOProc is gone; drop stale audio so a later read sees silence.
        ring.reset()
        converter = nil
        sourcePCMBuffer = nil
        convertedPCMBuffer = nil
    }

    /// Pulls system audio aligned to `micBuffer`'s frame length (zero-filled if underrun).
    /// Works in `maxIOFrames` slices so any buffer length is mixed.
    func mix(into micBuffer: AVAudioPCMBuffer) {
        guard let channels = micBuffer.floatChannelData else { return }
        let needed = Int(micBuffer.frameLength)
        guard needed > 0 else { return }
        if needed > maxIOFrames, !sa_atomic_bool_load(loggedMixOversize) {
            sa_atomic_bool_store(loggedMixOversize, true)
            Self.logger.notice("mic buffer \(needed, privacy: .public) frames > maxIOFrames; mixing in slices")
        }

        let mic = channels[0]
        var offset = 0
        while offset < needed {
            let chunk = min(maxIOFrames, needed - offset)
            _ = ring.read(into: scratchMix, count: chunk)
            for frame in 0..<chunk {
                mic[offset + frame] = min(max(mic[offset + frame] + scratchMix[frame], -1), 1)
            }
            offset += chunk
        }
        let channelCount = Int(micBuffer.format.channelCount)
        if channelCount > 1 {
            for channel in 1..<channelCount {
                let dest = channels[channel]
                for frame in 0..<needed {
                    dest[frame] = mic[frame]
                }
            }
        }
    }

    private func ingest(bufferList: UnsafePointer<AudioBufferList>) {
        let tapASBD = ioTapASBD.pointee
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: bufferList)
        )
        guard let firstData = buffers.first?.mData else { return }
        let samples = UnsafePointer(firstData.assumingMemoryBound(to: Float.self))

        let bytesPerFrame = max(1, Int(tapASBD.mBytesPerFrame))
        let frames = Int(buffers[0].mDataByteSize) / bytesPerFrame
        guard frames > 0 else { return }
        if frames > maxIOFrames, !sa_atomic_bool_load(loggedIngestOversize) {
            sa_atomic_bool_store(loggedIngestOversize, true)
            Self.logger.notice("tap buffer \(frames, privacy: .public) frames > maxIOFrames; ingesting in slices")
        }

        let channels = max(1, Int(tapASBD.mChannelsPerFrame))
        var offset = 0
        while offset < frames {
            let chunk = min(maxIOFrames, frames - offset)
            downmixToMono(
                samples: samples + offset * channels,
                frames: chunk,
                channelsPerFrame: channels,
                destination: scratchMono
            )
            ingestMonoChunk(frames: chunk)
            offset += chunk
        }
    }

    private func ingestMonoChunk(frames: Int) {
        if let converter,
           let sourcePCMBuffer,
           let convertedPCMBuffer,
           let dst = sourcePCMBuffer.floatChannelData {
            sourcePCMBuffer.frameLength = AVAudioFrameCount(frames)
            for index in 0..<frames {
                dst[0][index] = scratchMono[index]
            }
            let produced = SystemAudioConverterHelper.convertOnce(
                converter: converter,
                sourceBuffer: sourcePCMBuffer,
                outBuffer: convertedPCMBuffer
            )
            guard produced > 0, let out = convertedPCMBuffer.floatChannelData else { return }
            ring.write(from: out[0], count: produced)
            return
        }
        ring.write(from: scratchMono, count: frames)
    }

    private func downmixToMono(
        samples: UnsafePointer<Float>,
        frames: Int,
        channelsPerFrame: Int,
        destination: UnsafeMutablePointer<Float>
    ) {
        if channelsPerFrame == 1 {
            for frame in 0..<frames {
                destination[frame] = samples[frame]
            }
            return
        }

        for frame in 0..<frames {
            var sum: Float = 0
            let base = frame * channelsPerFrame
            for channel in 0..<channelsPerFrame {
                sum += samples[base + channel]
            }
            destination[frame] = sum / Float(channelsPerFrame)
        }
    }

    private func installOutputDeviceListener(onDefaultOutputChanged: @escaping @Sendable () -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            onDefaultOutputChanged()
        }
        outputPropertyListener = listener
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            listener
        )
    }

    private func removeOutputDeviceListener() {
        guard outputPropertyListener != nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if let outputPropertyListener {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main,
                outputPropertyListener
            )
        }
        outputPropertyListener = nil
    }
}