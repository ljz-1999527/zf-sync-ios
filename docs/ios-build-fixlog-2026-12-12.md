# ZF Sync iOS：云端构建接入与 CI 修复记录

- 日期：2026-12-12
- 范围：`zf_sync_app`（Flutter iOS 骨架）+ GitHub Actions 云端构建
- 仓库：<https://github.com/ljz-1999527/zf-sync-ios>（Public）
- 最终状态：**CI 构建成功**，产出未签名 IPA，可侧载安装

---

## 1. 本轮要解决的问题

上一阶段已经在 Windows 上完成了纯 Dart 协议层（PTP/IP + BLE）和 Flutter 工程骨架，但有一个硬限制：

> Xcode 只能运行在 macOS 上，本机是 Windows，无法编译 iOS。

因此本轮的真正目标是：**在没有 Mac 的前提下，把「写代码 → 编译出可安装的 IPA」这条链路打通**。

做法是把编译搬到 GitHub Actions 的 macOS runner 上，本地只负责开发与静态检查。

---

## 2. 最终落地的方案

| 环节 | 方案 |
|---|---|
| 本地开发 | Windows + Flutter 3.50.3，只跑 `pub get` / `analyze` |
| 云端编译 | GitHub Actions，`runs-on: macos-15`（Xcode 26.x） |
| 依赖组织 | 协议层**内嵌**到 `packages/zf_sync`，仓库自包含 |
| 产物 | `flutter build ios --release --no-codesign` → 手动 zip 成标准 IPA |
| 分发 | GitHub Actions artifact → Sideloadly / AltStore + 免费 Apple ID 侧载 |
| 排障 | 构建失败时把日志自动提交到 `ci-logs` 分支 |

选择 `macos-15` 而不是 `macos-latest`，是为了锁定 Xcode 版本：`latest` 镜像可能带更新的 Xcode，与 Flutter 3.50.3 出现兼容问题的概率更高。

---

## 3. 改动清单（按提交顺序）

### 3.1 `e53dee5` Initial ZF Sync iOS scaffold with CI

工程初始入库，包含四部分改造：

1. **协议层内嵌**
   原来 `pubspec.yaml` 写的是 `path: ../zf_sync`，一旦仓库根是 `zf_sync_app`，CI 里这个相对路径就不存在，`flutter pub get` 会直接失败。
   改为把 `lib/` 整个复制到 `packages/zf_sync`（41 个文件，约 439 KB），依赖改成：

   ```yaml
   zf_sync:
     path: packages/zf_sync
   ```

   仓库从此自包含，不再依赖上层目录结构。

2. **BLE 原生桥内联进 AppDelegate**
   把从 ZPill（MIT）适配的 `BlePlugin` 类直接写进 `ios/Runner/AppDelegate.swift`，而不是新增独立 Swift 文件。
   原因是独立文件需要在 `project.pbxproj` 里注册编译项，手改 Xcode 工程文件容易出错；内联后 `flutter create` 生成的工程可以直接编译。

3. **iOS 权限声明**（`ios/Runner/Info.plist`）

   ```xml
   <key>NSBluetoothAlwaysUsageDescription</key>
   <string>用于唤醒尼康 Zf 相机并读取相机 Wi-Fi 凭据</string>
   <key>NSLocalNetworkUsageDescription</key>
   <string>用于通过 Wi-Fi 与相机建立 PTP/IP 连接并传输照片</string>
   ```

4. **CI 工作流** `.github/workflows/ios-build.yml`
   依次执行：checkout → 安装 Flutter 3.50.3 → 打印 `xcodebuild -version` 与 `flutter doctor -v` → `pub get` → `analyze` → 构建 → 上传 artifact。
   其中版本打印是刻意加的诊断步骤，构建一旦失败，日志里能直接看到环境版本。

### 3.2 `ee9908f` ci: persist build failure log

第一次构建失败后遇到一个实际问题：**Actions 的日志正文读不到**。
GitHub 的 job logs 接口返回的是签名跳转，匿名或仅凭 git 凭据都拿不到正文，只能拿到 check-run 的注释（能确认「哪一步失败」，但看不到「哪一行报错」）。

解决办法是让 workflow 自己把日志写进仓库：
构建步骤用 `tee /tmp/zf-build.log` 留一份，失败时把文件提交到 `ci-logs` 分支：

```yaml
- name: Save failure log to ci-logs branch
  if: failure() && steps.build.outcome == 'failure'
  run: |
    mkdir -p ci-logs
    cp /tmp/zf-build.log ci-logs/last-error.txt
    git config user.name "github-actions[bot]"
    git config user.email "github-actions[bot]@users.noreply.github.com"
    git add -f ci-logs/last-error.txt
    git commit -m "ci: save iOS build failure log" || true
    git push origin HEAD:ci-logs --force || true
```

这样失败原因会以文件形式落在 `ci-logs/last-error.txt`，直接读文件即可，不再受日志接口限制。这套机制在后续两次排障里都起了作用，建议保留。

### 3.3 `a297291` fix: remove NativeLog references from BLE plugin

**第一次真正的编译错误**，也是本次最核心的一处修复。

从 ZPill 搬过来的 CoreBluetooth 代码里带了两行项目内日志调用：

```swift
NativeLog.w("ble", "BLE 已连接(\(uuid)),150ms 礼让后开始发现服务")
NativeLog.e("ble", "BLE 断连:\(uuid)\(reason)")
```

`NativeLog` 是 ZPill 自己的日志工具，本项目里并不存在这个类型，于是 Swift 编译报 `Cannot find 'NativeLog' in scope`。

改为系统日志，语义不变、无额外依赖：

```swift
NSLog("BLE connected: %@", peripheral.identifier.uuidString.lowercased())
NSLog("BLE disconnected: %@%@", peripheral.identifier.uuidString.lowercased(), reason)
```

> 教训：跨项目搬运 Swift 代码时，编译器不会提示「缺了哪个自定义工具类」，只会在调用点报 `Cannot find X in scope`。搬运后应先全局搜一遍项目私有符号。

### 3.4 `b13fed4` ci: pack unsigned IPA manually

**第二次失败**发生在 `Upload IPA` 步骤：编译已经通过，但 `flutter build ipa --release --no-codesign` 没有在 workflow 期望的路径产出 IPA，`actions/upload-artifact` 因 `if-no-files-found: error` 直接判失败。

改成「先构建 .app，再手动打成标准 IPA」：

```yaml
- name: Build iOS app bundle
  id: build
  run: |
    set -o pipefail
    flutter build ios --release --no-codesign 2>&1 | tee /tmp/zf-build.log

- name: Pack unsigned IPA
  run: |
    set -e
    ls -la build/ios/iphoneos
    mkdir -p build/ios/ipa Payload
    cp -R build/ios/iphoneos/Runner.app Payload/
    zip -q -r build/ios/ipa/zf-sync-unsigned.ipa Payload
    ls -lh build/ios/ipa/
```

IPA 的本质就是一个 zip，根目录下放 `Payload/Runner.app`。手动打包既能保证路径确定，也顺带打印了产物大小，便于核对。

---

## 4. 三次构建的结果对照

| # | 提交 | 失败/成功步骤 | 根因 | 修复 |
|---|---|---|---|---|
| 1 | `e53dee5` | `Build unsigned IPA` ❌ | Swift 里 `NativeLog` 未定义 | 换成 `NSLog` |
| 2 | `a297291` | `Upload IPA` ❌ | `--no-codesign` 未产出预期 IPA | 改 `build ios` + 手动 zip |
| 3 | `b13fed4` | 全部通过 ✅ | — | — |

成功运行：<https://github.com/ljz-1999527/zf-sync-ios/actions/runs/48956933081>
产物：`zf-sync-ios-unsigned`，约 6.4 MB。

---

## 5. 怎么拿到并安装 IPA

1. 打开上面的运行页面，拉到底部 **Artifacts**。
2. 下载 `zf-sync-ios-unsigned`（zip），解压得到 `zf-sync-unsigned.ipa`。
3. Windows 上装 **Sideloadly**，连接 iPhone，把 IPA 拖进去，登录免费 Apple ID 安装。
4. 免费账号签名 **7 天过期**，到期重签一次即可。

也可以在 iPhone 上用 AltStore 自签，原理相同，只是依赖一台常开的电脑做刷新服务。

---

## 6. 当前能力边界

**已具备**
- Flutter iOS 工程可在 Windows 上开发、静态检查；
- 云端一条命令产出可安装 IPA；
- BLE 辅助通道（扫描、4 步配对、唤醒 Wi-Fi、读 AP 凭据）的 Dart 逻辑与原生桥都已就位；
- PTP/IP 协议层（列文件、分块下载）在 CLI 侧已通过 mock 回归。

**尚未具备**
- **照片列表 / 下载的 UI 未接**：`main.dart` 目前只有 BLE 页面，PTP/IP 仍只在 CLI 里跑通；
- **真机未验证**：BLE 配对、唤醒、凭据解密全部只在假相机上验证过协议自洽，Zf 真机行为未确认；
- **Bonjour 服务类型未确认**：需要在真机抓包看 Zf 广播的具体服务类型，才能补 `NSBonjourServices`；
- **签名未配置**：当前是未签名 IPA，只能侧载；要上 TestFlight / App Store 需要 $99/年开发者账号并改用自动签名。

---

## 7. 下一步建议顺序

1. 装 IPA 到 iPhone，先验证「扫描 → 配对 → 唤醒 Wi-Fi → 读凭据」这条链路在真机上是否成立。
2. 真机跑通后，在 App 里接照片网格：`GetObjectHandles` → `GetObjectInfo` → `GetThumb` 出缩略图。
3. 接单张下载：`GetPartialObject` 分块 → 进度条 → 写入系统相册。
4. 观察真机广播，确认 Bonjour 服务类型后补自动发现。

---

## 8. 排障速查

| 现象 | 大概率原因 | 处理 |
|---|---|---|
| `flutter pub get` 失败 | 仓库里缺 `packages/zf_sync` | 确认 `packages/zf_sync/lib` 已提交 |
| `Cannot find 'X' in scope` | 搬运代码带了项目私有符号 | 换成 `NSLog` 或本地实现 |
| `Upload IPA` 失败 | 产物路径不符 | 检查 `build/ios/iphoneos/Runner.app` 是否存在 |
| 构建失败但看不到日志 | 日志接口受限 | 读 `ci-logs` 分支的 `ci-logs/last-error.txt` |
| 侧载后打不开 | 签名过期或被吊销 | 用 Sideloadly 重签 |
| App 里蓝牙搜不到相机 | 相机未进入配对模式 / 权限未授权 | 相机进 `Wi-Fi 连接 (AP mode)`，系统设置里确认蓝牙权限 |

---

## 附：本地常用命令

```bat
cd /d D:\leaning_resourse\nikon\zf_sync_app

flutter pub get
flutter analyze

rem 只改代码时：本地验证完 push 即可，云端会自动构建
git add .
git commit -m "feat: ..."
git push origin main
```

```bat
rem 协议层单测（在 zf_sync 目录）
cd /d D:\leaning_resourse\nikon\zf_sync
..\dart-sdk\bin\dart.exe run tool\verify_ble.dart
..\dart-sdk\bin\dart.exe run tool\verify_mock.dart
```
