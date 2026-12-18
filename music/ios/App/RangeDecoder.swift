import AVFoundation
import AudioToolbox

/// Core Audio makes synchronous compressed-byte reads. The successor worker hands this decoder to
/// playback only after its last prefix read. Exactly one worker owns the cursor at any time.
final class MP3RangeDecoder {
    typealias Read = (Int64, Int) -> PlaybackResult<Data>
    private final class Source {
        let length: Int64
        let read: Read
        let tailBlockStart: Int64
        var failure: PlaybackFailure?
        var readingPCM = false
        var audioReadEnd: Int64?
        init(_ length: Int64, tailBlockStart: Int64, read: @escaping Read) {
            self.length = length
            self.tailBlockStart = tailBlockStart
            self.read = read
        }
    }
    private let source: Source
    private var audio: AudioFileID?
    private var decoder: ExtAudioFileRef?
    private var nativeRate: Double = 44100
    private var nextFrame: Int64 = 0
    struct Length: Codable, Equatable {
        let frames: Int64
        let estimated: Bool
        static let unknown = Length(frames: 0, estimated: true)
    }
    private(set) var length = Length.unknown
    private var pendingTail: AVAudioPCMBuffer?
    let format: AVAudioFormat
    var frames: Int64 { length.frames }
    /// Observed compressed-audio progress since opening or the most recent seek.
    var audioReadEnd: Int64? { source.audioReadEnd }
    private(set) var hasDeclaredTiming = false

    private init(source: Source, format: AVAudioFormat) {
        self.source = source
        self.format = format
    }

    /// Keep ownership of partially opened Core Audio handles until the result is known.
    static func open(bytes: Int64, knownLength: Length = .unknown, typeHint: AudioFileTypeID = kAudioFileMP3Type,
                     tailBlockStart: Int64? = nil, read: @escaping Read) -> PlaybackResult<MP3RangeDecoder> {
        guard bytes != 0 else { return .failure(.unreadable) }
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) else {
            return .failure(.failed("CD audio format unavailable"))
        }
        let source = Source(bytes, tailBlockStart: tailBlockStart ?? bytes, read: read)
        return MP3RangeDecoder(source: source, format: stereo).configure(typeHint, knownLength)
    }

    private func configure(_ typeHint: AudioFileTypeID, _ knownLength: Length) -> PlaybackResult<MP3RangeDecoder> {
        let opened = AudioFileOpenWithCallbacks(Unmanaged.passUnretained(source).toOpaque(), { ctx, offset, requested, dest, actual in
            let source = Unmanaged<Source>.fromOpaque(ctx).takeUnretainedValue()
            actual.pointee = 0
            // Core Audio can call back again before returning its OSStatus. Keep the original failure.
            guard source.failure == nil else { return kAudioFileUnspecifiedError }
            let n = min(Int64(requested), max(0, source.length - offset))
            guard n > 0 else { return noErr }
            switch source.read(offset, Int(n)) {
            case .failure(let reason):
                source.failure = reason
                return kAudioFileUnspecifiedError
            case .success(let data):
                guard data.count == n else {
                    source.failure = .failed("Short range")
                    return kAudioFileUnspecifiedError
                }
                // Only PCM reads advance the refill cursor. Header rereads cannot move it back,
                // and a standalone probe of the final block cannot move it to EOF.
                if source.readingPCM, offset < source.tailBlockStart {
                    source.audioReadEnd = max(source.audioReadEnd ?? 0, min(offset + n, source.tailBlockStart))
                }
                data.copyBytes(to: dest.assumingMemoryBound(to: UInt8.self), count: data.count)
                actual.pointee = UInt32(data.count)
                return noErr
            }
        }, nil, { ctx in Unmanaged<Source>.fromOpaque(ctx).takeUnretainedValue().length }, nil,
        typeHint, &audio)
        if let failure = check(opened) { return .failure(failure) }
        var timing = AudioFilePacketTableInfo()
        var timingBytes = UInt32(MemoryLayout.size(ofValue: timing))
        if AudioFileGetProperty(audio!, kAudioFilePropertyPacketTableInfo, &timingBytes, &timing) == noErr {
            // ExtAudioFile already excludes declared priming and remainder from the decoded timeline.
            hasDeclaredTiming = timing.mPrimingFrames > 0 || timing.mRemainderFrames > 0
        }
        if let failure = check(ExtAudioFileWrapAudioFileID(audio!, false, &decoder)) { return .failure(failure) }
        var native = AudioStreamBasicDescription()
        var formatBytes = UInt32(MemoryLayout.size(ofValue: native))
        if let failure = check(ExtAudioFileGetProperty(decoder!, kExtAudioFileProperty_FileDataFormat, &formatBytes, &native)) { return .failure(failure) }
        guard native.mSampleRate > 0, (1...2).contains(native.mChannelsPerFrame) else {
            return .failure(.unreadable)
        }
        nativeRate = native.mSampleRate
        // Asking ExtAudioFile for an exact length indexes every packet of an unindexed MP3.
        // Its packet table, when present, already gives the playable length excluding encoder padding.
        if !knownLength.estimated {
            length = knownLength
        } else if timing.mNumberValidFrames > 0, let valid = Int64(exactly: (Double(timing.mNumberValidFrames) * format.sampleRate / nativeRate).rounded()) {
            length = Length(frames: valid, estimated: false)
        } else {
            length = Length(frames: estimatedFrames(), estimated: true)
        }
        if let failure = check(ExtAudioFileSetProperty(decoder!, kExtAudioFileProperty_ClientDataFormat,
                                         UInt32(MemoryLayout<AudioStreamBasicDescription>.size), format.streamDescription)) { return .failure(failure) }
        return .success(self)
    }

    /// Core Audio refines this estimate as it sees ordinary playback packets.
    private func estimatedFrames() -> Int64 {
        var seconds: Double = 0
        var length = UInt32(MemoryLayout.size(ofValue: seconds))
        guard AudioFileGetProperty(audio!, kAudioFilePropertyEstimatedDuration, &length, &seconds) == noErr else { return 0 }
        return max(0, Int64(exactly: (seconds * format.sampleRate).rounded()) ?? 0)
    }

    #if DEBUG
    /// The explicit near-end audition needs a precise capture position even on unindexed recordings.
    func exactFramesForAudition() -> PlaybackResult<Int64> {
        var nativeFrames: Int64 = 0
        var length = UInt32(MemoryLayout.size(ofValue: nativeFrames))
        if let failure = check(ExtAudioFileGetProperty(decoder!, kExtAudioFileProperty_FileLengthFrames, &length, &nativeFrames)) { return .failure(failure) }
        guard let count = Int64(exactly: (Double(nativeFrames) * format.sampleRate / nativeRate).rounded()) else {
            return .failure(.failed("Invalid MP3 duration"))
        }
        return .success(count)
    }
    #endif

    /// Ask Apple's MP3 stream parser for a time-to-byte hint using only retained header bytes.
    /// This influences HTTP range sizing. ExtAudioFileSeek still positions the actual decoder.
    static func seekByte(seconds: Double, duration: Double, size: Int64, header: Data?) -> (offset: Int64, exact: Bool) {
        let fallback = Int64(exactly: (Double(size) * min(1, seconds / duration)).rounded(.down)) ?? size
        var parser: AudioFileStreamID?
        guard let header, !header.isEmpty,
              AudioFileStreamOpen(nil, { _,_,_,_ in }, { _,_,_,_,_ in }, kAudioFileMP3Type, &parser) == noErr,
              let parser else { return (fallback, false) }
        defer { AudioFileStreamClose(parser) }
        let status = header.withUnsafeBytes { AudioFileStreamParseBytes(parser, UInt32($0.count), $0.baseAddress!, []) }
        var format = AudioStreamBasicDescription()
        var length = UInt32(MemoryLayout.size(ofValue: format))
        guard status == noErr, AudioFileStreamGetProperty(parser, kAudioFileStreamProperty_DataFormat, &length, &format) == noErr,
              format.mFramesPerPacket > 0, let packet = Int64(exactly: (seconds * format.mSampleRate / Double(format.mFramesPerPacket)).rounded(.down))
        else { return (fallback, false) }
        var start: Int64 = 0, offset: Int64 = 0
        var flags = AudioFileStreamSeekFlags()
        length = UInt32(MemoryLayout.size(ofValue: start))
        guard AudioFileStreamGetProperty(parser, kAudioFileStreamProperty_DataOffset, &length, &start) == noErr,
              AudioFileStreamSeek(parser, packet, &offset, &flags) == noErr,
              start >= 0, start < size, offset >= 0, offset < size - start else { return (fallback, false) }
        return (start + offset, flags.isEmpty)
    }

    deinit {
        if let decoder { ExtAudioFileDispose(decoder) }
        if let audio { AudioFileClose(audio) }
    }

    /// The byte callback can explain an otherwise ambiguous codec rejection.
    private func check(_ status: OSStatus) -> PlaybackFailure? {
        source.failure ?? Self.decoderFailure(status)
    }

    /// Only known input failures justify skipping this recording. Resource, hardware
    /// and unknown errors leave the current track available for another attempt.
    static func decoderFailure(_ status: OSStatus) -> PlaybackFailure? {
        switch status {
        case noErr: return nil
        case kAudioFileInvalidFileError, kAudioFileInvalidChunkError, kAudioFileUnsupportedFileTypeError,
             kAudioFileUnsupportedDataFormatError, kAudioCodecBadDataError, kAudioCodecUnsupportedFormatError,
             kAudioConverterErr_InputSampleRateOutOfRange, kExtAudioFileError_InvalidDataFormat:
            return .unreadable
        default: return .failed("Audio decoder failed (\(status))")
        }
    }

    /// Cache misses resolve on the worker. The render thread only sees ready PCM.
    func decode(_ count: Int, at position: Int64? = nil) -> PlaybackResult<AVAudioPCMBuffer> {
        if let position {
            guard let frame = Int64(exactly: (Double(position) * nativeRate / format.sampleRate).rounded()) else {
                return .failure(.failed("Invalid seek position"))
            }
            if let failure = check(ExtAudioFileSeek(decoder!, frame)) { return .failure(failure) }
            source.audioReadEnd = nil
        }
        var n = UInt32(count)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n) else { return .failure(.failed("PCM allocation failed")) }
        pcm.frameLength = n
        source.readingPCM = true
        let status = ExtAudioFileRead(decoder!, &n, pcm.mutableAudioBufferList)
        source.readingPCM = false
        if let failure = check(status) { return .failure(failure) }
        pcm.frameLength = n
        nextFrame = (position ?? nextFrame) + Int64(n)
        if length.estimated {
            // Only samples actually decoded establish EOF. A seek past EOF can return zero immediately.
            if n == 0 && position != nil { length = Length(frames: estimatedFrames(), estimated: true) }
            else if n < count { length = Length(frames: nextFrame, estimated: false) }
            else { length = Length(frames: max(nextFrame, estimatedFrames()), estimated: true) }
        }
        if let failure = source.failure { return .failure(failure) }
        return .success(pcm)
    }

    /// Keep enough unscheduled PCM for the 150 ms trailing trim and the 88-frame overlap.
    /// Even if EOF falls exactly on a read boundary, the final buffer contains the real tail.
    func decodePlaybackChunk(_ count: Int, at position: Int64?) -> PlaybackResult<(AVAudioPCMBuffer, final: Bool)> {
        let hold = 6615 + 88
        let previous = position == nil ? pendingTail : nil
        let requested = previous == nil ? count + hold : count
        let fresh: AVAudioPCMBuffer
        switch decode(requested, at: position) {
        case .failure(let reason): return .failure(reason)
        case .success(let pcm): fresh = pcm
        }
        let n = Int(fresh.frameLength)
        let final = n < requested
        pendingTail = final ? nil : fresh
        if final && previous == nil { return .success((fresh, true)) }
        let head = previous == nil ? 0 : hold
        let body = final ? n : n - hold
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(head + body)) else {
            return .failure(.failed("PCM allocation failed"))
        }
        pcm.frameLength = pcm.frameCapacity
        for ch in 0..<Int(format.channelCount) {
            let out = pcm.floatChannelData![ch]
            if let previous {
                out.update(from: previous.floatChannelData![ch] + (Int(previous.frameLength) - hold), count: hold)
            }
            out.advanced(by: head).update(from: fresh.floatChannelData![ch], count: body)
        }
        return .success((pcm, final))
    }
}
