import Foundation
import AVFoundation
import LangCore

public enum PCMConverter {
    /// Resample mono Float32 samples to `targetRate` and quantize to signed 16-bit, clipping at full scale.
    public static func toInt16Mono(_ pcm: SpeechPCM, targetRate: Int) throws(EngineError) -> [Int16] {
        guard !pcm.samples.isEmpty else { return [] }
        let resampled = Double(targetRate) == pcm.sampleRate ? pcm.samples : try resample(pcm, to: Double(targetRate))
        return resampled.map { sample in
            let clipped = min(1, max(-1, sample.isNaN ? 0 : sample))
            return Int16((clipped * 32767).rounded())
        }
    }

    private static func resample(_ pcm: SpeechPCM, to targetRate: Double) throws(EngineError) -> [Float] {
        let failure = EngineError(.internalError, "could not convert the synthesized audio")
        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: pcm.sampleRate, channels: 1, interleaved: false),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat),
              let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(pcm.samples.count)),
              let inChannel = input.floatChannelData?[0]
        else { throw failure }
        pcm.samples.withUnsafeBufferPointer { inChannel.update(from: $0.baseAddress!, count: pcm.samples.count) }
        input.frameLength = AVAudioFrameCount(pcm.samples.count)

        let capacity = AVAudioFrameCount((Double(pcm.samples.count) * targetRate / pcm.sampleRate).rounded(.up)) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity),
              let outChannel = output.floatChannelData?[0]
        else { throw failure }

        var supplied = false
        var convertError: NSError?
        let status = converter.convert(to: output, error: &convertError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, convertError == nil else { throw failure }
        return Array(UnsafeBufferPointer(start: outChannel, count: Int(output.frameLength)))
    }
}
