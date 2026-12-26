// Compile this standalone test next to media/togata_core.dll to exercise
// PortableCodec's real worker isolate and FFI without starting the player.
import 'dart:io';

import 'package:togata/portable/codec.dart';

Future<void> main() async {
  const pass = ' 迁移测试专用口令 🔐 ';
  const message = '{"kind":"fixture","data":"迁移示例"}';
  final envelope = await PortableCodec.seal(message, pass);
  final large = '本地合成数据' * 65536;
  final sealed = await PortableCodec.seal(large, pass);
  if (await PortableCodec.open(sealed, pass) != large) {
    throw StateError('Large portable round trip failed');
  }
  if (envelope.contains(message) ||
      envelope.contains(pass) ||
      await PortableCodec.open(envelope, pass) != message ||
      await PortableCodec.seal(message, pass) == envelope) {
    throw StateError('Portable round trip failed');
  }
  for (final (data, key) in [
    (envelope, pass.trim()),
    (message, pass),
    ('${envelope.substring(0, 20)}${envelope[20] == "A" ? "B" : "A"}${envelope.substring(21)}', pass),
  ]) {
    try {
      await PortableCodec.open(data, key);
    } on FormatException catch (error) {
      if ([data, key, message].any(error.toString().contains)) throw StateError('Unexpected error detail');
      continue;
    }
    throw StateError('Unexpected unauthenticated import');
  }
  stdout.writeln('Portable FFI round trip and rejection checks passed.');
}
