import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../desktop.dart';

part 'popup.dart';

const background = Color(0xff111110);
const paper = Color(0xfff6f3eb);
const flame = Color(0xffff825f);
const bodyFont = 'Microsoft YaHei UI';
const displayFont = 'Smiley';

ThemeData magazineTheme(bool light) {
  final ink = light ? background : paper;
  final canvas = light ? paper : background;
  final surface = light ? const Color(0xfffffdf7) : const Color(0xff1f1e1d);
  final accent = light ? const Color(0xffb83615) : flame;
  final line = ink.withValues(alpha: .11);
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(6));
  final scheme = ColorScheme.fromSeed(
    seedColor: accent,
    brightness: light ? Brightness.light : Brightness.dark,
    primary: accent,
    surface: surface,
    onSurface: ink,
    outlineVariant: line,
    onSurfaceVariant: ink.withValues(alpha: .66),
    surfaceTint: Colors.transparent,
  );
  return ThemeData(
    colorScheme: scheme,
    fontFamily: bodyFont,
    fontFamilyFallback: const ['Microsoft YaHei', 'Segoe UI'],
    scaffoldBackgroundColor: canvas,
    dividerColor: line,
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    visualDensity: VisualDensity.standard,
    iconTheme: IconThemeData(color: ink, size: 21),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: ink,
        iconSize: 21,
        hoverColor: ink.withValues(alpha: .10),
        shape: shape,
        minimumSize: const Size(38, 38),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: ink,
        overlayColor: ink.withValues(alpha: .10),
        shape: shape,
        textStyle: const TextStyle(fontFamily: bodyFont, fontSize: 13),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        foregroundColor: canvas,
        backgroundColor: ink,
        shape: shape,
        minimumSize: const Size(82, 44),
        textStyle: const TextStyle(fontFamily: bodyFont, fontSize: 14, fontWeight: FontWeight.w600),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? canvas : ink,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected) ? accent : line,
      ),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    inputDecorationTheme: InputDecorationTheme(
      hintStyle: TextStyle(color: ink.withValues(alpha: .56), fontSize: 13),
      isDense: true,
      filled: true,
      fillColor: ink.withValues(alpha: .055),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(7)),
      enabledBorder: OutlineInputBorder(
        borderSide: BorderSide(color: line),
        borderRadius: BorderRadius.circular(7),
      ),
      focusedBorder: OutlineInputBorder(
        borderSide: BorderSide(color: accent),
        borderRadius: BorderRadius.circular(7),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    ),
    sliderTheme: SliderThemeData(
      activeTrackColor: ink,
      inactiveTrackColor: line,
      thumbColor: ink,
      trackHeight: 3,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
    ),
    dividerTheme: DividerThemeData(color: line, thickness: 1, space: 24),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 420),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(color: ink, borderRadius: BorderRadius.circular(5)),
      textStyle: TextStyle(color: canvas, fontFamily: bodyFont, fontSize: 12),
    ),
  );
}

extension Palette on BuildContext {
  Color get ink => Theme.of(this).colorScheme.onSurface;
  Color get ground => Theme.of(this).scaffoldBackgroundColor;
  Color get panel => Theme.of(this).colorScheme.surface;
  Color get muted => Theme.of(this).colorScheme.onSurfaceVariant;
  Color get accent => Theme.of(this).colorScheme.primary;
  Color get line => Theme.of(this).colorScheme.outlineVariant;
  bool get night => Theme.of(this).brightness == Brightness.dark;
}

TextStyle headline(double size, {Color? color, double height = 1.25}) => TextStyle(
  fontFamily: displayFont,
  fontSize: size,
  color: color,
  height: height,
  fontWeight: FontWeight.w400,
);

String clockText(num seconds) {
  final whole = seconds.abs().toInt();
  String pair(int n) => n.toString().padLeft(2, '0');
  return [if (whole >= 3600) (whole ~/ 3600).toString(), pair(whole ~/ 60 % 60), pair(whole % 60)].join(':');
}

String briefDate(DateTime date) {
  final at = date.toLocal();
  return '${at.year}.${at.month.toString().padLeft(2, '0')}.${at.day.toString().padLeft(2, '0')}';
}

String readableBytes(num bytes) {
  if (bytes >= 1073741824) return '${(bytes / 1073741824).toStringAsFixed(2)} GiB';
  if (bytes >= 1048576) return '${(bytes / 1048576).toStringAsFixed(1)} MiB';
  return '${(bytes / 1024).round()} KiB';
}

String sentence(Iterable<String> pieces) => pieces.where((s) => s.isNotEmpty).join('   ·   ');

String errorText(Object e) => switch (e) {
  FormatException(:final message) => message,
  StateError(:final message) => message,
  _ => e.toString(),
};

class Hint extends StatelessWidget {
  const Hint(
    this.text, {
    super.key,
    this.warning = false,
    this.padding = const EdgeInsets.symmetric(vertical: 6),
  });
  final String text;
  final bool warning;
  final EdgeInsetsGeometry padding;
  @override
  Widget build(BuildContext context) => Padding(
    padding: padding,
    child: Text(
      text,
      style: TextStyle(color: warning ? context.accent : context.muted, fontSize: 13, height: 1.7),
    ),
  );
}

class Section extends StatelessWidget {
  const Section(this.label, {this.action, super.key});
  final String label;
  final Widget? action;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 20, bottom: 10),
    child: Row(
      children: [
        Expanded(child: Text(label, style: headline(20))),
        ?action,
      ],
    ),
  );
}

class ActionRow extends StatelessWidget {
  const ActionRow(
    this.title, {
    super.key,
    this.detail = '',
    this.trailing,
    this.icon,
    this.onTap,
    this.chosen = false,
    this.maxLines = 2,
  });
  final String title, detail;
  final Widget? trailing;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool chosen;
  final int maxLines;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Material(
      color: context.ink.withValues(alpha: chosen ? .078 : .031),
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(icon, color: chosen ? context.accent : context.ink),
                const SizedBox(width: 13),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: maxLines,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: chosen ? context.accent : context.ink,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (detail.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          detail,
                          style: TextStyle(color: context.muted, fontSize: 12, height: 1.5),
                        ),
                      ),
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 8),
                trailing!,
              ] else if (chosen)
                Icon(Icons.check_rounded, color: context.accent, size: 19)
              else if (onTap != null)
                Icon(Icons.chevron_right_rounded, color: context.muted, size: 18),
            ],
          ),
        ),
      ),
    ),
  );
}

class Toggle extends StatelessWidget {
  const Toggle(this.title, this.value, this.onChanged, {super.key, this.detail = ''});
  final String title, detail;
  final bool value;
  final ValueChanged<bool> onChanged;
  @override
  Widget build(BuildContext context) => ActionRow(
    title,
    detail: detail,
    onTap: () => onChanged(!value),
    trailing: Switch(value: value, onChanged: onChanged),
  );
}

class Pill extends StatelessWidget {
  const Pill(this.label, this.selected, this.onTap, {super.key, this.trailing});
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: onTap,
    style: TextButton.styleFrom(
      foregroundColor: selected ? context.accent : context.ink,
      backgroundColor: selected ? context.accent.withValues(alpha: .12) : context.ink.withValues(alpha: .05),
      minimumSize: const Size(42, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label),
        if (trailing != null) ...[const SizedBox(width: 5), trailing!],
      ],
    ),
  );
}

Widget desktopControls(BuildContext context, Widget child) {
  final icons = IconButtonTheme.of(context);
  return TooltipVisibility(
    visible: false,
    child: IconButtonTheme(
      data: IconButtonThemeData(
        variant: icons.variant,
        style: (icons.style ?? const ButtonStyle()).copyWith(
          // material_ui drops the accessible name along with the hidden tooltip.
          foregroundBuilder: (context, states, icon) {
            if (context.widget case ButtonStyleButton(tooltip: final label?)) {
              return Semantics(label: label, child: icon);
            }
            return icon ?? const SizedBox.shrink();
          },
        ),
      ),
      child: child,
    ),
  );
}

Widget textTooltip(String message, Widget child) => TooltipVisibility(
  visible: true,
  child: Tooltip(message: message, child: child),
);

class WindowButtons extends StatelessWidget {
  const WindowButtons(this.desktop, this.exit, {super.key});
  final Desktop desktop;
  final VoidCallback exit;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      IconButton(
        onPressed: desktop.minimize,
        tooltip: '最小化',
        icon: const Icon(Icons.remove_rounded, size: 17),
      ),
      IconButton(
        onPressed: desktop.maximize,
        tooltip: desktop.maximized ? '还原' : '最大化',
        icon: Icon(desktop.maximized ? Icons.filter_none_rounded : Icons.crop_square_rounded, size: 15),
      ),
      IconButton(
        onPressed: exit,
        tooltip: '关闭',
        icon: const Icon(Icons.close_rounded, size: 17),
        style: IconButton.styleFrom(hoverColor: const Color(0xffdc4328)),
      ),
    ],
  );
}

const sheetWidth = 490.0;

Future<T?> sideSheet<T>(BuildContext context, WidgetBuilder builder, {bool dismissible = true}) {
  // A route picker opened inside a playback menu stays at that button.
  final parent = _PopupScope.of(context);
  if (parent != null && parent.anchor != null) {
    return anchoredPanel<T>(context, builder, anchor: parent.anchor!, controlBar: parent.controlBar);
  }
  FocusManager.instance.primaryFocus?.unfocus();
  return showGeneralDialog<T>(
    context: context,
    barrierLabel: '关闭侧栏',
    barrierDismissible: dismissible,
    barrierColor: Colors.black.withValues(alpha: .63),
    transitionDuration: const Duration(milliseconds: 220),
    transitionBuilder: (ctx, animation, secondary, child) => child,
    pageBuilder: (ctx, animation, secondary) => Align(
      alignment: Alignment.centerRight,
      child: _panelMotion(
        animation,
        _PanelType.side,
        SizedBox(
          width: sheetWidth,
          height: double.infinity,
          child: Material(
            color: ctx.panel,
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border(left: BorderSide(color: ctx.line)),
              ),
              child: Builder(builder: builder),
            ),
          ),
        ),
      ),
    ),
  );
}

class Panel extends StatelessWidget {
  const Panel(this.title, {required this.body, this.footer, this.onBack, this.header, super.key});
  final String title;
  final Widget body;
  final Widget? footer, header;
  final VoidCallback? onBack;

  factory Panel.list(
    String title,
    List<Widget> items, {
    Widget? footer,
    Widget? header,
    VoidCallback? onBack,
  }) => Panel(
    title,
    footer: footer,
    onBack: onBack,
    header: header,
    body: Builder(
      builder: (context) {
        final popup = _PopupScope.of(context);
        final menu = popup?.anchor != null;
        return ListView(
          shrinkWrap: popup != null,
          padding: menu ? const EdgeInsets.fromLTRB(12, 0, 12, 10) : const EdgeInsets.fromLTRB(30, 0, 30, 24),
          children: items,
        );
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final popup = _PopupScope.of(context);
    final menu = popup?.anchor != null;
    return Column(
      mainAxisSize: popup == null ? MainAxisSize.max : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: menu ? const EdgeInsets.fromLTRB(17, 4, 6, 4) : const EdgeInsets.fromLTRB(27, 14, 18, 13),
          child: Row(
            children: [
              Expanded(
                child: Text(title, style: headline(menu ? 19 : 24), overflow: TextOverflow.ellipsis),
              ),
              IconButton(
                onPressed: onBack ?? () => Navigator.pop(context),
                tooltip: '关闭 · Esc',
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
        ),
        ?header,
        if (popup != null) Flexible(child: body) else Expanded(child: body),
        if (footer != null) Padding(padding: const EdgeInsets.fromLTRB(30, 12, 30, 22), child: footer!),
      ],
    );
  }
}

Future<bool> confirm(BuildContext context, String title, String description, String action) async =>
    await centeredPanel<bool>(
      context,
      (ctx) => Panel.list(
        title,
        [Text(description, style: const TextStyle(height: 1.7))],
        footer: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            const SizedBox(width: 8),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
          ],
        ),
      ),
    ) ??
    false;
