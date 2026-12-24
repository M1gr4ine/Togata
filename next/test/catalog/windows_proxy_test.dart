import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:togata_next/catalog/windows_proxy.dart';

void main() {
  final image = Uri.parse('https://example.org/image');
  final other = Uri.parse('https://example.org/other');

  test('environment wins before loading Windows settings', () async {
    var reads = 0;
    final proxy = WindowsProxy(
      environment: (_) => 'PROXY localhost:7890',
      load: () async {
        reads++;
        return null;
      },
    );
    expect(await proxy.resolve(image), 'PROXY localhost:7890');
    expect(reads, 0);
  });

  test('coalesces configuration reads, expires and clears snapshot', () async {
    var reads = 0;
    var now = DateTime(2026);
    final gate = Completer<WindowsProxySettings?>();
    final proxy = WindowsProxy(
      environment: (_) => null,
      clock: () => now,
      load: () {
        reads++;
        return reads == 1 ? gate.future : Future.value(const WindowsProxySettings(server: 'second:81'));
      },
    );
    final first = proxy.resolve(image);
    final concurrent = proxy.resolve(other);
    expect(reads, 1);
    gate.complete(const WindowsProxySettings(server: 'first:80'));
    expect(await Future.wait([first, concurrent]), ['PROXY first:80', 'PROXY first:80']);
    expect(await proxy.resolve(image), 'PROXY first:80');
    now = now.add(const Duration(seconds: 5));
    expect(await proxy.resolve(image), 'PROXY second:81');
    proxy.clear();
    expect(await proxy.resolve(image), 'PROXY second:81');
    expect(reads, 3);
  });

  test('clear prevents a stale in-flight read replacing the new snapshot', () async {
    final gate = Completer<WindowsProxySettings?>();
    var reads = 0;
    final proxy = WindowsProxy(
      environment: (_) => null,
      load: () {
        reads++;
        return reads == 1 ? gate.future : Future.value(const WindowsProxySettings(server: 'new:81'));
      },
    );
    final old = proxy.resolve(image);
    proxy.clear();
    expect(await proxy.resolve(image), 'PROXY new:81');
    gate.complete(const WindowsProxySettings(server: 'old:80'));
    expect(await old, 'PROXY old:80');
    expect(await proxy.resolve(image), 'PROXY new:81');
    expect(reads, 2);
  });

  test('batches PAC evaluations but resolves each URL separately', () async {
    var calls = 0;
    final seen = <Uri>[];
    final proxy = WindowsProxy(
      environment: (_) => null,
      load: () async => const WindowsProxySettings(configuration: 'https://example.org/proxy.pac'),
      automatic: (settings, urls) async {
        calls++;
        seen.addAll(urls);
        return [for (final uri in urls) uri == image ? 'DIRECT' : 'PROXY proxy:80'];
      },
    );
    expect(await Future.wait([proxy.resolve(image), proxy.resolve(other)]), ['DIRECT', 'PROXY proxy:80']);
    expect(seen, [image, other]);
    expect(calls, 1);
    expect(await proxy.resolve(image), 'DIRECT');
    expect(calls, 2);
  });

  test('explicit PAC failure falls back to manual or reports error', () async {
    WindowsProxy make(WindowsProxySettings settings) => WindowsProxy(
      environment: (_) => null,
      load: () async => settings,
      automatic: (_, urls) async => List.filled(urls.length, null),
    );
    final manual = make(
      const WindowsProxySettings(configuration: 'https://example.org/pac', server: 'proxy:80'),
    );
    expect(await manual.resolve(image), 'PROXY proxy:80');
    final failing = make(const WindowsProxySettings(configuration: 'https://example.org/pac'));
    await expectLater(failing.resolve(image), throwsA(isA<HttpException>()));
  });

  test('manual rules respect bypass and scheme', () async {
    final proxy = WindowsProxy(
      environment: (_) => null,
      load: () async =>
          const WindowsProxySettings(server: 'http=one:81;https=two:82', bypass: '*.example.org'),
    );
    expect(await proxy.resolve(Uri.parse('https://a.example.org/x')), 'DIRECT');
    expect(await proxy.resolve(image), 'PROXY two:82');
    expect(await proxy.resolve(Uri.parse('http://example.org/x')), 'PROXY one:81');
  });
}
