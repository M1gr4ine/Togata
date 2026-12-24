import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:togata_next/player/engine.dart';

const _limit = Duration(seconds: 12);

Future<void> main(List<String> args) async {
  if (args.length < 2 || args.length > 3 || args.length == 3 && args[2] != '--budget') {
    throw ArgumentError('cache_dump_check <libmpv.dll> <local silent fixture> [--budget]');
  }
  final engine = await Engine.create(File(args.first).absolute.path, 0);
  try {
    await engine.set('cache', 'yes');
    await engine.set('cache-secs', 20);
    final started = engine.events.firstWhere((e) => e.name == 'started').timeout(_limit);
    await engine.load(File(args[1]).absolute.path, generation: 1, muted: true);
    final loaded = await started;
    if (loaded.state.selected('audio') == null) throw StateError('离线样例没有音轨。');
    final ready = engine.events
        .firstWhere((e) => e.state.buffer >= 7 && e.state.position >= 1)
        .timeout(_limit);
    await ready;
    await engine.set('pause', true);

    final position = await engine.call('get', 'time-pos') as double;
    final start = position + .1;
    final size = await engine.cacheSpan(start, 6);
    if (size.anchor > start + .25 ||
        size.seconds < .2 ||
        size.seconds > 6 ||
        args.length == 3 && size.seconds >= 5.8) {
      throw StateError('缓存窗口无效：$size');
    }
    final draining = await _Pipe.open(hold: false);
    try {
      await engine.dumpAudio(start, start + size.seconds, draining.path).timeout(_limit);
      await draining.expect('connected');
      final bytes = int.parse((await draining.read()).substring('bytes='.length));
      if (bytes <= 4096 || bytes > (32 << 20)) throw StateError('缓存导出大小异常：$bytes');
      stdout.writeln('PASS actual cache export, $bytes bytes, span ${size.seconds}s');
    } finally {
      await draining.close();
    }

    final blocked = await _Pipe.open(hold: true);
    try {
      final dumping = engine.dumpAudio(start, start + size.seconds, blocked.path);
      final result = dumping.then<String?>((_) => null, onError: (Object e) => e.toString());
      await blocked.expect('connected');
      // Two regular polling intervals elapse with a full pipe. They must not
      // strand the isolate in a synchronous libmpv property call.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final pending = await engine
          .cacheSpan(start, 6)
          .then<String?>((_) => null, onError: (Object e) => e.toString())
          .timeout(const Duration(seconds: 2));
      if (pending == null || !pending.contains('还未结束')) throw StateError('阻塞时不应开始第二笔读取。');
      await engine.cancelDump().timeout(const Duration(seconds: 2));
      final error = await result.timeout(const Duration(seconds: 2));
      if (error == null || !error.contains('导出已取消')) throw StateError('未按预期取消缓存导出：$error');
      await engine.cancelDump();
    } finally {
      await blocked.close();
    }

    final seeked = engine.events.firstWhere((e) => e.name == 'seeked').timeout(_limit);
    await engine.seek(3.0);
    if (((await seeked).state.position - 3).abs() > .075) throw StateError('取消缓存导出后无法定位。');
    stdout.writeln('PASS main playback loop responsive during blocked dump, native abort, and seek resumes');
  } finally {
    await engine.dispose();
  }
}

class _Pipe {
  _Pipe(this.process, this.name, this.stderr, this.lines);
  final Process process;
  final String name;
  final Future<String> stderr;
  final StreamIterator<String> lines;
  String get path =>
      r'\\.\pipe'
      '\\$name';

  static Future<_Pipe> open({required bool hold}) async {
    final random = Random.secure();
    final tag = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final name = 'togata-cache-test-$tag.mkv';
    final consume = hold
        ? r'[Console]::ReadLine() | Out-Null'
        : r'''
$buffer = New-Object byte[] 16384
$total = 0
while (($count = $pipe.Read($buffer, 0, $buffer.Length)) -gt 0) { $total += $count }
[Console]::WriteLine("bytes=$total")
''';
    final script =
        r"$ErrorActionPreference = 'Stop'"
        '\n'
        r'[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)'
        '\n'
        "\$pipe = [IO.Pipes.NamedPipeServerStream]::new('$name', 'In', 1, 'Byte', 'Asynchronous', 4096, 4096)\n"
        r'''try {
 [Console]::WriteLine('ready')
 $pipe.WaitForConnection()
 [Console]::WriteLine('connected')
'''
        '\n$consume\n'
        r'} finally { $pipe.Dispose() }';
    final encoded = base64Encode([
      for (final code in script.codeUnits) ...[code & 255, code >> 8],
    ]);
    final process = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-EncodedCommand',
      encoded,
    ]);
    final pipe = _Pipe(
      process,
      name,
      process.stderr.transform(const Utf8Decoder(allowMalformed: true)).join(),
      StreamIterator(process.stdout.transform(utf8.decoder).transform(const LineSplitter())),
    );
    try {
      await pipe.expect('ready');
      return pipe;
    } catch (_) {
      await pipe.close();
      rethrow;
    }
  }

  Future<String> read() async {
    if (!await lines.moveNext().timeout(_limit)) throw StateError('测试管道返回：${await stderr}');
    return lines.current;
  }

  Future<void> expect(String expected) async {
    final line = await read();
    if (line != expected) throw StateError('测试管道预期 $expected，实际 $line');
  }

  Future<void> close() async {
    await process.stdin.close();
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill();
      await process.exitCode;
    }
    await lines.cancel();
  }
}
