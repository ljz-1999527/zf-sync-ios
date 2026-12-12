/// 假相机的对象表：合成媒体 + 缺省人设 + 真实文件目录装载。
///
/// 纯 Dart，零第三方依赖：缩略图载荷是一枚真实的 107B JPEG
/// （来自 mathiasbynens/small，MIT），正文可在尾部补确定性字节以压出
/// GetPartialObject 分块路径；真实目录模式直接读文件原字节。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:zf_sync/core/ptpip/object_format.dart';

/// 一枚最小的合法 JPEG（SOI ... EOI），用于 mock 的缩略图与照片载荷。
const String _kJpegBase64 =
    '/9j/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/yQALCAABAAEBAREA/8wABgAQEAX/2gAIAQEAAD8A0s8g/9k=';

Uint8List? _jpegBytes;

Uint8List _baseJpeg() => _jpegBytes ??= base64.decode(_kJpegBase64);

/// 确定性伪随机字节（LCG）：补足正文长度用，同 seed 必同字节。
Uint8List synthesizeBlob(int length, {int seed = 1}) {
  final out = Uint8List(length);
  var state = 0x6D2B79F5 ^ seed;
  for (var i = 0; i < length; i++) {
    state = (state * 1103515245 + 12345) & 0x7FFFFFFF;
    out[i] = (state >> 16) & 0xFF;
  }
  return out;
}

/// 合成照片正文：真实 JPEG 头尾 + 可选确定性尾部填充。
///
/// 填充放在 EOI 之后，解码器会忽略；仅用于让 mock >.1MB 的正文
/// 走满 GetPartialObject 的多块重组路径（F-11 / A-02）。
Uint8List synthesizeJpeg(int width, int height,
    {int seed = 0, int minBytes = 0}) {
  final jpeg = _baseJpeg();
  if (minBytes <= jpeg.length) return Uint8List.fromList(jpeg);
  final out = Uint8List(minBytes)
    ..setRange(0, jpeg.length, jpeg)
    ..setRange(jpeg.length, minBytes, synthesizeBlob(minBytes - jpeg.length, seed: seed + 1000));
  return out;
}

/// 一个合成对象（句柄 → 元数据 + 三档载荷）。
final class MockObject {
  const MockObject({
    required this.handle,
    required this.storageId,
    required this.format,
    required this.filename,
    required this.body,
    required this.thumb,
    required this.largeThumb,
    required this.parent,
    required this.captureDate,
    this.thumbWidth = 0,
    this.thumbHeight = 0,
    this.imageWidth = 0,
    this.imageHeight = 0,
  });

  final int handle;
  final int storageId;
  final int format;
  final String filename;
  final Uint8List body;
  final Uint8List thumb;
  final Uint8List largeThumb;
  final int parent;
  final String captureDate;
  final int thumbWidth;
  final int thumbHeight;
  final int imageWidth;
  final int imageHeight;

  bool get isFolder => format == ObjectFormatCode.association;
}

/// 缺省人设：DCIM 文件夹 + 2 JPG（>1MiB，压出分块）+ 1 NEF + 1 MOV。
List<MockObject> defaultMockObjects() => [
      MockObject(
        handle: 0x00010000,
        storageId: 0x00010001,
        format: ObjectFormatCode.association,
        filename: 'DCIM',
        body: Uint8List(0),
        thumb: Uint8List(0),
        largeThumb: Uint8List(0),
        parent: 0,
        captureDate: '20261206T101530.00',
      ),
      MockObject(
        handle: 0x00010001,
        storageId: 0x00010001,
        format: ObjectFormatCode.exifJpeg,
        filename: 'DSC_0001.JPG',
        body: synthesizeJpeg(6000, 4000, seed: 1, minBytes: 1536 * 1024),
        thumb: synthesizeJpeg(160, 120, seed: 1),
        largeThumb: synthesizeJpeg(320, 240, seed: 1),
        parent: 0x00010000,
        captureDate: '20261206T101530.00',
        thumbWidth: 160,
        thumbHeight: 120,
        imageWidth: 6000,
        imageHeight: 4000,
      ),
      MockObject(
        handle: 0x00010002,
        storageId: 0x00010001,
        format: ObjectFormatCode.exifJpeg,
        filename: 'DSC_0002.JPG',
        body: synthesizeJpeg(6000, 4000, seed: 2, minBytes: 1200 * 1024),
        thumb: synthesizeJpeg(160, 120, seed: 2),
        largeThumb: synthesizeJpeg(320, 240, seed: 2),
        parent: 0x00010000,
        captureDate: '20261206T102101.00',
        thumbWidth: 160,
        thumbHeight: 120,
        imageWidth: 6000,
        imageHeight: 4000,
      ),
      MockObject(
        handle: 0x00010003,
        storageId: 0x00010001,
        format: ObjectFormatCode.undefined, // NEF 真机实测码
        filename: 'DSC_0003.NEF',
        body: synthesizeBlob(2 * 1024 * 1024, seed: 3),
        thumb: synthesizeJpeg(160, 120, seed: 3),
        largeThumb: synthesizeJpeg(320, 240, seed: 3),
        parent: 0x00010000,
        captureDate: '20261206T103012.00',
        thumbWidth: 160,
        thumbHeight: 120,
        imageWidth: 6048,
        imageHeight: 4024,
      ),
      MockObject(
        handle: 0x00010004,
        storageId: 0x00010001,
        format: ObjectFormatCode.mp4,
        filename: 'DSC_0004.MOV',
        body: synthesizeBlob(256 * 1024, seed: 4),
        thumb: synthesizeJpeg(160, 120, seed: 4),
        largeThumb: synthesizeJpeg(320, 240, seed: 4),
        parent: 0x00010000,
        captureDate: '20261206T110244.00',
        thumbWidth: 160,
        thumbHeight: 120,
        imageWidth: 3840,
        imageHeight: 2160,
      ),
    ];

/// 从真实目录装载对象（CLI `--objects-dir`）：文件名/大小/字节如实。
List<MockObject> loadObjectsFromDirectory(String dirPath) {
  final dir = Directory(dirPath);
  if (!dir.existsSync()) {
    throw ArgumentError('对象目录不存在: $dirPath');
  }
  final files = dir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  if (files.isEmpty) {
    throw ArgumentError('对象目录为空: $dirPath');
  }
  final objects = <MockObject>[
    MockObject(
      handle: 0x00010000,
      storageId: 0x00010001,
      format: ObjectFormatCode.association,
      filename: 'DCIM',
      body: Uint8List(0),
      thumb: Uint8List(0),
      largeThumb: Uint8List(0),
      parent: 0,
      captureDate: '20261206T101530.00',
    ),
  ];
  var handle = 0x00010001;
  for (final file in files) {
    final name = file.uri.pathSegments.last;
    final ext = name.contains('.')
        ? name.substring(name.lastIndexOf('.') + 1).toLowerCase()
        : '';
    final body = file.readAsBytesSync();
    final isJpeg = ext == 'jpg' || ext == 'jpeg';
    final thumb = isJpeg ? body : synthesizeJpeg(160, 120, seed: handle);
    objects.add(MockObject(
      handle: handle,
      storageId: 0x00010001,
      format: switch (ext) {
        'jpg' || 'jpeg' => ObjectFormatCode.exifJpeg,
        'nef' || 'nrw' => ObjectFormatCode.undefined,
        'mov' => ObjectFormatCode.quickTime,
        'mp4' => ObjectFormatCode.mp4,
        _ => ObjectFormatCode.undefined,
      },
      filename: name,
      body: body,
      thumb: thumb,
      largeThumb: isJpeg ? body : thumb,
      parent: 0x00010000,
      captureDate: '20261206T101530.00',
      thumbWidth: isJpeg ? 0 : 160,
      thumbHeight: isJpeg ? 0 : 120,
    ));
    handle++;
  }
  return objects;
}
