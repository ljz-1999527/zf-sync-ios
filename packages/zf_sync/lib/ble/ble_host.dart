/// BLE 宿主契约（纯 Dart，零 Flutter 依赖）。
///
/// iOS 侧由 CoreBluetooth 插件实现；测试由 FakeBleHost 实现。
/// 协议方言（配对握手 / 0x2005 唤醒 / 0x2004 凭据）全部在 `zf_ble_session.dart`，
/// 本层只负责扫描、GATT 连接、读写与订阅。
library;

import 'dart:typed_data';

/// 一次扫描发现的 BLE 设备。
final class BleDevice {
  const BleDevice({
    required this.name,
    required this.uuid,
    required this.rssi,
    this.mfgData,
  });

  /// 广播名（Zf 配对态如 `Z f_8014411`；可能为空串）。
  final String name;

  /// 系统侧设备标识（iOS peripheral.identifier）。
  final String uuid;

  final int rssi;

  /// 厂商数据原始字节（Nikon 0x0399：首两字节 LE 公司 ID + 4B deviceId）。
  final Uint8List? mfgData;

  /// 原生扫描事件 Map → BleDevice。
  static BleDevice fromMap(Map<Object?, Object?> map) => BleDevice(
        name: map['name'] as String? ?? '',
        uuid: map['uuid'] as String? ?? '',
        rssi: (map['rssi'] as num?)?.toInt() ?? 0,
        mfgData: map['mfg'] as Uint8List?,
      );

  @override
  String toString() => '$name ($uuid) rssi=$rssi';
}

/// BLE 事件流元素。
sealed class BleEvent {
  const BleEvent();
}

final class BleStateChanged extends BleEvent {
  const BleStateChanged(this.state);
  final String state;
}

final class BleDeviceFound extends BleEvent {
  const BleDeviceFound(this.device);
  final BleDevice device;
}

/// 连接就绪（服务发现完成），带特征属性表。
final class BleConnected extends BleEvent {
  const BleConnected({
    required this.uuid,
    required this.characteristics,
    required this.writeWithoutResponseMtu,
  });

  final String uuid;
  final Map<String, String> characteristics;
  final int writeWithoutResponseMtu;
}

final class BleDisconnected extends BleEvent {
  const BleDisconnected(this.uuid);
  final String uuid;
}

final class BleNotified extends BleEvent {
  const BleNotified({required this.uuid, required this.data});
  final String uuid;
  final Uint8List data;
}

final class BleError extends BleEvent {
  const BleError({required this.code, required this.message, this.uuid});
  final String code;
  final String? uuid;
  final String message;

  @override
  String toString() => 'BleError($code): $message';
}

/// 平台侧错误（插件层抛出的统一形态）。
final class BlePlatformException implements Exception {
  const BlePlatformException(this.code, [this.message = '']);
  final String code;
  final String message;

  @override
  String toString() => message.isEmpty ? code : '$code: $message';
}

/// BLE 宿主接口。
abstract interface class BleHost {
  Stream<BleEvent> get events;

  /// 蓝牙是否可用；首次调用会触发系统蓝牙权限弹窗。
  Future<bool> isAvailable();

  /// 配对扫描；相机 BLE 广播通常只在配对模式持续数十秒，必须设超时。
  Future<List<BleDevice>> scan({Duration timeout = const Duration(seconds: 10)});

  Future<void> stopScan();

  /// 按广播厂商数据里的 deviceId 扫描（重连已配对相机）。
  Future<List<BleDevice>> scanForDeviceId(int deviceId,
      {Duration timeout = const Duration(seconds: 10)});

  /// 连接设备；就绪以 [BleConnected] 事件为准。
  Future<void> connectPaired(String peripheralUuid);

  Future<void> setNotify(String characteristicUuid);

  Future<Uint8List?> read(String characteristicUuid);

  Future<void> write(String characteristicUuid, Uint8List data,
      {bool withoutResponse = false});

  Future<void> disconnect();
}
