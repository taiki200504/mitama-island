import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import OpenIslandApp

@Suite struct EarshotAudioMixTests {
    @Test("Summed samples clip at full scale")
    func sumWithClip() {
        let mic: [Float] = [0.5, -0.5, 0.1]
        let system: [Float] = [0.6, -0.6, 0.2]
        let mixed = EarshotAudioMix.sumWithClip(microphone: mic, system: system)
        #expect(mixed == [1, -1, 0.3])
    }

    @Test("Short system audio is treated as silence for the tail")
    func systemUnderrunPadsSilence() {
        let mic: [Float] = [0.2, 0.3, 0.4]
        let system: [Float] = [0.1]
        let mixed = EarshotAudioMix.sumWithClip(microphone: mic, system: system)
        #expect(mixed == [0.3, 0.3, 0.4])
    }

    @Test("Interleaved stereo is downmixed to mono")
    func monoFromStereoBufferList() {
        let frames = 2
        let channels = 2
        var storage: [Float] = [1, 0, 0, 1]
        var bufferList = AudioBufferList()
        bufferList.mNumberBuffers = 1
        storage.withUnsafeMutableBufferPointer { raw in
            bufferList.mBuffers.mNumberChannels = UInt32(channels)
            bufferList.mBuffers.mDataByteSize = UInt32(raw.count * MemoryLayout<Float>.size)
            bufferList.mBuffers.mData = UnsafeMutableRawPointer(raw.baseAddress)
            let mono = withUnsafePointer(to: bufferList) { ptr in
                EarshotAudioMix.monoFloatSamples(from: ptr, frames: frames, channelsPerFrame: channels)
            }
            #expect(mono.count == frames)
            #expect(abs(mono[0] - 0.5) < 0.0001)
            #expect(abs(mono[1] - 0.5) < 0.0001)
        }
    }
}

@Suite struct SystemOutputTapTests {
    @Test("Aggregate device plist wires the subtap uid and drift compensation")
    func aggregateDescriptionShape() {
        let uid = "tap-uid-example"
        let tapEntry = SystemOutputCapture.aggregateTapEntry(subTapUID: uid)
        #expect(tapEntry[kAudioSubTapUIDKey] as? String == uid)
        #expect(tapEntry[kAudioSubTapDriftCompensationKey] as? Bool == true)

        let description = SystemOutputCapture.aggregateDeviceDescription(
            name: "test",
            deviceUID: "device",
            subTapUID: uid
        )
        #expect(description[kAudioAggregateDeviceIsPrivateKey] as? Bool == true)
        #expect(description[kAudioAggregateDeviceTapAutoStartKey] as? Bool == true)
        let taps = description[kAudioAggregateDeviceTapListKey] as? [[String: Any]]
        #expect(taps?.count == 1)
        #expect(taps?.first?[kAudioSubTapUIDKey] as? String == uid)
    }

    @Test("Teardown destroys the aggregate device before the process tap")
    func destroyOrder() {
        var events: [String] = []
        SystemOutputCapture.performDestroy(
            tapID: 10,
            aggregateID: 20,
            destroyAggregate: { id in
                #expect(id == 20)
                events.append("aggregate")
            },
            destroyTap: { id in
                #expect(id == 10)
                events.append("tap")
            }
        )
        #expect(events == ["aggregate", "tap"])
    }

    @Test("Fresh capture is inactive until started")
    func inactiveUntilStarted() {
        let capture = SystemOutputCapture()
        #expect(!capture.isActive)
        capture.stop()
        #expect(!capture.isActive)
    }

    @Test("Mixing flag turns off immediately without stopping the instance")
    func mixingFlagImmediateOff() {
        let capture = SystemOutputCapture()
        capture.setMixingEnabled(true)
        #expect(capture.shouldMix())
        capture.setMixingEnabled(false)
        #expect(!capture.shouldMix())
    }
}

@Suite struct SystemAudioFloatRingTests {
    @Test("Overflow drops excess writes; consumer skips to target fill on read")
    func overflowDropsAndConsumerSkips() {
        let ring = SystemAudioFloatRing(capacity: 10, targetFill: 4)
        let first = [Float](repeating: 1, count: 8)
        first.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: first.count) }
        let second = [Float](repeating: 2, count: 8)
        second.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: second.count) }
        #expect(ring.availableSamples == 10)
        var out = [Float](repeating: -1, count: 2)
        out.withUnsafeMutableBufferPointer { raw in
            #expect(ring.read(into: raw.baseAddress!, count: 2) == 2)
        }
        #expect(ring.availableSamples == 2)
    }

    @Test("Producer and consumer race never corrupts order (no producer-side readIndex move)")
    func concurrentProducerConsumerKeepsOrder() async {
        let ring = SystemAudioFloatRing(capacity: 256, targetFill: 64)
        let total = 400_000
        let producer = Task.detached {
            var next: Float = 1
            var chunk = [Float](repeating: 0, count: 37)
            while Int(next) <= total {
                let n = min(chunk.count, total - Int(next) + 1)
                for i in 0..<n { chunk[i] = next + Float(i) }
                chunk.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: n) }
                next += Float(n)
            }
        }
        let consumer = Task.detached { () -> Bool in
            var last: Float = 0
            var out = [Float](repeating: 0, count: 61)
            var idle = 0
            while idle < 200_000 {
                let got = out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 61) }
                if got == 0 { idle += 1; continue }
                idle = 0
                for i in 0..<got {
                    if out[i] <= last { return false }
                    last = out[i]
                }
                if Int(last) >= total { break }
            }
            return true
        }
        await producer.value
        #expect(await consumer.value)
    }

    @Test("Underrun read zero-pads without consuming future samples")
    func underrunZeroPads() {
        let ring = SystemAudioFloatRing(capacity: 8, targetFill: 4)
        let chunk: [Float] = [0.25, 0.5]
        chunk.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: chunk.count) }
        var out = [Float](repeating: -1, count: 4)
        out.withUnsafeMutableBufferPointer { raw in
            let read = ring.read(into: raw.baseAddress!, count: 4)
            #expect(read == 2)
        }
        #expect(out == [0.25, 0.5, 0, 0])
        #expect(ring.availableSamples == 0)
        chunk.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: chunk.count) }
        #expect(ring.availableSamples == 2)
    }
}

@Suite struct SystemAudioConverterHelperTests {
    @Test("Converter input block supplies one buffer then noDataNow")
    func converterSuppliesOnce() {
        guard let source = SystemAudioConverterHelper.monoFloat32Format(sampleRate: 44_100),
              let target = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let converter = AVAudioConverter(from: source, to: target),
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 512),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 1024) else {
            Issue.record("formats unavailable")
            return
        }
        sourceBuffer.frameLength = 512
        if let channel = sourceBuffer.floatChannelData?[0] {
            for index in 0..<512 { channel[index] = 0.5 }
        }
        var inputCalls = 0
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, status in
            inputCalls += 1
            if inputCalls == 1 {
                status.pointee = .haveData
                return sourceBuffer
            }
            status.pointee = .noDataNow
            return nil
        }
        #expect(status != .error)
        #expect(error == nil)
        #expect(inputCalls >= 2)
        #expect(outBuffer.frameLength > 0)

        outBuffer.frameLength = 0
        let produced = SystemAudioConverterHelper.convertOnce(
            converter: converter,
            sourceBuffer: sourceBuffer,
            outBuffer: outBuffer
        )
        #expect(produced > 0)
    }
}

@Suite struct SystemOutputMixingTests {
    private func micBuffer(frames: Int, rate: Double, value: Float) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { buffer.floatChannelData![0][i] = value }
        return buffer
    }

    private func feed(_ capture: SystemOutputCapture, count: Int, value: Float) {
        let samples = [Float](repeating: value, count: count)
        samples.withUnsafeBufferPointer { capture.ring.write(from: $0.baseAddress!, count: count) }
    }

    @Test("16 kHz ring satisfies a 4096-frame mic read")
    func sixteenKilohertzSatisfiesMicBlock() {
        let capture = SystemOutputCapture()
        #expect(capture.configureRing(sampleRate: 16_000))
        #expect(capture.ring.capacity >= 4096)
        #expect(capture.ring.targetFill >= 4096)
        feed(capture, count: 4096, value: 0.25)
        let mic = micBuffer(frames: 4096, rate: 16_000, value: 0)
        capture.mix(into: mic)
        let samples = mic.floatChannelData![0]
        #expect(samples[0] == 0.25)
        #expect(samples[4095] == 0.25)
    }

    @Test("A 4800-frame mix is split into maxIOFrames slices, not skipped")
    func oversizeMixIsSliced() {
        let capture = SystemOutputCapture(maxIOFrames: 4096)
        #expect(capture.configureRing(sampleRate: 48_000))
        feed(capture, count: 4800, value: 0.1)
        let mic = micBuffer(frames: 4800, rate: 48_000, value: 0)
        capture.mix(into: mic)
        let samples = mic.floatChannelData![0]
        #expect(abs(samples[0] - 0.1) < 0.0001)
        #expect(abs(samples[4095] - 0.1) < 0.0001)
        #expect(abs(samples[4096] - 0.1) < 0.0001)
        #expect(abs(samples[4799] - 0.1) < 0.0001)
        #expect(capture.didLogMixOversize)
    }

    @Test("After stop, mix is safe and leaves the mic untouched")
    func mixAfterStopIsSilent() {
        let capture = SystemOutputCapture(maxIOFrames: 4096)
        feed(capture, count: 2000, value: 0.5)
        capture.setMixingEnabled(false)
        capture.stop()
        #expect(!capture.isActive)
        let mic = micBuffer(frames: 4800, rate: 48_000, value: 0.2)
        capture.mix(into: mic)
        let samples = mic.floatChannelData![0]
        #expect(samples[0] == 0.2)
        #expect(samples[4799] == 0.2)
    }
}
