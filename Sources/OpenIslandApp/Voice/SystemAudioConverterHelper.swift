import AVFoundation
import Foundation

enum SystemAudioConverterHelper {
    /// Runs one convert pass; the input block supplies `sourceBuffer` once, then `.noDataNow`.
    static func convertOnce(
        converter: AVAudioConverter,
        sourceBuffer: AVAudioPCMBuffer,
        outBuffer: AVAudioPCMBuffer
    ) -> Int {
        var inputDelivered = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, status in
            if inputDelivered {
                status.pointee = .noDataNow
                return nil
            }
            inputDelivered = true
            status.pointee = .haveData
            return sourceBuffer
        }
        guard status != .error, error == nil else { return 0 }
        return Int(outBuffer.frameLength)
    }

    static func monoFloat32Format(sampleRate: Double) -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )
    }
}