import Foundation

// Usage:
//   spike apple   --wav FILE --out FILE [--speed 1.0]
//   spike whisper --wav FILE --out FILE --server http://127.0.0.1:8089 [--speed 1.0]
//                 [--partial 2.0] [--silence 0.5] [--max 25]

func argValue(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let args = Array(CommandLine.arguments.dropFirst())

// spike fm --transcript FILE --out FILE [--reps 3]   (Apple on-device LLM extraction; no audio)
if args.first == "fm" {
    guard let tpath = argValue("--transcript", in: args), let out = argValue("--out", in: args),
          let text = try? String(contentsOfFile: tpath, encoding: .utf8) else {
        print("usage: spike fm --transcript FILE --out FILE [--reps N]"); exit(2)
    }
    if #available(macOS 26.0, *) {
        do {
            try await runFoundationModels(transcript: text, reps: Int(argValue("--reps", in: args) ?? "3") ?? 3, out: out)
        } catch { print("error: \(error)"); exit(1) }
    } else { print("fm mode needs macOS 26"); exit(2) }
    exit(0)
}

guard let mode = args.first, let wav = argValue("--wav", in: args), let out = argValue("--out", in: args) else {
    print("usage: spike (apple|whisper) --wav FILE --out FILE [options]")
    exit(2)
}
let speed = Double(argValue("--speed", in: args) ?? "1.0") ?? 1.0

do {
    let (samples, rate) = try loadSamples(path: wav)
    let log = try EventLog(path: out)
    log.write(["kind": "start", "mode": mode, "wav": wav, "audioSeconds": Double(samples.count) / rate,
               "speed": speed, "pid": ProcessInfo.processInfo.processIdentifier])
    switch mode {
    case "apple":
        if #available(macOS 26.0, *) {
            try await runApple(samples: samples, rate: rate, speed: speed, log: log)
        } else {
            print("apple mode needs macOS 26"); exit(2)
        }
    case "dictation":
        if #available(macOS 26.0, *) {
            try await runDictation(samples: samples, rate: rate, speed: speed, log: log)
        } else {
            print("dictation mode needs macOS 26"); exit(2)
        }
    case "whisper":
        guard let server = argValue("--server", in: args), let url = URL(string: server) else {
            print("--server required"); exit(2)
        }
        try await runWhisper(
            samples: samples, rate: rate, speed: speed, server: url,
            partialInterval: Double(argValue("--partial", in: args) ?? "2.0") ?? 2.0,
            silenceToFinal: Double(argValue("--silence", in: args) ?? "0.5") ?? 0.5,
            maxUtterance: Double(argValue("--max", in: args) ?? "25") ?? 25,
            prompt: argValue("--prompt", in: args),
            log: log
        )
    default:
        print("unknown mode \(mode)"); exit(2)
    }
    log.close()
} catch {
    print("error: \(error)")
    exit(1)
}
