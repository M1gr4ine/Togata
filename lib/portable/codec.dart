import 'dart:convert';
import 'dart:isolate';

import '../transport.dart' show PortableBridge;

/// Only the authenticated envelope crosses the file / clipboard boundary.
/// Keep the KDF off the UI isolate. Never surface native exception details.
abstract final class PortableCodec {
  static const _prefix = 'togata1.';
  static const _limit = 16 * 1024 * 1024;
  // V1 uses 16 bytes of salt, 12 bytes of nonce and 16 bytes of tag.
  static const _overhead = 44;
  static final _nonBase64Url = RegExp(r'[^A-Za-z0-9_-]');
  static const _failure = FormatException('无法解密，请核对迁移文件和口令。');

  static bool validPassphrase(String value) =>
      value.length <= 1024 &&
      value.trim().runes.length >= 8 &&
      !RegExp(r'[\x00-\x1f\x7f-\x9f\uD800-\uDFFF]', unicode: true).hasMatch(value) &&
      utf8.encode(value).length <= 1024;

  static bool isEnvelope(String value) =>
      value.length >= _prefix.length + 60 &&
      value.length <= _prefix.length + ((_limit + _overhead) * 4 + 2) ~/ 3 &&
      (value.length - _prefix.length) % 4 != 1 &&
      value.startsWith(_prefix) &&
      value.indexOf(_nonBase64Url, _prefix.length) == -1;

  static Future<String> seal(String data, String passphrase) async {
    if (!validPassphrase(passphrase)) throw const FormatException('请设置至少 8 个字符的迁移口令。');
    if (data.isEmpty || data.length > _limit) throw const FormatException('迁移内容为空或过大。');
    try {
      final result = await Isolate.run(
        () => PortableBridge.call('portableSeal', {'data': data, 'passphrase': passphrase}),
      );
      if (isEnvelope(result)) return result;
    } catch (_) {
      // No plaintext fallback.
    }
    throw const FormatException('无法加密迁移内容，请检查数据大小和本机组件。');
  }

  static Future<String> open(String envelope, String passphrase) async {
    if (!validPassphrase(passphrase) || !isEnvelope(envelope)) throw _failure;
    try {
      return await Isolate.run(
        () => PortableBridge.call('portableOpen', {'envelope': envelope, 'passphrase': passphrase}),
      );
    } catch (_) {
      throw _failure;
    }
  }
}
