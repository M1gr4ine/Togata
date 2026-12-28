part of 'settings.dart';

extension _CloudPanel on _SyncDialogState {
  Future<void> _createSpace() async {
    final space = CloudPair.create(address.text);
    await store.save(space);
    pair = space;
    newComputer = true;
    if (mounted) _offer();
  }

  Future<void> _scan() async {
    FocusScope.of(context).unfocus();
    try {
      final result = await widget.mobile!.invokeMethod<Object>('scanSyncQr');
      if (!mounted || result == null) return;
      provider = _Provider.cloudflare;
      if (pair != null) {
        if (result is! String || !result.startsWith(CloudInvite.prefix)) {
          throw const SyncFailure('请在电脑上打开新版 Cloudflare 同步二维码。');
        }
        final link = CloudInvite.scan(result);
        final adding = link.space.qr != pair!.qr;
        if (adding) {
          if (!link.canJoin || link.space.origin != pair!.origin) {
            throw const SyncFailure('请用同一服务下尚未配对的电脑生成二维码。手机仍在原空间。');
          }
          final suffix = link.space.code.split('-').last;
          final agreed = await confirm(
            context,
            '添加电脑到当前空间？',
            '请核对电脑配对码最后一组是 $suffix。添加后，这台电脑可以读写当前空间的记录，其他设备会继续同步。',
            '添加电脑',
          );
          if (!agreed || !mounted) return;
        }
        invite = link;
        await _exchange(link, adding: adding);
        return;
      }
      _dropInvite();
      manual = true;
      if (result case {'mode': 'manual'}) return;
      pairingCode.clear();
      if (result is! String) throw const SyncFailure('未能读取二维码，请重新扫描。');
      // The original single-space trial QR encodes only the file URL.
      if (result.startsWith('https://') && result.endsWith('/sync.dat')) {
        final origin = CloudPair.validateOrigin(result.substring(0, result.length - '/sync.dat'.length));
        _clearFields();
        address.text = '$origin/sync.dat';
        provider = _Provider.webdav;
        return;
      }
      final link = result.startsWith(CloudInvite.prefix) ? CloudInvite.scan(result) : null;
      final scanned = link?.space ?? CloudPair.scan(result);
      address.text = scanned.origin;
      pairingCode.text = scanned.code;
      manual = false;
      invite = link;
      if (link != null && scanned.origin == widget.cloudOrigin && widget.profile.remember) {
        await _exchange(link);
      }
    } on PlatformException catch (e) {
      provider = _Provider.cloudflare;
      manual = pair == null;
      throw SyncFailure(switch (e.code) {
        'camera_denied' => '请在系统设置中允许 Togata 使用相机，或手动输入配置。',
        'camera_unavailable' => '相机不可用，请手动输入配置。',
        _ => '扫码失败，请重试或手动输入配置。',
      });
    }
  }

  Future<void> _forget() async {
    _dropInvite();
    final agreed = await confirm(context, '解除本机配对？', '只移除这台设备的配对信息。云端记录和其他设备不变。如果这是唯一的设备，请先保存配对码。', '解除配对');
    if (!agreed || !mounted) return;
    await store.forget();
    if (mounted) _lock();
  }

  List<Widget> _cloudPanel() {
    if (unreadable) {
      return [TextButton(onPressed: pending ? null : () => _run(_forget), child: const Text('解除本机配对'))];
    }
    final desktop = widget.mobile == null;
    final saved = pair;
    if (saved != null && !manual) {
      final credentials = [
        _description('配对码'),
        SelectableText(saved.code, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        _description('配对码可读写这个空间的记录，请勿分享。'),
      ];
      return [
        if (desktop) ...[
          if (invite != null && pairingStatus.isEmpty) ...[
            Center(child: _PairQr(invite!.qr)),
            _description(
              newComputer
                  ? '用手机打开「跨设备同步 → Cloudflare」扫码。手机已有同步空间时，确认添加这台电脑即可共用原空间。'
                  : '保持此窗口打开。手机在「我的 → 跨设备同步 → Cloudflare」扫码后，两端将自动合并记录。',
            ),
          ],
          if (invite == null && widget.profile.remember)
            TextButton(
              onPressed: pending ? null : () => _run(() async => _offer()),
              child: const Text('刷新二维码'),
            ),
        ],
        _description('服务地址'),
        SelectableText(saved.origin),
        if (desktop)
          ...credentials
        else
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            title: const Text('查看配对码'),
            children: credentials,
          ),
        Wrap(
          children: [
            if (!desktop)
              TextButton(
                onPressed: pending || sync?.busy == true || !widget.profile.remember
                    ? null
                    : () => _run(_scan),
                child: const Text('扫码添加电脑或重新同步'),
              ),
            if (desktop && sync == null)
              TextButton(
                onPressed: pending
                    ? null
                    : () => _run(() async {
                        _dropInvite();
                        address.text = saved.origin;
                        manual = true;
                      }),
                child: const Text('加入已有空间'),
              ),
            TextButton(
              onPressed: pending || sync?.busy == true ? null : () => _run(_forget),
              child: const Text('解除本机配对'),
            ),
          ],
        ),
      ];
    }
    return [
      SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: [
          ButtonSegment(value: false, label: Text(desktop ? (saved == null ? '创建空间' : '本机二维码') : '扫码')),
          ButtonSegment(value: true, label: Text(desktop ? '加入已有空间' : '手动输入')),
        ],
        selected: {manual},
        onSelectionChanged: pending
            ? null
            : (values) => _run(() async {
                if (!desktop && !values.single) return _scan();
                _dropInvite();
                if (saved != null) _clearFields();
                manual = values.single;
                if (saved != null && !manual) _offer();
              }),
      ),
      if (manual || desktop) ...[
        _field(address, 'Cloudflare 服务地址'),
        if (manual) _field(pairingCode, '配对码', secret: true),
        if (manual) _description('请使用自己电脑上的服务地址和配对码。加入后，两端的观看记录会合并。'),
        if (desktop && !manual) _description('填写已部署的同步服务地址，例如 https://togata-sync.example.workers.dev。'),
      ] else ...[
        if (pairingStatus.isEmpty) _description('已扫描同步空间'),
        Text(address.text),
        if (pairingStatus.isEmpty) _description('请只扫描自己电脑上的二维码。核对服务地址后，点「立即同步」配对并合并记录。'),
      ],
    ];
  }
}

class _PairQr extends StatelessWidget {
  const _PairQr(this.payload);
  final String payload;

  @override
  Widget build(BuildContext context) => Semantics(
    image: true,
    label: 'Cloudflare 同步配对二维码',
    child: CustomPaint(size: const Size.square(216), painter: _QrPainter(payload)),
  );
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.payload);
  final String payload;
  late final image = QrImage(QrCode(payload: QrPayload.fromString(payload)));

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..isAntiAlias = false;
    canvas.drawRect(Offset.zero & size, paint..color = Colors.white);
    final count = image.moduleCount;
    final cell = size.shortestSide / (count + 8);
    paint.color = Colors.black;
    for (int y = 0; y < count; y++) {
      for (int x = 0; x < count; x++) {
        if (image.isDark(y, x)) {
          canvas.drawRect(Rect.fromLTWH((x + 4) * cell, (y + 4) * cell, cell, cell), paint);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) => payload != oldDelegate.payload;
}
