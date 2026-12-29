import AVFoundation
@testable import FluidVoice_Debug
import XCTest

final class AudioBufferConverterTests: XCTestCase {
    func testStereoDownmixIncludesRightChannel() throws {
        let buffer = try self.makeFloatBuffer(sampleRate: 16_000, channels: 2, frameCount: 16)
        self.fill(buffer, channel: 1, with: 1)

        let samples = try AudioBufferConverter.monoSamples(from: buffer, targetSampleRate: 16_000)

        XCTAssertEqual(samples.count, 16)
        self.assertAllSamples(samples, equalTo: 0.5)
    }

    func testStereoDownmixIncludesLeftChannel() throws {
        let buffer = try self.makeFloatBuffer(sampleRate: 16_000, channels: 2, frameCount: 16)
        self.fill(buffer, channel: 0, with: 1)

        let samples = try AudioBufferConverter.monoSamples(from: buffer, targetSampleRate: 16_000)

        XCTAssertEqual(samples.count, 16)
        self.assertAllSamples(samples, equalTo: 0.5)
    }

    func testStereoDownmixPreservesMatchingChannels() throws {
        let buffer = try self.makeFloatBuffer(sampleRate: 16_000, channels: 2, frameCount: 16)
        self.fill(buffer, channel: 0, with: 1)
        self.fill(buffer, channel: 1, with: 1)

        let samples = try AudioBufferConverter.monoSamples(from: buffer, targetSampleRate: 16_000)

        XCTAssertEqual(samples.count, 16)
        self.assertAllSamples(samples, equalTo: 1)
    }

    func testMonoFloatFastPathPreservesSamples() throws {
        let expected: [Float] = [0.25, -0.5, 0.75, -1]
        let buffer = try self.makeFloatBuffer(
            sampleRate: 16_000,
            channels: 1,
            frameCount: expected.count
        )
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for (index, sample) in expected.enumerated() {
            channelData[0][index] = sample
        }

        let samples = try AudioBufferConverter.monoSamples(from: buffer, targetSampleRate: 16_000)

        XCTAssertEqual(samples, expected)
    }

    func testStereoDownmixAndResampleIncludesRightChannel() throws {
        let buffer = try self.makeFloatBuffer(sampleRate: 48_000, channels: 2, frameCount: 480)
        self.fill(buffer, channel: 1, with: 1)

        let samples = try AudioBufferConverter.monoSamples(from: buffer, targetSampleRate: 16_000)

        XCTAssertEqual(samples.count, 160)
        let average = samples.reduce(0, +) / Float(samples.count)
        XCTAssertEqual(average, 0.5, accuracy: 0.01)
        XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.4)
    }

    func testLocalAPIAudioChunkReaderBoundsMemoryAndPreservesFinalChunk() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-api-chunks-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let buffer = try self.makeFloatBuffer(sampleRate: 16_000, channels: 1, frameCount: 4000)
        do {
            let outputFile = try AVAudioFile(forWriting: fileURL, settings: buffer.format.settings)
            try outputFile.write(from: buffer)
        }

        let reader = try LocalAPIAudioDecoder.ChunkReader(
            fileURL: fileURL,
            chunkDurationSeconds: 0.1
        )

        let firstChunk = try await reader.nextSamples()
        let secondChunk = try await reader.nextSamples()
        let finalChunk = try await reader.nextSamples()

        XCTAssertEqual(firstChunk.count, 1600)
        XCTAssertEqual(secondChunk.count, 1600)
        XCTAssertEqual(finalChunk.count, 800)
        let exhaustedChunk = try await reader.nextSamples()
        XCTAssertTrue(exhaustedChunk.isEmpty)
        XCTAssertEqual(LocalAPIAudioDecoder.maxChunkDurationSeconds, 20 * 60)
    }

    func testLocalAPIExtensionlessUploadUsesTemporaryWAVAndCleansUp() async throws {
        let expectedData = Data([0, 1, 2, 3])
        let fileURL = try await LocalAPIAudioDecoder.temporaryFile(
            fromAudioData: expectedData,
            suggestedExtension: ""
        )

        XCTAssertEqual(fileURL.pathExtension, "wav")
        XCTAssertEqual(try Data(contentsOf: fileURL), expectedData)

        await LocalAPIAudioDecoder.removeTemporaryFile(at: fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testStreamingAntiAliasedResamplerPreservesDCGainAndPassthrough() {
        var passthrough = StreamingAntiAliasedResampler()
        let direct: [Float] = [0.25, -0.5, 0.75, -1.0, 0.125]
        XCTAssertEqual(passthrough.process(direct, sourceSampleRate: 16_000), direct)

        var resampler = StreamingAntiAliasedResampler()
        let input = [Float](repeating: 0.75, count: 48_000)
        let output = resampler.process(input, sourceSampleRate: 48_000)

        XCTAssertEqual(output.count, 16_000)
        self.assertAllSamples(output, equalTo: 0.75, accuracy: 0.00_01)
    }

    func testStreamingAntiAliasedResamplerPreservesPassbandAndRejectsAliasingTones() {
        let sourceRate = 48_000.0
        let sampleCount = 48_000

        let passbandInput = self.makeSineWave(frequencyHz: 1_000, sampleRate: sourceRate, count: sampleCount)
        var passbandResampler = StreamingAntiAliasedResampler()
        let passbandOutput = passbandResampler.process(passbandInput, sourceSampleRate: sourceRate)
        let passbandGain = self.steadyStateRMS(passbandOutput) / self.steadyStateRMS(passbandInput)
        XCTAssertEqual(passbandGain, 1.0, accuracy: 0.02, "1 kHz passband tone should be preserved at unity gain")

        for stopbandFrequency in [12_000.0, 15_000.0] {
            let stopbandInput = self.makeSineWave(
                frequencyHz: stopbandFrequency,
                sampleRate: sourceRate,
                count: sampleCount
            )
            var stopbandResampler = StreamingAntiAliasedResampler()
            let stopbandOutput = stopbandResampler.process(stopbandInput, sourceSampleRate: sourceRate)
            let gain = self.steadyStateRMS(stopbandOutput) / self.steadyStateRMS(stopbandInput)
            let attenuationDB = 20.0 * log10(max(Double(gain), 1e-12))
            XCTAssertLessThan(
                attenuationDB,
                -40.0,
                "Out-of-band \(Int(stopbandFrequency)) Hz tone must be attenuated >40 dB (got \(attenuationDB) dB)"
            )
        }
    }

    func testStreamingAntiAliasedResamplerMultiChunkMatchesSingleShot() {
        for sourceRate in [48_000.0, 44_100.0] {
            let sampleCount = Int(sourceRate)
            let input: [Float] = (0..<sampleCount).map { index in
                let t = Double(index) / sourceRate
                return Float(0.6 * sin(2.0 * .pi * 1_000.0 * t) + 0.4 * sin(2.0 * .pi * 12_000.0 * t))
            }

            var singleShot = StreamingAntiAliasedResampler()
            let expected = singleShot.process(input, sourceSampleRate: sourceRate)

            var streaming = StreamingAntiAliasedResampler()
            var actual: [Float] = []
            let chunkSizes = [83, 517, 480, 1_024, 173, 960]
            var cursor = 0
            var chunkIndex = 0
            while cursor < input.count {
                let size = chunkSizes[chunkIndex % chunkSizes.count]
                let end = min(input.count, cursor + size)
                actual.append(contentsOf: streaming.process(Array(input[cursor..<end]), sourceSampleRate: sourceRate))
                cursor = end
                chunkIndex += 1
            }

            XCTAssertEqual(actual.count, expected.count, "Chunked sample count diverged at \(sourceRate) Hz")
            for (index, pair) in zip(actual, expected).enumerated() {
                XCTAssertEqual(
                    pair.0,
                    pair.1,
                    accuracy: 0.00_001,
                    "Chunked sample \(index) diverged at \(sourceRate) Hz"
                )
            }

            // Reset clears history/phase so a new stream reproduces the exact same output.
            streaming.reset()
            let afterReset = streaming.process(input, sourceSampleRate: sourceRate)
            XCTAssertEqual(afterReset, expected)
        }
    }

    private func makeSineWave(frequencyHz: Double, sampleRate: Double, count: Int) -> [Float] {
        (0..<count).map { index in
            Float(sin(2.0 * .pi * frequencyHz * Double(index) / sampleRate))
        }
    }

    private func steadyStateRMS(_ samples: [Float]) -> Float {
        let trim = min(200, samples.count / 10)
        let slice = samples[trim..<(samples.count - trim)]
        guard slice.isEmpty == false else { return 0 }
        let sumSquares = slice.reduce(0.0) { $0 + Double($1) * Double($1) }
        return Float(sqrt(sumSquares / Double(slice.count)))
    }

    private func makeFloatBuffer(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        frameCount: Int
    ) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        return buffer
    }

    private func fill(_ buffer: AVAudioPCMBuffer, channel: Int, with value: Float) {
        guard let channelData = buffer.floatChannelData else {
            XCTFail("Expected Float32 channel data")
            return
        }
        for frame in 0..<Int(buffer.frameLength) {
            channelData[channel][frame] = value
        }
    }

    private func assertAllSamples(
        _ samples: [Float],
        equalTo expected: Float,
        accuracy: Float = 0.00_001
    ) {
        for sample in samples {
            XCTAssertEqual(sample, expected, accuracy: accuracy)
        }
    }
}
