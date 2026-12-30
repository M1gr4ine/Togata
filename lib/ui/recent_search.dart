import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../profile.dart';
import 'theme.dart';

class RecentSearchAnchor extends StatefulWidget {
  const RecentSearchAnchor({
    required this.controller,
    required this.focusNode,
    required this.profile,
    required this.onChanged,
    required this.onSelected,
    required this.child,
    super.key,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final Profile profile;
  final VoidCallback onChanged;
  final ValueChanged<String> onSelected;
  final Widget child;

  @override
  State<RecentSearchAnchor> createState() => RecentSearchAnchorState();
}

class RecentSearchAnchorState extends State<RecentSearchAnchor> {
  final _portal = OverlayPortalController();
  final _highlight = GlobalKey();
  int _index = -1;
  late String _text;

  @override
  void initState() {
    super.initState();
    _text = widget.controller.text;
    widget.focusNode.addListener(_focus);
    widget.controller.addListener(_edit);
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_focus);
    widget.controller.removeListener(_edit);
    super.dispose();
  }

  void _focus() {
    if (widget.focusNode.hasFocus) {
      show();
    } else {
      dismiss();
    }
  }

  void _edit() {
    if (_text == widget.controller.text) return;
    _text = widget.controller.text;
    if (_text.isEmpty && widget.focusNode.hasFocus) {
      show();
    } else {
      dismiss();
    }
  }

  void show() {
    if (!widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
      return;
    }
    if (widget.profile.remember && widget.profile.queries.isNotEmpty && !_portal.isShowing) {
      _index = -1;
      _portal.show();
    }
  }

  bool dismiss() {
    if (!_portal.isShowing) return false;
    _portal.hide();
    return true;
  }

  void _select(String term) {
    dismiss();
    widget.controller.value = TextEditingValue(
      text: term,
      selection: TextSelection.collapsed(offset: term.length),
    );
    widget.focusNode.unfocus();
    widget.onSelected(term);
  }

  void _remove(String? term) {
    final profile = widget.profile;
    final removed = term == null ? profile.queries.toList() : [term];
    final position = term == null ? 0 : profile.queries.indexOf(term);
    profile.queries.removeWhere(removed.contains);
    widget.onChanged();
    if (profile.queries.isEmpty) {
      dismiss();
    } else {
      setState(() => _index = -1);
    }
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          content: Text(term == null ? '已清空最近搜索' : '已移除搜索记录'),
          action: SnackBarAction(
            label: '撤销',
            onPressed: () {
              if (!mounted || !profile.remember) return;
              final queries = profile.queries;
              final existing = queries.map((v) => v.toLowerCase()).toSet();
              final restore = removed
                  .where((v) => !existing.contains(v.toLowerCase()))
                  .take(12 - queries.length);
              queries.insertAll(term == null ? queries.length : math.min(position, queries.length), restore);
              widget.onChanged();
              setState(() => _index = -1);
            },
          ),
        ),
      );
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (!_portal.isShowing || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final queries = widget.profile.queries;
    if (key == LogicalKeyboardKey.escape) {
      dismiss();
    } else if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      final down = key == LogicalKeyboardKey.arrowDown;
      setState(
        () => _index = _index < 0
            ? (down ? 0 : queries.length - 1)
            : (_index + (down ? 1 : -1)) % queries.length,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final row = _highlight.currentContext;
        if (row != null) Scrollable.ensureVisible(row, alignment: .5);
      });
    } else if ((key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) && _index >= 0) {
      _select(queries[_index]);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => TapRegion(
    groupId: _portal,
    onTapOutside: (_) {
      if (dismiss()) widget.focusNode.unfocus();
    },
    child: Focus(
      canRequestFocus: false,
      onKeyEvent: _key,
      child: OverlayPortal.overlayChildLayoutBuilder(
        controller: _portal,
        overlayChildBuilder: (context, info) {
          final offset = MatrixUtils.transformPoint(
            info.childPaintTransform,
            Offset(0, info.childSize.height),
          );
          final top = offset.dy + 4;
          // Scaffold may already have consumed the keyboard insets in its body.
          final view = View.of(context);
          final available =
              info.overlaySize.height -
              top -
              view.viewInsets.bottom / view.devicePixelRatio -
              MediaQuery.paddingOf(context).bottom -
              8;
          final queries = widget.profile.queries;
          return Positioned(
            left: offset.dx,
            top: top,
            width: info.childSize.width,
            child: TextFieldTapRegion(
              child: TapRegion(
                groupId: _portal,
                child: ExcludeFocus(
                  child: Material(
                    color: context.panel,
                    elevation: 5,
                    shadowColor: Colors.black38,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: BorderSide(color: context.ink.withValues(alpha: .12)),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: available.clamp(0, 352)),
                      child: SingleChildScrollView(
                        primary: false,
                        child: Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(left: 14, right: 4),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text('最近搜索', style: TextStyle(color: context.muted, fontSize: 13)),
                                  ),
                                  TextButton(onPressed: () => _remove(null), child: const Text('清空')),
                                ],
                              ),
                            ),
                            for (final (index, term) in queries.indexed)
                              InkWell(
                                key: index == _index ? _highlight : null,
                                onTap: () => _select(term),
                                child: ColoredBox(
                                  color: index == _index
                                      ? context.accent.withValues(alpha: .12)
                                      : Colors.transparent,
                                  child: Padding(
                                    padding: const EdgeInsets.only(left: 14, right: 2),
                                    child: Row(
                                      children: [
                                        Icon(Icons.history_rounded, color: context.muted, size: 18),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Text(term, maxLines: 1, overflow: TextOverflow.ellipsis),
                                        ),
                                        IconButton(
                                          tooltip: '移除「$term」',
                                          constraints: const BoxConstraints.tightFor(width: 44, height: 44),
                                          onPressed: () => _remove(term),
                                          icon: Icon(Icons.close_rounded, size: 17, color: context.muted),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
        child: widget.child,
      ),
    ),
  );
}
