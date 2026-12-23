import CoreMedia
import Foundation

/// Conversions between `EncodedFrame` and Core Media.
enum H264Samples {
    static let nalUnitLengthSize: Int32 = 4

    static func formatDescription(for sets: H264ParameterSets) throws -> CMVideoFormatDescription {
        // Core Media reads the pointers it is given, so empty sets, which have
        // none, are turned away here.
        guard !sets.sequence.isEmpty, !sets.picture.isEmpty else { throw NearglassError.malformedMessage }
        var description: CMVideoFormatDescription?
        let sequence = [UInt8](sets.sequence), picture = [UInt8](sets.picture)
        let status = sequence.withUnsafeBufferPointer { sequence in
            picture.withUnsafeBufferPointer { picture in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: 2,
                    parameterSetPointers: [sequence.baseAddress!, picture.baseAddress!],
                    parameterSetSizes: [sequence.count, picture.count],
                    nalUnitHeaderLength: nalUnitLengthSize,
                    formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { throw NearglassError.videoToolbox(status) }
        return description
    }

    static func parameterSets(of format: CMFormatDescription) throws -> H264ParameterSets {
        func parameterSet(_ index: Int) throws -> Data {
            var bytes: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let bytes else { throw NearglassError.videoToolbox(status) }
            return Data(bytes: bytes, count: size)
        }
        return H264ParameterSets(sequence: try parameterSet(0), picture: try parameterSet(1))
    }

    /// Wraps the picture into a sample buffer with no timing: decoders and
    /// display layers handle it as soon as it comes.
    static func sampleBuffer(for data: Data, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        guard !data.isEmpty else { throw NearglassError.malformedMessage }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw NearglassError.videoToolbox(status) }
        status = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard status == noErr else { throw NearglassError.videoToolbox(status) }

        var sample: CMSampleBuffer?
        var size = data.count
        status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw NearglassError.videoToolbox(status) }
        return sample
    }
}
