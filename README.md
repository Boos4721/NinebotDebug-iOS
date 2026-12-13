# NinebotDebug for iOS

用 iPhone 或 iPad 连接九号仪表，查看车辆状态、管理 DIS 和 TFT 固件。支持 **iOS / iPadOS 16 及以上**，本项目由社区维护。

**[下载最新版 IPA](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest/download/NinebotDebug-iOS-unsigned.ipa)**　·　[备用下载 · gh-proxy.com](https://gh-proxy.com/https://github.com/Boos4721/NinebotDebug-iOS/releases/latest/download/NinebotDebug-iOS-unsigned.ipa)　·　[更新说明](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest)　·　[SHA-256 校验文件](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest/download/NinebotDebug-iOS-unsigned.ipa.sha256)

> IPA 未签名，下载后需要自行签名安装。遇到「临时配对」闪退，请使用 **2.8.9 或更高版本**。更新 App 无需刷写车辆固件。

## 安装与更新

1. 在 iPhone 或 iPad 上点击 **下载最新版 IPA**，将 `NinebotDebug-iOS-unsigned.ipa` 保存到「文件」App。
2. 在已配置的 AltStore 或 SideStore 中选择该 IPA，用自己的 Apple 账户签名并安装。
3. 打开 NinebotDebug，允许蓝牙访问。在「车辆」页连接仪表，等待读取身份完成后再选择配对方式。

已安装的用户可在「控制与设置 → 应用更新」检查版本。需要旧版时，在[历史版本](https://github.com/Boos4721/NinebotDebug-iOS/releases?q=ios-v)中选择 `ios-v` 开头的标签，展开 **Assets** 下载 `.ipa`。`upstream-` 开头的条目是同步的上游资源。

<details>
<summary>下载较慢、拿到旧包或想核对文件？</summary>

备用下载使用第三方代理，缓存可能延迟更新。遇到旧包时，从[最新发布页](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest)的 **Assets** 直接下载该版本的 IPA 和 `.ipa.sha256`。在 macOS 上把两份文件放进同一目录，在该目录运行以下命令。

```sh
shasum -a 256 -c NinebotDebug-iOS-unsigned.ipa.sha256
```

看到 `NinebotDebug-iOS-unsigned.ipa: OK` 表示文件与发布的校验值一致。校验失败时请重新下载同一版本的两个文件。

</details>

## 常用功能

| 页面 | 可以做什么 |
| --- | --- |
| 车辆 | 扫描附近仪表、读取身份、临时配对或使用保存在钥匙串中的密钥认证。 |
| 固件 | 按车型下载 DIS / TFT 固件，导入或导出 BIN，进行 TEA / XTEA 转换。支持蓝牙 IAP 和 TFT Wi-Fi OTA。 |
| 控制与设置 | 切换外观、查看日志、检查更新。MZMIX2024 还提供灯光、转把和功率相关功能。 |

**选择固件**　App 按需下载[固件目录](FirmwareAssets/)中的文件，校验大小和 SHA-256 后缓存在本机。清单可独立更新，点「刷新固件列表」即可获取。使用 TFT 2.5.15 原厂版、优化版或小米主题时，可在「固件」页选择「通用 TFT」。

**写入前**　核对车型和仪表板卡，保留原始恢复包并确保供电稳定。`2PDA` 对应多个车型，需手动确认。「通用 TFT」不会自动验证硬件兼容性。使用 TFT Wi-Fi OTA 时，先通过蓝牙读取热点信息，再到系统设置连接仪表热点。

**功能边界**　当前没有经过验证的 TFT 闪存读取协议，「提取仪表固件」会提示暂不支持。TEA / XTEA 转换只处理已有文件。模拟器测试无法验证实际车辆的蓝牙连接、配对和固件写入。

## 构建与测试

用 Xcode 打开 [NinebotDebug.xcodeproj](NinebotDebug.xcodeproj)，或在 macOS 仓库根目录执行以下命令。若未安装 iPhone 17 模拟器，请替换成已安装的设备名称。

```sh
xcodebuild -project NinebotDebug.xcodeproj -scheme NinebotDebug \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
python3 -m unittest discover -s Tests -p 'test_*.py' -v
Scripts/package-unsigned-ipa.sh
```

本地打包产物位于 `dist/NinebotDebug-iOS-unsigned.ipa`，不包含固件 BIN。推送分支会触发[构建和测试](.github/workflows/ios-build.yml)。发布时同步更新 `Info.plist` 与 [package_firmware.json](package_firmware.json) 的版本和说明，再推送 `ios-v` 加版本号的标签，由[发布流程](.github/workflows/ios-release.yml)生成 IPA 和校验文件。

本项目用 SwiftUI 和 CoreBluetooth 移植自 [EVWD1337/NinebotDebug](https://github.com/EVWD1337/NinebotDebug)，车型与固件初始基线为 `d5161aa`。[同步任务](.github/workflows/sync-upstream-releases.yml)每六小时检查一次上游发布。详见[许可证](LICENSE)和[第三方声明](THIRD_PARTY_NOTICES.md)。
