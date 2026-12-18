import SwiftUI
import AppKit

@main
struct EasyScanApp: App {
    @StateObject private var manager = ScannerManager()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("精益 EasyScan — SmartOffice SC6012U") {
            ContentView(manager: manager)
                .onAppear {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
        }
        .commands {
            CommandMenu("扫描仪") {
                Button("开始扫描") { manager.startScan() }
                    .keyboardShortcut("s", modifiers: [.command])
                Button("退纸 (Eject)") { manager.ejectPaper() }
                    .keyboardShortcut("e", modifiers: [.command])
                Button("刷新 USB 连接") { manager.refreshConnection() }
                    .keyboardShortcut("r", modifiers: [.command])
                Divider()
                Button("导出多页 PDF...") { manager.exportPDF() }
                    .disabled(manager.pages.isEmpty || manager.isScanning)
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("生成离线测试页") { manager.generateOfflineTestPage() }
            }
        }
    }
}
