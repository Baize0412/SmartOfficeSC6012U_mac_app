import Foundation
import AppKit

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
        print("PASS: incomplete frame rejection, black/white polarity, blank detection, multipage PDF dimensions")
    }
}
