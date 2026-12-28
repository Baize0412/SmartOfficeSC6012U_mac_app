import Foundation
import AppKit
import CoreImage
import CoreText
import Vision
import UniformTypeIdentifiers

enum ScanColorMode: String, CaseIterable, Identifiable {
    case color = "彩色 (24位 RGB)"
    case gray  = "灰阶 (8位)"
    case bw    = "黑白 (1位文档)"
    var id: String { rawValue }

    var cMode: sc6012u_color_mode_t {
        switch self {
        case .color: return SC6012U_MODE_RGB
        case .gray:  return SC6012U_MODE_GRAY
        case .bw:    return SC6012U_MODE_BW
        }
    }

    var bitsPerPixel: UInt8 {
        self == .bw ? 1 : 8
    }
}

enum ColorDropout: String, CaseIterable, Identifiable {
    case none  = "无滤色"
    case red   = "滤红"
    case green = "滤绿"
    case blue  = "滤蓝"
    var id: String { rawValue }

    var cDropout: sc6012u_dropout_t {
        switch self {
        case .none:  return SC6012U_DROPOUT_NONE
        case .red:   return SC6012U_DROPOUT_RED
        case .green: return SC6012U_DROPOUT_GREEN
        case .blue:  return SC6012U_DROPOUT_BLUE
        }
    }
}

struct PaperPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let width300: UInt32
    let height300: UInt32

    static let all: [PaperPreset] = [
        PaperPreset(id: "a4_p", name: "A4 纵向 (210×297 mm)", width300: 2482, height300: 3508),
        PaperPreset(id: "a4_l", name: "A4 横向 (297×210 mm)", width300: 3508, height300: 2482),
        PaperPreset(id: "a3",   name: "A3 (297×420 mm)",      width300: 3508, height300: 4961),
        PaperPreset(id: "a5_p", name: "A5 纵向 (148×210 mm)", width300: 1748, height300: 2480),
        PaperPreset(id: "a5_l", name: "A5 横向 (210×148 mm)", width300: 2480, height300: 1748),
        PaperPreset(id: "b5",   name: "B5 JIS (182×257 mm)",  width300: 2150, height300: 3036),
        PaperPreset(id: "ltr",  name: "信纸 Letter (8.5×11\")", width300: 2550, height300: 3300),
        PaperPreset(id: "ldg",  name: "Ledger (11×17\")",     width300: 3300, height300: 5100),
        PaperPreset(id: "card", name: "名片 (91×55 mm)",      width300: 1075, height300: 650),
        PaperPreset(id: "id",   name: "证件/信用卡",           width300: 1016, height300: 638),
        PaperPreset(id: "long", name: "长纸模式 (210×1270 mm)", width300: 2482, height300: 15000),
        PaperPreset(id: "max",  name: "最大扫描面积",           width300: 3508, height300: 4961)
    ]
}

struct ScannedPage: Identifiable {
    let id = UUID()
    var image: NSImage
    var dpi: Int
    var sideLabel: String
    var timestamp: Date
    var ocrText: String = ""
    var ocrBlocks: [OCRBlock] = []
}

final class LogBridge {
    var onLog: ((String) -> Void)?
}

private func cLogCallback(_ msg: UnsafePointer<CChar>?, _ ctx: UnsafeMutableRawPointer?) {
    guard let msg = msg, let ctx = ctx else { return }
    let bridge = Unmanaged<LogBridge>.fromOpaque(ctx).takeUnretainedValue()
    let str = String(cString: msg)
    bridge.onLog?(str)
}

// USB calls run on ioQueue. Each queued operation retains the connection
// (including its C callback target) until the operation finishes.
private final class ScannerConnection: @unchecked Sendable {
    let handle: OpaquePointer
    let bridge = LogBridge()

    init?() {
        guard let h = sc6012u_create() else { return nil }
        handle = h
        sc6012u_set_log_callback(h, cLogCallback, Unmanaged.passUnretained(bridge).toOpaque())
    }

    deinit { sc6012u_destroy(handle) }
}

@MainActor
final class ScannerManager: ObservableObject {
    // Connection & Hardware State
    @Published var isConnected: Bool = false
    @Published var paperPresent: Bool = false
    @Published var deviceTitle: String = "Plustek SmartOffice SC6012U"
    @Published var firmwareVersion: String = "-"
    @Published var usbPipeSummary: String = "未连接"
    @Published var statusMessage: String = "正在等待连接 SmartOffice SC6012U (VID:07B3 PID:0E10/0E32)..."
    @Published var isScanning: Bool = false
    @Published var scanProgress: Double = 0.0
    @Published var debugLogs: [String] = []

    // Scan Settings
    @Published var colorMode: ScanColorMode = .color
    @Published var duplex: Bool = true
    @Published var dpi: Int = 200
    @Published var paper: PaperPreset = PaperPreset.all[0]
    @Published var dropout: ColorDropout = .none
    @Published var brightness: Double = 0.0      // -50...50
    @Published var contrast: Double = 0.0        // -50...50
    @Published var threshold: Double = 128.0     // 0...255
    @Published var removeBlackBorders: Bool = true
    @Published var autoOrient: Bool = true
    @Published var whitenBackground: Bool = true
    @Published var autoCropAndDeskew: Bool = true
    @Published var skipBlankPages: Bool = false
    @Published var enableOCR: Bool = true
    @Published var searchablePDF: Bool = true
    @Published var continuousADF: Bool = true

    // Scanned Pages
    @Published var pages: [ScannedPage] = []
    @Published var selectedPageID: UUID?

    // UI State
    @Published var showDiagnostics: Bool = false
    @Published var showOCRText: Bool = false
    @Published var zoomScale: CGFloat = 1.0

    private let connection = ScannerConnection()
    private var pollTimer: Timer?
    private nonisolated static let ciContext = CIContext(options: nil)
    private let ioQueue = DispatchQueue(label: "com.plustek.sc6012u.io", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "com.plustek.sc6012u.processing", qos: .userInitiated)
    private let logFileURL = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("easyscan_debug.log")

    init() {
        // Preserve the last session for troubleshooting, while bounding idle polling logs.
        if let size = try? logFileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > 5 * 1024 * 1024 {
            let previous = logFileURL.deletingPathExtension().appendingPathExtension("previous.log")
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: logFileURL, to: previous)
        }
        connection?.bridge.onLog = { [weak self] line in
            Task { @MainActor in
                self?.appendLog(line)
            }
        }
        appendLog("[APP] EasyScan for Mac (SC6012U 原生 IOKit 驱动 v4) 已启动")
        refreshConnection()
        startPolling()
    }

    deinit {
        pollTimer?.invalidate()
    }

    func appendLog(_ text: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let line = "[\(df.string(from: Date()))] \(text)"
        debugLogs.append(line)
        if debugLogs.count > 400 {
            debugLogs.removeFirst(debugLogs.count - 400)
        }
        if let data = (line + "\n").data(using: .utf8) {
            if let fh = try? FileHandle(forWritingTo: logFileURL) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: logFileURL)
            }
        }
    }

    func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, !self.isScanning else { return }
                self.pollHardwareQuietly()
            }
        }
    }

    private func pollHardwareQuietly() {
        guard let connection else { return }
        ioQueue.async { [weak self] in
            let h = connection.handle
            let present = sc6012u_is_device_present()
            if !present {
                sc6012u_close(h)
                Task { @MainActor in
                    if self?.isConnected == true {
                        self?.isConnected = false
                        self?.paperPresent = false
                        self?.usbPipeSummary = "未连接"
                        self?.statusMessage = "扫描仪已断开，等待重新连接 (VID:07B3 PID:0E10/0E32)"
                        self?.appendLog("[USB] 设备已断开")
                    }
                }
                return
            }

            if !sc6012u_is_open(h) {
                if sc6012u_open(h) == SC6012U_OK.rawValue {
                    var info = sc6012u_device_info_t()
                    _ = sc6012u_inquiry(h, &info)
                    var hw = sc6012u_hw_status_t()
                    let hasPaper = (sc6012u_read_paper_sensor(h, &hw) == SC6012U_OK.rawValue) && hw.paper_present
                    let vendor = Self.cTupleToString(info.vendor)
                    let product = Self.cTupleToString(info.product)
                    let fw = Self.cTupleToString(info.firmware)
                    let pipeStr = "BulkIN #\(info.pipe_bulk_in) (\(info.max_packet_in)B) / BulkOUT #\(info.pipe_bulk_out)"
                    Task { @MainActor in
                        self?.isConnected = true
                        self?.paperPresent = hasPaper
                        self?.deviceTitle = product.isEmpty ? "Plustek SmartOffice SC6012U" : "\(vendor) \(product)"
                        self?.firmwareVersion = fw.isEmpty ? "29AU" : fw
                        self?.usbPipeSummary = pipeStr
                        self?.statusMessage = hasPaper ? "已就绪 — ADF 进纸器检测到纸张" : "已连接 — 请在 ADF 进纸器放入纸张"
                    }
                }
            } else {
                var hw = sc6012u_hw_status_t()
                if sc6012u_read_paper_sensor(h, &hw) == SC6012U_OK.rawValue {
                    let hasPaper = hw.paper_present
                    Task { @MainActor in
                        guard self?.paperPresent != hasPaper else { return }
                        self?.paperPresent = hasPaper
                        if self?.isScanning == false {
                            self?.statusMessage = hasPaper ? "已就绪 — ADF 进纸器检测到纸张" : "已连接 — 请在 ADF 进纸器放入纸张"
                        }
                    }
                }
            }
        }
    }

    func refreshConnection() {
        appendLog("[APP] 正在扫描 USB 总线 (VID=0x07B3, PID=0x0E10/0x0E32)...")
        pollHardwareQuietly()
    }

    func resetUSB() {
        guard !isScanning else { return }
        guard let connection, isConnected else {
            appendLog("[USB] 未连接设备，无法复位")
            return
        }
        ioQueue.async {
            _ = sc6012u_usb_vendor_reset(connection.handle)
        }
    }

    func ejectPaper() {
        guard !isScanning else { return }
        guard let connection, isConnected else {
            statusMessage = "未检测到扫描仪，无法执行退纸"
            return
        }
        statusMessage = "正在退纸..."
        ioQueue.async { [weak self] in
            let rc = sc6012u_eject_paper(connection.handle)
            Task { @MainActor in
                self?.statusMessage = (rc == SC6012U_OK.rawValue) ? "退纸完成" : "退纸失败 (错误码: \(rc))"
            }
        }
    }

    func applyQuickProfile(_ index: Int) {
        switch index {
        case 0: // A4 彩色双面 200dpi
            colorMode = .color; duplex = true; dpi = 200; paper = PaperPreset.all[0]
        case 1: // A4 灰阶双面 200dpi
            colorMode = .gray; duplex = true; dpi = 200; paper = PaperPreset.all[0]
        case 2: // A4 黑白双面 300dpi
            colorMode = .bw; duplex = true; dpi = 300; paper = PaperPreset.all[0]
        case 3: // A3 彩色单面 200dpi
            colorMode = .color; duplex = false; dpi = 200; paper = PaperPreset.all[2]
        case 4: // 名片/证件 300dpi
            colorMode = .color; duplex = true; dpi = 300; paper = PaperPreset.all[8]
        default: break
        }
        appendLog("[预设] 已切换至: \(paper.name) / \(colorMode.rawValue) / \(dpi)DPI / \(duplex ? "双面" : "单面")")
    }

    func startScan() {
        guard !isScanning else { return }
        guard let connection, isConnected else {
            statusMessage = "未检测到 SmartOffice SC6012U，请先连接 USB 线并打开扫描仪电源（或点击“生成离线测试页”体验功能）"
            return
        }

        let pagesBeforeScan = pages.count
        isScanning = true
        scanProgress = 0.05
        statusMessage = "正在发送扫描参数 (SET WINDOW)..."

        var params = sc6012u_scan_params_t()
        params.dpi_x = UInt16(dpi)
        params.dpi_y = UInt16(dpi)
        params.x_300 = 0
        params.y_300 = 0
        params.width_300 = paper.width300
        params.height_300 = paper.height300
        params.mode = colorMode.cMode
        params.bits_per_pixel = colorMode.bitsPerPixel
        params.duplex = duplex
        params.brightness = UInt8(max(0, min(255, Int(128 + brightness * 2.5))))
        params.contrast = UInt8(max(0, min(255, Int(128 + contrast * 2.5))))
        params.threshold = UInt8(max(0, min(255, Int(threshold))))
        params.dropout = dropout.cDropout
        params.continuous = continuousADF

        let localDpi = dpi
        let localMode = colorMode
        let localDuplex = duplex
        let localContinuous = continuousADF
        let localBrightness = brightness
        let localContrast = contrast
        let localRemoveBorders = removeBlackBorders
        let localAutoOrient = autoOrient
        let localWhiten = whitenBackground
        let localAutoCrop = autoCropAndDeskew
        let localSkipBlank = skipBlankPages
        let localOCR = enableOCR

        let settings = params
        ioQueue.async { [weak self] in
            guard let self else { return }
            let h = connection.handle
            var window = settings
            var sheetCount = 0
            let processingGroup = DispatchGroup()
            var batchError: String?

            // Continuous ADF protocol (matching ScanAPI_x64.dll):
            // 1. Send SET WINDOW (with SEND 0x2A/0xA1 = 36 00 00 00 for continuous) ONCE per batch.
            // 2. Send SCAN (0x1B) ONCE per batch so the ADF motor keeps running continuously.
            // 3. Loop wait_scan_ready -> read front/back -> enqueue async image processing on
            //    processingQueue (without blocking ioQueue!) until NO_PAPER.
            // 4. Send OBJECT POSITION (0x31 0x01) ONCE at the end of the batch.
            let setup = sc6012u_set_window(h, &window)
            if setup != SC6012U_OK.rawValue {
                batchError = "设置扫描参数失败（\(setup)），请查看诊断日志"
            } else {
                let start = sc6012u_start_scan(h, localDuplex)
                if start != SC6012U_OK.rawValue {
                    var status: UInt16 = 0
                    _ = sc6012u_read_device_status(h, &status)
                    batchError = "启动扫描失败（\(start)，状态 0x\(String(format: "%04X", status))）"
                }
            }

            if batchError == nil {
                while true {
                    sheetCount += 1
                    let sheet = sheetCount
                    DispatchQueue.main.async {
                        self.statusMessage = "正在连续扫描第 \(sheet) 张纸..."
                        self.scanProgress = min(0.92, 0.15 + Double(sheet) * 0.05)
                    }

                    let ready = sc6012u_wait_scan_ready(h, 30000)
                    if ready == SC6012U_ERR_NO_PAPER.rawValue {
                        if sheet == 1 {
                            batchError = "进纸器无纸，请先在 ADF 放入纸张"
                        } else {
                            let doneCount = sheet - 1
                            DispatchQueue.main.async {
                                self.appendLog("[SCAN] 连续进纸完成，共扫描 \(doneCount) 张纸")
                            }
                        }
                        break
                    }
                    if ready == SC6012U_ERR_PAPER_JAM.rawValue {
                        batchError = "第 \(sheet) 张检测到卡纸，请取出纸张后重试"
                        break
                    }
                    if ready == SC6012U_ERR_COVER_OPEN.rawValue {
                        batchError = "扫描仪上盖未合紧，请合上后重试"
                        break
                    }
                    guard ready == SC6012U_OK.rawValue else {
                        batchError = "第 \(sheet) 张等待扫描仪就绪失败（\(ready)），请检查进纸状态"
                        break
                    }

                    // Drain both sides immediately on ioQueue and hand off to processingQueue
                    // so the scanner's internal buffer never stalls while CPU/Vision processes sheet N.
                    var readError: String?
                    var rawSides: [(cgImage: CGImage, dpi: Int, label: String)] = []
                    for side in 0..<(localDuplex ? 2 : 1) {
                        let label = localDuplex ? (side == 0 ? "正面" : "背面") : "单面"
                        let name = "第 \(sheet) 张\(label)"
                        var frame = sc6012u_page_t()
                        let rc = sc6012u_read_page(h, UInt8(side), &window, &frame)
                        let info = frame.info
                        let log = "[SCAN] \(name) layout=\(info.layout) \(info.width)×\(info.lines) px，行长 \(info.bytes_per_line)，间隔 \(info.gap)，接收 \(frame.received_bytes)/\(info.total_bytes) 字节"
                        DispatchQueue.main.async { self.appendLog(log) }

                        guard rc == SC6012U_OK.rawValue, let pixels = frame.pixels else {
                            readError = "\(name) 读取失败（\(rc)，\(frame.received_bytes)/\(info.total_bytes) 字节），未保存该面"
                            break
                        }
                        let data = Data(bytesNoCopy: pixels, count: frame.row_bytes * Int(info.lines), deallocator: .free)
                        guard let image = Self.buildCGImage(raw: data, width: Int(info.width), height: Int(info.lines), mode: localMode) else {
                            readError = "\(name) 图像重建失败，未保存该面"
                            break
                        }
                        let actualDpi = info.dpi_x > 0 ? Int(info.dpi_x) : localDpi
                        rawSides.append((cgImage: image, dpi: actualDpi, label: label))
                    }

                    // Hand the whole sheet (front+back) to processingQueue as one unit so
                    // ioQueue immediately releases the hardware buffer and feeds sheet N+1.
                    let expectedSides = localDuplex ? 2 : 1
                    let incompleteDuplex = (readError != nil && rawSides.count < expectedSides)
                    if !rawSides.isEmpty && !incompleteDuplex {
                        let sheetRaw = rawSides
                        processingGroup.enter()
                        self.processingQueue.async {
                            autoreleasepool {
                                var processedUI: [(cgImage: CGImage, dpi: Int, label: String, ocrText: String, ocrBlocks: [OCRBlock])] = []
                                for item in sheetRaw {
                                    var processed = Self.postProcessImage(
                                        item.cgImage,
                                        brightness: localBrightness,
                                        contrast: localContrast,
                                        removeBlackBorders: localRemoveBorders,
                                        whitenBackground: localWhiten,
                                        autoCrop: localAutoCrop
                                    )
                                    if localSkipBlank && Self.isMostlyBlank(processed) {
                                        let skippedLabel = item.label
                                        DispatchQueue.main.async {
                                            self.appendLog("[过滤] 自动跳过空白页（第 \(sheet) 张\(skippedLabel)）")
                                        }
                                        continue
                                    }
                                    if localAutoOrient {
                                        let oriented = ImageEnhancer.autoOrient(processed)
                                        processed = oriented.image
                                        if oriented.rotatedDegreesCW != 0 {
                                            let deg = oriented.rotatedDegreesCW
                                            let rotLabel = item.label
                                            DispatchQueue.main.async {
                                                self.appendLog("[纠偏] 第 \(sheet) 张\(rotLabel)已自动顺时针旋转 \(deg)°")
                                            }
                                        }
                                    }
                                    let ocrResult = localOCR ? ImageEnhancer.recognizeText(in: processed) : (text: "", blocks: [])
                                    processedUI.append((cgImage: processed, dpi: item.dpi, label: item.label, ocrText: ocrResult.text, ocrBlocks: ocrResult.blocks))
                                }

                                DispatchQueue.main.async {
                                    for p in processedUI {
                                        let nsImage = NSImage(cgImage: p.cgImage, size: NSSize(width: p.cgImage.width, height: p.cgImage.height))
                                        let page = ScannedPage(image: nsImage, dpi: p.dpi, sideLabel: p.label, timestamp: Date(), ocrText: p.ocrText, ocrBlocks: p.ocrBlocks)
                                        self.pages.append(page)
                                        self.selectedPageID = page.id
                                    }
                                    processingGroup.leave()
                                }
                            }
                        }
                    } else if incompleteDuplex {
                        DispatchQueue.main.async {
                            self.appendLog("[SCAN] 第 \(sheet) 张双面读取不完整（仅收到 \(rawSides.count)/\(expectedSides) 面），已丢弃该张，请重新放入扫描")
                        }
                    }

                    if let readError {
                        batchError = readError
                        break
                    }
                    if !localContinuous { break }

                    // Pop the completed sheet from the scanner's internal RAM ring buffer
                    // (ScanAPI_x64.dll @ 0x180016490: SEND 0x2A/0xA2, payload 00 00)
                    // so ready_pages decrements and the ADF keeps feeding without stalling.
                    let releaseRc = sc6012u_release_page(h)
                    if releaseRc == SC6012U_ERR_NO_PAPER.rawValue {
                        DispatchQueue.main.async {
                            self.appendLog("[SCAN] 连续进纸完成，共扫描 \(sheet) 张纸")
                        }
                        break
                    }
                    if releaseRc == SC6012U_ERR_PAPER_JAM.rawValue {
                        batchError = "第 \(sheet) 张后检测到卡纸，请取出纸张后重试"
                        break
                    }
                    if releaseRc == SC6012U_ERR_COVER_OPEN.rawValue {
                        batchError = "扫描仪上盖未合紧，请合上后重试"
                        break
                    }
                    if releaseRc != SC6012U_OK.rawValue {
                        batchError = "第 \(sheet) 张释放扫描仪缓存失败（\(releaseRc)），已中止连续扫描"
                        break
                    }
                }
            }

            // Finish batch: stop/eject feeder ONCE after all sheets are read (or on error).
            let eject = sc6012u_eject_paper(h)
            if batchError == nil && eject != SC6012U_OK.rawValue {
                batchError = "所有纸张已读完，退纸结束指令失败（\(eject)），请检查扫描仪"
            }

            if batchError == nil {
                DispatchQueue.main.async {
                    self.statusMessage = "进纸完成，正在完成页面后处理..."
                    self.scanProgress = 0.95
                }
            }

            let finalError = batchError
            processingGroup.notify(queue: .main) {
                MainActor.assumeIsolated {
                    self.isScanning = false
                    let addedCount = max(0, self.pages.count - pagesBeforeScan)
                    if let finalError {
                        self.appendLog("[ERROR] " + finalError)
                        self.statusMessage = finalError
                        self.scanProgress = 0
                    } else {
                        self.scanProgress = 1.0
                        self.statusMessage = "扫描完成，本次新增 \(addedCount) 页，当前共 \(self.pages.count) 页"
                    }
                }
            }
        }
    }

    // Offline generator for preview, editing, OCR and export.
    func generateOfflineTestPage() {
        let width = 1240
        let height = 1754
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()

        NSColor(calibratedRed: 0.10, green: 0.36, blue: 0.68, alpha: 1.0).setFill()
        NSRect(x: 80, y: height - 220, width: width - 160, height: 120).fill()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 40),
            .foregroundColor: NSColor.white
        ]
        "Plustek SmartOffice SC6012U — Mac 移植测试页".draw(at: NSPoint(x: 110, y: height - 185), withAttributes: titleAttrs)

        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28),
            .foregroundColor: NSColor.black
        ]
        let lines = [
            "设备型号：Plustek SmartOffice SC6012U (模块 29AU)",
            "USB 标识：VID 0x07B3 / PID 0x0E32 (原生 IOKit 用户态驱动)",
            "当前配置：\(paper.name) | \(colorMode.rawValue) | \(dpi) DPI | \(duplex ? "双面" : "单面")",
            "协议验证：22-byte USBC CBW + SCSI SET WINDOW (0x24) + SCAN (0x1B) + READ (0x28)",
            "OCR 测试文本：本页用于验证中英文文字识别、PDF 导出和独立文本保存。",
            "English OCR Sample: Document digitization and duplex ADF scanning on Apple Silicon macOS."
        ]
        for (idx, text) in lines.enumerated() {
            text.draw(at: NSPoint(x: 100, y: height - 340 - idx * 75), withAttributes: bodyAttrs)
        }

        // Draw a calibration color bar
        let colors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .darkGray, .black]
        for (i, c) in colors.enumerated() {
            c.setFill()
            NSRect(x: 100 + i * 130, y: 320, width: 110, height: 110).fill()
        }

        NSGraphicsContext.restoreGraphicsState()

        if let cg = rep.cgImage {
            let processed = Self.postProcessImage(cg, brightness: brightness, contrast: contrast, removeBlackBorders: false, whitenBackground: false, autoCrop: false)
            let img = NSImage(cgImage: processed, size: NSSize(width: processed.width, height: processed.height))
            let ocrResult = enableOCR ? ImageEnhancer.recognizeText(in: processed) : (text: "", blocks: [])
            let page = ScannedPage(image: img, dpi: dpi, sideLabel: "离线测试页", timestamp: Date(), ocrText: ocrResult.text, ocrBlocks: ocrResult.blocks)
            pages.append(page)
            selectedPageID = page.id
            statusMessage = "已生成离线测试页（可测试旋转、OCR、双层 PDF 导出与分享）"
            appendLog("[TEST] 已生成离线测试页 (\(width)x\(height))，OCR 识别字数: \(ocrResult.text.count)")
        }
    }

    // MARK: - Image Reconstruction & Processing

    nonisolated static func buildCGImage(raw: Data, width: Int, height: Int, mode: ScanColorMode) -> CGImage? {
        guard width > 0, height > 0, width <= Int(UInt16.max), height <= Int(UInt16.max) else { return nil }
        let rowBytes = mode == .color ? width * 3 : (mode == .bw ? (width + 7) / 8 : width)
        guard raw.count == rowBytes * height, let provider = CGDataProvider(data: raw as CFData) else { return nil }
        let space = mode == .color ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray()
        // PBM and the driver use set bits for black. Core Graphics normally maps 1 to white.
        let decode: [CGFloat]? = mode == .bw ? [1, 0] : nil
        return CGImage(width: width, height: height, bitsPerComponent: mode == .bw ? 1 : 8,
                       bitsPerPixel: mode == .color ? 24 : (mode == .bw ? 1 : 8),
                       bytesPerRow: rowBytes, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: decode, shouldInterpolate: false, intent: .defaultIntent)
    }

    nonisolated static func postProcessImage(_ cgImage: CGImage, brightness: Double, contrast: Double, removeBlackBorders: Bool = true, whitenBackground: Bool = false, autoCrop: Bool) -> CGImage {
        if !removeBlackBorders && !whitenBackground && !autoCrop && abs(brightness) <= 0.5 && abs(contrast) <= 0.5 { return cgImage }
        var workingCG = cgImage
        if abs(brightness) > 0.5 || abs(contrast) > 0.5 {
            let ci = CIImage(cgImage: workingCG)
            if let f = CIFilter(name: "CIColorControls") {
                f.setValue(ci, forKey: kCIInputImageKey)
                f.setValue(brightness / 100.0, forKey: kCIInputBrightnessKey)
                f.setValue(1.0 + contrast / 100.0, forKey: kCIInputContrastKey)
                if let out = f.outputImage, let rendered = ciContext.createCGImage(out, from: out.extent) {
                    workingCG = rendered
                }
            }
        }
        var didRemoveBorders = false
        if removeBlackBorders,
           let trimmed = BorderRemover.removeBlackBorders(from: workingCG, context: ciContext) {
            workingCG = trimmed
            didRemoveBorders = true
        }
        if !didRemoveBorders && autoCrop {
            let ci = CIImage(cgImage: workingCG)
            let detector = CIDetector(ofType: CIDetectorTypeRectangle, context: ciContext,
                                      options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
            // An ADF scan spans the feed length. Avoid turning a small table
            // inside a document into the whole page.
            if let rect = detector?.features(in: ci).first as? CIRectangleFeature,
               rect.bounds.height >= 0.8 * ci.extent.height {
                if let persp = CIFilter(name: "CIPerspectiveCorrection") {
                    persp.setValue(ci, forKey: kCIInputImageKey)
                    persp.setValue(CIVector(cgPoint: rect.topLeft), forKey: "inputTopLeft")
                    persp.setValue(CIVector(cgPoint: rect.topRight), forKey: "inputTopRight")
                    persp.setValue(CIVector(cgPoint: rect.bottomLeft), forKey: "inputBottomLeft")
                    persp.setValue(CIVector(cgPoint: rect.bottomRight), forKey: "inputBottomRight")
                    if let out = persp.outputImage, out.extent.width > 100, out.extent.height > 100 {
                        // Keep fully covered pixels. Rounding the fractional edge out
                        // leaves a translucent line that some viewers render black.
                        let r = out.extent
                        let cropped = out.cropped(to: CGRect(x: ceil(r.minX), y: ceil(r.minY),
                                                             width: floor(r.maxX) - ceil(r.minX),
                                                             height: floor(r.maxY) - ceil(r.minY)))
                        if let rendered = ciContext.createCGImage(cropped, from: cropped.extent) {
                            workingCG = rendered
                        }
                    }
                }
            }
        }
        if whitenBackground {
            workingCG = ImageEnhancer.whitenBackground(workingCG)
        }
        return workingCG
    }

    nonisolated static func isMostlyBlank(_ cgImage: CGImage) -> Bool {
        // A scanner's bare paper is often around 220, not pure white. Sample
        // relative to the background, retaining faint marks when uncertain.
        let w = 512, h = 512
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return false }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w * h)
        var histogram = [Int](repeating: 0, count: 256)
        for pixel in pixels { histogram[Int(pixel)] += 1 }
        var count = 0
        for level in 0...255 {
            count += histogram[level]
            if count >= w * h * 4 / 5 {
                guard level >= 180 else { return false }
                return histogram.prefix(level - 36).reduce(0, +) < 40
            }
        }
        return false
    }

    nonisolated static func performOCR(cgImage: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return lines.joined(separator: "\n")
        } catch {
            return ""
        }
    }

    // MARK: - Page Editing

    func rotateSelected(clockwise: Bool) {
        guard let id = selectedPageID, let idx = pages.firstIndex(where: { $0.id == id }) else { return }
        let old = pages[idx].image
        guard let image = old.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        if let cg = ImageEnhancer.rotate(image, clockwiseDegrees: clockwise ? 90 : 270) {
            pages[idx].image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            if enableOCR {
                let res = ImageEnhancer.recognizeText(in: cg)
                pages[idx].ocrText = res.text
                pages[idx].ocrBlocks = res.blocks
            } else {
                pages[idx].ocrBlocks = []
            }
        }
    }

    func autoOrientSelected() {
        guard let id = selectedPageID, let idx = pages.firstIndex(where: { $0.id == id }) else { return }
        guard let cg = pages[idx].image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let res = ImageEnhancer.autoOrient(cg)
        if res.rotatedDegreesCW != 0 {
            pages[idx].image = NSImage(cgImage: res.image, size: NSSize(width: res.image.width, height: res.image.height))
            if enableOCR {
                let ocr = ImageEnhancer.recognizeText(in: res.image)
                pages[idx].ocrText = ocr.text
                pages[idx].ocrBlocks = ocr.blocks
            } else {
                pages[idx].ocrBlocks = []
            }
            let msg = "第 \(idx + 1) 页已自动顺时针旋转 \(res.rotatedDegreesCW)°"
            statusMessage = msg
            appendLog("[ORIENT] " + msg)
        } else {
            statusMessage = "第 \(idx + 1) 页方向已正，无需旋转"
        }
    }

    func whitenSelected() {
        guard let id = selectedPageID, let idx = pages.firstIndex(where: { $0.id == id }) else { return }
        guard let cg = pages[idx].image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let whitened = ImageEnhancer.whitenBackground(cg)
        pages[idx].image = NSImage(cgImage: whitened, size: NSSize(width: whitened.width, height: whitened.height))
        if enableOCR {
            let ocr = ImageEnhancer.recognizeText(in: whitened)
            pages[idx].ocrText = ocr.text
            pages[idx].ocrBlocks = ocr.blocks
        }
        statusMessage = "已对第 \(idx + 1) 页执行去底灰漂白"
        appendLog("[WHITEN] " + statusMessage)
    }

    func removeBlackBordersSelected() {
        guard let id = selectedPageID, let idx = pages.firstIndex(where: { $0.id == id }) else { return }
        guard let cg = pages[idx].image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let oldSize = "\(cg.width)×\(cg.height)"
        if let trimmed = BorderRemover.removeBlackBorders(from: cg, context: Self.ciContext) {
            pages[idx].image = NSImage(cgImage: trimmed, size: NSSize(width: trimmed.width, height: trimmed.height))
            if enableOCR {
                let ocr = ImageEnhancer.recognizeText(in: trimmed)
                pages[idx].ocrText = ocr.text
                pages[idx].ocrBlocks = ocr.blocks
            } else {
                pages[idx].ocrBlocks = []
            }
            let msg = "已去除第 \(idx + 1) 页黑边 (\(oldSize) → \(trimmed.width)×\(trimmed.height))"
            statusMessage = msg
            appendLog("[CROP] " + msg)
        } else {
            statusMessage = "第 \(idx + 1) 页未检测到明显黑边"
        }
    }

    func removeBlackBordersAll() {
        guard !pages.isEmpty else { return }
        var trimmedCount = 0
        for idx in pages.indices {
            guard let cg = pages[idx].image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            if let trimmed = BorderRemover.removeBlackBorders(from: cg, context: Self.ciContext) {
                pages[idx].image = NSImage(cgImage: trimmed, size: NSSize(width: trimmed.width, height: trimmed.height))
                if enableOCR {
                    let ocr = ImageEnhancer.recognizeText(in: trimmed)
                    pages[idx].ocrText = ocr.text
                    pages[idx].ocrBlocks = ocr.blocks
                } else {
                    pages[idx].ocrBlocks = []
                }
                trimmedCount += 1
            }
        }
        statusMessage = trimmedCount > 0
            ? "已自动去除 \(trimmedCount)/\(pages.count) 页黑边"
            : "所有页面均未检测到明显黑边"
        appendLog("[CROP] " + statusMessage)
    }

    func deleteSelected() {
        guard let id = selectedPageID, let idx = pages.firstIndex(where: { $0.id == id }) else { return }
        pages.remove(at: idx)
        selectedPageID = pages.indices.contains(idx) ? pages[idx].id : pages.last?.id
    }

    func clearAllPages() {
        pages.removeAll()
        selectedPageID = nil
        statusMessage = "已清空所有页面"
    }

    // MARK: - Exporting

    // Supply Quartz with JPEG-backed images so large ADF batches do not
    // embed uncompressed RGB data. Keep monochrome rasters lossless.
    private nonisolated static func pdfImage(_ image: CGImage) -> CGImage {
        guard image.bitsPerPixel >= 24,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.92]),
              let provider = CGDataProvider(data: data as CFData),
              let jpeg = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return image }
        return jpeg
    }

    // A PDF point is 1/72 inch. Keep the original pixels, including after rotation.
    // When searchable == true and ocrBlocks are present, embed an invisible CoreText layer
    // aligned to each recognized line so macOS Preview/Spotlight can search and copy text.
    static func writePDF(_ pages: [ScannedPage], to url: URL, searchable: Bool = true) throws {
        let bytes = NSMutableData()
        guard !pages.isEmpty, let consumer = CGDataConsumer(data: bytes as CFMutableData),
              let pdf = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for page in pages {
            guard page.dpi > 0, let image = page.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let scale = 72.0 / CGFloat(page.dpi)
            var rect = CGRect(x: 0, y: 0, width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            let box = Data(bytes: &rect, count: MemoryLayout<CGRect>.size)
            pdf.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
            autoreleasepool {
                pdf.draw(pdfImage(image), in: rect)
                if searchable && !page.ocrBlocks.isEmpty {
                    drawInvisibleTextLayer(page.ocrBlocks, pageRect: rect, in: pdf)
                }
            }
            pdf.endPDFPage()
        }
        pdf.closePDF()
        try (bytes as Data).write(to: url, options: .atomic)
    }

    private static func drawInvisibleTextLayer(_ blocks: [OCRBlock], pageRect: CGRect, in pdf: CGContext) {
        pdf.saveGState()
        pdf.setTextDrawingMode(.invisible)
        for block in blocks {
            let text = block.text
            guard !text.isEmpty else { continue }
            let bx = block.boundingBox.minX * pageRect.width
            let by = block.boundingBox.minY * pageRect.height
            let bw = block.boundingBox.width * pageRect.width
            let bh = block.boundingBox.height * pageRect.height
            guard bw > 1, bh > 1 else { continue }

            let baseFontSize = max(4.0, bh * 0.85)
            var font = CTFontCreateWithName("PingFangSC-Regular" as CFString, baseFontSize, nil)
            var line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            let baseWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            if baseWidth > bw && baseWidth > 1.0 {
                let fittedSize = max(3.0, baseFontSize * (bw / baseWidth))
                font = CTFontCreateWithName("PingFangSC-Regular" as CFString, fittedSize, nil)
                line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            }

            pdf.textMatrix = CGAffineTransform(translationX: bx, y: by + bh * 0.12)
            CTLineDraw(line, pdf)
        }
        pdf.restoreGState()
    }

    func exportPDF() {
        guard !pages.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "SmartOffice_Scan_\(Self.dateStamp()).pdf"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try Self.writePDF(pages, to: url, searchable: searchablePDF)
                statusMessage = searchablePDF
                    ? "已导出双层可搜索 PDF: \(url.lastPathComponent)"
                    : "已导出多页 PDF: \(url.lastPathComponent)"
                appendLog("[EXPORT] PDF 已保存至 \(url.path) (双层可搜索=\(searchablePDF))")
                if enableOCR && pages.contains(where: { !$0.ocrText.isEmpty }) {
                    let allText = pages.enumerated().map { "--- 第 \($0.offset + 1) 页 ---\n\($0.element.ocrText)" }.joined(separator: "\n\n")
                    let txtUrl = url.deletingPathExtension().appendingPathExtension("ocr.txt")
                    do {
                        try allText.write(to: txtUrl, atomically: true, encoding: .utf8)
                        appendLog("[OCR] 同步保存识别文本: \(txtUrl.lastPathComponent)")
                    } catch {
                        statusMessage = "PDF 已导出，OCR 文本写入失败"
                        appendLog("[OCR] \(error.localizedDescription)")
                    }
                }
            } catch {
                statusMessage = "PDF 导出失败，\(error.localizedDescription)"
                appendLog("[EXPORT] " + statusMessage)
            }
        }
    }

    // MARK: - Native macOS Sharing (WeChat / QQ / Telegram / AirDrop / Mail ...)

    private func prepareSharePDF() -> URL? {
        guard !pages.isEmpty else { return nil }
        let shareDir = FileManager.default.temporaryDirectory.appendingPathComponent("EasyScanShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
        let pdfURL = shareDir.appendingPathComponent("SmartOffice_Scan_\(Self.dateStamp()).pdf")
        do {
            try Self.writePDF(pages, to: pdfURL, searchable: searchablePDF)
            return pdfURL
        } catch {
            statusMessage = "生成分享 PDF 失败：\(error.localizedDescription)"
            appendLog("[SHARE] " + statusMessage)
            return nil
        }
    }

    func shareViaSystemPicker() {
        guard let pdfURL = prepareSharePDF() else { return }
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let contentView = window.contentView else {
            statusMessage = "无法打开系统分享面板"
            return
        }
        let screenPoint = NSEvent.mouseLocation
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let viewPoint = contentView.convert(windowPoint, from: nil)
        let anchorRect = NSRect(x: max(16, min(contentView.bounds.width - 16, viewPoint.x)),
                                y: max(16, min(contentView.bounds.height - 16, viewPoint.y)),
                                width: 1, height: 1)
        let picker = NSSharingServicePicker(items: [pdfURL])
        picker.show(relativeTo: anchorRect, of: contentView, preferredEdge: .minY)
        statusMessage = "已打开系统分享菜单（可选择微信、QQ、Telegram、隔空投送等）"
        appendLog("[SHARE] 已调用系统分享面板: \(pdfURL.lastPathComponent)")
    }

    func copyPDFToPasteboard() {
        guard let pdfURL = prepareSharePDF() else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([pdfURL as NSURL])
        statusMessage = "已复制 PDF 文件到剪贴板 — 可在微信 / QQ / Telegram 聊天窗口直接 ⌘V 粘贴发送"
        appendLog("[SHARE] 已复制 PDF 至剪贴板: \(pdfURL.path)")
    }

    func revealSharePDFInFinder() {
        guard let pdfURL = prepareSharePDF() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([pdfURL])
        statusMessage = "已在访达中定位 PDF，可直接拖拽到微信 / QQ / Telegram 发送"
        appendLog("[SHARE] 已在访达中显示: \(pdfURL.path)")
    }

    func exportImages(asJPEG: Bool) {
        guard !pages.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择导出文件夹"
        if panel.runModal() == .OK, let dir = panel.url {
            let stamp = Self.dateStamp()
            for (i, page) in pages.enumerated() {
                guard let tiff = page.image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff) else { continue }
                let data = asJPEG
                    ? rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
                    : rep.representation(using: .png, properties: [:])
                let ext = asJPEG ? "jpg" : "png"
                let outUrl = dir.appendingPathComponent("Scan_\(stamp)_\(String(format: "%03d", i + 1)).\(ext)")
                try? data?.write(to: outUrl)
            }
            statusMessage = "已导出 \(pages.count) 张 \(asJPEG ? "JPEG" : "PNG") 图片至 \(dir.lastPathComponent)"
            appendLog("[EXPORT] 导出 \(pages.count) 张图片至 \(dir.path)")
        }
    }

    private static func dateStamp() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        return df.string(from: Date())
    }

    private nonisolated static func cTupleToString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
