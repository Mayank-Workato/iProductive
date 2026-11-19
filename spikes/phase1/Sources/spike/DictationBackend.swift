import Foundation
import AVFoundation
import Speech

/// Same feeding loop as runApple, but with macOS 26 DictationTranscriber (the engine behind system dictation).
@available(macOS 26.0, *)
func runDictation(samples: [Float], rate: Double, speed: Double, log: EventLog) async throws {
    let transcriber = DictationTranscriber(
        locale: Locale(identifier: "en-US"),
        contentHints: [],
        transcriptionOptions: [],
        reportingOptions: [.volatileResults],
        attributeOptions: [.audioTimeRange]
    )
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
        throw SpikeError("no compatible audio format")
    }
    log.write(["kind": "info", "targetFormat": "\(target)", "engine": "DictationTranscriber"])

    let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    guard let converter = AVAudioConverter(from: source, to: target) else { throw SpikeError("no converter") }

    let clock = RunClock()
    let fed = FedPosition()
    let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

    let results = Task {
        for try await r in transcriber.results {
            log.write([
                "kind": "result",
                "wall": clock.now,
                "audioPos": fed.seconds,
                "final": r.isFinal,
                "text": String(r.text.characters),
                "start": r.range.start.seconds,
                "end": r.range.end.seconds,
            ])
        }
    }

    try await analyzer.start(inputSequence: stream)

    let chunk = Int(rate * 0.1)
    var index = 0
    while index < samples.count {
        let n = min(chunk, samples.count - index)
        await sleepUntil(Double(index) / rate / speed, clock: clock)

        let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(n))!
        input.frameLength = AVAudioFrameCount(n)
        samples.withUnsafeBufferPointer { src in
            input.floatChannelData![0].update(from: src.baseAddress! + index, count: n)
        }

        let outCapacity = AVAudioFrameCount(Double(n) * target.sampleRate / rate) + 64
        let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCapacity)!
        var supplied = false
        var convError: NSError?
        let status = converter.convert(to: output, error: &convError) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error { throw SpikeError("convert failed: \(convError?.localizedDescription ?? "?")") }

        continuation.yield(AnalyzerInput(buffer: output))
        index += n
        fed.seconds = Double(index) / rate
    }

    continuation.finish()
    let finishStart = clock.now
    try await analyzer.finalizeAndFinishThroughEndOfInput()
    try await results.value
    log.write(["kind": "done", "wall": clock.now, "audioSeconds": Double(samples.count) / rate,
               "finalizeSeconds": clock.now - finishStart])
}
