/// BleHost 的 iOS/CoreBluetooth 实现（MethodChannel `zf_sync/ble`）。
///
/// 对应原生 `ios/Runner/BlePlugin.swift`。协议方言不在这里，全在
/// `package:zf_sync/ble/zf_ble_session.dart`。
library;

import 'package:flutter/services.dart';
import 'package:zf_sync/ble/ble_host.dart';

final class MethodChannelBleHost implements BleHost {
  MethodChannelBleHost();

  static const MethodChannel _methods = MethodChannel('zf_sync/ble');
  static const EventChannel _events = EventChannel('zf_sync/ble/events');

  Stream<BleEvent>? _stream;

  @override
  Stream<BleEvent> get events => _stream ??= _events
      .receiveBroadcastStream()
      .expand(_parseEvent);

  @override
  Future<bool> isAvailable() async =>
      await _methods.invokeMethod<bool>('isAvailable') ?? false;

  Future<String> deviceName() async =>
      await _methods.invokeMethod<String>('deviceName') ?? '';

  Future<void> openBluetoothSettings() =>
      _methods.invokeMethod<void>('openBluetoothSettings');

  Future<void> openWifiSettings() =>
      _methods.invokeMethod<void>('openWifiSettings');

  @override
  Future<List<BleDevice>> scan({Duration timeout = const Duration(seconds: 10)}) =>
      _scan('scan', null, timeout);

  @override
  Future<List<BleDevice>> scanForDeviceId(int deviceId,
          {Duration timeout = const Duration(seconds: 10)}) =>
      _scan('scanForDeviceId', deviceId, timeout);

  Future<List<BleDevice>> _scan(
      String method, int? deviceId, Duration timeout) async {
    final raw = await _methods.invokeMethod<List<Object?>?>(method,
        <String, Object?>{
      if (deviceId != null) 'deviceId': deviceId,
      'seconds': timeout.inSeconds,
    });
    return (raw ?? const <Object?>[])
        .whereType<Map<Object?, Object?>>()
        .map(BleDevice.fromMap)
        .toList(growable: false);
  }

  @override
  Future<void> stopScan() => _methods.invokeMethod<void>('stopScan');

  @override
  Future<void> connectPaired(String peripheralUuid) =>
      _methods.invokeMethod<void>('connectPaired', peripheralUuid);

  @override
  Future<void> setNotify(String characteristicUuid) =>
      _methods.invokeMethod<void>('setNotify', characteristicUuid);

  @override
  Future<Uint8List?> read(String characteristicUuid) =>
      _methods.invokeMethod<Uint8List?>('read', characteristicUuid);

  @override
  Future<void> write(String characteristicUuid, Uint8List data,
          {bool withoutResponse = false}) =>
      _methods.invokeMethod<void>('write', <String, Object?>{
        'uuid': characteristicUuid,
        'data': data,
        'withoutResponse': withoutResponse,
      });

  @override
  Future<void> disconnect() => _methods.invokeMethod<void>('disconnect');

  static Iterable<BleEvent> _parseEvent(Object? raw) sync* {
    if (raw is! Map) return;
    final map = Map<Object?, Object?>.from(raw);
    switch (map['type']) {
      case 'state':
        yield BleStateChanged(map['state'] as String? ?? 'unknown');
      case 'discovered':
        yield BleDeviceFound(BleDevice.fromMap(map));
      case 'connected':
        final chars = <String, String>{};
        final rawChars = map['characteristics'];
        if (rawChars is Map) {
          rawChars.forEach((k, v) => chars['$k'] = '$v');
        }
        yield BleConnected(
          uuid: map['uuid'] as String? ?? '',
          characteristics: chars,
          writeWithoutResponseMtu: (map['mtu'] as num?)?.toInt() ?? 20,
        );
      case 'disconnected':
        yield BleDisconnected(map['uuid'] as String? ?? '');
      case 'notify':
        yield BleNotified(
          uuid: map['uuid'] as String? ?? '',
          data: (map['data'] as Uint8List?) ?? Uint8List(0),
        );
      case 'error':
        yield BleError(
          code: map['code'] as String? ?? 'unknown',
          message: map['message'] as String? ?? '',
          uuid: map['uuid'] as String?,
        );
    }
  }
}
