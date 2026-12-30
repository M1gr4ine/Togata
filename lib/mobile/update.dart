import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../ui/settings_ui.dart';
import '../ui/theme.dart';
import '../update.dart';
import 'library.dart';

Future<PackageUpdate> createMobileUpdate(MobileLibrary library, {UpdateRequest? request}) async {
  final info = await library.channel.invokeMapMethod<String, String>('updateInfo');
  if (defaultTargetPlatform == TargetPlatform.iOS) {
    if (info case {'version': final String current}) {
      return AppleUpdate('Togata-iOS.ipa', currentVersion: current, request: request);
    }
    throw const FormatException('无法读取当前版本。');
  }
  if (info case {'version': final String current, 'apk': final String path}) {
    return AndroidUpdate(File(path), currentVersion: current, request: request);
  }
  throw const FormatException('无法读取当前版本和更新目录。');
}

class MobileUpdateDialog extends StatefulWidget {
  const MobileUpdateDialog(this.library, {this.request, this.checked, super.key});
  final MobileLibrary library;
  final UpdateRequest? request;
  final PackageUpdate? checked;

  @override
  State<MobileUpdateDialog> createState() => _MobileUpdateDialogState();
}

enum _Step { check, latest, releasePage, download, install, permission, blocked }

class _MobileUpdateDialogState extends State<MobileUpdateDialog> {
  MethodChannel get channel => widget.library.channel;
  PackageUpdate? update;
  String? version;
  String? failure;
  _Step step = _Step.check;
  bool busy = false, savingChannel = false;
  int received = 0;

  @override
  void initState() {
    super.initState();
    if (widget.checked case final checked?) {
      update = checked;
      version = checked.version;
      step = checked is AppleUpdate ? _Step.releasePage : _Step.download;
    }
    _run();
  }

  @override
  void dispose() {
    update?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    final updater = await createMobileUpdate(widget.library, request: widget.request);
    if (!mounted) return;
    setState(() => update = updater);
    version = await updater.check(includeBeta: widget.library.profile.betaUpdates);
    if (!mounted) return;
    if (version == null) {
      step = _Step.latest;
    } else if (updater is AppleUpdate) {
      step = _Step.releasePage;
    } else {
      step = await (updater as AndroidUpdate).verifiedCache() ? _Step.install : _Step.download;
    }
  }

  Future<void> _install() async {
    if (step == _Step.permission) {
      final allowed = await channel.invokeMethod<bool>('openInstallSettings');
      if (allowed != true) {
        failure = '还没有允许安装。安装包已保留，可以稍后再试。';
        return;
      }
      if (!mounted) return;
      setState(() => step = _Step.install);
    }
    await widget.library.profile.settle();
    if (!mounted) return;
    await channel.invokeMethod<void>('installUpdate', version);
    if (mounted) Navigator.pop(context);
  }

  Future<void> _run({bool? includeBeta}) async {
    if (busy) return;
    setState(() {
      busy = true;
      failure = null;
      received = 0;
      if (includeBeta != null) {
        savingChannel = true;
        step = _Step.check;
        version = null;
        update = null;
      }
    });
    try {
      if (includeBeta != null) {
        await widget.library.profile.setBetaUpdates(includeBeta);
        if (!mounted) return;
        setState(() => savingChannel = false);
      }
      switch (step) {
        case _Step.check:
          await _check();
        case _Step.releasePage:
          final page = (update! as AppleUpdate).releasePage;
          await channel.invokeMethod<void>('openRelease', page.toString());
          if (mounted) Navigator.pop(context);
        case _Step.download:
          final android = update! as AndroidUpdate;
          // A startup check only fetched release metadata. Reuse a verified APK if present.
          if (android != widget.checked || !await android.verifiedCache()) {
            if (!mounted || ModalRoute.isCurrentOf(context) == false) return;
            await android.download((bytes, _) {
              if (mounted) setState(() => received = bytes);
            });
          }
          step = _Step.install;
        case _Step.permission || _Step.install:
          await _install();
        case _Step.latest || _Step.blocked:
          return;
      }
    } on PlatformException catch (error) {
      if (error.code == 'permission') {
        step = _Step.permission;
      } else {
        if (error.code == 'missingApk') step = _Step.download;
        if (error.code == 'apk') step = _Step.blocked;
        failure = error.message ?? '更新操作失败。';
      }
    } on UpdateCancelled {
      failure = '已取消下载。';
    } on FileSystemException {
      failure = savingChannel ? '无法保存更新渠道，请检查手机剩余空间。' : '无法读写安装包，请检查手机剩余空间。';
    } on TimeoutException {
      failure = '更新请求超时，请检查网络后重试。';
    } on UpdateHttpException catch (error) {
      failure = error.message;
    } on IOException {
      failure = '无法连接更新服务，请检查网络后重试。';
    } on FormatException catch (error) {
      failure = error.message;
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          savingChannel = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloading = busy && step == _Step.download;
    final installing = busy && (step == _Step.install || step == _Step.permission);
    final size = update?.downloadSize ?? 0;
    final title = switch (step) {
      _Step.check => savingChannel ? '正在保存更新渠道' : (busy ? '正在检查更新' : '检查更新失败'),
      _Step.latest => '没有更高的版本',
      _Step.releasePage => '发现新版本',
      _Step.download => downloading ? '正在下载更新' : '发现新版本',
      _Step.install => busy ? '正在核验安装包' : '安装包已就绪',
      _Step.permission => '允许安装更新',
      _Step.blocked => '无法安装此版本',
    };
    final action = switch (step) {
      _Step.check => '重新检查',
      _Step.releasePage => '前往发布页',
      _Step.download => '下载更新',
      _Step.install => '安装更新',
      _Step.permission => '去设置',
      _Step.latest || _Step.blocked => null,
    };
    return PopScope(
      canPop: !installing && !savingChannel,
      child: Material(
        color: context.panel,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        child: SafeArea(
          top: false,
          minimum: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(title, style: headline(23)),
                      const SizedBox(height: 8),
                      if (update?.currentVersion case final current?)
                        Text(
                          version == null
                              ? '当前版本 $current'
                              : '$current → $version${update is AndroidUpdate ? '  ·  ${readableBytes(size)}' : ''}',
                        ),
                      const Section('更新渠道'),
                      SegmentedButton<bool>(
                        showSelectedIcon: false,
                        style: SegmentedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          selectedBackgroundColor: context.ink,
                          selectedForegroundColor: context.ground,
                          side: BorderSide(color: context.line),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        segments: const [
                          ButtonSegment(value: false, label: Text('稳定版')),
                          ButtonSegment(value: true, label: Text('Beta')),
                        ],
                        selected: {widget.library.profile.betaUpdates},
                        onSelectionChanged: busy ? null : (values) => _run(includeBeta: values.single),
                      ),
                      const Hint('Beta 可能不稳定。切回稳定版后，只会提示更高的稳定版本。'),
                      if (busy) ...[
                        const SizedBox(height: 16),
                        LinearProgressIndicator(
                          value: downloading ? received / size : null,
                          semanticsLabel: title,
                        ),
                        if (downloading)
                          Hint(
                            '${(100 * received / size).floor()}%  ·  ${readableBytes(received)} / ${readableBytes(size)}',
                          ),
                      ],
                      if (failure != null) Hint(failure!, warning: true),
                      if (step == _Step.permission)
                        const Hint('在系统设置里打开「允许来自此来源的应用」，返回后继续安装。')
                      else if ((step == _Step.releasePage || step == _Step.download && !busy) &&
                          update!.notes.trim().isNotEmpty)
                        Hint(update!.notes.trim()),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  if (!installing && !savingChannel)
                    TextButton(
                      onPressed: downloading ? update!.cancel : () => Navigator.pop(context),
                      child: Text(downloading ? '取消下载' : '关闭'),
                    ),
                  if (!busy && action != null) SettingsButton(action, onPressed: _run),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
