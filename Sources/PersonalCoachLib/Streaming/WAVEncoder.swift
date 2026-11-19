import Foundation

/// 16-bit mono PCM WAV, the format whisper-server accepts over HTTP.
public enum WAVEncoder {
    public static func encode(samples: [Float], sampleRate: Int) -> Data {
        var pcm = Data(capacity: samples.count * 2)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * 32767)
            withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
        }
        func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var d = Data()
        d.append(Data("RIFF".utf8)); d.append(le32(UInt32(36 + pcm.count)))
        d.append(Data("WAVE".utf8)); d.append(Data("fmt ".utf8))
        d.append(le32(16)); d.append(le16(1)); d.append(le16(1))
        d.append(le32(UInt32(sampleRate))); d.append(le32(UInt32(sampleRate * 2)))
        d.append(le16(2)); d.append(le16(16))
        d.append(Data("data".utf8)); d.append(le32(UInt32(pcm.count)))
        d.append(pcm)
        return d
    }
}
