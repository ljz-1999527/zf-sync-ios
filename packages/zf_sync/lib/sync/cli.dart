/// CLI 命令解析与交互 shell（F-01 / F-04 / F-05 / F-09 / F-12 / A-06）。
// ignore_for_file: avoid_print
library;

import 'dart:io';

import '../core/log/app_log.dart' show AppLog;
import '../core/ptpip/transport.dart' show kPtpIpPort;
import 'sync_client.dart';

const String _usage = '''
Nikon Zf 高速同步工具 v0.1（基础版）

用法:
  dart run bin/zf_sync.dart [全局选项] <命令> [命令选项]

全局选项:
  --host IP        相机 IP（默认 192.168.1.1；mock 用 127.0.0.1）
  --port N         PTP/IP 端口（默认 15740）
  --no-keepalive   关闭心跳保活
  --verbose        打印协议层日志

命令:
  connect                    仅建立会话并打印状态
  list [--jpeg]              列出照片（默认全部）
  download <文件|handle> [-o DIR] [--chunk-size N]
                             下载单张照片并校验大小
  thumb [文件|handle] [--all N]
                             实测缩略图字节数与像素尺寸（诊断用）
  shell                      进入交互模式（可重连、重复下载）
  help                       显示本帮助

示例:
  dart run bin/zf_sync.dart --host 127.0.0.1 list --jpeg
  dart run bin/zf_sync.dart --host 127.0.0.1 download DSC_0001.JPG -o ./downloads
''';

/// 解析后的全局选项。
final class _Options {
  String host = '192.168.1.1';
  int port = kPtpIpPort;
  bool keepalive = true;
  bool verbose = false;
}

Future<int> runCli(List<String> args) async {
  final opts = _Options();
  var i = 0;
  while (i < args.length && args[i].startsWith('--')) {
    switch (args[i]) {
      case '--host':
        if (++i >= args.length) return _fail('--host 缺少 IP');
        opts.host = args[i];
      case '--port':
        if (++i >= args.length) return _fail('--port 缺少端口');
        opts.port = int.tryParse(args[i]) ?? kPtpIpPort;
      case '--no-keepalive':
        opts.keepalive = false;
      case '--verbose':
        opts.verbose = true;
      case '--help':
        print(_usage);
        return 0;
      default:
        return _fail('未知全局选项 ${args[i]}\n$_usage');
    }
    i++;
  }
  if (opts.verbose) {
    AppLog.configure(mirror: (line) => print('  [protocol] $line'));
  }

  final rest = args.sublist(i);
  final command = rest.isEmpty ? 'shell' : rest[0];
  final sub = rest.sublist(1);

  final client = SyncClient(
    host: opts.host,
    port: opts.port,
    enableKeepalive: opts.keepalive,
  );
  client.stateChanges.listen((state) => print('[状态] ${state.label}'));

  try {
    switch (command) {
      case 'help':
        print(_usage);
        return 0;
      case 'connect':
        await client.connect();
        print('已连接 ${opts.host}:${opts.port}。');
        return 0;
      case 'list':
        await client.connect();
        final jpegOnly = sub.contains('--jpeg');
        final entries = await client.listPhotos(jpegOnly: jpegOnly);
        _printEntries(entries);
        return 0;
      case 'download':
        return await _downloadCommand(client, sub, opts);
      case 'thumb':
        return await _thumbCommand(client, sub);
      case 'shell':
        await _shell(client, opts);
        return 0;
      default:
        return _fail('未知命令 $command\n$_usage');
    }
  } on Object catch (e) {
    // A-06：任何链路/下载异常都以明确提示收口，不打印堆栈、不崩溃。
    print('错误：${friendlyError(e)}');
    return 1;
  } finally {
    await client.close();
  }
}

int _fail(String message) {
  print('错误：$message');
  return 64;
}

void _printEntries(List<PhotoEntry> entries) {
  if (entries.isEmpty) {
    print('相机上没有找到照片。');
    return;
  }
  print('共 ${entries.length} 张（按拍摄时间倒序）：');
  print('─' * 88);
  print('${'文件名'.padRight(22)} ${'句柄'.padRight(12)} ${'大小'.padRight(12)} 拍摄时间');
  for (final e in entries) {
    print('${_pad(e.filename, 22)} '
        '${_pad('0x${e.handle.toRadixString(16)}', 12)} '
        '${_pad(_formatSize(e.size), 12)} '
        '${e.captureDate ?? '-'}');
  }
  print('─' * 88);
}

String _pad(String s, int width) =>
    s.length >= width ? s : s + ' ' * (width - s.length);

String _formatSize(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(2)} MB';
  }
  if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '$bytes B';
}

Future<int> _thumbCommand(SyncClient client, List<String> sub) async {
  var count = 1;
  String? target;
  for (var i = 0; i < sub.length; i++) {
    switch (sub[i]) {
      case '--all':
        if (++i >= sub.length) return _fail('--all 缺少张数');
        count = int.tryParse(sub[i]) ?? count;
      default:
        if (target == null) target = sub[i];
    }
  }

  await client.connect();
  final entries = await client.listPhotos();
  if (entries.isEmpty) {
    print('相机上没有找到照片。');
    return 0;
  }

  final List<PhotoEntry> picked;
  if (target != null) {
    final one = _matchEntry(entries, target);
    if (one == null) {
      print('未找到 "$target"。当前照片：');
      _printEntries(entries);
      return 1;
    }
    picked = [one];
  } else {
    final n = count < 1 ? 1 : (count > entries.length ? entries.length : count);
    picked = entries.take(n).toList();
  }

  print('实测缩略图（${picked.length} 张，按拍摄时间倒序）：');
  final probes = <ThumbProbe>[];
  for (final entry in picked) {
    final probe = await client.probeThumb(entry);
    probes.add(probe);
    _printThumbProbe(probe);
  }
  _printThumbSummary(probes);
  return 0;
}

/// 多张跑完的分布汇总：尺寸是否一致，一眼可见。
void _printThumbSummary(List<ThumbProbe> probes) {
  if (probes.length < 2) return;
  String keyOf(ThumbVariant v) =>
      v.ok ? (v.jpeg?.dimensionText ?? '非 JPEG') : '失败';

  String dist(ThumbVariant Function(ThumbProbe) pick) {
    final counts = <String, int>{};
    for (final p in probes) {
      final k = keyOf(pick(p));
      counts[k] = (counts[k] ?? 0) + 1;
    }
    return counts.entries.map((e) => '${e.key} ×${e.value}').join('，');
  }

  final okSmall = probes.where((p) => p.small.ok).toList();
  final okLarge = probes.where((p) => p.large.ok).toList();
  String sizeRange(List<int> bytes) {
    if (bytes.isEmpty) return '-';
    final min = bytes.reduce((a, b) => a < b ? a : b);
    final max = bytes.reduce((a, b) => a > b ? a : b);
    return min == max
        ? _formatSize(min)
        : '${_formatSize(min)}–${_formatSize(max)}';
  }

  print('');
  print('汇总（${probes.length} 张）：');
  print('  GetThumb(0x100A)     ${dist((p) => p.small)}   '
      '字节 ${sizeRange(okSmall.map((p) => p.small.bytes).toList())}');
  print('  GetLargeThumb(0x90C4) ${dist((p) => p.large)}   '
      '字节 ${sizeRange(okLarge.map((p) => p.large.bytes).toList())}');
}

void _printThumbProbe(ThumbProbe probe) {
  final entry = probe.entry;
  print('');
  print('${entry.filename}   原图 ${_formatSize(entry.size)}   '
      '格式 0x${entry.format.toRadixString(16)}');
  _printVariant('GetThumb(0x100A)', probe.small);
  _printVariant('GetLargeThumb(0x90C4)', probe.large);
}

void _printVariant(String label, ThumbVariant v) {
  if (!v.ok) {
    print('  ${_pad(label, 20)} 失败 ${v.elapsedMs} ms：${v.error}');
    return;
  }
  print('  ${_pad(label, 20)} '
      '${_pad(_formatSize(v.bytes), 10)} '
      '${_pad(v.jpeg?.toString() ?? '非 JPEG/未解析', 16)} '
      '${v.elapsedMs} ms');
}

Future<int> _downloadCommand(
    SyncClient client, List<String> sub, _Options opts) async {
  if (sub.isEmpty) return _fail('download 需要指定文件名或 handle\n$_usage');
  String? target;
  String? outputDir;
  var chunkSize = 1024 * 1024;
  for (var i = 0; i < sub.length; i++) {
    switch (sub[i]) {
      case '-o':
        if (++i >= sub.length) return _fail('-o 缺少目录');
        outputDir = sub[i];
      case '--chunk-size':
        if (++i >= sub.length) return _fail('--chunk-size 缺少字节数');
        chunkSize = int.tryParse(sub[i]) ?? chunkSize;
      default:
        if (target == null) target = sub[i];
    }
  }
  if (target == null) return _fail('download 需要指定文件名或 handle');

  await client.connect();
  final entries = await client.listPhotos();
  final entry = _matchEntry(entries, target);
  if (entry == null) {
    print('未找到 "$target"。当前照片：');
    _printEntries(entries);
    return 1;
  }

  final dir = outputDir ?? './downloads';
  final path = '$dir/${entry.filename}';
  print('下载 ${entry.filename}（${_formatSize(entry.size)}）→ $path');
  final result = await client.download(
    entry,
    path,
    chunkSize: chunkSize,
    onProgress: (p) {
      final line = '进度 ${p.percent.toStringAsFixed(1)}%  '
          '${_formatSize(p.transferred)}/${_formatSize(p.total)}  '
          '${p.speedText}';
      stdout.write('\r$line');
    },
  );
  stdout.write('\n');
  print('完成：${result.path}（${_formatSize(result.size)}，'
      '平均 ${_formatSize(result.averageSpeedBytesPerSec.round())}/s，'
      '耗时 ${result.elapsed.inMilliseconds} ms）');
  print('校验通过：文件大小与 ObjectInfo 一致。');
  return 0;
}

PhotoEntry? _matchEntry(List<PhotoEntry> entries, String key) {
  for (final e in entries) {
    if (e.filename == key) return e;
  }
  int? wanted;
  if (key.toLowerCase().startsWith('0x')) {
    wanted = int.tryParse(key.substring(2), radix: 16);
  } else if (RegExp(r'^\d+$').hasMatch(key)) {
    final n = int.tryParse(key);
    if (n != null && n > 0xFFFF) wanted = n;
  }
  if (wanted != null) {
    for (final e in entries) {
      if (e.handle == wanted) return e;
    }
  }
  return null;
}

Future<void> _shell(SyncClient client, _Options opts) async {
  print('Zf Sync 交互模式。输入 help 查看命令，quit 退出。');
  const shellHelp = '''
  connect              建立连接
  status               查看连接状态
  list [--jpeg]        列出照片
  download <文件|handle> [-o DIR]   下载单张
  thumb [文件|handle] [--all N]     实测缩略图尺寸（诊断）
  disconnect           断开
  reconnect            重连（无需重启工具）
  host <IP>            修改相机 IP
  help / quit
''';
  while (true) {
    stdout.write('zf> ');
    final line = stdin.readLineSync();
    if (line == null) {
      print('');
      return;
    }
    final parts = line.trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
    if (parts.isEmpty) continue;
    try {
      switch (parts[0]) {
        case 'quit' || 'exit':
          return;
        case 'help':
          print(shellHelp);
        case 'host':
          if (parts.length < 2) {
            print('用法：host <IP>');
          } else {
            client.host = parts[1];
            print('相机 IP 已设为 ${parts[1]}');
          }
        case 'status':
          print('连接状态：${client.state.label}  目标 ${client.host}:${opts.port}');
        case 'connect':
          await client.connect();
          print('已连接。');
        case 'disconnect':
          await client.disconnect();
          print('已断开。');
        case 'reconnect':
          await client.reconnect();
          print('重连成功。');
        case 'list':
          if (!client.isConnected) await client.connect();
          final entries =
              await client.listPhotos(jpegOnly: parts.contains('--jpeg'));
          _printEntries(entries);
        case 'download':
          if (parts.length < 2) {
            print('用法：download <文件|handle> [-o DIR]');
            break;
          }
          if (!client.isConnected) await client.connect();
          final entries = await client.listPhotos();
          final entry = _matchEntry(entries, parts[1]);
          if (entry == null) {
            print('未找到 ${parts[1]}，请先 list。');
            break;
          }
          String? dir;
          var chunkSize = 1024 * 1024;
          for (var i = 2; i < parts.length - 1; i++) {
            if (parts[i] == '-o') dir = parts[i + 1];
            if (parts[i] == '--chunk-size') {
              chunkSize = int.tryParse(parts[i + 1]) ?? chunkSize;
            }
          }
          final path = '${dir ?? './downloads'}/${entry.filename}';
          final result = await client.download(
            entry,
            path,
            chunkSize: chunkSize,
            onProgress: (p) {
              stdout.write('\r进度 ${p.percent.toStringAsFixed(1)}%  '
                  '${_formatSize(p.transferred)}/${_formatSize(p.total)}  '
                  '${p.speedText}');
            },
          );
          stdout.write('\n');
          print('完成：${result.path}（${_formatSize(result.size)}，'
              '${result.speed()}/s）');
        case 'thumb':
          await _thumbCommand(client, parts.sublist(1));
        default:
          print('未知命令 ${parts[0]}，输入 help 查看。');
      }
    } on Object catch (e) {
      // A-06：单条命令失败只回到提示符，进程不退出、不崩溃。
      print('错误：${friendlyError(e)}');
    }
  }
}

extension _DownloadResultSpeed on DownloadResult {
  String speed() {
    final v = averageSpeedBytesPerSec;
    if (v >= 1024 * 1024) return '${(v / 1024 / 1024).toStringAsFixed(2)} MB';
    if (v >= 1024) return '${(v / 1024).toStringAsFixed(0)} KB';
    return '${v.round()} B';
  }
}
