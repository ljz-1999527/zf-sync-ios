/// 最小 JPEG 头解析：只为诊断「相机返回的缩略图到底多大」。
///
/// 不做解码、不依赖第三方包，只沿标记段走到 SOF 读宽高。
/// 相机可能返回「头 + JPEG」的怪形态，所以先在前 512B 内找 SOI。
library;

import 'dart:typed_data';

/// 解析结果。[soiOffset] 是 SOI 相对载荷起点的偏移，
/// 大于 0 说明相机塞了前缀头（真机上见过）。
final class JpegProbeResult {
  const JpegProbeResult({
    required this.width,
    required this.height,
    required this.soiOffset,
    required this.progressive,
  });

  final int width;
  final int height;
  final int soiOffset;
  final bool progressive;

  String get dimensionText => '$width×$height';

  @override
  String toString() => '$dimensionText${progressive ? ' 渐进式' : ''}';
}

/// 在 [bytes] 里找 SOI 并解析 SOF 宽高；不是 JPEG 或头不完整时返回 null。
JpegProbeResult? probeJpeg(Uint8List bytes) {
  final soi = _findSoi(bytes);
  if (soi < 0) return null;

  var i = soi + 2;
  while (i + 1 < bytes.length) {
    if (bytes[i] != 0xFF) return null;
    // 允许 0xFF 填充字节。
    var marker = bytes[i + 1];
    while (marker == 0xFF && i + 2 < bytes.length) {
      i++;
      marker = bytes[i + 1];
    }
    i += 2;

    // 无参数标记。
    if (marker == 0xD8 || marker == 0x01) continue;
    if (marker == 0xD9) return null; // EOI 之前没遇到 SOF
    if (i + 1 >= bytes.length) return null;

    final length = (bytes[i] << 8) | bytes[i + 1];
    if (length < 2) return null;

    if (_isSof(marker)) {
      // SOF 段：长度(2) 精度(1) 高(2) 宽(2)
      if (i + 6 >= bytes.length) return null;
      final height = (bytes[i + 3] << 8) | bytes[i + 4];
      final width = (bytes[i + 5] << 8) | bytes[i + 6];
      if (width <= 0 || height <= 0) return null;
      return JpegProbeResult(
        width: width,
        height: height,
        soiOffset: soi,
        progressive: _isProgressive(marker),
      );
    }

    // 跳过 SOS 之后的熵编码数据：没有 SOF 就不必再走。
    if (marker == 0xDA) return null;

    i += length;
  }
  return null;
}

int _findSoi(Uint8List bytes) {
  final limit = bytes.length < 512 ? bytes.length - 1 : 512;
  for (var i = 0; i + 1 < limit; i++) {
    if (bytes[i] == 0xFF && bytes[i + 1] == 0xD8) return i;
  }
  return -1;
}

/// SOF 家族：C0-C3 / C5-C7 / C9-CB / CD-CF，排除 C4(DHT)、C8(JPG)、CC(DAC)。
bool _isSof(int marker) {
  if (marker < 0xC0 || marker > 0xCF) return false;
  return marker != 0xC4 && marker != 0xC8 && marker != 0xCC;
}

bool _isProgressive(int marker) =>
    marker == 0xC2 || marker == 0xC6 || marker == 0xCA || marker == 0xCE;
