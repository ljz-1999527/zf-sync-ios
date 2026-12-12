/// ZF Sync iOS 骨架：BLE 辅助通道（扫描 / 配对 / 唤醒 / 读凭据）。
///
/// 照片列表与下载（Wi-Fi PTP/IP）在下一步接入；本页只验证 BLE 链路。
library;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:zf_sync/ble/ble_host.dart';
import 'package:zf_sync/ble/wifi_credentials.dart';
import 'package:zf_sync/ble/zf_ble_session.dart';

import 'method_channel_ble_host.dart';

void main() => runApp(const ZfApp());

class ZfApp extends StatelessWidget {
  const ZfApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'ZF Sync',
        theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
        home: const BleHomePage(),
      );
}

class BleHomePage extends StatefulWidget {
  const BleHomePage({super.key});

  @override
  State<BleHomePage> createState() => _BleHomePageState();
}

class _BleHomePageState extends State<BleHomePage> {
  final host = MethodChannelBleHost();
  late final ZfBleSession session;

  List<BleScanHit> hits = const [];
  BleDevice? selected;
  ZfBleState state = ZfBleState.idle;
  String log = '相机需先进入「连接至智能设备」的配对模式。';
  WifiCredentials? credentials;

  @override
  void initState() {
    super.initState();
    session = ZfBleSession(
      host: host,
      controllerName: 'ZF Sync',
      onTrace: (line) {
        if (!mounted) return;
        setState(() => log = line);
      },
    );
  }

  @override
  void dispose() {
    session.dispose();
    super.dispose();
  }

  Future<void> scan() async {
    setState(() => log = '扫描中…（相机需在配对模式）');
    try {
      final result = await session.scanCameras();
      setState(() {
        hits = result;
        selected = result.isEmpty ? null : result.first.device;
        log = '发现 ${result.length} 个设备';
      });
    } on Object catch (e) {
      setState(() => log = '扫描失败: $e');
    }
  }

  Future<void> pair() async {
    final device = selected;
    if (device == null) return;
    setState(() => log = '配对中…');
    try {
      await session.connectAndPair(device);
      setState(() {
        state = session.state;
        log = '配对完成，序列号 ${session.identity?.serial ?? '-'}';
      });
    } on Object catch (e) {
      setState(() {
        state = session.state;
        log = '配对失败: $e';
      });
    }
  }

  Future<void> wake() async {
    final ok = await session.wakeCameraWifi();
    setState(() => log = ok ? '已请求相机唤醒 Wi-Fi' : '唤醒失败');
  }

  Future<void> readCredentials() async {
    try {
      final creds = await session.readCredentials();
      setState(() {
        credentials = creds;
        log = creds == null
            ? '凭据解密失败（需真机核对）'
            : '凭据已读：${creds.ssid} / ${creds.securityLabel}';
      });
    } on Object catch (e) {
      setState(() => log = '读凭据失败: $e');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('ZF Sync · BLE 辅助')),
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: ListView(
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('状态: ${state.name}', style: const TextStyle(fontSize: 16)),
                      const SizedBox(height: 8),
                      Text(log),
                      if (session.lastError != null)
                        Text('错误: ${session.lastError}',
                            style: const TextStyle(color: Colors.red)),
                    ],
                  ),
                ),
              ),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton(onPressed: scan, child: const Text('扫描相机')),
                  FilledButton(
                    onPressed: selected == null ? null : pair,
                    child: const Text('配对'),
                  ),
                  FilledButton(
                    onPressed: state == ZfBleState.ready ? wake : null,
                    child: const Text('唤醒 Wi-Fi'),
                  ),
                  FilledButton(
                    onPressed: state == ZfBleState.ready ? readCredentials : null,
                    child: const Text('读凭据'),
                  ),
                  OutlinedButton(
                    onPressed: () => host.openWifiSettings(),
                    child: const Text('去系统 Wi-Fi'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Text('发现的设备', style: TextStyle(fontSize: 16)),
              for (final hit in hits)
                ListTile(
                  title: Text(hit.device.name.isEmpty ? '(无名设备)' : hit.device.name),
                  subtitle: Text(
                    '${hit.device.uuid}  电源=${hit.power?.name ?? '未知'}  '
                    '期望控制器=${hit.expectedControllerId ?? '-'}',
                  ),
                  selected: hit.device.uuid == selected?.uuid,
                  onTap: () => setState(() => selected = hit.device),
                ),
              if (credentials != null)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('相机 AP 凭据', style: TextStyle(fontSize: 16)),
                        Text('SSID: ${credentials!.ssid}'),
                        Text('密码: ${credentials!.password}'),
                        Text('安全: ${credentials!.securityLabel}'),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
}
