import Foundation
import CoreImage
import CoreGraphics

enum BorderRemover {
    struct DetectionResult {
        let centerX: Double       // Top-down pixel coords
        let centerY: Double       // Top-down pixel coords
        let outputWidth: Int
        let outputHeight: Int
        let skewAngleRad: Double  // Positive = paper leans right as y increases downward
        let paperLuminance: UInt8
        let hasLeftBorder: Bool
        let hasRightBorder: Bool
        let hasTopBorder: Bool
        let hasBottomBorder: Bool
    }

    /// Detects and removes scanner black borders (typically caused by scanning
    /// non-standard paper sizes in an ADF scanner with a black backing roller),
    /// while simultaneously straightening slight feed tilt via CoreGraphics.
    /// Returns nil when no black border is detected or the image is too small/dark.
    static func removeBlackBorders(from cgImage: CGImage, context: CIContext? = nil) -> CGImage? {
        _ = context
        guard let det = detectPaperBounds(in: cgImage) else { return nil }
        let origW = cgImage.width
        let origH = cgImage.height
        let outW = det.outputWidth
        let outH = det.outputHeight
        guard outW >= 64, outH >= 64,
              Double(outW) >= Double(origW) * 0.2,
              Double(outH) >= Double(origH) * 0.2 else {
            return nil
        }

        let isGray = (cgImage.colorSpace?.model == .monochrome) || (cgImage.bitsPerPixel <= 8)
        let colorSpace = isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = isGray
            ? CGImageAlphaInfo.none.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        let bytesPerRow = isGray ? outW : outW * 4

        guard let ctx = CGContext(data: nil,
                                  width: outW,
                                  height: outH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow,
                                  space: colorSpace,
                                  bitmapInfo: bitmapInfo) else {
            return nil
        }

        // Fill with paper background color so tiny corner wedges from deskew rotation
        // blend seamlessly into paper instead of turning black.
        let bg = CGFloat(det.paperLuminance >= 220 ? 1.0 : Double(det.paperLuminance) / 255.0)
        if isGray {
            ctx.setFillColor(gray: bg, alpha: 1.0)
        } else {
            ctx.setFillColor(red: bg, green: bg, blue: bg, alpha: 1.0)
        }
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        ctx.interpolationQuality = .high
        let centerXCG = CGFloat(det.centerX)
        let centerYCG = CGFloat(Double(origH) - det.centerY)

        ctx.translateBy(x: CGFloat(outW) * 0.5, y: CGFloat(outH) * 0.5)
        if abs(det.skewAngleRad) > 1e-4 {
            ctx.rotate(by: CGFloat(-det.skewAngleRad))
        }
        ctx.translateBy(x: -centerXCG, y: -centerYCG)
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: origW, height: origH))

        return ctx.makeImage()
    }

    static func detectPaperBounds(in cgImage: CGImage) -> DetectionResult? {
        let origW = cgImage.width
        let origH = cgImage.height
        guard origW >= 64, origH >= 64 else { return nil }

        // Downsample to <= 1024px on the longest side in 8-bit grayscale for fast analysis.
        let scale = min(1.0, 1024.0 / Double(max(origW, origH)))
        let w = max(32, Int((Double(origW) * scale).rounded()))
        let h = max(32, Int((Double(origH) * scale).rounded()))

        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let rawPtr = ctx.data else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = UnsafeBufferPointer(start: rawPtr.assumingMemoryBound(to: UInt8.self), count: w * h)

        // 1. Estimate paper brightness from the central 50% of the image.
        var centerHist = [Int](repeating: 0, count: 256)
        var centerCount = 0
        let y0 = h / 4, y1 = (3 * h) / 4
        let x0 = w / 4, x1 = (3 * w) / 4
        for y in y0..<y1 {
            let rowOff = y * w
            for x in x0..<x1 {
                centerHist[Int(pixels[rowOff + x])] += 1
                centerCount += 1
            }
        }
        var paperLum = 255
        var accum = 0
        let target75 = (centerCount * 3) / 4
        for level in 0...255 {
            accum += centerHist[level]
            if accum >= target75 {
                paperLum = level
                break
            }
        }
        // Bail out on all-black or very dark images so we don't crop dark photos.
        guard paperLum >= 100 else { return nil }
        let thresh = UInt8(min(max(Int(Double(paperLum) * 0.42), 55), 115))

        // 2. Sample horizontal rows to locate sustained paper transitions from left and right.
        //    Using a sustained run ignores 1-2px bright sensor artifacts at x=0 and dust specks.
        let runLen = max(8, w / 60)
        let minBright = Int(ceil(Double(runLen) * 0.85))
        let sampleCount = min(h, 120)
        let yStart = Int(Double(h) * 0.03)
        let yEnd = max(yStart + 1, Int(Double(h) * 0.97))

        var ys: [Double] = []
        var xsLeft: [Double] = []
        var xsRight: [Double] = []
        ys.reserveCapacity(sampleCount)
        xsLeft.reserveCapacity(sampleCount)
        xsRight.reserveCapacity(sampleCount)

        var prefix = [Int](repeating: 0, count: w + 1)
        for i in 0..<sampleCount {
            let y = sampleCount > 1
                ? yStart + (i * (yEnd - yStart)) / (sampleCount - 1)
                : h / 2
            let rowOff = y * w
            prefix[0] = 0
            for x in 0..<w {
                prefix[x + 1] = prefix[x] + (pixels[rowOff + x] > thresh ? 1 : 0)
            }

            var leftEdge: Int? = nil
            let maxLeftX = w - runLen
            if maxLeftX >= 0 {
                for x in 0...maxLeftX {
                    if pixels[rowOff + x] > thresh && (prefix[x + runLen] - prefix[x]) >= minBright {
                        leftEdge = x
                        break
                    }
                }
            }

            var rightEdge: Int? = nil
            if runLen <= w {
                for x in stride(from: w - 1, through: runLen - 1, by: -1) {
                    if pixels[rowOff + x] > thresh && (prefix[x + 1] - prefix[x + 1 - runLen]) >= minBright {
                        rightEdge = x
                        break
                    }
                }
            }

            if let l = leftEdge, let r = rightEdge, (r - l) >= w / 4 {
                ys.append(Double(y))
                xsLeft.append(Double(l))
                xsRight.append(Double(r))
            }
        }

        let inlierTol = max(3.0, Double(w) * 0.008)
        guard let fitL = fitRobustLine(ys: ys, xs: xsLeft, inlierTol: inlierTol),
              let fitR = fitRobustLine(ys: ys, xs: xsRight, inlierTol: inlierTol) else {
            return nil
        }

        // 3. Verify whether each side actually has a dark border (vs. paper flush with frame).
        let minSideBorder = max(3.0, Double(w) * 0.005)
        let midY = Double(h) * 0.5
        let leftAtMid = fitL.a + fitL.b * midY
        let rightAtMid = fitR.a + fitR.b * midY

        let hasLeftBorder = leftAtMid >= minSideBorder &&
            darkFractionOutside(pixels: pixels, w: w, h: h, ys: ys, thresh: thresh, isLeft: true, a: fitL.a, b: fitL.b) >= 0.65
        let hasRightBorder = (Double(w - 1) - rightAtMid) >= minSideBorder &&
            darkFractionOutside(pixels: pixels, w: w, h: h, ys: ys, thresh: thresh, isLeft: false, a: fitR.a, b: fitR.b) >= 0.65

        var aL = fitL.a, bL = fitL.b
        var aR = fitR.a, bR = fitR.b

        if !hasLeftBorder {
            aL = 0
            bL = 0
            if hasRightBorder {
                let minR = min(fitR.a, fitR.a + fitR.b * Double(h - 1))
                aR = minR
                bR = 0
            }
        }
        if !hasRightBorder {
            aR = Double(w - 1)
            bR = 0
            if hasLeftBorder {
                let maxL = max(fitL.a, fitL.a + fitL.b * Double(h - 1))
                aL = maxL
                bL = 0
            }
        }

        // 4. Detect top and bottom black borders within the horizontal paper span.
        let runV = max(6, h / 120)
        var rowIsPaper = [Bool](repeating: false, count: h)
        for y in 0..<h {
            let xl = max(0, min(w - 1, Int((aL + bL * Double(y)).rounded())))
            let xr = max(0, min(w - 1, Int((aR + bR * Double(y)).rounded())))
            let span = xr - xl
            let pad = max(4, span / 20)
            if xr - pad > xl + pad {
                let rowOff = y * w
                var bright = 0
                let count = (xr - pad) - (xl + pad)
                for x in (xl + pad)..<(xr - pad) {
                    if pixels[rowOff + x] > thresh { bright += 1 }
                }
                rowIsPaper[y] = Double(bright) >= Double(count) * 0.5
            }
        }

        let minVertRun = Int(ceil(Double(runV) * 0.85))
        var yTop = 0
        for y in 0..<(h / 3) {
            var count = 0
            for k in 0..<runV where (y + k) < h {
                if rowIsPaper[y + k] { count += 1 }
            }
            if count >= minVertRun {
                yTop = y
                break
            }
        }

        var yBot = h - 1
        for y in stride(from: h - 1, through: (2 * h) / 3, by: -1) {
            var count = 0
            for k in 0..<runV where (y - k) >= 0 {
                if rowIsPaper[y - k] { count += 1 }
            }
            if count >= minVertRun {
                yBot = y
                break
            }
        }

        let minVertBorder = max(3, h / 200)
        let hasTopBorder = yTop >= minVertBorder
        let hasBottomBorder = (h - 1 - yBot) >= minVertBorder
        if !hasTopBorder { yTop = 0 }
        if !hasBottomBorder { yBot = h - 1 }

        // No border on any side -> leave the image untouched.
        guard hasLeftBorder || hasRightBorder || hasTopBorder || hasBottomBorder else {
            return nil
        }

        // 5. Map geometry back to original pixels + apply small edge-cleanup inset
        //    only on sides where a black border was detected.
        let sx = Double(origW) / Double(w)
        let sy = Double(origH) / Double(h)
        let inset = max(3.0, Double(min(origW, origH)) * 0.002)

        let topY = hasTopBorder ? min(Double(origH - 1), Double(yTop) * sy + inset) : 0.0
        let botY = hasBottomBorder ? max(topY + 1, Double(yBot) * sy - inset) : Double(origH)
        let centerY = (topY + botY) * 0.5
        let centerYS = centerY / sy

        let xLeftMid = clamp((aL + bL * centerYS) * sx + (hasLeftBorder ? inset : 0.0), 0, Double(origW))
        let xRightMid = clamp((aR + bR * centerYS) * sx - (hasRightBorder ? inset : 0.0), 0, Double(origW))
        let centerX = (xLeftMid + xRightMid) * 0.5

        // Convert slope from downsampled space to original pixel space.
        let slopeOrig: Double
        if hasLeftBorder && hasRightBorder {
            slopeOrig = ((bL + bR) * 0.5) * (sx / sy)
        } else {
            slopeOrig = 0.0
        }
        let skewAngle = atan(slopeOrig)

        let perpWidth = (xRightMid - xLeftMid) * cos(skewAngle)
        let height = botY - topY
        let outW = Int(floor(perpWidth))
        let outH = Int(floor(height))

        guard outW >= 64, outH >= 64,
              Double(outW) >= Double(origW) * 0.2,
              Double(outH) >= Double(origH) * 0.2 else {
            return nil
        }

        return DetectionResult(
            centerX: centerX,
            centerY: centerY,
            outputWidth: outW,
            outputHeight: outH,
            skewAngleRad: skewAngle,
            paperLuminance: UInt8(paperLum),
            hasLeftBorder: hasLeftBorder,
            hasRightBorder: hasRightBorder,
            hasTopBorder: hasTopBorder,
            hasBottomBorder: hasBottomBorder
        )
    }

    private static func darkFractionOutside(
        pixels: UnsafeBufferPointer<UInt8>, w: Int, h: Int,
        ys: [Double], thresh: UInt8, isLeft: Bool, a: Double, b: Double
    ) -> Double {
        var dark = 0
        var total = 0
        for yVal in ys {
            let y = max(0, min(h - 1, Int(yVal.rounded())))
            let edge = Int((a + b * yVal).rounded())
            let rowOff = y * w
            if isLeft {
                // Skip columns 0..1 to ignore 1-2px back-side CIS sensor artifacts.
                let startX = 2
                let endX = min(w - 1, edge - 2)
                if endX > startX {
                    for x in startX..<endX {
                        if pixels[rowOff + x] <= thresh { dark += 1 }
                        total += 1
                    }
                }
            } else {
                let startX = max(0, edge + 2)
                let endX = w - 2
                if endX > startX {
                    for x in startX..<endX {
                        if pixels[rowOff + x] <= thresh { dark += 1 }
                        total += 1
                    }
                }
            }
        }
        return total > 0 ? Double(dark) / Double(total) : 0.0
    }

    /// Theil-Sen median slope + inlier OLS refinement (50% breakdown point).
    private static func fitRobustLine(ys: [Double], xs: [Double], inlierTol: Double) -> (a: Double, b: Double)? {
        let n = ys.count
        guard n >= 4 else { return nil }
        guard let yMin = ys.min(), let yMax = ys.max(), yMax > yMin else { return nil }
        let dyMin = (yMax - yMin) * 0.2
        let maxSlope = 0.35 // ~19 degrees

        var slopes: [Double] = []
        slopes.reserveCapacity((n * n) / 4)
        for i in 0..<n {
            for j in (i + 1)..<n {
                let dy = ys[j] - ys[i]
                if dy >= dyMin {
                    let s = (xs[j] - xs[i]) / dy
                    if abs(s) <= maxSlope {
                        slopes.append(s)
                    }
                }
            }
        }
        guard !slopes.isEmpty else { return nil }
        slopes.sort()
        var b = slopes[slopes.count / 2]

        var intercepts = [Double](repeating: 0, count: n)
        for i in 0..<n { intercepts[i] = xs[i] - b * ys[i] }
        intercepts.sort()
        var a = intercepts[n / 2]

        // Refine with OLS on inliers.
        var sumY = 0.0, sumX = 0.0
        var inlierIndices: [Int] = []
        inlierIndices.reserveCapacity(n)
        for i in 0..<n {
            if abs(xs[i] - (a + b * ys[i])) <= inlierTol {
                inlierIndices.append(i)
                sumY += ys[i]
                sumX += xs[i]
            }
        }
        if inlierIndices.count >= 4 {
            let cnt = Double(inlierIndices.count)
            let meanY = sumY / cnt
            let meanX = sumX / cnt
            var num = 0.0, den = 0.0
            for i in inlierIndices {
                let dy = ys[i] - meanY
                num += dy * (xs[i] - meanX)
                den += dy * dy
            }
            if den > 1e-6 {
                b = num / den
                a = meanX - b * meanY
            }
        }
        return (a, b)
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(v, lo), hi)
    }
}
