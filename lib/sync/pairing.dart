import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../desktop.dart';
import '../environment.dart';
import '../portable/codec.dart';
import '../profile.dart' show atomicWrite;
import 'transport.dart';

final class CloudPair {
  CloudPair._(this.origin, this._compact);

  factory CloudPair.create(String origin) {
    final service = validateOrigin(origin);
    try {
      final random = Random.secure();
      final seed = List.generate(_seedLength, (_) => _alphabet[random.nextInt(_alphabet.length)]).join();
      return CloudPair._(service, seed + _checkDigits(service, seed));
    } on UnsupportedError {
      throw const SyncFailure('此设备无法生成安全的 Cloudflare 配对码。');
    }
  }

  factory CloudPair.manual(String origin, String code) {
    final service = validateOrigin(origin);
    final compact = code.replaceAll(_separators, '');
    if (!_codePattern.hasMatch(compact)) throw _invalidCode;
    final canonical = compact.toUpperCase();
    if (canonical.substring(_seedLength) != _checkDigits(service, canonical.substring(0, _seedLength))) {
      throw _invalidCode;
    }
    return CloudPair._(service, canonical);
  }

  factory CloudPair.scan(String qr) {
    final fields = qr.trim().split(':');
    if (fields.length != 4 || fields[0] != 'togata-sync' || fields[1] != '1' || fields[2].contains('/')) {
      throw const SyncFailure('请扫描 Togata 的 Cloudflare 同步二维码。');
    }
    return CloudPair.manual('https://${fields[2]}', fields[3]);
  }

  static const _label = r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?';
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  static const _seedLength = 26;
  static const _invalidCode = SyncFailure('Cloudflare 配对码无效，请核对服务地址和 6 组字符。');
  static final _originPattern = RegExp(
    '^https://($_label\\.$_label\\.workers\\.dev)/?\$',
    caseSensitive: false,
  );
  static final _separators = RegExp(r'[ -]');
  static final _codePattern = RegExp('^[$_alphabet]{30}\$', caseSensitive: false);

  static String validateOrigin(String input) {
    final match = _originPattern.firstMatch(input.trim());
    if (match == null) throw const SyncFailure('请输入有效的 HTTPS workers.dev 服务地址。');
    return 'https://${match[1]!.toLowerCase()}';
  }

  final String origin;
  final String _compact;

  String get code => [for (var i = 0; i < _compact.length; i += 5) _compact.substring(i, i + 5)].join('-');
  String get qr => 'togata-sync:1:${origin.substring('https://'.length)}:$code';

  late final SyncTarget target = _target();
  late final String passphrase = _derive('togata-sync/v1/encryption');

  SyncTarget _target() {
    final password = _derive('togata-sync/v1/auth\n$origin');
    final user = sha256.convert(utf8.encode(password)).toString().substring(0, 32);
    return SyncTarget('$origin/v1/sync.dat', user: user, password: password);
  }

  String _derive(String label) {
    final key = utf8.encode(_compact.substring(0, _seedLength));
    final result = Hmac(sha256, key).convert(utf8.encode(label));
    return base64UrlEncode(result.bytes).replaceAll('=', '');
  }

  static String _checkDigits(String origin, String seed) {
    final digest = sha256.convert(utf8.encode('$origin\n$seed')).bytes;
    final prefix = (digest[0] << 12) | (digest[1] << 4) | (digest[2] >> 4);
    return [
      for (final shift in [15, 10, 5, 0]) _alphabet[(prefix >> shift) & 31],
    ].join();
  }
}

/// Only the displayed QR carries a one-time invitation. The saved pairing
/// and the code used for manual entry keep their original identity.
final class CloudInvite {
  CloudInvite._(this.space, this.id, this.canJoin);

  factory CloudInvite.create(CloudPair space, {bool canJoin = false}) {
    final random = Random.secure();
    final id = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    return CloudInvite._(space, id, canJoin);
  }

  static const prefix = 'togata-sync:2:';
  factory CloudInvite.scan(String text) {
    final parts = text.trim().split(':');
    final canJoin = parts.length == 6 && parts.last == 'add';
    if ((parts.length != 5 && !canJoin) ||
        !text.startsWith(prefix) ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(parts[4])) {
      throw const SyncFailure('同步二维码无效，请在电脑上刷新后重新扫描。');
    }
    return CloudInvite._(CloudPair.scan('togata-sync:1:${parts[2]}:${parts[3]}'), parts[4], canJoin);
  }

  final CloudPair space;
  final String id;
  final bool canJoin;
  String get qr => '$prefix${space.target.endpoint.host}:${space.code}:$id${canJoin ? ':add' : ''}';
  late final _signal = HttpsSyncFile(space.target);
  Future<void> send(PairStep step) async {
    await _signal.pair(id, step);
  }

  void close() => _signal.cancel();

  // Transfer the existing configuration only to this particular invitation.
  // The Worker sees neither the displayed code nor the original space key.
  String get _transferKey => '${space.passphrase}/add/$id';

  Future<void> addComputer(CloudPair original) async {
    final String envelope;
    try {
      envelope = await PortableCodec.seal(original.qr, _transferKey);
    } on FormatException {
      throw const SyncFailure('无法加密配对配置，未添加电脑。');
    }
    await _signal.pair(id, PairStep.join, invitation: envelope);
  }

  Future<CloudPair?> waitForPhone() async {
    final envelope = await _signal.pair(id, PairStep.wait);
    if (envelope == null) return null;
    if (!canJoin) throw const SyncFailure('此电脑已经配对，无法直接加入其他空间。');
    final CloudPair original;
    try {
      original = CloudPair.scan(await PortableCodec.open(envelope, _transferKey));
    } on FormatException {
      throw const SyncFailure('无法解密手机发来的配对配置，请刷新二维码。');
    }
    if (original.origin != space.origin) throw const SyncFailure('配对配置的服务地址与本机不同。');
    return original;
  }
}

/// Keeps the pairing on this device using the same native protection as translation credentials.
final class CloudPairStore {
  CloudPairStore(this._paths, {Desktop? desktop}) : _desktop = desktop;

  static const _secrets = MethodChannel('app.togata.next/secrets');
  static const _unreadable = SyncFailure('无法读取本机 Cloudflare 配对配置，请检查资料目录和本机密钥。');
  final Paths _paths;
  final Desktop? _desktop;
  late final _file = File(
    Platform.isIOS
        ? p.join(_paths.profile, 'device', 'cloud-pair.dat')
        : p.join(_paths.profile, 'cloud-pair.dat'),
  );

  Future<({CloudPair pair, bool? automatic})?> read() async {
    try {
      final kind = await FileSystemEntity.type(_file.path, followLinks: false);
      if (kind == FileSystemEntityType.notFound) return null;
      if (kind != FileSystemEntityType.file || await _file.length() > 1024 * 1024) throw _unreadable;
      final plain = await _protect(await _file.readAsBytes(), decrypt: true);
      try {
        final data = jsonDecode(utf8.decode(plain));
        if (data case {'qr': String qr, 'automatic': bool? enabled}) {
          return (pair: CloudPair.scan(qr), automatic: enabled);
        }
        throw _unreadable;
      } finally {
        try {
          plain.fillRange(0, plain.length, 0);
        } on UnsupportedError {
          // The mobile engine can provide its own read-only message buffer.
        }
      }
    } catch (_) {
      throw _unreadable;
    }
  }

  // A newly generated QR has no sync preference until the first connection.
  Future<void> save(CloudPair pair, {bool? automatic}) async {
    final plain = utf8.encode(jsonEncode({'qr': pair.qr, 'automatic': automatic}));
    try {
      final encrypted = await _protect(plain, decrypt: false);
      await atomicWrite(_file.path, encrypted);
    } catch (_) {
      throw const SyncFailure('无法加密保存本机 Cloudflare 配对配置。');
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  Future<void> forget() async {
    try {
      if (await FileSystemEntity.type(_file.path, followLinks: false) != FileSystemEntityType.notFound) {
        await _file.delete();
      }
    } on FileSystemException {
      throw const SyncFailure('无法删除本机 Cloudflare 配对配置，请检查资料目录。');
    }
  }

  Future<Uint8List> _protect(Uint8List bytes, {required bool decrypt}) async {
    final desktop = _desktop;
    if (desktop != null) return desktop.protect(bytes, decrypt: decrypt);
    final output = await _secrets.invokeMethod<Uint8List>(decrypt ? 'decrypt' : 'encrypt', bytes);
    if (output == null || output.isEmpty) throw StateError('本机密钥接口未返回数据。');
    return output;
  }
}
