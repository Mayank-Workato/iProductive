import Foundation

/// Energy-based voice activity detector with an adaptive noise floor.
struct EnergyVAD {
    private var floorDB = -50.0
    let marginDB: Double

    init(marginDB: Double = 10) { self.marginDB = marginDB }

    /// Returns true if the frame looks like speech.
    mutating func isVoiced(_ frame: ArraySlice<Float>) -> Bool {
        var sum = 0.0
        for s in frame { sum += Double(s) * Double(s) }
        let rms = sqrt(sum / Double(max(1, frame.count)))
        let db = 20 * log10(max(rms, 1e-7))
        // Floor falls quickly to quiet frames and rises very slowly.
        if db < floorDB { floorDB = db } else { floorDB += 0.02 * (db - floorDB) * 0.1 }
        floorDB = max(-70, floorDB)
        return db > max(-48, floorDB + marginDB)
    }
}

private struct Job {
    enum Kind { case partial, final }
    let kind: Kind
    let utterance: Int
    let samples: ArraySlice<Float>
    let startSec: Double
    let endSec: Double
    let createdWall: Double
}

private final class JobQueue {
    private let lock = NSLock()
    private var jobs: [Job] = []
    private var closed = false

    func push(_ job: Job) { lock.lock(); jobs.append(job); lock.unlock() }
    func close() { lock.lock(); closed = true; lock.unlock() }

    /// Takes the next job. Stale partials are skipped when something newer is queued.
    func take() -> (job: Job?, finished: Bool, skipped: Int) {
        lock.lock(); defer { lock.unlock() }
        var skipped = 0
        while let first = jobs.first {
            if first.kind == .partial, jobs.count > 1 {
                jobs.removeFirst(); skipped += 1; continue
            }
            jobs.removeFirst()
            return (first, false, skipped)
        }
        return (nil, closed, skipped)
    }
}

private func transcribe(_ job: Job, server: URL, rate: Int, prompt: String?) async throws -> String {
    let boundary = "spike-\(UUID().uuidString)"
    var body = Data()
    func field(_ name: String, _ value: String) {
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
    }
    field("temperature", "0.0")
    field("response_format", "json")
    field("language", "en")
    if let prompt, !prompt.isEmpty { field("prompt", prompt) }
    body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
    body.append(wavData(samples: job.samples, rate: rate))
    body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

    var req = URLRequest(url: server.appendingPathComponent("inference"))
    req.httpMethod = "POST"
    req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    req.httpBody = body
    let (data, _) = try await URLSession.shared.data(for: req)
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let text = obj["text"] as? String else { throw SpikeError("bad response: \(String(data: data, encoding: .utf8) ?? "")") }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Simulates live use of whisper.cpp: audio arrives in 100 ms chunks; an energy VAD cuts utterances;
/// the open utterance is re-transcribed every `partialInterval` seconds (partial) and once more
/// when it ends (final). The server keeps the model loaded, as an in-process whisper would.
func runWhisper(samples: [Float], rate: Double, speed: Double, server: URL,
                partialInterval: Double, silenceToFinal: Double, maxUtterance: Double,
                prompt: String? = nil, log: EventLog) async throws {
    let clock = RunClock()
    let fed = FedPosition()
    let queue = JobQueue()
    let sampleRate = Int(rate)

    let worker = Task {
        while true {
            let next = queue.take()
            if next.skipped > 0 { log.write(["kind": "skippedPartials", "count": next.skipped, "wall": clock.now]) }
            guard let job = next.job else {
                if next.finished { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
                continue
            }
            let started = clock.now
            do {
                let text = try await transcribe(job, server: server, rate: sampleRate, prompt: prompt)
                let done = clock.now
                log.write([
                    "kind": "result", "wall": done, "audioPos": fed.seconds,
                    "final": job.kind == .final, "text": text,
                    "start": job.startSec, "end": job.endSec, "utterance": job.utterance,
                    "queueWait": started - job.createdWall, "inference": done - started,
                    "audioDuration": job.endSec - job.startSec,
                ])
            } catch {
                log.write(["kind": "error", "message": "\(error)", "wall": clock.now])
            }
        }
    }

    var vad = EnergyVAD()
    let chunk = Int(rate * 0.1)
    let preRoll = Int(rate * 0.3)
    var inSpeech = false
    var utteranceStart = 0
    var lastVoiceEnd = 0
    var lastPartialWall = 0.0
    var utterance = 0
    var index = 0

    func finish(upTo end: Int) {
        let slice = samples[max(0, utteranceStart)..<min(samples.count, end)]
        queue.push(Job(kind: .final, utterance: utterance, samples: slice,
                       startSec: Double(utteranceStart) / rate, endSec: Double(end) / rate,
                       createdWall: clock.now))
        utterance += 1
        inSpeech = false
    }

    while index < samples.count {
        let n = min(chunk, samples.count - index)
        await sleepUntil(Double(index) / rate / speed, clock: clock)
        let end = index + n
        fed.seconds = Double(end) / rate

        if vad.isVoiced(samples[index..<end]) {
            if !inSpeech {
                inSpeech = true
                utteranceStart = max(0, index - preRoll)
                lastPartialWall = clock.now
            }
            lastVoiceEnd = end
        }

        if inSpeech {
            let silence = Double(end - lastVoiceEnd) / rate
            let length = Double(end - utteranceStart) / rate
            if silence >= silenceToFinal || length >= maxUtterance {
                finish(upTo: min(samples.count, lastVoiceEnd + Int(0.2 * rate)))
            } else if clock.now - lastPartialWall >= partialInterval && length >= 1.0 {
                lastPartialWall = clock.now
                queue.push(Job(kind: .partial, utterance: utterance,
                               samples: samples[utteranceStart..<end],
                               startSec: Double(utteranceStart) / rate, endSec: Double(end) / rate,
                               createdWall: clock.now))
            }
        }
        index = end
    }
    if inSpeech { finish(upTo: samples.count) }

    queue.close()
    await worker.value
    log.write(["kind": "done", "wall": clock.now, "audioSeconds": Double(samples.count) / rate])
}
