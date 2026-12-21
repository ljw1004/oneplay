import AVFoundation
import XCTest
@testable import OnePlayMusic

final class PCMOutputTests: XCTestCase {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!

    /// The expected stream is computed independently of the callback's block sizes.
    func testLastSampleEdits() throws {
        let n = 65536
        let a = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)))
        let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)))
        for ch in 0..<2 {
            for i in 0..<n {
                a.floatChannelData![ch][i] = Float((i * 7 + ch) % 997) / 1000
                b.floatChannelData![ch][i] = -Float((i * 31 + ch) % 991) / 1000
            }
        }
        for edit in [n-300, n-87, n-86, n, n+1] {
            let output = PCMOutput()
            XCTAssertTrue(output.copy(a, frames: 0..<n, at: 0))
            XCTAssertTrue(output.copy(b, frames: 0..<n, at: Int64(n)))
            XCTAssertTrue(output.publish(end: Int64(n), prefix: n, mix: 88))
            let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n*2)))
            let data = try XCTUnwrap(rendered.floatChannelData)
            XCTAssertEqual(output.render(edit, data[0], data[1]), edit)
            let stopped = output.publish(end: Int64(n), stop: true)
            XCTAssertEqual(stopped, edit <= n-87)
            let count = edit + output.render(2*n-edit, data[0]+edit, data[1]+edit)
            XCTAssertEqual(count, stopped ? n : 2*n-88)
            XCTAssertEqual(output.ended, stopped)
            for ch in 0..<2 {
                for i in 0..<count {
                    let j = i - (n-88)
                    let expected: Float
                    if stopped || j < 0 { expected = a.floatChannelData![ch][i] }
                    else if i >= n { expected = b.floatChannelData![ch][j] }
                    else {
                        let gain = Float(j)/87
                        expected = a.floatChannelData![ch][i] * (1-gain) + b.floatChannelData![ch][j] * gain
                    }
                    if data[ch][i] != expected { return XCTFail("Mismatch at frame \(i) channel \(ch), edit \(edit)") }
                }
            }
        }
    }

    /// A callback that found no B must leave the media position at EOF. A new
    /// target can replace the old one in the same space up to its first sample.
    func testWaitRedirectAndClock() throws {
        let output = PCMOutput()
        let signal = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        let data = try XCTUnwrap(signal.floatChannelData)
        for ch in 0..<2 { data[ch].update(repeating: Float(ch+1), count: 4096) }
        XCTAssertTrue(output.copy(signal, frames: 0..<128, at: 0))
        output.publish(end: 128)
        XCTAssertEqual(output.render(256, data[0], data[1]), 128)
        XCTAssertEqual(output.render(256, data[0], data[1]), 0)
        XCTAssertEqual(output.position, 128)
        XCTAssertTrue(output.copy(signal, frames: 0..<256, at: 128))
        output.publish(end: 128, prefix: 256)
        XCTAssertTrue(output.publish(end: 128))
        data[0].update(repeating: -1, count: 256)
        XCTAssertTrue(output.copy(signal, frames: 0..<256, at: 128))
        output.publish(end: 128, prefix: 256)
        output.setPaused(true)
        XCTAssertEqual(output.render(256, data[0], data[1]), 0)
        output.setPaused(false)
        output.setDeadline(.now)
        XCTAssertEqual(output.render(256, data[0], data[1]), 0)
        XCTAssertFalse(output.claimed)
        output.setDeadline(nil)
        XCTAssertEqual(output.render(256, data[0], data[1]), 256)
        XCTAssertTrue(output.claimed)
        XCTAssertEqual(data[0][0], -1)
        XCTAssertEqual(output.position, 384)
    }

    /// Cross both the physical ring boundary and a partial overlap. Pausing
    /// after one incoming sample cannot rewind into the old tail on resume.
    func testWrappedPrefixAcrossPause() throws {
        let output = PCMOutput()
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
        let buffers = try XCTUnwrap(pcm.floatChannelData)
        for channel in 0..<2 { buffers[channel].update(repeating: 1, count: 44100) }
        var end: Int64 = 0
        for _ in 0..<25 {
            XCTAssertTrue(output.copy(pcm, frames: 0..<44100, at: end))
            end += 44100
            output.publish(end: end)
            XCTAssertEqual(output.render(44100, buffers[0], buffers[1]), 44100)
        }
        XCTAssertTrue(output.copy(pcm, frames: 0..<44080, at: end))
        end += 44080
        for channel in 0..<2 { buffers[channel].update(repeating: -1, count: 1024) }
        XCTAssertTrue(output.copy(pcm, frames: 0..<1024, at: end))
        output.publish(end: end, prefix: 1024, mix: 88)
        XCTAssertEqual(output.render(44080-86, buffers[0], buffers[1]), 44080-86)
        XCTAssertTrue(output.claimed)
        XCTAssertEqual(output.position, end+2)
        output.setPaused(true)
        XCTAssertEqual(output.render(128, buffers[0], buffers[1]), 0)
        output.setPaused(false)
        XCTAssertEqual(output.render(1024, buffers[0], buffers[1]), 1022)
        for i in 0..<86 {
            XCTAssertEqual(buffers[0][i], 1-2*Float(i+2)/87, accuracy: 0.000001)
        }
        XCTAssertEqual(buffers[1][1021], -1)
    }
}
