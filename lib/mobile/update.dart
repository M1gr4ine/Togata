import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../ui/theme.dart';
import '../update.dart';
import 'library.dart';

class MobileUpdateDialog extends StatefulWidget {
  const MobileUpdateDialog(this.library, {this.request, super.key});
  final MobileLibrary library;
  final UpdateRequest? request;

  @override
  State<MobileUpdateDialog> createState() => _MobileUpdateDialogState();
}

enum _Step { check, latest, releasePage, download, install, permission, blocked }

class _MobileUpdateDialogState extends State<MobileUpdateDialog> {
  MethodChannel get channel => widget.library.channel;
  AndroidUpdate? update;
  AppleUpdate? ios;
  String? version;
  String? failure;
  _Step step = _Step.check;
  bool busy = false;
  int received = 0;

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    update?.cancel();
    ios?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    final info = await channel.invokeMapMethod<String, String>('updateInfo');
    if (!mounted) return;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      if (info case {'version': final String current}) {
        final release = AppleUpdate('Togata-iOS.ipa', currentVersion: current, request: widget.request);
        setState(() => ios = release);
        version = await release.check();
        step = version == null ? _Step.latest : _Step.releasePage;
        return;
      }
      throw const FormatException('无法读取当前版本。');
    }
    if (info case {'version': final String current, 'apk': final String path}) {
      setState(() => update = AndroidUpdate(File(path), currentVersion: current, request: widget.request));
    } else {
      throw const FormatException('无法读取当前版本和更新目录。');
    }
    version = await update!.check();
    if (version == null) {
      step = _Step.latest;
    } else {
      step = await update!.verifiedCache() ? _Step.install : _Step.download;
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

  Future<void> _run() async {
    if (busy) return;
    setState(() {
      busy = true;
      failure = null;
      received = 0;
    });
    try {
      switch (step) {
        case _Step.check:
          await _check();
        case _Step.releasePage:
          await channel.invokeMethod<void>('openRelease', ios!.releasePage.toString());
          if (mounted) Navigator.pop(context);
        case _Step.download:
          await update!.download((bytes, _) {
            if (mounted) setState(() => received = bytes);
          });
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
      failure = '无法读写安装包，请检查手机剩余空间。';
    } on TimeoutException {
      failure = '更新请求超时，请检查网络后重试。';
    } on IOException {
      failure = '无法连接 GitHub 更新服务，请检查网络后重试。';
    } on FormatException catch (error) {
      failure = error.message;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloading = busy && step == _Step.download;
    final installing = busy && (step == _Step.install || step == _Step.permission);
    final size = update?.downloadSize ?? 0;
    final title = switch (step) {
      _Step.check => busy ? '正在检查更新' : '检查更新失败',
      _Step.latest => '已是最新版本',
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
      canPop: !installing,
      child: AlertDialog(
        scrollable: true,
        title: Text(title, style: headline(23)),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (ios case final release?) ...[
              Text(version == null ? '当前版本 ${release.currentVersion}' : '${release.currentVersion} → $version'),
              if (step == _Step.releasePage) ...[
                const Hint('iOS 需要在应用外签名安装，当前应用不会自动覆盖。'),
                if (release.notes.trim().isNotEmpty) Hint(release.notes.trim()),
              ],
            ],
            if (update != null)
              Text(
                version == null
                    ? '当前版本 ${update!.currentVersion}'
                    : '${update!.currentVersion} → $version  ·  ${readableBytes(size)}',
              ),
            if (busy) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(value: downloading ? received / size : null, semanticsLabel: title),
              if (downloading)
                Hint(
                  '${(100 * received / size).floor()}%  ·  ${readableBytes(received)} / ${readableBytes(size)}',
                ),
            ],
            if (failure != null) Hint(failure!, warning: true),
            if (step == _Step.permission)
              const Hint('在系统设置里打开「允许来自此来源的应用」，返回后继续安装。')
            else if (step == _Step.install && !busy)
              const Hint('请在 Android 系统弹窗中确认安装。')
            else if (step == _Step.download && !busy && update!.notes.trim().isNotEmpty)
              Hint(update!.notes.trim()),
          ],
        ),
        actions: [
          if (!installing)
            TextButton(
              onPressed: downloading ? update!.cancel : () => Navigator.pop(context),
              child: Text(downloading ? '取消下载' : '关闭'),
            ),
          if (!busy && action != null) FilledButton(onPressed: _run, child: Text(action)),
        ],
      ),
    );
  }
}
