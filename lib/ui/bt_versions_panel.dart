import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import 'artwork.dart';
import 'theme.dart';

String btOptionDetail(BtOption option) => sentence([
  option.provider,
  if (option.quality.isNotEmpty) '标称 ${option.quality}',
  ?option.size,
  if (option.seeds != null) '站报做种 ${option.seeds}',
]);

Panel btVersionsPanel({
  required Film? film,
  required Widget query,
  required Widget controls,
  required bool busy,
  required VoidCallback onSearch,
  required List<BtOption> options,
  required ValueChanged<BtOption> onSelect,
  List<Widget> messages = const [],
  String? Function(BtOption)? verifiedDetail,
  bool downloading = false,
}) {
  ActionRow row(BtOption option) {
    final verified = verifiedDetail?.call(option);
    return ActionRow(
      option.name,
      maxLines: 3,
      detail: sentence([btOptionDetail(option), ?verified]),
      chosen: verified != null,
      onTap: () => onSelect(option),
    );
  }

  return Panel.list(downloading ? '选择 BT 下载版本' : 'BT 片源', [
    if (film != null) ...[Section(film.title), Hint(meta(film))],
    query,
    const SizedBox(height: 8),
    Row(
      children: [
        Expanded(child: controls),
        const SizedBox(width: 8),
        FilledButton(onPressed: busy ? null : onSearch, child: const Text('查找版本')),
      ],
    ),
    const SizedBox(height: 14),
    if (busy) const LinearProgressIndicator(minHeight: 2),
    ...messages,
    for (final option in options) row(option),
  ]);
}
