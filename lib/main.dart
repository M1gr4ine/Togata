import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart' show kBackMouseButton;
import 'package:path/path.dart' as p;

import 'catalog/catalog.dart';
import 'desk.dart';
import 'desktop.dart';
import 'environment.dart';
import 'profile.dart';
import 'ui/startup_update.dart';
import 'ui/studio.dart';
import 'ui/theme.dart';

// The runner can handle an explicit --profile before starting Flutter. Only
// Paths.fromArgs knows which directory a portable or linked install uses.
Future<Profile?> openDesktopProfile(
  Paths paths,
  Desktop desktop,
  List<String> remaining, {
  required bool upgrading,
}) async {
  if (paths.macOS || remaining.contains('--background-check')) {
    return Profile.open(paths, upgrading: upgrading);
  }
  try {
    return await Profile.open(
      paths,
      upgrading: upgrading,
      onLockChanged: (held) => desktop.setProfileWindow(held ? paths.profile : null),
    );
  } on ProfileInUse {
    // Don't swallow a file, URL or update launch. Concurrent starts may
    // contend for the lock just before the owner registers its window.
    if (upgrading || remaining.isNotEmpty) rethrow;
    for (var attempt = 0; attempt < 20; attempt++) {
      if (desktop.activateProfileWindow(paths.profile)) return null;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    rethrow;
  }
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final key = GlobalKey<StudioState>();
  late final Desktop desktop;
  desktop = Desktop(
    (file) => key.currentState?.open(file),
    (files) => key.currentState?.addFiles(files),
    ({required quit}) {
      final studio = key.currentState;
      if (studio == null) {
        desktop.close();
      } else {
        unawaited(quit ? studio.quit() : studio.requestClose());
      }
    },
    () => key.currentState?.windowChanged(),
  );

  try {
    final paths = Paths.fromArgs(args, macOSHome: Platform.isMacOS ? Platform.environment['HOME']! : null);
    final values = [...args];
    final profileIndex = values.indexOf('--profile');
    if (profileIndex != -1) values.removeRange(profileIndex, profileIndex + 2);
    final upgrade = paths.macOS ? -1 : values.indexOf('--updated-from');
    final previousName = upgrade < 0 ? null : values[upgrade + 1];
    if (upgrade != -1) values.removeRange(upgrade, upgrade + 2);
    final profile = await openDesktopProfile(paths, desktop, values, upgrading: previousName != null);
    if (profile == null) {
      desktop.close();
      return;
    }
    paths.log('dart main');
    if (paths.diagnostics) {
      FlutterError.onError = (details) {
        paths.log(
          'UI error ${details.exceptionAsString().split('\n').first} ${details.stack?.toString().split('\n').take(4).join(' ')}',
        );
        FlutterError.presentError(details);
      };
    }
    PlatformDispatcher.instance.onError = (error, stack) {
      paths.log('uncaught ${error.runtimeType} ${stack.toString().split('\n').take(5).join(' ')}');
      key.currentState?.report(error);
      return true;
    };
    final desk = FilmDesk(paths, profile);
    desktop.onNetworkChanged = desk.networkChanged;
    final initial = values
        .where((value) => !value.startsWith('--'))
        .map((value) => p.isAbsolute(value) || value.contains(':') ? value : p.absolute(value))
        .toList();
    final direct = initial.length == 1 && isMoviePath(initial.single) ? importMovie(initial.single) : null;
    if (direct == null) {
      await desk.load();
      unawaited(desk.sourceUpdates.onStartup());
    }
    final appearance = ValueNotifier(desk.profile.light);
    final studio = Studio(
      key: key,
      desk: desk,
      desktop: desktop,
      appearance: appearance,
      initial: initial,
      direct: direct,
      previousName: previousName,
      startupUpdate: StartupUpdate(),
    );
    runApp(
      ValueListenableBuilder<bool>(
        valueListenable: appearance,
        builder: (context, light, child) => MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'Togata · 电影刊物',
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: magazineTheme(light),
          themeAnimationDuration: const Duration(milliseconds: 160),
          builder: (context, child) => Listener(
            onPointerDown: (event) {
              if (event.buttons == kBackMouseButton) key.currentState?.navigateBack();
            },
            child: VideoOverlayHost(report: desktop.coverVideo, child: desktopControls(context, child!)),
          ),
          home: child,
        ),
        child: studio,
      ),
    );
  } catch (error) {
    runApp(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: magazineTheme(false),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 540,
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('无法打开 Togata', style: headline(30)),
                    Hint(
                      Platform.isMacOS
                          ? '请检查应用包是否完整，以及当前账户能否读写资料目录。'
                          : '请把完整程序解压到可写目录。用过更新或自定义目录，请检查 userdata.path 指向的资料是否还在。',
                    ),
                    SelectableText(errorText(error)),
                    const SizedBox(height: 24),
                    FilledButton(onPressed: desktop.close, child: const Text('关闭')),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
