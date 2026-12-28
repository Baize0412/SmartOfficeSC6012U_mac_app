import Foundation
import CoreGraphics
import Vision

struct OCRBlock {
    let text: String
    /// Normalized Vision coordinates with origin at bottom-left (0...1, 0...1),
    /// matching PDF page coordinates directly.
    let boundingBox: CGRect
}

enum ImageEnhancer {
    // MARK: - Structured OCR (Text + Bounding Boxes for Searchable PDF)

    static func recognizeText(in cgImage: CGImage) -> (text: String, blocks: [OCRBlock]) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            var blocks: [OCRBlock] = []
            var lines: [String] = []
            for obs in request.results ?? [] {
                guard let cand = obs.topCandidates(1).first else { continue }
                let str = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !str.isEmpty else { continue }
                lines.append(str)
                blocks.append(OCRBlock(text: str, boundingBox: obs.boundingBox))
            }
            return (lines.joined(separator: "\n"), blocks)
        } catch {
            return ("", [])
        }
    }

    // MARK: - Auto Text Orientation Correction (0° / 90° / 180° / 270°)

    /// Detects whether the scanned page is sideways or upside-down using Vision
    /// accurate Chinese+English text recognition plus layout-geometry cues
    /// (footer position, binding strip side, and top-to-bottom question numbering)
    /// across all four 90-degree orientations, then rotates it upright.
    /// Returns the rotated CGImage and clockwise degrees applied (0, 90, 180, or 270).
    static func autoOrient(_ cgImage: CGImage) -> (image: CGImage, rotatedDegreesCW: Int) {
        guard cgImage.width >= 128, cgImage.height >= 128 else { return (cgImage, 0) }
        guard let sample = downsampleForAnalysis(cgImage, maxDimension: 1024) else {
            return (cgImage, 0)
        }

        // Map CGImagePropertyOrientation -> clockwise degrees needed to make image upright.
        // .up = 0°, .right = 90° CW, .down = 180°, .left = 270° CW (90° CCW).
        let candidates: [(CGImagePropertyOrientation, Int)] = [
            (.up, 0),
            (.right, 90),
            (.down, 180),
            (.left, 270)
        ]

        var scores: [Int: Double] = [:]
        for (orientation, cwDeg) in candidates {
            scores[cwDeg] = orientationScore(sample, orientation: orientation)
        }

        let upScore = scores[0] ?? 0
        guard let best = scores.max(by: { $0.value < $1.value }) else {
            return (cgImage, 0)
        }

        // Rotate when another orientation clearly wins by text readability or layout cues.
        guard best.key != 0,
              best.value >= 12.0,
              (best.value > upScore * 1.20 || best.value > upScore + 30.0) else {
            return (cgImage, 0)
        }

        if let rotated = rotate(cgImage, clockwiseDegrees: best.key) {
            return (rotated, best.key)
        }
        return (cgImage, 0)
    }

    private static func orientationScore(_ cgImage: CGImage, orientation: CGImagePropertyOrientation) -> Double {
        let request = VNRecognizeTextRequest()
        // IMPORTANT: .fast only supports Latin languages and ignores zh-Hans on macOS.
        // Always use .accurate on the 1024px downsample so Chinese exam pages are scored properly.
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
            var total = 0.0
            var layoutBonus = 0.0
            var numberedItems: [(num: Int, midX: Double, midY: Double)] = []
            let footerRegex = try? NSRegularExpression(pattern: "第\\s*\\d+\\s*页|共\\s*\\d+\\s*页")
            let bindingKeywords = ["考生须知", "装订线", "考场编号", "座位号"]
            let numRegex = try? NSRegularExpression(pattern: "^(\\d{1,2})[.．、]")

            for obs in request.results ?? [] {
                guard let cand = obs.topCandidates(1).first else { continue }
                let raw = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
                // NFKC normalizes Kangxi radicals (e.g. ⻚ -> 页, ⽣ -> 生).
                let trimmed = raw.precomposedStringWithCompatibilityMapping
                let count = trimmed.count
                guard count >= 2, cand.confidence >= 0.35 else { continue }
                let box = obs.boundingBox
                let aspectWeight = box.width >= box.height ? 1.15 : 0.75
                total += Double(cand.confidence) * Double(min(count, 40)) * aspectWeight

                let midX = Double(box.midX)
                let midY = Double(box.midY)
                let ns = trimmed as NSString
                let fullRange = NSRange(location: 0, length: ns.length)

                // Vision coords have origin at bottom-left (midY=0 is bottom, midY=1 is top).
                if let re = footerRegex, re.firstMatch(in: trimmed, range: fullRange) != nil {
                    if midY < 0.20 { layoutBonus += 60.0 }
                    else if midY > 0.80 { layoutBonus -= 60.0 }
                }
                if bindingKeywords.contains(where: { trimmed.contains($0) }) {
                    if midX < 0.25 || midY > 0.78 { layoutBonus += 25.0 }
                    else if midX > 0.75 { layoutBonus -= 25.0 }
                }
                if let re = numRegex,
                   let m = re.firstMatch(in: trimmed, range: fullRange),
                   m.numberOfRanges > 1,
                   let n = Int(ns.substring(with: m.range(at: 1))) {
                    numberedItems.append((n, midX, midY))
                }
            }

            // Question numbers in the same column must run top-to-bottom (decreasing midY in Vision coords).
            for a in numberedItems {
                for b in numberedItems where b.num == a.num + 1 && abs(a.midX - b.midX) < 0.22 {
                    if b.midY < a.midY - 0.01 {
                        layoutBonus += 18.0
                    } else if b.midY > a.midY + 0.01 {
                        layoutBonus -= 18.0
                    }
                }
            }

            return total + layoutBonus
        } catch {
            return 0.0
        }
    }

    /// Pure CoreGraphics lossless 90°/180°/270° clockwise rotation preserving RGB/Gray color space.
    static func rotate(_ cgImage: CGImage, clockwiseDegrees: Int) -> CGImage? {
        let deg = ((clockwiseDegrees % 360) + 360) % 360
        if deg == 0 { return cgImage }

        let origW = cgImage.width
        let origH = cgImage.height
        let swap = (deg == 90 || deg == 270)
        let outW = swap ? origH : origW
        let outH = swap ? origW : origH

        let isGray = (cgImage.colorSpace?.model == .monochrome) || (cgImage.bitsPerPixel <= 8)
        let colorSpace = isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = isGray
            ? CGImageAlphaInfo.none.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        let bytesPerRow = isGray ? outW : outW * 4

        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.interpolationQuality = .none

        switch deg {
        case 90:
            // 90° clockwise in CoreGraphics (y-up): translate(0, outH) then rotate(-π/2)
            ctx.translateBy(x: 0, y: CGFloat(outH))
            ctx.rotate(by: -.pi / 2)
        case 180:
            ctx.translateBy(x: CGFloat(outW), y: CGFloat(outH))
            ctx.rotate(by: .pi)
        case 270:
            // 90° counter-clockwise in CoreGraphics (y-up): translate(outW, 0) then rotate(+π/2)
            ctx.translateBy(x: CGFloat(outW), y: 0)
            ctx.rotate(by: .pi / 2)
        default:
            return cgImage
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: origW, height: origH))
        return ctx.makeImage()
    }

    // MARK: - Document Background Whitening & Bleed-Through Removal

    /// Whitens gray scanned paper background and suppresses faint back-side bleed-through
    /// while preserving dark text and colored annotations (red/blue ink, stamps).
    static func whitenBackground(_ cgImage: CGImage) -> CGImage {
        let w = cgImage.width
        let h = cgImage.height
        guard w >= 32, h >= 32 else { return cgImage }

        let isGray = (cgImage.colorSpace?.model == .monochrome) || (cgImage.bitsPerPixel <= 8)
        let colorSpace = isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = isGray
            ? CGImageAlphaInfo.none.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        let bpp = isGray ? 1 : 4
        let bytesPerRow = w * bpp

        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo),
              let rawPtr = ctx.data else {
            return cgImage
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let buf = UnsafeMutableBufferPointer(start: rawPtr.assumingMemoryBound(to: UInt8.self), count: h * bytesPerRow)

        // 1. Estimate paper background luminance (85th percentile of center 80%).
        var hist = [Int](repeating: 0, count: 256)
        var sampleCount = 0
        let yStart = h / 10, yEnd = (9 * h) / 10
        let xStart = w / 10, xEnd = (9 * w) / 10
        let stepY = max(1, (yEnd - yStart) / 300)
        let stepX = max(1, (xEnd - xStart) / 300)

        for y in stride(from: yStart, to: yEnd, by: stepY) {
            let rowOff = y * bytesPerRow
            for x in stride(from: xStart, to: xEnd, by: stepX) {
                let lum: Int
                if isGray {
                    lum = Int(buf[rowOff + x])
                } else {
                    let o = rowOff + x * 4
                    lum = (77 * Int(buf[o]) + 150 * Int(buf[o + 1]) + 29 * Int(buf[o + 2])) >> 8
                }
                hist[lum] += 1
                sampleCount += 1
            }
        }

        var bgLum = 240
        let target85 = (sampleCount * 85) / 100
        var acc = 0
        for level in 0...255 {
            acc += hist[level]
            if acc >= target85 {
                bgLum = level
                break
            }
        }
        // Skip dark photos or already pure-white synthetic pages with no gray cast.
        guard bgLum >= 145 else { return cgImage }

        // White-point sits slightly below paper background to clear gray paper + light bleed-through.
        let whitePoint = min(244.0, max(155.0, Double(bgLum) - 18.0))
        let blackPoint = 14.0
        let span = max(1.0, whitePoint - blackPoint)

        // Precompute 256-entry luminance lookup table for crisp text & clean white background.
        var lut = [UInt8](repeating: 0, count: 256)
        for v in 0...255 {
            let dv = Double(v)
            if dv <= blackPoint {
                lut[v] = 0
            } else if dv >= whitePoint {
                lut[v] = 255
            } else {
                let t = (dv - blackPoint) / span
                // Gentle gamma curve keeps faint pencil/pen strokes readable while lifting paper gray.
                let mapped = pow(t, 0.90) * 255.0
                lut[v] = UInt8(min(255, max(0, Int(mapped.rounded()))))
            }
        }

        if isGray {
            for i in 0..<buf.count {
                buf[i] = lut[Int(buf[i])]
            }
        } else {
            let colorLift = 255.0 / whitePoint
            let pixelCount = w * h
            for p in 0..<pixelCount {
                let o = p * 4
                let r = Int(buf[o])
                let g = Int(buf[o + 1])
                let b = Int(buf[o + 2])
                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                let chroma = maxC - minC

                if chroma < 26 {
                    // Neutral pixel (paper, gray bleed-through, black/gray text): apply crisp LUT.
                    let lum = (77 * r + 150 * g + 29 * b) >> 8
                    if Double(lum) >= whitePoint {
                        buf[o] = 255
                        buf[o + 1] = 255
                        buf[o + 2] = 255
                    } else {
                        buf[o] = lut[r]
                        buf[o + 1] = lut[g]
                        buf[o + 2] = lut[b]
                    }
                } else {
                    // Colored ink/stamp: lift paper tint proportionally while preserving hue & saturation.
                    buf[o] = UInt8(min(255, Int((Double(r) * colorLift).rounded())))
                    buf[o + 1] = UInt8(min(255, Int((Double(g) * colorLift).rounded())))
                    buf[o + 2] = UInt8(min(255, Int((Double(b) * colorLift).rounded())))
                }
            }
        }

        return ctx.makeImage() ?? cgImage
    }

    // MARK: - Helpers

    private static func downsampleForAnalysis(_ cgImage: CGImage, maxDimension: Int) -> CGImage? {
        let origW = cgImage.width
        let origH = cgImage.height
        let longest = max(origW, origH)
        if longest <= maxDimension { return cgImage }
        let scale = Double(maxDimension) / Double(longest)
        let w = max(32, Int((Double(origW) * scale).rounded()))
        let h = max(32, Int((Double(origH) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
