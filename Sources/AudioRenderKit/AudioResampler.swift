import AVFoundation
import AudioCore
import Foundation

package enum AudioResampler {
    package static func resampleMono(_ samples: [Float], from sourceSR: Int, to targetSR: Int) throws -> [Float] {
        guard sourceSR > 0, targetSR > 0, !samples.isEmpty else {
            throw ProviderCapabilityError.invalidInput("Invalid audio sample rate or empty PCM")
        }
        guard let srcFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sourceSR), channels: 1, interleaved: false),
              let dstFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(targetSR), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw ProviderCapabilityError.invalidInput("Unable to initialize AVAudioConverter")
        }

        let inputFrames = AVAudioFrameCount(samples.count)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: inputFrames) else {
            throw ProviderCapabilityError.invalidInput("Unable to allocate input PCM buffer")
        }
        inputBuffer.frameLength = inputFrames
        samples.withUnsafeBufferPointer { src in
            if let dst = inputBuffer.floatChannelData?[0], let base = src.baseAddress {
                dst.update(from: base, count: samples.count)
            }
        }

        let ratio = Double(targetSR) / Double(sourceSR)
        let outputCapacity = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 64
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outputCapacity) else {
            throw ProviderCapabilityError.invalidInput("Unable to allocate output PCM buffer")
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if status == .error, let error {
            throw error
        }
        let count = Int(outputBuffer.frameLength)
        guard let channelData = outputBuffer.floatChannelData?[0], count > 0 else {
            return []
        }
        return Array(UnsafeBufferPointer(start: channelData, count: count))
    }
}
