import AVFoundation
import Synchronization

/// One producer under PlaybackRun's lock, one real-time consumer. Only the consumer can
/// cross a join. It claims the prefix before touching it, so a writer that successfully
/// withdraws the offer may immediately reuse that space. The node retains this storage.
final class PCMOutput: @unchecked Sendable {
    // At most 8 seconds queued + one 4-second decoder chunk + a 12-second prefix.
    // Leave room for decoder tail retention and the 88 frames behind the mix cursor.
    private static let capacity = 26 * 44_100
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: 2 * capacity)
    private let read = Atomic<Int64>(0)
    private let cutoff = Atomic<UInt64>(.max)
    private let progress = Atomic<UInt64>(0)

    /// One indivisible publication. A's committed end, B's optional frame count,
    /// overlap and transport flags must all describe the same edit. The upper bits
    /// change on each offer so even two identical prefixes have distinct identities.
    private struct Schedule {
        var bits: UInt128
        static let pause: UInt128 = 1 << 96
        static let stop: UInt128 = 1 << 97
        static let ended: UInt128 = 1 << 98
        static let claimed: UInt128 = 1 << 99
        var end: Int64 { Int64(truncatingIfNeeded: bits) }
        var count: Int { Int(UInt32(truncatingIfNeeded: bits >> 64) & 0x00ff_ffff) }
        var mix: Int { Int(UInt8(truncatingIfNeeded: bits >> 88)) }
        var committed: Bool { bits & (Self.ended | Self.claimed) != 0 }
    }
    private let schedule = Atomic<UInt128>(0)
    private var serial: UInt128 = 0
    // Only the render thread accesses these, including when a mix spans callbacks.
    private var mixEnd: Int64 = 0
    private var mixCount = 0

    deinit { samples.deallocate() }

    var position: Int64 { read.load(ordering: .acquiring) }
    var claimed: Bool { schedule.load(ordering: .acquiring) & Schedule.claimed != 0 }
    var ended: Bool { schedule.load(ordering: .acquiring) & Schedule.ended != 0 }
    var lastRender: UInt64 { progress.load(ordering: .relaxed) }

    /// Update independently of a join. Already delivered device buffers cannot be recalled.
    func setPaused(_ paused: Bool) {
        if paused { _ = schedule.bitwiseOr(Schedule.pause, ordering: .acquiringAndReleasing) }
        else { _ = schedule.bitwiseAnd(~Schedule.pause, ordering: .acquiringAndReleasing) }
    }

    /// Dispatching the timer task may be late. The continuous clock includes sleep.
    func setDeadline(_ deadline: ContinuousClock.Instant?) {
        guard let deadline else { cutoff.store(.max, ordering: .releasing); return }
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let interval = ContinuousClock.now.duration(to: deadline).components
        let ns = interval.seconds * 1_000_000_000 + interval.attoseconds / 1_000_000_000
        cutoff.store(now + UInt64(max(0, ns)), ordering: .releasing)
    }

    /// Append only at the end of the committed region. Space behind the reader stays
    /// live for the final overlap. A full store is an invariant violation in the producer.
    func copy(_ pcm: AVAudioPCMBuffer, frames: Range<Int>, at frame: Int64) -> Bool {
        guard frame + Int64(frames.count) - position <= Self.capacity - 88,
              let data = pcm.floatChannelData else { return false }
        let offset = Int(frame % Int64(Self.capacity))
        let first = min(frames.count, Self.capacity - offset)
        for ch in 0..<2 {
            let base = samples + ch * Self.capacity
            let src = data[ch] + frames.lowerBound
            (base + offset).update(from: src, count: first)
            if first < frames.count { base.update(from: src + first, count: frames.count - first) }
        }
        return true
    }

    /// The worker acknowledges a claimed handoff only after promoting its anchor.
    /// Edits and readiness changes lose to a concurrent render claim or natural end.
    @discardableResult
    func publish(end: Int64, prefix: Int = 0, mix: Int = 0, stop: Bool = false, promoting: Bool = false) -> Bool {
        let old = Schedule(bits: schedule.load(ordering: .acquiring))
        if old.committed && !promoting { return false }
        serial &+= 1
        var bits = UInt128(end) | UInt128(prefix) << 64 | UInt128(mix) << 88
        bits |= (serial << 100) | (old.bits & Schedule.pause)
        if stop { bits |= Schedule.stop }
        return schedule.compareExchange(expected: old.bits, desired: bits, ordering: .acquiringAndReleasing).exchanged
    }

    /// AVAudioEngine supplies noninterleaved stereo buffers in decoder format.
    func makeNode(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { [self] silence, _, count, output in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            let frames = Int(count)
            let left = buffers[0].mData!.assumingMemoryBound(to: Float.self)
            let right = buffers[1].mData!.assumingMemoryBound(to: Float.self)
            let filled = render(frames, left, right)
            if filled < frames {
                (left + filled).update(repeating: 0, count: frames - filled)
                (right + filled).update(repeating: 0, count: frames - filled)
            }
            silence.pointee = ObjCBool(filled == 0)
            return noErr
        }
    }

    /// No locks, dispatch, ARC-owned sample objects or waits here. An edit can
    /// invalidate a proposal as the callback reaches it. Reload the winner before
    /// copying any of B. A's plain tail remains in the ring for a late withdrawal.
    func render(_ frames: Int, _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) -> Int {
        var frame = read.load(ordering: .relaxed)
        var written = 0
        var collisions = 0
        while true {
            let state = Schedule(bits: schedule.load(ordering: .acquiring))
            let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
            progress.store(now, ordering: .relaxed)
            if state.bits & (Schedule.pause | Schedule.ended) != 0 || now >= cutoff.load(ordering: .acquiring) { break }
            let remaining = Int(state.end - frame)
            let overlap = state.mix >= 2 && remaining >= state.mix - 1 ? state.mix : 0
            let solo = remaining - max(0, overlap - 1)
            if solo > 0 && written < frames {
                let offset = Int(frame % Int64(Self.capacity))
                let n = min(solo, frames - written, Self.capacity - offset)
                for ch in 0..<2 {
                    let base = samples + ch * Self.capacity
                    let dst = (ch == 0 ? left : right) + written
                    dst.update(from: base + offset, count: n)
                    let ramp = min(n, Int(mixEnd - frame))
                    if ramp > 0 {
                        for i in 0..<ramp {
                            let gain = Float(mixCount - Int(mixEnd - frame) + i) / Float(mixCount - 1)
                            let prior = (offset + i + Self.capacity - mixCount) % Self.capacity
                            dst[i] = base[prior] * (1 - gain) + dst[i] * gain
                        }
                    }
                }
                written += n
                frame += Int64(n)
                read.store(frame, ordering: .releasing)
                continue
            }
            let next: UInt128
            if remaining == 0 && state.bits & Schedule.stop != 0 {
                next = UInt128(frame) | Schedule.ended
            } else if written < frames && state.count > 0 && solo == 0 {
                next = UInt128(state.end + Int64(state.count)) | Schedule.claimed
            } else { break }
            if schedule.compareExchange(expected: state.bits, desired: next, ordering: .acquiringAndReleasing).exchanged {
                if next & Schedule.ended != 0 { break }
                mixCount = overlap
                mixEnd = state.end + Int64(overlap)
                // Publish B's cursor before checking Pause/expiry again. The
                // zero-gain frame was already emitted from A's solo tail.
                frame = state.end + (overlap > 0 ? 1 : 0)
                read.store(frame, ordering: .releasing)
            } else {
                collisions += 1
                if collisions >= 4 { break }
            }
        }
        return written
    }
}
