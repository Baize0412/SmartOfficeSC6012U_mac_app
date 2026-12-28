# Plustek SmartOffice SC6012U for macOS

An unofficial USB scanner driver, SwiftUI scanning app and command-line tool for Apple Silicon Macs. The driver runs in user space using IOKit. No kernel extension or Windows software is required.

这是一个社区开发的精益 SmartOffice SC6012U 扫描仪驱动和中文扫描应用。通过 USB 直接连接扫描仪，无需安装内核扩展或关闭系统完整性保护。

目前市面上能够买到的最便宜的A3大幅面溃纸式扫描仪，二手价格100-400¥左右。此项目是其MAC驱动

## 快速开始

需要 Apple Silicon Mac、macOS 13 或更高版本、Xcode Command Line Tools 和 Python 3。构建脚本会在仓库根目录生成本地签名的 `EasyScan.app`，再次构建会替换该应用。

```bash
git clone https://github.com/Baize0412/SmartOfficeSC6012U_mac_app.git
cd SmartOfficeSC6012U_mac_app
./SmartOfficeSC6012U_Mac/build.sh
open ./EasyScan.app
```

连接扫描仪并放入纸张。首次使用建议选择 **200 DPI、彩色、自动裁边**，关闭连续进纸和跳过空白页，先检查一张纸的正反面。应用支持旋转页面、导出多页 PDF、批量导出 JPEG 或 PNG，以及使用 Apple Vision 在本地识别中英文并另存文本。

## 测试与设备支持

```bash
./SmartOfficeSC6012U_Mac/test.sh
```

测试使用合成图像和模拟 USB 数据，无需连接设备。实机采集及回放验证覆盖了 SC6012U 的 291U 模块（USB `07B3:0E10`，固件 1.00）和 200 DPI 彩色双面扫描。其他型号、分辨率、灰阶、黑白和长纸模式仍需实机验证。

[使用与开发说明](SmartOfficeSC6012U_Mac/README.md) 包含命令行示例、图像解码原理和故障排查方法。反馈问题时，请先移除日志中的个人路径、文档名称和扫描内容。

## 许可与项目范围

本仓库的源代码和文档采用 [MIT 许可证](LICENSE)。项目根据设备通信协议独立实现，与 Plustek 无隶属关系。仓库不包含厂商驱动、固件、安装包或扫描原件。产品名称及商标归各自权利人所有。
