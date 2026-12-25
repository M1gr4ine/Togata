import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import 'library.dart';

/// Only explicit confirmation changes the selected providers; opening does no lookup.
Future<void> chooseMobileSources(BuildContext context, MobileLibrary library) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => _SourceChoices(library),
);

class _SourceChoices extends StatefulWidget {
  const _SourceChoices(this.library);
  final MobileLibrary library;
  @override
  State<_SourceChoices> createState() => _SourceChoicesState();
}

class _SourceChoicesState extends State<_SourceChoices> {
  late final List<SourceRule> rules = widget.library.catalog.rules;
  late Set<String> selected = {
    ...widget.library.enabled,
    if (widget.library.profile.online &&
        widget.library.profile.selectedSites != null &&
        widget.library.profile.useArchive)
      archiveProviderId,
  };
  bool saving = false;
  String error = '';

  Future<void> save() async {
    setState(() {
      saving = true;
      error = '';
    });
    try {
      await widget.library.setSources(selected);
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted)
        setState(() {
          saving = false;
          error = '保存失败：$e';
        });
    }
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    height: MediaQuery.sizeOf(context).height * .8,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 12, 4),
          child: Row(
            children: [
              const Expanded(
                child: Text('选择片源', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
              ),
              TextButton(onPressed: saving ? null : () => Navigator.pop(context), child: const Text('取消')),
            ],
          ),
        ),
        const Padding(padding: EdgeInsets.symmetric(horizontal: 20), child: Text('查找时会向勾选的站点发送片名；未勾选时不会查询。')),
        Wrap(
          children: [
            TextButton(
              onPressed: saving
                  ? null
                  : () => setState(() => selected = widget.library.catalog.recommended.toSet()),
              child: const Text('推荐'),
            ),
            TextButton(onPressed: saving ? null : () => setState(selected.clear), child: const Text('清空')),
          ],
        ),
        Expanded(
          child: ListView(
            children: [
              for (final rule in rules)
                CheckboxListTile(
                  value: selected.contains(rule.id),
                  title: Text(rule.name),
                  subtitle: Text(rule.isStation ? '外网片库 · ${Uri.parse(rule.url).host}' : Uri.parse(rule.url).host),
                  onChanged: saving
                      ? null
                      : (checked) => setState(() {
                          if (checked == true) {
                            selected.add(rule.id);
                          } else {
                            selected.remove(rule.id);
                          }
                        }),
                ),
              CheckboxListTile(
                value: selected.contains(archiveProviderId),
                title: const Text('互联网档案馆'),
                onChanged: saving
                    ? null
                    : (checked) => setState(() {
                        if (checked == true) {
                          selected.add(archiveProviderId);
                        } else {
                          selected.remove(archiveProviderId);
                        }
                      }),
              ),
            ],
          ),
        ),
        if (error.isNotEmpty) Padding(padding: const EdgeInsets.all(12), child: Text(error)),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: FilledButton(onPressed: saving ? null : save, child: const Text('保存')),
        ),
      ],
    ),
  );
}
