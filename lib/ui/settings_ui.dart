import 'package:material_ui/material_ui.dart';

import 'theme.dart';

const _title = TextStyle(fontSize: 15, fontWeight: FontWeight.w600);

bool _desktop(BuildContext context) => switch (Theme.of(context).platform) {
  TargetPlatform.windows || TargetPlatform.macOS => true,
  _ => false,
};

class SettingsGroup extends StatelessWidget {
  const SettingsGroup({required this.children, super.key});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Material(
    color: context.night || _desktop(context) ? context.ink.withValues(alpha: .06) : context.panel,
    borderRadius: BorderRadius.circular(14),
    clipBehavior: Clip.antiAlias,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, row) in children.indexed) ...[
          if (i > 0) const Divider(height: 1, thickness: .5, indent: 16, endIndent: 16),
          row,
        ],
      ],
    ),
  );
}

class SettingsRow extends StatelessWidget {
  const SettingsRow(
    this.title, {
    this.value = '',
    this.detail = '',
    this.icon,
    this.onTap,
    this.trailing,
    super.key,
  });

  final String title, value, detail;
  final IconData? icon;
  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    hoverColor: context.ink.withValues(alpha: .05),
    focusColor: context.accent.withValues(alpha: .12),
    child: Container(
      constraints: BoxConstraints(minHeight: _desktop(context) ? 48 : 56),
      padding: EdgeInsets.symmetric(horizontal: 16, vertical: _desktop(context) ? 8 : 12),
      alignment: Alignment.centerLeft,
      child: Row(
        children: [
          if (icon != null) ...[Icon(icon, size: 20, color: context.muted), const SizedBox(width: 12)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  spacing: 10,
                  runSpacing: 3,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(title, style: _title),
                    if (value.isNotEmpty) Text(value, style: TextStyle(fontSize: 14, color: context.muted)),
                  ],
                ),
                if (detail.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(detail, style: TextStyle(fontSize: 12, height: 1.45, color: context.muted)),
                  ),
              ],
            ),
          ),
          if (trailing != null || onTap != null) const SizedBox(width: 6),
          if (trailing != null)
            trailing!
          else if (onTap != null)
            Icon(Icons.chevron_right_rounded, color: context.muted, size: 19),
        ],
      ),
    ),
  );
}

class SettingsSwitch extends StatelessWidget {
  const SettingsSwitch(
    this.title, {
    required this.value,
    required this.onChanged,
    this.detail = '',
    super.key,
  });
  final String title, detail;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => SwitchListTile(
    dense: _desktop(context),
    contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: _desktop(context) ? 0 : 4),
    title: Text(title, style: _title),
    subtitle: detail.isEmpty
        ? null
        : Text(detail, style: TextStyle(fontSize: 12, height: 1.45, color: context.muted)),
    value: value,
    onChanged: onChanged,
  );
}

class SettingsButton extends StatelessWidget {
  const SettingsButton(this.label, {required this.onPressed, this.progress, super.key});
  final String label;
  final VoidCallback? onPressed;
  final double? progress;

  @override
  Widget build(BuildContext context) {
    final fraction = progress?.clamp(0.0, 1.0);
    return FilledButton(
      clipBehavior: fraction == null ? Clip.none : Clip.antiAlias,
      style: FilledButton.styleFrom(
        backgroundColor: context.accent,
        foregroundColor: context.ground,
        minimumSize: const Size(0, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        backgroundBuilder: fraction == null
            ? null
            : (context, _, child) => TweenAnimationBuilder<double>(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 100),
                tween: Tween(end: fraction),
                child: child,
                builder: (context, value, child) {
                  // Use the same edge for the fill and the text so the label stays readable as it passes.
                  LinearGradient split(Color left, Color right) =>
                      LinearGradient(colors: [left, right], stops: [value, value]);
                  final dim = Color.lerp(Colors.black, context.accent, context.night ? .42 : .25)!;
                  return Ink(
                    decoration: BoxDecoration(gradient: split(context.accent, dim)),
                    child: ShaderMask(
                      shaderCallback: split(context.ground, paper).createShader,
                      blendMode: BlendMode.srcIn,
                      child: child,
                    ),
                  );
                },
              ),
      ),
      onPressed: onPressed,
      child: fraction == null
          ? Text(label)
          : Semantics(value: '${(fraction * 100).floor()}%', child: Text(label)),
    );
  }
}
