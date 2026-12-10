import CoreAudio
import XCTest
@testable import Faderbar

/// Feeds the realtime callback synthetic buffers, to cover device layouts that the
/// machine running the tests does not have.
final class RenderTests: XCTestCase {
    /// One buffer of an `AudioBufferList`: its channel count and samples
    /// (interleaved when it has more than one channel). `nil` models a disabled stream.
    private struct Buffer {
        var channels: Int
        var samples: [Float32]?
    }

    private let frames = 8

    /// Runs `render` and returns the contents of the output buffers afterwards.
    private func render(
        inputs: [Buffer],
        outputs: [Buffer],
        layout: ProcessTap.Layout = .init(),
        state: TapRealtimeState = TapRealtimeState(),
        playsThrough: Bool = true
    ) -> [[Float32]?] {
        func makeList(_ buffers: [Buffer]) -> (UnsafeMutableAudioBufferListPointer, [UnsafeMutablePointer<Float32>?]) {
            let list = AudioBufferList.allocate(maximumBuffers: max(buffers.count, 1))
            list.count = buffers.count
            var storage: [UnsafeMutablePointer<Float32>?] = []
            for (index, buffer) in buffers.enumerated() {
                var pointer: UnsafeMutablePointer<Float32>?
                if let samples = buffer.samples {
                    pointer = .allocate(capacity: max(samples.count, 1))
                    pointer?.initialize(from: samples, count: samples.count)
                }
                storage.append(pointer)
                list[index] = AudioBuffer(
                    mNumberChannels: UInt32(buffer.channels),
                    mDataByteSize: UInt32((buffer.samples?.count ?? 0) * MemoryLayout<Float32>.size),
                    mData: pointer.map(UnsafeMutableRawPointer.init)
                )
            }
            return (list, storage)
        }

        let (inputList, inputStorage) = makeList(inputs)
        let (outputList, outputStorage) = makeList(outputs)
        defer {
            (inputStorage + outputStorage).forEach { $0?.deallocate() }
            free(inputList.unsafeMutablePointer)
            free(outputList.unsafeMutablePointer)
        }

        ProcessTap.render(
            input: UnsafePointer(inputList.unsafeMutablePointer),
            output: outputList.unsafeMutablePointer,
            state: state, layout: layout, playsThrough: playsThrough
        )

        return zip(outputs, outputStorage).map { buffer, pointer in
            pointer.map { Array(UnsafeBufferPointer(start: $0, count: buffer.samples?.count ?? 0)) }
        }
    }

    /// Interleaved stereo with left = 0.5 and right = -0.25 in every frame.
    private var stereoTap: Buffer {
        Buffer(channels: 2, samples: (0..<frames).flatMap { _ in [Float32(0.5), -0.25] })
    }

    private func silence(channels: Int) -> Buffer {
        Buffer(channels: channels, samples: Array(repeating: 9, count: frames * channels))
    }

    private func steadyState(gain: Float) -> TapRealtimeState {
        let state = TapRealtimeState()
        state.targetGain = gain
        state.currentGain = gain
        return state
    }

    func testInterleavedTapToStereoOutputAppliesGain() {
        let state = steadyState(gain: 0.5)
        let out = render(inputs: [stereoTap], outputs: [silence(channels: 2)], state: state)
        XCTAssertEqual(out[0], (0..<frames).flatMap { _ in [Float32(0.25), -0.125] })
        let peaks = state.takePeaks()
        XCTAssertEqual(peaks.left, 0.25)
        XCTAssertEqual(peaks.right, 0.125)
        XCTAssertEqual(state.consecutiveLayoutMismatches, 0)
    }

    func testNonInterleavedTap() {
        var layout = ProcessTap.Layout()
        layout.tapIsInterleaved = false
        let left = Buffer(channels: 1, samples: Array(repeating: 0.5, count: frames))
        let right = Buffer(channels: 1, samples: Array(repeating: -0.25, count: frames))
        let out = render(inputs: [left, right], outputs: [silence(channels: 2)], layout: layout)
        XCTAssertEqual(out[0], (0..<frames).flatMap { _ in [Float32(0.5), -0.25] })
    }

    func testMicrophoneBufferAheadOfTapIsNeverPlayed() {
        let microphone = Buffer(channels: 1, samples: Array(repeating: 0.9, count: frames))
        let out = render(inputs: [microphone, stereoTap], outputs: [silence(channels: 2)])
        XCTAssertEqual(out[0], (0..<frames).flatMap { _ in [Float32(0.5), -0.25] })
    }

    func testMissingTapStreamGivesSilenceNotMicrophone() {
        let state = TapRealtimeState()
        let microphone = Buffer(channels: 1, samples: Array(repeating: 0.9, count: frames))
        let out = render(inputs: [microphone], outputs: [silence(channels: 2)], state: state)
        XCTAssertEqual(out[0], Array(repeating: 0, count: frames * 2))
        XCTAssertEqual(state.consecutiveLayoutMismatches, 1)
        XCTAssertEqual(state.takePeaks().left, 0)
    }

    func testTwoMonoMicrophonesAreNotMistakenForAnInterleavedTap() {
        let state = TapRealtimeState()
        let microphone = Buffer(channels: 1, samples: Array(repeating: 0.9, count: frames))
        let out = render(inputs: [microphone, microphone], outputs: [silence(channels: 2)], state: state)
        XCTAssertEqual(out[0], Array(repeating: 0, count: frames * 2))
        XCTAssertEqual(state.consecutiveLayoutMismatches, 1)
    }

    func testStereoPairOnChannelsThreeAndFour() {
        var layout = ProcessTap.Layout()
        layout.leftChannel = 2
        layout.rightChannel = 3
        let out = render(inputs: [stereoTap], outputs: [silence(channels: 4)], layout: layout)
        XCTAssertEqual(out[0], (0..<frames).flatMap { _ in [Float32(0), 0, 0.5, -0.25] })
    }

    func testStereoPairAcrossSeparateBuffers() {
        var layout = ProcessTap.Layout()
        layout.leftChannel = 2
        layout.rightChannel = 3
        let out = render(
            inputs: [stereoTap],
            outputs: [silence(channels: 2), silence(channels: 1), silence(channels: 1)],
            layout: layout
        )
        XCTAssertEqual(out[0], Array(repeating: 0, count: frames * 2))
        XCTAssertEqual(out[1], Array(repeating: 0.5, count: frames))
        XCTAssertEqual(out[2], Array(repeating: -0.25, count: frames))
    }

    func testOutOfRangeStereoPairFallsBackToFirstTwoChannels() {
        var layout = ProcessTap.Layout()
        layout.leftChannel = 10
        layout.rightChannel = 11
        let state = TapRealtimeState()
        let out = render(inputs: [stereoTap], outputs: [silence(channels: 2)], layout: layout, state: state)
        XCTAssertEqual(out[0], (0..<frames).flatMap { _ in [Float32(0.5), -0.25] })
        XCTAssertEqual(state.consecutiveLayoutMismatches, 0)
    }

    func testMonoOutputGetsTheAverageOfBothChannels() {
        let out = render(inputs: [stereoTap], outputs: [silence(channels: 1)])
        XCTAssertEqual(out[0], Array(repeating: 0.125, count: frames))
    }

    func testTwoMonoOutputBuffers() {
        let out = render(inputs: [stereoTap], outputs: [silence(channels: 1), silence(channels: 1)])
        XCTAssertEqual(out[0], Array(repeating: 0.5, count: frames))
        XCTAssertEqual(out[1], Array(repeating: -0.25, count: frames))
    }

    func testDisabledOutputStreamIsSkippedInChannelOrder() {
        // Channels 0 and 1 belong to a stream without data; the pair 2/3 is playable.
        var layout = ProcessTap.Layout()
        layout.leftChannel = 2
        layout.rightChannel = 3
        let disabled = Buffer(channels: 2, samples: nil)
        let out = render(inputs: [stereoTap], outputs: [disabled, silence(channels: 2)], layout: layout)
        XCTAssertNil(out[0])
        XCTAssertEqual(out[1], (0..<frames).flatMap { _ in [Float32(0.5), -0.25] })
    }

    func testNoPlayableOutputIsReportedAsMismatch() {
        let state = TapRealtimeState()
        let disabled = Buffer(channels: 2, samples: nil)
        _ = render(inputs: [stereoTap], outputs: [disabled], state: state)
        XCTAssertEqual(state.consecutiveLayoutMismatches, 1)
    }

    func testMismatchStreakResetsAfterAGoodCallback() {
        let state = TapRealtimeState()
        let microphone = Buffer(channels: 1, samples: Array(repeating: 0.9, count: frames))
        _ = render(inputs: [microphone], outputs: [silence(channels: 2)], state: state)
        _ = render(inputs: [microphone], outputs: [silence(channels: 2)], state: state)
        XCTAssertEqual(state.consecutiveLayoutMismatches, 2)
        _ = render(inputs: [stereoTap], outputs: [silence(channels: 2)], state: state)
        XCTAssertEqual(state.consecutiveLayoutMismatches, 0)
    }

    func testGainRampsLinearlyAndLandsOnTarget() {
        let state = TapRealtimeState()
        state.currentGain = 1
        state.targetGain = 0
        let tap = Buffer(channels: 2, samples: Array(repeating: 1, count: frames * 2))
        let out = render(inputs: [tap], outputs: [silence(channels: 2)], state: state)[0]!
        let left = stride(from: 0, to: out.count, by: 2).map { out[$0] }
        for (index, sample) in left.enumerated() {
            XCTAssertEqual(sample, 1 - Float(index + 1) / Float(frames), accuracy: 1e-6)
        }
        XCTAssertEqual(left.last!, 0, accuracy: 1e-6)
        XCTAssertEqual(state.currentGain, 0)
    }

    func testMonitorModeMeasuresButWritesNothing() {
        let state = TapRealtimeState()
        let out = render(inputs: [stereoTap], outputs: [silence(channels: 2)], state: state, playsThrough: false)
        XCTAssertEqual(out[0], Array(repeating: 0, count: frames * 2))
        let peaks = state.takePeaks()
        XCTAssertEqual(peaks.left, 0.5)
        XCTAssertEqual(peaks.right, 0.25)
    }

    func testOutputShorterThanInputIsNotOverrun() {
        let short = Buffer(channels: 2, samples: Array(repeating: 9, count: 4 * 2))
        let out = render(inputs: [stereoTap], outputs: [short])
        XCTAssertEqual(out[0], (0..<4).flatMap { _ in [Float32(0.5), -0.25] })
    }
}
