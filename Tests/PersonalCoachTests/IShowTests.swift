import Foundation
import iShowKit

/// iShow's live window: how iParse's transcript and translation events become lines.
func runIShowTests() {
    print("\n--- iShow live lines ---")

    func ev(_ id: String, _ stage: String, _ text: String, start: Double = 0, lang: String = "en",
            event: String = "e1", withdrawn: Bool = false) -> [String: Any] {
        var b: [String: Any] = ["id": id, "event_id": event, "stage": stage, "text": text, "start": start,
                                "end": start + 1, "language": lang, "speaker": "Them", "track": "system",
                                "engine": stage == "final" ? "whisper" : "apple", "final": stage == "final"]
        if withdrawn { b["withdrawn"] = true }
        return b
    }
    func tr(_ sid: String, _ text: String, final: Bool, event: String = "e1") -> [String: Any] {
        ["segment_id": sid, "event_id": event, "text": text, "target": "en", "source": "fr", "final": final,
         "stage": final ? "final" : "live_final"]
    }

    test("ishow: a line moves partial → live_final → final; a late partial is ignored") {
        var t = LiveTranscript()
        t.apply(transcript: ev("a", "partial", "hello wor"))
        t.apply(transcript: ev("a", "live_final", "hello world"))
        t.apply(transcript: ev("a", "final", "Hello, world."))
        let changed = t.apply(transcript: ev("a", "partial", "hello wo"))
        try expect(!changed, "late partial ignored")
        try assertEqual(t.lines.count, 1)
        try assertEqual(t.lines[0].text, "Hello, world.")
        try expect(t.lines[0].isFinal)
        try assertEqual(t.eventID, "e1")
    }

    test("ishow: lines stay ordered by start; withdrawn and empty finals are removed") {
        var t = LiveTranscript()
        t.apply(transcript: ev("b", "final", "second", start: 5))
        t.apply(transcript: ev("a", "final", "first", start: 1))
        t.apply(transcript: ev("c", "live_final", "third", start: 9))
        try assertEqual(t.lines.map(\.id), ["a", "b", "c"])
        t.apply(transcript: ev("b", "final", "", start: 5, withdrawn: true))
        t.apply(transcript: ev("c", "final", "", start: 9))
        try assertEqual(t.lines.map(\.id), ["a"])
    }

    test("ishow: translations attach, wait for their line, and a provisional one never replaces a final one") {
        var t = LiveTranscript()
        t.apply(translation: tr("a", "We must finalise.", final: false))      // before its line
        try expect(t.lines.isEmpty)
        t.apply(transcript: ev("a", "live_final", "Nous devons finaliser.", lang: "fr"))
        try assertEqual(t.lines[0].translation, "We must finalise.")
        t.apply(translation: tr("a", "We have to finalise the contract.", final: true))
        let changed = t.apply(translation: tr("a", "We must finalise", final: false))
        try expect(!changed)
        try assertEqual(t.lines[0].translation, "We have to finalise the contract.")
        try expect(t.lines[0].translationFinal)
        try expect(t.hasTranslations)
    }

    test("ishow: a line from another call starts a new transcript; stray translations are ignored") {
        var t = LiveTranscript()
        t.apply(transcript: ev("a", "final", "old call"))
        t.apply(transcript: ev("x", "partial", "new call", event: "e2"))
        try assertEqual(t.eventID, "e2")
        try assertEqual(t.lines.map(\.id), ["x"])
        try expect(!t.apply(translation: tr("x", "from the old call", final: true, event: "e1")))
    }

    test("ishow: languages by line count, oldest lines dropped past the limit") {
        var t = LiveTranscript(maxLines: 3)
        for (i, lang) in ["fr", "en", "fr", "de"].enumerated() {
            t.apply(transcript: ev("l\(i)", "final", "line \(i)", start: Double(i), lang: lang))
        }
        try assertEqual(t.lines.map(\.id), ["l1", "l2", "l3"])
        try assertEqual(t.languages, ["de", "en", "fr"])          // one each now; ties by name
        try assertEqual(clock(65), "1:05")
        try assertEqual(clock(3725), "1:02:05")
    }
}
