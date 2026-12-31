import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import 'artwork.dart';
import 'theme.dart';

const btPlaybackNotice = '选择版本将连接 BT 节点，可能公开 IP 并上传分片。';
const mobileBtBackgroundNotice = '切到后台暂停后保留连接 2 分钟，期间仍可能传输分片。';
const mobileBtPlaybackNotice = '$btPlaybackNotice$mobileBtBackgroundNotice';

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
  bool downloading = false,
}) {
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
    if (!downloading) const Hint(btPlaybackNotice),
    ...messages,
    for (final option in options)
      ActionRow(option.name, maxLines: 3, detail: btOptionDetail(option), onTap: () => onSelect(option)),
  ]);
}
