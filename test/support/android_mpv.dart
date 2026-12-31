import 'package:flutter_test/flutter_test.dart';
import 'package:togata/player/engine.dart';

/// Use the Android queue settings with libmpv's simulated output. Both
/// playback fixtures have 48 kHz audio. A phone may grant a larger buffer.
Future<Engine> headlessAndroidEngine(String library, Map<String, String> options, {double? deviceBuffer}) {
  expect(options['ao'], 'aaudio,audiotrack,opensles');
  expect(options['aaudio-performance-mode'], 'low-latency');
  final frames = int.parse(options['aaudio-buffer-capacity']!);
  final headless = Map.of(options);
  for (final key in [
    'wid',
    'gpu-api',
    'gpu-context',
    'opengl-es',
    'android-surface-size',
    'aaudio-performance-mode',
    'aaudio-buffer-capacity',
  ]) {
    headless.remove(key);
  }
  headless.addAll({
    'vo': 'null',
    'ao': 'null',
    'hwdec': 'no',
    'ao-null-buffer': '${deviceBuffer ?? frames / 48000}',
  });
  return Engine.create(library, 0, mobileOptions: headless);
}
