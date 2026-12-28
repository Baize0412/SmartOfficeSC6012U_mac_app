import Foundation
import AppKit
import PDFKit

@main
struct ExportTests {
    static func brightness(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: w * h))
    }

    @MainActor static func main() throws {
        let build = ScannerManager.buildCGImage
        precondition(build(Data(count: 8160), 2592, 3116, .color) == nil)
        precondition(build(Data(count: 5), 2, 1, .color) == nil)
        let mono = build(Data([0x80,0x80]), 9, 1, .bw)!
        let values = brightness(mono)
        precondition(values[0] == 0 && values[1] == 255 && values[8] == 0)
        let processed = ScannerManager.postProcessImage(mono, brightness: 0, contrast: 0, autoCrop: true)
        precondition(brightness(processed) == values)
        var gray = Data(repeating: 224, count: 512 * 512)
        precondition(ScannerManager.isMostlyBlank(build(gray, 512, 512, .gray)!))
        gray.replaceSubrange(3000..<3600, with: Data(repeating: 56, count: 600))
        precondition(!ScannerManager.isMostlyBlank(build(gray, 512, 512, .gray)!))

        func page(_ cg: CGImage, _ dpi: Int) -> ScannedPage {
            let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            return ScannedPage(image: image, dpi: dpi, sideLabel: "test", timestamp: Date())
        }
        let rgb = build(Data(repeating: 224, count: 400 * 600 * 3), 400, 600, .color)!
        let second = build(Data(repeating: 180, count: 900 * 300), 900, 300, .gray)!
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        try ScannerManager.writePDF([page(rgb, 200), page(second, 300)], to: url)
        let pdf = CGPDFDocument(url as CFURL)!
        precondition(pdf.numberOfPages == 2)
        precondition(pdf.page(at: 1)!.getBoxRect(.mediaBox).size == CGSize(width: 144, height: 216))
        precondition(pdf.page(at: 2)!.getBoxRect(.mediaBox).size == CGSize(width: 216, height: 72))

        // Black border removal tests:
        // 1) Clean white page without black borders should stay untouched.
        let cleanPage = build(Data(repeating: 245, count: 600 * 800), 600, 800, .gray)!
        let ciCtx = CIContext(options: nil)
        precondition(BorderRemover.removeBlackBorders(from: cleanPage, context: ciCtx) == nil)

        // 2) Skewed paper with thick left/right black borders + 1px column-0 bright sensor artifact.
        let bwW = 800, bwH = 1000
        var borderBuf = Data(repeating: 0, count: bwW * bwH)
        for y in 0..<bwH {
            borderBuf[y * bwW] = 185 // simulate back-side 1px bright sensor line at x=0
            let shift = Int(Double(y) * 0.015) // ~0.86 deg tilt
            let left = 90 + shift
            let right = 680 + shift
            for x in left..<right {
                borderBuf[y * bwW + x] = 248
            }
        }
        let bordered = build(borderBuf, bwW, bwH, .gray)!
        let trimmed = BorderRemover.removeBlackBorders(from: bordered, context: ciCtx)!
        precondition(trimmed.width >= 570 && trimmed.width <= 595, "unexpected trimmed width \(trimmed.width)")
        precondition(trimmed.height >= 980 && trimmed.height <= 1000, "unexpected trimmed height \(trimmed.height)")
        let trimmedVals = brightness(trimmed)
        let darkPixels = trimmedVals.filter { $0 < 120 }.count
        precondition(darkPixels == 0, "residual dark border pixels: \(darkPixels)")

        // 3) Background whitening: gray paper (210) -> white (255), dark text stays dark, red stamp stays red.
        let whW = 400, whH = 400
        var whBuf = Data(count: whW * whH * 3)
        for y in 0..<whH {
            for x in 0..<whW {
                let o = (y * whW + x) * 3
                if x >= 40 && x < 120 && y >= 40 && y < 120 {
                    // Dark text block
                    whBuf[o] = 30; whBuf[o + 1] = 30; whBuf[o + 2] = 30
                } else if x >= 220 && x < 300 && y >= 220 && y < 300 {
                    // Red seal / annotation
                    whBuf[o] = 210; whBuf[o + 1] = 40; whBuf[o + 2] = 40
                } else {
                    // Grayish paper background
                    whBuf[o] = 210; whBuf[o + 1] = 210; whBuf[o + 2] = 210
                }
            }
        }
        let grayPaperRGB = build(whBuf, whW, whH, .color)!
        let whitened = ImageEnhancer.whitenBackground(grayPaperRGB)
        let whCtx = CGContext(data: nil, width: whW, height: whH, bitsPerComponent: 8,
                              bytesPerRow: whW * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        whCtx.draw(whitened, in: CGRect(x: 0, y: 0, width: whW, height: whH))
        let whPtr = whCtx.data!.assumingMemoryBound(to: UInt8.self)
        let bgIdx = (10 * whW + 10) * 4
        precondition(whPtr[bgIdx] == 255 && whPtr[bgIdx + 1] == 255 && whPtr[bgIdx + 2] == 255, "background not whitened")
        let txtIdx = (80 * whW + 80) * 4
        precondition(whPtr[txtIdx] < 60, "text washed out")
        let redIdx = (260 * whW + 260) * 4
        precondition(Int(whPtr[redIdx]) - Int(whPtr[redIdx + 1]) > 100, "red ink lost saturation")

        // 4) Lossless rotation (90°/180°/270°) + Searchable PDF invisible text layer (Chinese + English).
        let rotTest = ImageEnhancer.rotate(grayPaperRGB, clockwiseDegrees: 90)!
        precondition(rotTest.width == whH && rotTest.height == whW)
        let rotBack = ImageEnhancer.rotate(rotTest, clockwiseDegrees: 270)!
        precondition(rotBack.width == whW && rotBack.height == whH)

        let blocks = [
            OCRBlock(text: "Plustek SmartOffice SC6012U", boundingBox: CGRect(x: 0.1, y: 0.75, width: 0.6, height: 0.08)),
            OCRBlock(text: "电工特种作业理论考核试题", boundingBox: CGRect(x: 0.1, y: 0.55, width: 0.6, height: 0.08))
        ]
        let searchablePage = ScannedPage(
            image: NSImage(cgImage: whitened, size: NSSize(width: whitened.width, height: whitened.height)),
            dpi: 200, sideLabel: "正面", timestamp: Date(),
            ocrText: blocks.map(\.text).joined(separator: "\n"), ocrBlocks: blocks
        )
        let searchableURL = url.deletingPathExtension().appendingPathExtension("searchable.pdf")
        try ScannerManager.writePDF([searchablePage], to: searchableURL, searchable: true)
        let searchableDoc = PDFDocument(url: searchableURL)!
        let extracted = searchableDoc.page(at: 0)?.string ?? ""
        precondition(extracted.contains("SC6012U") && extracted.contains("电工特种作业"),
                     "searchable PDF missing embedded text: \(extracted)")

        print("PASS: incomplete frame rejection, black/white polarity, blank detection, multipage PDF, black-border removal, background whitening, rotation, searchable PDF")
    }
}
