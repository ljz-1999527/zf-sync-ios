# ZF Sync iOS（骨架）

`zf_sync_app` 是 iOS App 骨架。当前只接 BLE 辅助通道：扫描相机、4 步配对、唤醒 Wi-Fi、读 AP 凭据。照片列表/下载（Wi-Fi PTP/IP）尚未接 UI。

## 组成

- `lib/main.dart`：最小界面与流程按钮。
- `lib/method_channel_ble_host.dart`：`BleHost` 的 Flutter 实现，通道 `zf_sync/ble` 与 `zf_sync/ble/events`。
- `ios/Runner/AppDelegate.swift`：从 ZPill（MIT）适配的 CoreBluetooth 原生桥（`BlePlugin` 类内联在此，避免手动改 Xcode 工程文件）。
- `ios/Runner/Info.plist`：蓝牙/本地网络/Bonjour 权限说明。
- `pubspec.yaml`：通过 path 依赖复用 `packages/zf_sync` 内嵌的纯 Dart 协议层。

构建链路与排障记录见 [`docs/ios-build-fixlog-2026-12-12.md`](docs/ios-build-fixlog-2026-12-12.md)。

## 运行

```sh
flutter pub get
flutter analyze
# iOS 构建必须在 macOS + Xcode 环境：
flutter build ios
```

Windows 上只能做 Dart 静态分析与工程生成，不能编译 iOS。

## 没有 Mac 时怎么编译

工程已自包含：协议层内嵌在 `packages/zf_sync`，不再依赖 `../zf_sync`。仓库根目录可以是 `zf_sync_app` 本身（推荐），也可以是上层 `nikon`；两处都放了 GitHub Actions 配置，GitHub 只读取仓库根目录下的 `.github/workflows`。在 macOS runner 上用 Flutter 3.50.3 构建**未签名 IPA**：

```bat
cd /d D:\leaning_resourse\nikon\zf_sync_app
git init
git add .
git commit -m "ZF Sync iOS scaffold"
git remote add origin https://github.com/<你的用户名>/<仓库名>.git
git push -u origin main
```

然后到 GitHub 仓库 Actions 页等构建完成，下载 artifact `zf-sync-ios-unsigned`。Windows 上用 **Sideloadly** 或 **AltStore** 配合免费 Apple ID 安装到 iPhone（7 天需重签）。若要 TestFlight/上架，需要 $99/年 Apple Developer 账号，并改用自动签名配置。

## 真机验证清单

1. 相机进入 `网络 → 连接至智能设备 → Wi-Fi 连接 (AP mode)` 的配对模式。
2. App 点「扫描相机」，选中设备后「配对」。
3. 配对状态变 `ready` 后点「唤醒 Wi-Fi」，再点「读凭据」。
4. 拿到 SSID/密码后点「去系统 Wi-Fi」手动加入；之后才能走 Wi-Fi PTP/IP 列文件/下载。

BLE 不传照片；照片仍走 15740 端口的 PTP/IP。
