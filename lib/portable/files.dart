import 'package:flutter/services.dart';

import 'codec.dart';

/// No automatic clipboard reads. The caller must initiate a file operation.
final class PortableFiles {
  const PortableFiles({required this.desktop});

  final bool desktop;
  static const _channel = MethodChannel('app.togata/mobile');
  static const _invalid = FormatException('请选择有效的加密迁移文件或复制完整密文。');

  Future<String?> read() async {
    final String? data;
    try {
      data = desktop
          ? (await Clipboard.getData(Clipboard.kTextPlain))?.text
          : await _channel.invokeMethod<String>('readPortable');
    } catch (_) {
      throw const FormatException('无法读取迁移内容，请重试。');
    }
    if (data == null && !desktop) return null;
    if (data == null || data.length > 512 * 1024) throw _invalid;
    final envelope = data.trim();
    if (!PortableCodec.isEnvelope(envelope)) throw _invalid;
    return envelope;
  }

  Future<bool> write(String envelope) async {
    if (envelope.length > 512 * 1024 || !PortableCodec.isEnvelope(envelope)) throw _invalid;
    try {
      if (desktop) {
        await Clipboard.setData(ClipboardData(text: envelope));
        return true;
      }
      return await _channel.invokeMethod<bool>('writePortable', {
            'name': 'Togata-API.txt',
            'data': envelope,
          }) ==
          true;
    } catch (_) {
      throw const FormatException('无法保存密文，请检查权限或重试。');
    }
  }
}
