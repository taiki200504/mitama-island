import AVFoundation
import CoreAudio
import Foundation

/// Mic plus system-output samples before they reach `SegmentWriter`.
enum EarshotAudioMix {
    /// Equal-power sum with hard clip at ±1. `system` may be shorter; missing frames count as silence.
    static func sumWithClip(microphone: [Float], system: [Float]) -> [Float] {
        let count = microphone.count
        guard count > 0 else { return [] }
        var out = [Float]()
        out.reserveCapacity(count)
        for index in 0..<count {
            let systemSample = index < system.count ? system[index] : 0
            let mixed = microphone[index] + systemSample
            out.append(min(max(mixed, -1), 1))
        }
        return out
    }

    static func write(_ samples: [Float], into buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let frames = min(Int(buffer.frameLength), samples.count)
        for frame in 0..<frames {
            channels[0][frame] = samples[frame]
        }
        if frames < Int(buffer.frameLength) {
            for frame in frames..<Int(buffer.frameLength) {
                channels[0][frame] = 0
            }
        }
    }

    /// Mono float samples from the aggregate device's input buffer list (interleaved or mono).
    static func monoFloatSamples(
        from bufferList: UnsafePointer<AudioBufferList>,
        frames: Int,
        channelsPerFrame: Int
    ) -> [Float] {
        guard frames > 0, channelsPerFrame > 0 else { return [] }
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: bufferList)
        )
        guard let firstData = buffers.first?.mData else { return [] }

        if channelsPerFrame == 1 {
            let samples = firstData.assumingMemoryBound(to: Float.self)
            return (0..<frames).map { samples[$0] }
        }

        let samples = firstData.assumingMemoryBound(to: Float.self)
        var mono = [Float]()
        mono.reserveCapacity(frames)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channelsPerFrame {
                sum += samples[frame * channelsPerFrame + channel]
            }
            mono.append(sum / Float(channelsPerFrame))
        }
        return mono
    }
}