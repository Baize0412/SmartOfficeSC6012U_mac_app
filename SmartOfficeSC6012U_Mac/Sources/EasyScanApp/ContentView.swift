import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var manager: ScannerManager

    var selectedPage: ScannedPage? {
        guard let id = manager.selectedPageID else { return manager.pages.last }
        return manager.pages.first(where: { $0.id == id })
    }

    var body: some View {
        VStack(spacing: 0) {
            topStatusBar
            Divider()
            HSplitView {
                leftSettingsPanel
                    .frame(minWidth: 270, idealWidth: 300, maxWidth: 340)
                centerPreviewPanel
                    .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                rightThumbnailPanel
                    .frame(minWidth: 160, idealWidth: 190, maxWidth: 230)
            }
            Divider()
            bottomFooterBar
        }
        .frame(minWidth: 980, minHeight: 680)
        .sheet(isPresented: $manager.showDiagnostics) {
            DiagnosticsSheet(manager: manager, isPresented: $manager.showDiagnostics)
        }
    }

    private var topStatusBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(manager.isConnected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(manager.deviceTitle)
                        .font(.headline)
                    Text(manager.isConnected
                         ? "已连接 · 固件 \(manager.firmwareVersion) · \(manager.paperPresent ? "ADF 有纸" : "ADF 无纸")"
                         : "未检测到设备 (VID:07B3 PID:0E10/0E32)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            Button(action: { manager.startScan() }) {
                Label(manager.isScanning ? "扫描中..." : "开始扫描", systemImage: "doc.viewfinder")
            }
            .buttonStyle(.borderedProminent)
            .disabled(manager.isScanning)
            .keyboardShortcut("s", modifiers: [.command])

            Button(action: { manager.ejectPaper() }) {
                Label("退纸", systemImage: "eject")
            }
            .disabled(!manager.isConnected || manager.isScanning)

            Button(action: { manager.refreshConnection() }) {
                Label("刷新 USB", systemImage: "arrow.clockwise")
            }

            Menu {
                Button("导出双层可搜索 PDF (+OCR 文本)...") { manager.exportPDF() }
                Button("批量导出 JPEG 图片...") { manager.exportImages(asJPEG: true) }
                Button("批量导出 PNG 图片...") { manager.exportImages(asJPEG: false) }
            } label: {
                Label("导出", systemImage: "square.and.arrow.down")
            }
            .disabled(manager.pages.isEmpty || manager.isScanning)

            Menu {
                Button {
                    manager.shareViaSystemPicker()
                } label: {
                    Label("系统分享 (微信 / QQ / Telegram / 隔空投送…)", systemImage: "square.and.arrow.up")
                }
                Button {
                    manager.copyPDFToPasteboard()
                } label: {
                    Label("复制 PDF 文件 (聊天窗口 ⌘V 直接发送)", systemImage: "doc.on.doc")
                }
                Button {
                    manager.revealSharePDFInFinder()
                } label: {
                    Label("在访达中显示 PDF (拖拽发送)", systemImage: "folder")
                }
            } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            .disabled(manager.pages.isEmpty || manager.isScanning)

            Button(action: { manager.showDiagnostics = true }) {
                Label("诊断日志", systemImage: "wrench.and.screwdriver")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var leftSettingsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("常用扫描预设") {
                    VStack(spacing: 6) {
                        presetButton("A4 彩色双面 · 200 DPI", idx: 0)
                        presetButton("A4 灰阶双面 · 200 DPI", idx: 1)
                        presetButton("A4 黑白双面 · 300 DPI", idx: 2)
                        presetButton("A3 彩色单面 · 200 DPI", idx: 3)
                        presetButton("名片 / 证件双面 · 300 DPI", idx: 4)
                    }
                    .padding(.vertical, 4)
                }

                GroupBox("扫描参数") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("色彩模式", selection: $manager.colorMode) {
                            ForEach(ScanColorMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }

                        Picker("分辨率", selection: $manager.dpi) {
                            ForEach([100, 150, 200, 300, 600], id: \.self) { val in
                                Text("\(val) DPI").tag(val)
                            }
                        }

                        Picker("纸张尺寸", selection: $manager.paper) {
                            ForEach(PaperPreset.all) { p in
                                Text(p.name).tag(p)
                            }
                        }

                        Picker("硬件滤色", selection: $manager.dropout) {
                            ForEach(ColorDropout.allCases) { d in
                                Text(d.rawValue).tag(d)
                            }
                        }

                        Toggle("双面扫描 (Duplex ADF)", isOn: $manager.duplex)
                        Toggle("连续进纸批量扫描", isOn: $manager.continuousADF)
                    }
                    .padding(.vertical, 4)
                }

                GroupBox("图像增强与 OCR") {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("亮度")
                                Spacer()
                                Text("\(Int(manager.brightness))").monospacedDigit()
                            }.font(.caption)
                            Slider(value: $manager.brightness, in: -50...50, step: 1)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("对比度")
                                Spacer()
                                Text("\(Int(manager.contrast))").monospacedDigit()
                            }.font(.caption)
                            Slider(value: $manager.contrast, in: -50...50, step: 1)
                        }

                        if manager.colorMode == .bw {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text("黑白阈值")
                                    Spacer()
                                    Text("\(Int(manager.threshold))").monospacedDigit()
                                }.font(.caption)
                                Slider(value: $manager.threshold, in: 1...254, step: 1)
                            }
                        }

                        Toggle("自动去除黑边", isOn: $manager.removeBlackBorders)
                        Toggle("自动文字方向校正", isOn: $manager.autoOrient)
                        Toggle("文档去底灰漂白", isOn: $manager.whitenBackground)
                        Toggle("自动裁边与透视纠偏", isOn: $manager.autoCropAndDeskew)
                        Toggle("自动跳过空白页", isOn: $manager.skipBlankPages)
                        Toggle("启用 macOS Vision 中英文 OCR", isOn: $manager.enableOCR)
                        if manager.enableOCR {
                            Toggle("导出双层可搜索 PDF", isOn: $manager.searchablePDF)
                        }
                    }
                    .padding(.vertical, 4)
                }

                GroupBox("离线验证") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("未连接扫描仪时可生成测试页，验证旋转、OCR 与导出流程。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Button(action: { manager.generateOfflineTestPage() }) {
                            Label("生成离线测试页", systemImage: "doc.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .padding(12)
        }
    }

    private func presetButton(_ title: String, idx: Int) -> some View {
        Button(action: { manager.applyQuickProfile(idx) }) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
    }

    private var centerPreviewPanel: some View {
        VStack(spacing: 0) {
            if let page = selectedPage {
                HStack(spacing: 10) {
                    Text("\(page.sideLabel) · \(page.dpi) DPI · \(Int(page.image.size.width))×\(Int(page.image.size.height)) px")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button(action: { manager.removeBlackBordersSelected() }) {
                        Label("去黑边", systemImage: "crop")
                    }
                    .controlSize(.small)
                    .help("去除当前页扫描黑边并纠偏")
                    Button(action: { manager.autoOrientSelected() }) {
                        Label("自动转正", systemImage: "text.viewfinder")
                    }
                    .controlSize(.small)
                    .help("识别文字方向并自动旋转至正向")
                    Button(action: { manager.whitenSelected() }) {
                        Label("去底灰", systemImage: "sun.max")
                    }
                    .controlSize(.small)
                    .help("漂白纸张灰底并抑制背面透字")
                    Button(action: { manager.rotateSelected(clockwise: false) }) {
                        Image(systemName: "rotate.left")
                    }.help("逆时针旋转 90°")
                    Button(action: { manager.rotateSelected(clockwise: true) }) {
                        Image(systemName: "rotate.right")
                    }.help("顺时针旋转 90°")
                    Button(action: { manager.zoomScale = max(0.4, manager.zoomScale - 0.2) }) {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    Text("\(Int(manager.zoomScale * 100))%").font(.caption).monospacedDigit()
                    Button(action: { manager.zoomScale = min(3.0, manager.zoomScale + 0.2) }) {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    Toggle("OCR 文本", isOn: $manager.showOCRText)
                        .toggleStyle(.button)
                        .controlSize(.small)
                    Button(role: .destructive, action: { manager.deleteSelected() }) {
                        Image(systemName: "trash")
                    }.help("删除当前页")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(NSColor.controlBackgroundColor))

                Divider()

                if manager.showOCRText {
                    HSplitView {
                        imageScrollView(page.image)
                        ScrollView {
                            Text(page.ocrText.isEmpty ? "（本页无 OCR 识别结果）" : page.ocrText)
                                .textSelection(.enabled)
                                .font(.system(.body, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                        .frame(minWidth: 220, idealWidth: 280)
                    }
                } else {
                    imageScrollView(page.image)
                }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "scanner")
                        .font(.system(size: 56))
                        .foregroundColor(.secondary)
                    Text("Plustek SmartOffice SC6012U")
                        .font(.title2.bold())
                    Text(manager.isConnected
                         ? "扫描仪已连接，放入纸张后点击右上角“开始扫描”"
                         : "请通过 USB 连接 SmartOffice SC6012U 并开启电源，\n或点击左侧“生成离线测试页”体验完整软件功能。")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(NSColor.textBackgroundColor))
            }
        }
    }

    private func imageScrollView(_ nsImage: NSImage) -> some View {
        ScrollView([.horizontal, .vertical]) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 680 * manager.zoomScale, maxHeight: 920 * manager.zoomScale)
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.underPageBackgroundColor))
    }

    private var rightThumbnailPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("已扫描页面 (\(manager.pages.count))")
                    .font(.caption.bold())
                Spacer()
                if !manager.pages.isEmpty {
                    Button("全部去黑边") { manager.removeBlackBordersAll() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    Button("清空") { manager.clearAllPages() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(Array(manager.pages.enumerated()), id: \.element.id) { idx, page in
                        let isSel = (page.id == selectedPage?.id)
                        VStack(spacing: 4) {
                            Image(nsImage: page.image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(height: 130)
                                .cornerRadius(4)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(isSel ? Color.accentColor : Color.gray.opacity(0.3), lineWidth: isSel ? 2.5 : 1)
                                )
                            Text("第 \(idx + 1) 页 · \(page.sideLabel)")
                                .font(.caption2)
                                .foregroundColor(isSel ? .accentColor : .secondary)
                        }
                        .padding(6)
                        .background(isSel ? Color.accentColor.opacity(0.1) : Color.clear)
                        .cornerRadius(6)
                        .onTapGesture {
                            manager.selectedPageID = page.id
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    private var bottomFooterBar: some View {
        HStack(spacing: 12) {
            Text(manager.statusMessage)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            if manager.isScanning {
                ProgressView(value: manager.scanProgress)
                    .frame(width: 140)
            }
            Text("USB 协议：Plustek 29AU USB-SCSI · macOS IOKit")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(NSColor.windowBackgroundColor))
    }
}

struct DiagnosticsSheet: View {
    @ObservedObject var manager: ScannerManager
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("SmartOffice SC6012U 驱动与协议诊断")
                    .font(.headline)
                Spacer()
                Button("关闭") { isPresented = false }
            }

            GroupBox("硬件与 USB 管道信息") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("目标设备：VID 0x07B3 / PID 0x0E10 (291U) · 0x0E32 (29AU)")
                    Text("连接状态：\(manager.isConnected ? "已连接" : "未连接")")
                    Text("固件版本：\(manager.firmwareVersion)")
                    Text("USB 管道：\(manager.usbPipeSummary)")
                }
                .font(.system(.caption, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            HStack {
                Button("刷新 USB 连接") { manager.refreshConnection() }
                Button("发送 USB 厂商复位 (0x50/0x66)") { manager.resetUSB() }
                    .disabled(!manager.isConnected)
                Button("复制诊断日志") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(manager.debugLogs.joined(separator: "\n"), forType: .string)
                }
                Spacer()
            }

            ScrollView {
                Text(manager.debugLogs.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(6)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.25)))
        }
        .padding(16)
        .frame(width: 660, height: 480)
    }
}
