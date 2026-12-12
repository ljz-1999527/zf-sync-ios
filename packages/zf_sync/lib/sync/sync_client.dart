/// 会话管理器：连接状态机 + 文件浏览 + 分块下载的对外门面。
///
/// 协议层直接复用 ZPill `core/ptpip` + `core/ptp`：
/// - 双 TCP 通道、尼康方言握手、全小端序编解码；
/// - PtpSession 串行事务、GetObjectHandles / GetObjectInfo / GetPartialObject。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../core/ptp/ptp_session.dart';
import '../core/ptpip/object_format.dart';
import '../core/ptpip/object_info.dart';
import '../core/ptpip/transport.dart';
import '../core/utils/jpeg_probe.dart';

/// 连接状态（F-04）。
enum ConnectionState {
  disconnected('未连接'),
  handshaking('握手中'),
  connected('已连接'),
  broken('断开');

  const ConnectionState(this.label);
  final String label;
}

/// 一张照片的列表项（F-07 / F-08 / F-09）。
final class PhotoEntry {
  const PhotoEntry({
    required this.handle,
    required this.filename,
    required this.size,
    required this.format,
    this.captureDate,
    this.modificationDate,
  });

  final int handle;
  final String filename;
  final int size;
  final int format;
  final String? captureDate;
  final String? modificationDate;

  /// 首版只认 JPEG 格式码与扩展名（F-10）。
  bool get isJpeg =>
      format == ObjectFormatCode.exifJpeg ||
      format == ObjectFormatCode.jfif ||
      filename.toUpperCase().endsWith('.JPG') ||
      filename.toUpperCase().endsWith('.JPEG');

  /// 用于倒序排序：拍摄时间缺失时退到修改时间。
  String get sortKey => captureDate ?? modificationDate ?? '';

  @override
  String toString() =>
      '$filename  handle=0x${handle.toRadixString(16)}  $size B  '
      '${captureDate ?? '-'}';
}

/// 下载进度快照（F-12 / F-13）。
final class DownloadProgress {
  const DownloadProgress({
    required this.transferred,
    required this.total,
    required this.speedBytesPerSec,
    required this.elapsed,
  });

  final int transferred;
  final int total;
  final double speedBytesPerSec;
  final Duration elapsed;

  double get percent => total <= 0 ? 0 : transferred / total * 100;

  String get speedText {
    if (speedBytesPerSec <= 0) return '—';
    if (speedBytesPerSec >= 1024 * 1024) {
      return '${(speedBytesPerSec / 1024 / 1024).toStringAsFixed(2)} MB/s';
    }
    return '${(speedBytesPerSec / 1024).toStringAsFixed(0)} KB/s';
  }
}

/// 一次成功下载的结果。
final class DownloadResult {
  const DownloadResult({
    required this.path,
    required this.size,
    required this.elapsed,
    required this.averageSpeedBytesPerSec,
  });

  final String path;
  final int size;
  final Duration elapsed;
  final double averageSpeedBytesPerSec;
}

/// 单档缩略图的实测结果（诊断用，不进生产路径）。
final class ThumbVariant {
  const ThumbVariant({
    required this.bytes,
    required this.elapsedMs,
    this.jpeg,
    this.error,
  });

  final int bytes;
  final int elapsedMs;

  /// JPEG 头解析出的宽高；载荷不是 JPEG 时为 null（NEF 会回压缩条带）。
  final JpegProbeResult? jpeg;

  /// 该档失败时的原因原文。
  final String? error;

  bool get ok => error == null;
}

/// 一张照片两档缩略图的实测结果。
final class ThumbProbe {
  const ThumbProbe({
    required this.entry,
    required this.small,
    required this.large,
  });

  final PhotoEntry entry;

  /// GetThumb(0x100A)。
  final ThumbVariant small;

  /// Nikon GetLargeThumb(0x90C4)。
  final ThumbVariant large;
}

/// 同步工具不可用/操作失败（F-06 / A-06：明确错误提示，不崩溃）。
final class SyncException implements Exception {
  const SyncException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 把底层异常翻译成用户可读的中文提示。
String friendlyError(Object e) {
  if (e is SyncException) return e.message;
  if (e is PtpInitRejectException) {
    return '相机拒绝连接（InitFail reason=0x${e.reason.toRadixString(16)}）。'
        '常见原因：SnapBridge 或其他设备已占用相机唯一连接槽位，'
        '请先在相机上断开其他连接后重试。';
  }
  if (e is SocketException) {
    final timedOut = e.toString().toLowerCase().contains('timed out') ||
        e.toString().contains('超时');
    return '无法连接 $e。请确认：相机 Wi-Fi 已开启、'
        '电脑与相机在同一网络（热点模式请连相机热点）、IP 与端口正确。'
        '${timedOut ? '若能 ping 通但 15740 超时，请改用相机 AP 热点或普通路由器（手机热点可能隔离客户端间 TCP）；并确认相机屏幕显示 Wi-Fi 已连接、PTP/IP 服务已启动。' : ''}';
  }
  if (e is TimeoutException) {
    return '连接或事务超时：${e.message}。请确认相机处于'
        '「连接至智能设备」模式且屏幕未休眠。';
  }
  if (e is PtpLinkException) return 'PTP/IP 链路断开：${e.message}';
  if (e is StateError) return '会话状态错误：${e.message}';
  return '操作失败：$e';
}

/// 连接状态 + 命令路由（F-01~F-06）。
final class SyncClient {
  SyncClient({
    this.host = '192.168.1.1',
    this.port = kPtpIpPort,
    this.hostname = 'ZF Sync',
    this.enableKeepalive = true,
    this.keepaliveInterval = const Duration(seconds: 15),
    this.transactionTimeout = const Duration(seconds: 20),
  });

  String host;
  int port;
  final String hostname;
  final bool enableKeepalive;
  final Duration keepaliveInterval;
  final Duration transactionTimeout;

  PtpIpTransport? _transport;
  PtpSession? _session;
  StreamSubscription<String>? _breakageSub;
  ConnectionState _state = ConnectionState.disconnected;

  final _stateCtrl = StreamController<ConnectionState>.broadcast();

  ConnectionState get state => _state;
  bool get isConnected => _state == ConnectionState.connected && _session != null;

  /// 连接状态变化流（未连接 / 握手中 / 已连接 / 断开）。
  Stream<ConnectionState> get stateChanges => _stateCtrl.stream;

  void _setState(ConnectionState next) {
    if (_state == next) return;
    _state = next;
    if (!_stateCtrl.isClosed) _stateCtrl.add(next);
  }

  /// 建立 PTP/IP 会话：双通道握手 + OpenSession（F-02 / F-03）。
  Future<void> connect() async {
    if (_state == ConnectionState.handshaking) return;
    if (isConnected) return;
    await disconnect(silent: true);

    _setState(ConnectionState.handshaking);
    final transport = PtpIpTransport(
      hostname: hostname,
      enableKeepalive: enableKeepalive,
      keepaliveInterval: keepaliveInterval,
      transactionTimeout: transactionTimeout,
    );
    _breakageSub = transport.breakages.listen((reason) {
      _setState(ConnectionState.broken);
      _session = null;
      _breakageSub?.cancel();
      _breakageSub = null;
      unawaited(transport.close());
    });

    try {
      await transport.connect(host, port: port);
      final session = PtpSession(transport: transport);
      await session.open();
      _transport = transport;
      _session = session;
      _setState(ConnectionState.connected);
    } on Object catch (e) {
      await _breakageSub?.cancel();
      _breakageSub = null;
      await transport.close();
      _setState(ConnectionState.disconnected);
      throw SyncException(friendlyError(e));
    }
  }

  /// 手动断开（F-05）；不重启进程即可再次 [connect]。
  Future<void> disconnect({bool silent = false}) async {
    final session = _session;
    final transport = _transport;
    _session = null;
    _transport = null;
    await _breakageSub?.cancel();
    _breakageSub = null;
    if (session != null) {
      try {
        await session.close();
      } on Object {
        // 链路已断时 CloseSession 尽力而为，不影响本地清理。
      }
    }
    try {
      await transport?.close();
    } on Object {
      // 同上。
    }
    if (!silent) _setState(ConnectionState.disconnected);
  }

  /// 手动重连（F-05）。
  Future<void> reconnect() async {
    await disconnect(silent: true);
    await connect();
  }

  PtpSession _requireSession() {
    final session = _session;
    if (session == null || _state != ConnectionState.connected) {
      throw const SyncException('尚未连接相机，请先执行 connect。');
    }
    return session;
  }

  /// 列出照片，按拍摄时间倒序（F-07 / F-08 / F-09 / F-10）。
  Future<List<PhotoEntry>> listPhotos({bool jpegOnly = false}) async {
    final session = _requireSession();
    try {
      // Zf 方言：parent 传 0 才是全量枚举（GetObjectHandlesParams.parentRoot）。
      final handles = await session.getObjectHandles();
      final entries = <PhotoEntry>[];
      for (final handle in handles) {
        try {
          final info = await session.getObjectInfo(handle);
          if (info.compressedSize <= 0 || info.filename.isEmpty) {
            continue; // 文件夹等无正文对象
          }
          if (jpegOnly && !_isJpeg(info)) continue;
          entries.add(PhotoEntry(
            handle: handle,
            filename: info.filename,
            size: info.compressedSize,
            format: info.objectFormat,
            captureDate: info.captureDate,
            modificationDate: info.modificationDate,
          ));
        } on Object {
          // 单张元信息失败不影响整卡列表（例如拍摄中的临时文件）。
          continue;
        }
      }
      entries.sort((a, b) => b.sortKey.compareTo(a.sortKey));
      return entries;
    } on Object catch (e) {
      throw SyncException(friendlyError(e));
    }
  }

  static bool _isJpeg(PtpObjectInfo info) =>
      info.objectFormat == ObjectFormatCode.exifJpeg ||
      info.objectFormat == ObjectFormatCode.jfif ||
      info.filename.toUpperCase().endsWith('.JPG') ||
      info.filename.toUpperCase().endsWith('.JPEG');

  /// 实测单张照片两档缩略图的字节数、像素尺寸与耗时。
  ///
  /// 专为「Zf 的 GetLargeThumb 到底回多大」这类问题准备：只看真实数字，
  /// 不做任何回退或缓存。largeThumb 走 `force: true` 直发 —— 无线 STA 下
  /// 相机的 operationsSupported 是假门，按表拦截会误判为不支持。
  Future<ThumbProbe> probeThumb(PhotoEntry entry) async {
    final session = _requireSession();

    Future<ThumbVariant> measure(Future<Uint8List> Function() call) async {
      final sw = Stopwatch()..start();
      try {
        final data = await call();
        sw.stop();
        return ThumbVariant(
          bytes: data.length,
          elapsedMs: sw.elapsedMilliseconds,
          jpeg: probeJpeg(data),
        );
      } on Object catch (e) {
        sw.stop();
        return ThumbVariant(
          bytes: 0,
          elapsedMs: sw.elapsedMilliseconds,
          error: e is UnsupportedError ? e.message : friendlyError(e),
        );
      }
    }

    final small = await measure(() => session.getThumb(entry.handle));
    final large = await measure(
      () => session.getLargeThumb(entry.handle, force: true),
    );
    return ThumbProbe(entry: entry, small: small, large: large);
  }

  /// 分块下载单张照片（F-11~F-15）。
  ///
  /// [onProgress] 每块回调一次；[chunkSize] 首版固定 1MiB（可覆盖）。
  Future<DownloadResult> download(
    PhotoEntry entry,
    String targetPath, {
    int chunkSize = 1024 * 1024,
    void Function(DownloadProgress progress)? onProgress,
  }) async {
    final session = _requireSession();
    if (chunkSize < 4096) {
      throw const SyncException('分块大小不能小于 4096 字节。');
    }

    final file = File(targetPath);
    await file.parent.create(recursive: true);
    final sink = file.openWrite(mode: FileMode.write);
    final stopwatch = Stopwatch()..start();
    final window = <({int at, int bytes})>[];
    var offset = 0;
    var transferred = 0;

    try {
      while (offset < entry.size) {
        final want = chunkSize < entry.size - offset
            ? chunkSize
            : entry.size - offset;
        final Uint8List chunk;
        try {
          chunk = await session.getPartialObject(entry.handle, offset, want);
        } on Object catch (e) {
          throw SyncException('下载 ${entry.filename} 偏移 $offset 失败：'
              '${friendlyError(e)}');
        }
        if (chunk.isEmpty) {
          throw SyncException(
              '下载 ${entry.filename} 时相机在偏移 $offset 返回空数据块，'
              '连接可能已断开。');
        }
        sink.add(chunk);
        offset += chunk.length;
        transferred += chunk.length;

        final now = stopwatch.elapsedMilliseconds;
        window.add((at: now, bytes: chunk.length));
        while (window.isNotEmpty && now - window.first.at > 1000) {
          window.removeAt(0);
        }
        // 首块（或两块挤在同一毫秒内）没有可用的时间跨度，算出来的瞬时速度
        // 会是天文数字（1 MiB / 1 ms = 1000 MB/s）。这种情况回退到整体平均。
        final span = now - window.first.at;
        final double speed;
        if (window.length < 2 || span < 50) {
          speed = transferred * 1000 / (now <= 0 ? 1 : now);
        } else {
          final windowBytes = window.fold<int>(0, (sum, s) => sum + s.bytes);
          speed = windowBytes * 1000 / span;
        }

        onProgress?.call(DownloadProgress(
          transferred: transferred,
          total: entry.size,
          speedBytesPerSec: speed.toDouble(),
          elapsed: stopwatch.elapsed,
        ));
      }
      await sink.flush();
    } on Object {
      await sink.close();
      // 失败保留已下载部分，便于排查；不伪装成成功。
      rethrow;
    }
    await sink.close();
    stopwatch.stop();

    final actual = await file.length();
    if (actual != entry.size) {
      throw SyncException('下载校验失败：${entry.filename} '
          '本地 $actual B，相机声明 ${entry.size} B。');
    }
    final seconds = stopwatch.elapsed.inMilliseconds / 1000;
    return DownloadResult(
      path: targetPath,
      size: actual,
      elapsed: stopwatch.elapsed,
      averageSpeedBytesPerSec: seconds > 0 ? actual / seconds : 0,
    );
  }

  Future<void> close() async {
    await _stateCtrl.close();
    await disconnect(silent: true);
  }
}
