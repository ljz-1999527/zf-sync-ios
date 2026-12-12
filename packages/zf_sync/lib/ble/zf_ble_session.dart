/// Zf BLE 辅助会话：GATT 连接 → 4 步配对 → 唤醒 Wi-Fi → 读 0x2004 凭据。
///
/// 协议字节沿用 ZPill `core/ble`（MIT）：17B 配对帧、8 组 salt 挑战、
/// LSS 会话密钥派生与 97/98B 凭据解密。本文件只做流程编排，不依赖 Flutter。
library;

import 'dart:async';
import 'dart:typed_data';

import 'adv_payload.dart';
import 'ble_host.dart';
import 'gatt_uuids.dart';
import 'pairing_engine.dart';
import 'pairing_message.dart';
import 'wifi_credentials.dart';

/// BLE 会话状态。
enum ZfBleState { idle, connecting, pairing, ready, failed }

/// 配对成功后保存的客户端身份（重连可复用，避免相机眼里的新设备）。
final class BleIdentity {
  const BleIdentity({
    required this.deviceId,
    required this.nonce,
    required this.serial,
    required this.cameraName,
    required this.controllerName,
  });

  final int deviceId;
  final int nonce;
  final String serial;
  final String cameraName;
  final String controllerName;

  Map<String, Object?> toMap() => <String, Object?>{
        'deviceId': deviceId,
        'nonce': nonce,
        'serial': serial,
        'cameraName': cameraName,
        'controllerName': controllerName,
      };
}

/// 一次扫描命中：设备 + 从 Nikon 厂商数据解出的电源态/期望控制器 ID。
final class BleScanHit {
  const BleScanHit({
    required this.device,
    this.power,
    this.expectedControllerId,
  });

  final BleDevice device;
  final NikonAdvPowerState? power;
  final int? expectedControllerId;

  bool get isStandby => power == NikonAdvPowerState.standby;
}

/// BLE 辅助会话。
final class ZfBleSession {
  ZfBleSession({
    required this.host,
    this.controllerName = 'ZF Sync',
    void Function(String line)? onTrace,
  }) : _trace = onTrace ?? ((_) {}) {
    _sub = host.events.listen(_onEvent);
  }

  final BleHost host;
  final String controllerName;
  final void Function(String line) _trace;
  late final StreamSubscription<BleEvent> _sub;

  final _engine = NikonPairingEngine();
  ZfBleState _state = ZfBleState.idle;
  String? _lastError;

  Completer<BleConnected>? _connected;
  Completer<void>? _paired;
  PairingMessage? _stage1;
  Uint8List? _stage2Frame;
  int? _saltIndex;
  bool _stage3Sent = false;
  LssHandshakeMaterial? _lssMaterial;

  ZfBleState get state => _state;
  String? get lastError => _lastError;
  BleIdentity? get identity => _identity;
  BleIdentity? _identity;

  void _setState(ZfBleState s) {
    if (_state == s) return;
    _state = s;
    _trace('state → ${s.name}');
  }

  /// 扫描相机：按 Nikon 厂商数据 0x0399 解析电源态与期望 deviceId。
  ///
  /// 注意 Zf 广播只在配对态持续数十秒；相机进配对菜单后再调用。
  Future<List<BleScanHit>> scanCameras({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final devices = await host.scan(timeout: timeout);
    return [
      for (final d in devices)
        BleScanHit(
          device: d,
          power: advertisedPowerState(d.mfgData),
          expectedControllerId: expectedControllerDeviceId(d.mfgData),
        ),
    ];
  }

  /// 连接并配对一台相机。
  ///
  /// [identity] 为已保存的身份时复用 deviceId/nonce（相机眼里还是同一客户端）。
  Future<void> connectAndPair(
    BleDevice device, {
    BleIdentity? identity,
    Duration connectTimeout = const Duration(seconds: 20),
    Duration pairTimeout = const Duration(seconds: 25),
  }) async {
    if (_state == ZfBleState.connecting ||
        _state == ZfBleState.pairing) {
      throw StateError('已有 BLE 会话在进行中');
    }
    _resetAttempt();
    _lastError = null;
    _setState(ZfBleState.connecting);

    final connected = Completer<BleConnected>();
    _connected = connected;
    try {
      await host.connectPaired(device.uuid);
      final event = await connected.future.timeout(connectTimeout);
      _trace('GATT 就绪 ${event.uuid} mtu=${event.writeWithoutResponseMtu}');

      _stage1 = _engine.createStage1(
        savedDevice: identity?.deviceId,
        savedNonce: identity?.nonce,
      );
      final paired = Completer<void>();
      _paired = paired;
      _setState(ZfBleState.pairing);

      await host.setNotify(kNikonCharPairing);
      await host.setNotify(kNikonCharNot1);
      await host.setNotify(kNikonCharNot2);

      // 深睡相机读一次标准电量作唤醒刺激，拒读也不阻断握手。
      try {
        await host.read(kNikonCharBattery);
      } on Object catch (_) {
        _trace('唤醒 poke 未回，继续握手');
      }

      await host.write(kNikonCharPairing, _stage1!.encode());
      _trace('stage1 → device=0x${_stage1!.device.toRadixString(16)}');

      await paired.future.timeout(pairTimeout);
    } on Object catch (e) {
      _lastError = e.toString();
      _setState(ZfBleState.failed);
      rethrow;
    }
  }

  void _resetAttempt() {
    _stage1 = null;
    _stage2Frame = null;
    _saltIndex = null;
    _stage3Sent = false;
    _lssMaterial = null;
    _identity = null;
    _connected = null;
    _paired = null;
  }

  void _onEvent(BleEvent event) {
    switch (event) {
      case BleConnected(:final uuid):
        final c = _connected;
        if (c != null && !c.isCompleted) c.complete(event);
        _trace('已连接 $uuid');

      case BleNotified(:final uuid, :final data) when uuid == kNikonCharPairing:
        unawaited(_onPairingFrame(data));

      case BleDisconnected():
        final c = _connected;
        if (c != null && !c.isCompleted) {
          c.completeError(const BlePlatformException('disconnected', '连接被关闭'));
        }
        final p = _paired;
        if (p != null && !p.isCompleted) {
          p.completeError(const BlePlatformException('disconnected', '配对中被断开'));
        }
        _setState(ZfBleState.idle);

      case BleError(:final code, :final message):
        final p = _paired;
        if (p != null && !p.isCompleted) {
          p.completeError(BlePlatformException(code, message));
        }
        _lastError = message;

      default:
        break;
    }
  }

  Future<void> _onPairingFrame(Uint8List data) async {
    final stage1 = _stage1;
    if (stage1 == null) return;
    if (data.length != PairingMessage.length) {
      _trace('PAIR 帧长度异常 ${data.length}');
      return;
    }

    if (!_stage3Sent) {
      final stage2 = PairingMessage.decode(data);
      final pair = _engine.verifyStage2AndBuildStage3(stage1, stage2);
      if (pair == null) {
        _fail('stage2 无 salt 命中');
        return;
      }
      final (stage3, saltIndex) = pair;
      _stage2Frame = Uint8List.fromList(data);
      _saltIndex = saltIndex;
      _stage3Sent = true;
      try {
        await host.write(kNikonCharPairing, stage3.encode());
        _trace('stage3 → salt=$saltIndex');
      } on Object catch (e) {
        _fail('stage3 写失败: $e');
      }
      return;
    }

    // stage4：字节 9..17 是相机序列号（ASCII），同时是凭据 KDF 的 key1。
    final serial = _engine.extractSerial(PairingMessage.decode(data));
    final s1 = stage1.encode();
    final s2 = _stage2Frame;
    if (s2 != null) {
      _lssMaterial = LssHandshakeMaterial(
        key1: Uint8List.fromList(data.sublist(9, 17)),
        key2: Uint8List.fromList(s1.sublist(9, 17)),
        saltIndex: _saltIndex ?? 0,
        cameraNonce: Uint8List.fromList(s2.sublist(1, 9)),
        phoneNonce: Uint8List.fromList(s1.sublist(1, 9)),
      );
    }

    // Zf 方言：先写控制器名，再收口；不等 0x2008 通知。
    final name = controllerName.codeUnits;
    final payload = Uint8List(32);
    for (var i = 0; i < name.length && i < 32; i++) {
      payload[i] = name[i] & 0xFF;
    }
    try {
      await host.write(kNikonCharName, payload);
    } on Object catch (e) {
      _fail('控制器名写失败: $e');
      return;
    }

    _identity = BleIdentity(
      deviceId: stage1.device,
      nonce: stage1.nonce,
      serial: serial,
      cameraName: '',
      controllerName: controllerName,
    );
    final p = _paired;
    if (p != null && !p.isCompleted) p.complete();
    _setState(ZfBleState.ready);
    _trace('配对完成，序列号 $serial');
  }

  void _fail(String reason) {
    _lastError = reason;
    final c = _connected;
    if (c != null && !c.isCompleted) {
      c.completeError(BlePlatformException('pairFailed', reason));
    }
    final p = _paired;
    if (p != null && !p.isCompleted) {
      p.completeError(BlePlatformException('pairFailed', reason));
    }
    _setState(ZfBleState.failed);
  }

  /// 通过 BLE 唤醒相机 Wi-Fi（0x2005 写 0x01）。
  Future<bool> wakeCameraWifi() async {
    if (_state != ZfBleState.ready) {
      throw StateError('尚未完成 BLE 配对，当前状态 ${_state.name}');
    }
    try {
      await host.write(kNikonCharWifi, Uint8List.fromList([0x01]));
      _trace('0x2005 ← 0x01，已请求唤醒 Wi-Fi');
      return true;
    } on Object catch (e) {
      _lastError = '唤醒失败: $e';
      return false;
    }
  }

  /// 读取并解密相机 AP 凭据（0x2004，97/98B blob）。
  Future<WifiCredentials?> readCredentials() async {
    if (_state != ZfBleState.ready) {
      throw StateError('尚未完成 BLE 配对，当前状态 ${_state.name}');
    }
    final blob = await host.read(kNikonCharConfig);
    if (blob == null || blob.length < 97) {
      _lastError = '0x2004 凭据长度不足（${blob?.length ?? 0}B）';
      return null;
    }
    final creds = decodeWifiCredentials(blob, lss: _lssMaterial);
    if (creds == null) {
      _lastError = '凭据解密未中（LSS 派生 + 定键候选全试未中）';
      return null;
    }
    _trace('凭据已解：SSID ${creds.ssid.length} 字符，安全 ${creds.securityLabel}');
    return creds;
  }

  Future<void> disconnect() async {
    await host.disconnect();
    _setState(ZfBleState.idle);
  }

  Future<void> dispose() async {
    await _sub.cancel();
    await host.disconnect();
  }
}
