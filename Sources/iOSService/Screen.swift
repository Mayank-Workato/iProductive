import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PCChannel
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Windows and screenshots.
///
///   screen.windows {pid?}  -> {windows: [{window_id, pid, bundle_id, app, title, x, y, w, h, layer, on_screen}],
///                              displays: [{display_id, w, h, main}]}
///   screen.capture {window_id | display_id, max_side?: 1920, format?: "jpeg"|"png", quality?: 0.8}
///                  -> {width, height, format, dhash, mean, spread, wall_ms, mono_ns} + image bytes
///
/// dhash is a 256-bit difference hash (64 hex digits) of a 17x16 grey thumbnail: near-identical
/// screens differ in a few bits, slides on one template in many. mean and spread (0–255) let the
/// caller skip black or blank frames.
enum ScreenAccess {
    static func register(_ server: PCServer) {
        server.handle("screen.windows") { body, _ in
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let pid = (body["pid"] as? NSNumber).map { pid_t($0.int32Value) }
            let windows = content.windows.filter { w in
                guard let app = w.owningApplication else { return false }
                return pid == nil || app.processID == pid
            }.map { w -> [String: Any] in
                ["window_id": Int(w.windowID), "pid": Int(w.owningApplication?.processID ?? 0),
                 "bundle_id": w.owningApplication?.bundleIdentifier ?? NSNull(),
                 "app": w.owningApplication?.applicationName ?? "", "title": w.title ?? "",
                 "x": w.frame.origin.x, "y": w.frame.origin.y, "w": w.frame.width, "h": w.frame.height,
                 "layer": w.windowLayer, "on_screen": w.isOnScreen]
            }
            let mainID = CGMainDisplayID()
            let displays = content.displays.map { d -> [String: Any] in
                ["display_id": Int(d.displayID), "w": d.width, "h": d.height, "main": d.displayID == mainID]
            }
            return (["windows": windows, "displays": displays], Data())
        }

        server.handle("screen.capture") { body, _ in
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            let filter: SCContentFilter
            let size: CGSize
            if let wid = (body["window_id"] as? NSNumber)?.uint32Value {
                guard let w = content.windows.first(where: { $0.windowID == wid }) else {
                    throw PCChannelError("not_found", "no such window")
                }
                filter = SCContentFilter(desktopIndependentWindow: w)
                size = w.frame.size
            } else {
                let did = (body["display_id"] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
                guard let d = content.displays.first(where: { $0.displayID == did }) else {
                    throw PCChannelError("not_found", "no such display")
                }
                // Never photograph PersonalCoach's own windows.
                let own = content.applications.filter { $0.bundleIdentifier.hasPrefix("com.personalcoach") }
                filter = SCContentFilter(display: d, excludingApplications: own, exceptingWindows: [])
                size = CGSize(width: d.width, height: d.height)
            }
            let maxSide = CGFloat((body["max_side"] as? NSNumber)?.doubleValue ?? 1920)
            let scale = min(1, maxSide / max(size.width, size.height, 1)) * filter.pointPixelScale.cgFloat
            let config = SCStreamConfiguration()
            config.width = max(1, Int(size.width * scale))
            config.height = max(1, Int(size.height * scale))
            config.showsCursor = false
            let wall = PCCodec.nowMs()
            let mono = Int64(DispatchTime.now().uptimeNanoseconds)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let format = (body["format"] as? String) == "png" ? "png" : "jpeg"
            let quality = (body["quality"] as? NSNumber)?.doubleValue ?? 0.8
            guard let data = encode(image, format: format, quality: quality) else {
                throw PCChannelError("internal", "could not encode the screenshot")
            }
            let (hash, mean, spread) = fingerprint(image)
            return (["width": image.width, "height": image.height, "format": format, "dhash": hash,
                     "mean": mean, "spread": spread, "wall_ms": wall, "mono_ns": mono], data)
        }
    }

    static func encode(_ image: CGImage, format: String, quality: Double) -> Data? {
        let data = NSMutableData()
        let type = (format == "png" ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// Difference hash of a 17x16 grey thumbnail, plus its mean brightness and spread.
    static func fingerprint(_ image: CGImage) -> (String, Double, Double) {
        let w = 17, h = 16
        var pixels = [UInt8](repeating: 0, count: w * h)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return (String(repeating: "0", count: 64), 0, 0) }
        var hex = ""
        var nibble = 0, count = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                nibble = nibble << 1 | (pixels[y * w + x] > pixels[y * w + x + 1] ? 1 : 0)
                count += 1
                if count == 4 { hex += String(nibble, radix: 16); nibble = 0; count = 0 }
            }
        }
        let values = pixels.map(Double.init)
        let mean = values.reduce(0, +) / Double(values.count)
        let spread = (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
        return (hex, mean, spread)
    }
}

private extension Float {
    var cgFloat: CGFloat { CGFloat(self) }
}
