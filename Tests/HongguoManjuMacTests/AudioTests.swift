import AudioDSP
import XCTest

/// Exercise the exact render callback with a simulated 48 kHz clock, without opening an output device.
final class AudioTests: XCTestCase {
    private func write(_ ring: OpaquePointer, _ frames: Int, left: Int16 = 16_384, right: Int16 = -8_192) {
        var pcm = [Int16](repeating: left, count: frames * 2)
        for i in stride(from: 1, to: pcm.count, by: 2) { pcm[i] = right }
        pcm.withUnsafeBytes { hg_write(ring, $0.baseAddress, $0.count) }
    }

    private func pull(_ ring: OpaquePointer, _ frames: Int) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: .nan, count: frames)
        var right = left
        hg_render(ring, &left, &right, frames)
        return (left, right)
    }

    private func maxStep(_ samples: [Float]) -> Float {
        zip(samples, samples.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
    }

    func testStableClockPreservesStereoSamplesAcrossRingWraps() throws {
        let ring = try XCTUnwrap(hg_create(1, 2_304, 0))
        defer { hg_destroy(ring) }
        let block = 256
        let prefill = 2_304 + block / 2
        var written = 0
        func left(_ i: Int) -> Int16 { Int16((37 * i) % 30_000 - 15_000) }
        func right(_ i: Int) -> Int16 { Int16((53 * i) % 11_000 - 5_000) }

        for tick in 0..<300 {
            let count = tick == 0 ? prefill : block
            let pcm = (written..<(written + count)).flatMap { [left($0), right($0)] }
            pcm.withUnsafeBytes { hg_write(ring, $0.baseAddress, $0.count) }
            written += count
            let output = pull(ring, block)
            if tick == 0 { continue } // ignore startup fade
            XCTAssertTrue((0..<block).allSatisfy { i in
                let frame = tick * block + i
                return output.left[i] == Float(left(frame)) / 32_768 &&
                    output.right[i] == Float(right(frame)) / 32_768
            }, "Unexpected PCM at block \(tick)")
        }
        let stats = hg_stats(ring)
        XCTAssertEqual(stats.received, UInt64(written))
        XCTAssertEqual(stats.underruns, 0)
        XCTAssertEqual(stats.resyncs, 0)
    }

    func testClockDriftAndPacketJitterStayBoundedForOneMinute() throws {
        // Without drift correction the faster source adds 7,680 frames and the slower one runs dry.
        let jitter = [0, 320, -192, 576, -448, 96, -352, 0]
        let packet = [Int16](repeating: 8_192, count: 1_024 * 2)
        let block = 256
        for rate in [47_872, 48_128] {
            let ring = try XCTUnwrap(hg_create(1, 2_304, 0))
            defer { hg_destroy(ring) }
            write(ring, 3_072, left: 8_192, right: 8_192)
            var nextPacket = 1
            var l = [Float](repeating: 0, count: block)
            var r = l
            for tick in 0..<(60 * 48_000 / block) {
                let clock = tick * block * rate / 48_000
                while nextPacket * 1_024 + jitter[nextPacket % jitter.count] <= clock {
                    packet.withUnsafeBytes { hg_write(ring, $0.baseAddress, $0.count) }
                    nextPacket += 1
                }
                hg_render(ring, &l, &r, block)
                guard l.last == 0.25 && r.last == 0.25 else {
                    return XCTFail("Dropout at block \(tick), source rate \(rate)")
                }
            }
            let stats = hg_stats(ring)
            XCTAssertEqual(stats.underruns, 0)
            XCTAssertEqual(stats.resyncs, 0)
            XCTAssertTrue((512...4_800).contains(stats.available))
        }
    }

    func testUnderrunFadesToSilenceAndReprimesWithoutStaleAudio() throws {
        let ring = try XCTUnwrap(hg_create(1, 2_304, 0))
        defer { hg_destroy(ring) }
        write(ring, 3_072)
        let samples = (0..<14).flatMap { _ in pull(ring, 256).left }
        XCTAssertEqual(samples[512], 0.5)
        XCTAssertTrue(samples.suffix(256).allSatisfy { $0 == 0 })
        XCTAssertLessThan(maxStep(samples), 0.005)
        XCTAssertEqual(hg_stats(ring).available, 0)

        write(ring, 1_024, left: -16_384)
        let waiting = pull(ring, 256)
        XCTAssertTrue((waiting.left + waiting.right).allSatisfy { $0 == 0 })
        write(ring, 2_048, left: -16_384)
        let resumed = pull(ring, 256).left
        XCTAssertTrue(resumed.allSatisfy { $0 <= 0 })
        XCTAssertLessThan(maxStep([0] + resumed), 0.005)
        XCTAssertEqual(resumed.last, -0.5)
        XCTAssertEqual(hg_stats(ring).underruns, 1)
    }

    func testBacklogResyncFadesBetweenOppositePolarities() throws {
        let ring = try XCTUnwrap(hg_create(1, 2_304, 0))
        defer { hg_destroy(ring) }
        write(ring, 3_072)
        let previous = pull(ring, 256).left
        write(ring, 12_288, left: -16_384)
        let next = pull(ring, 512).left
        XCTAssertEqual(previous.last, 0.5)
        XCTAssertEqual(next.last, -0.5)
        XCTAssertLessThan(maxStep(previous + next), 0.005)
        let stats = hg_stats(ring)
        XCTAssertEqual(stats.resyncs, 1)
        XCTAssertEqual(stats.underruns, 0)
        XCTAssertLessThan(stats.available, 3_072)
    }

    func testRejectsPartialFramesAndOversizedPacketsWithoutOverwritingQueuedAudio() throws {
        let ring = try XCTUnwrap(hg_create(1, 2_304, 0))
        defer { hg_destroy(ring) }
        write(ring, 3_072)
        var partial = [UInt8](repeating: 0xff, count: 7)
        hg_write(ring, &partial, 7)
        write(ring, 32_769, left: -16_384)
        XCTAssertEqual(hg_stats(ring).received, 3_072)
        XCTAssertEqual(pull(ring, 256).left.last, 0.5)
    }

    func testDeviceStallFlushesLostPacketsOnlyAfterFadingToSilence() throws {
        for primed in [false, true] {
            let ring = try XCTUnwrap(hg_create(1, 3_840, 0))
            defer { hg_destroy(ring) }
            write(ring, 4_096)
            let previous = primed ? pull(ring, 256).left : [0]
            write(ring, 28_672)
            write(ring, 1_024, left: -16_384) // new packet does not fit
            let fade = (0..<4).flatMap { _ in pull(ring, 64).left }
            XCTAssertLessThan(maxStep(previous + fade), 0.005)
            XCTAssertEqual(fade.last, 0)
            XCTAssertEqual(hg_stats(ring).available, 0)
            XCTAssertEqual(hg_stats(ring).resyncs, 1)
            write(ring, 1_024, left: -16_384)
            XCTAssertTrue(pull(ring, 256).left.allSatisfy { $0 == 0 })
            write(ring, 3_072, left: -16_384)
            let next = pull(ring, 256).left
            XCTAssertLessThan(maxStep([0] + next), 0.005)
            XCTAssertEqual(next.last, -0.5)
            XCTAssertEqual(hg_stats(ring).underruns, 0)
        }
    }

    func testGainChangesAreSmoothedAndBothChannelsAreLimited() throws {
        let ring = try XCTUnwrap(hg_create(1, 2_304, 0))
        defer { hg_destroy(ring) }
        write(ring, 6_144, left: 24_576, right: -24_576)
        let initial = pull(ring, 256)
        hg_gain(ring, 0)
        let muted = pull(ring, 2_048)
        hg_gain(ring, 1.8)
        let boosted = pull(ring, 2_048)
        XCTAssertEqual(initial.left[255], 0.75)
        XCTAssertEqual(muted.left[2_047], 0, accuracy: 0.0001)
        XCTAssertLessThan(maxStep(initial.left + muted.left + boosted.left), 0.008)
        XCTAssertGreaterThan(boosted.left[2_047], 0.95)
        XCTAssertTrue(zip(boosted.left, boosted.right).allSatisfy { l, r in
            l == -r && abs(l) <= 1
        })
    }

    func testColdBootReserveCoversATemporary107msStallThenRetires() throws {
        let ring = try XCTUnwrap(hg_create(1, 3_840, 2_304))
        defer { hg_destroy(ring) }
        write(ring, 6_272)
        let packet = [Int16](repeating: 16_384, count: 512)
        var l = [Float](repeating: 0, count: 256)
        var r = l
        for tick in 0..<(48_000 * 45 / 256) {
            if tick == 121 { write(ring, 5_120) }
            if tick > 0 && !(101...120).contains(tick) {
                packet.withUnsafeBytes { hg_write(ring, $0.baseAddress, $0.count) }
            }
            hg_render(ring, &l, &r, 256)
            guard l.last == 0.5 else { return XCTFail("Gap at block \(tick)") }
        }
        let stats = hg_stats(ring)
        XCTAssertEqual(stats.underruns, 0)
        XCTAssertEqual(stats.resyncs, 0)
        XCTAssertTrue((3_500...4_100).contains(stats.available))
    }

    func testLateFirstRotationAfterTwentyEightSecondsStillHasHeadroom() throws {
        let ring = try XCTUnwrap(hg_create(1, 3_840, 2_304))
        defer { hg_destroy(ring) }
        write(ring, 6_272)
        let packet = [Int16](repeating: 16_384, count: 512)
        var l = [Float](repeating: 0, count: 256)
        var r = l
        for tick in 0..<(48_000 * 28 / 256) {
            if tick > 0 { packet.withUnsafeBytes { hg_write(ring, $0.baseAddress, $0.count) } }
            hg_render(ring, &l, &r, 256)
        }
        // The feed, first rotation and back-to-back re-entry can span 20–30 s.
        for _ in 0..<20 {
            hg_render(ring, &l, &r, 256)
            XCTAssertEqual(l.last, 0.5)
            XCTAssertEqual(r.last, 0.5)
        }
        XCTAssertEqual(hg_stats(ring).underruns, 0)
    }

    func testLargeDevicePullWaitsForEnoughSamples() throws {
        let ring = try XCTUnwrap(hg_create(1, 2_304, 0))
        defer { hg_destroy(ring) }
        write(ring, 8_192)
        XCTAssertTrue(pull(ring, 8_192).left.allSatisfy { $0 == 0 })
        XCTAssertEqual(hg_stats(ring).available, 8_192)
        write(ring, 1_024)
        XCTAssertEqual(pull(ring, 8_192).left.last, 0.5)
        XCTAssertEqual(hg_stats(ring).underruns, 0)
    }
}
