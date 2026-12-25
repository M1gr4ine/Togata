import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../ui/theme.dart';
import 'app.dart';
import 'library.dart';

Future<void> startMobile() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const _Start());
}

class _Start extends StatefulWidget {
  const _Start();
  @override
  State<_Start> createState() => _StartState();
}

class _StartState extends State<_Start> {
  late final Future<MobileLibrary> library = _open();
  Future<MobileLibrary> _open() async {
    const channel = MethodChannel('app.togata/mobile');
    final paths = await channel.invokeMapMethod<String, dynamic>('paths');
    if (paths == null || paths['content'] is! String || paths['profile'] is! String || paths['btCache'] is! String) {
      throw const FormatException('无法取得手机片库、资料或缓存目录。');
    }
    final library = await MobileLibrary.open(
      paths['content'] as String,
      paths['profile'] as String,
      btCache: paths['btCache'] as String,
      channel: channel,
    );
    channel.setMethodCallHandler((call) async {
      if (call.method != 'networkAvailable') throw MissingPluginException();
      library.resetNetwork();
    });
    return library;
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<MobileLibrary>(
    future: library,
    builder: (context, result) {
      if (result.hasData) return MobileApp(library: result.requireData);
      return MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Center(
            child: result.hasError
                ? Padding(padding: const EdgeInsets.all(24), child: SelectableText('无法打开片库\n${result.error}'))
                : const CircularProgressIndicator(),
          ),
        ),
      );
    },
  );
}
