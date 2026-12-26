import 'package:material_ui/material_ui.dart';

import '../player/translation.dart';
import '../ui/theme.dart' show centeredPanel;
import 'controller.dart';
import 'service.dart';

export 'controller.dart' show SpeechController;

extension SpeechControls on SpeechController {
  Future<bool> toggle(BuildContext context, {required SpeechProfile profile}) =>
      request(profile, (api) async {
        if (!context.mounted) return null;
        // The desktop panel reports its bounds to the native video child.
        return centeredPanel<SpeechOptions>(context, (_) => _Consent(api), width: 460);
      });
}

class _Consent extends StatefulWidget {
  const _Consent(this.api);
  final ApiProfile api;
  @override
  State<_Consent> createState() => _ConsentState();
}

class _ConsentState extends State<_Consent> {
  late final model = TextEditingController(
    text: widget.api.address.host == 'api.groq.com' ? 'whisper-large-v3-turbo' : 'whisper-1',
  );
  bool segments = true, translate = true, invalid = false;

  @override
  void dispose() {
    model.dispose();
    super.dispose();
  }

  void _accept() {
    final choice = SpeechOptions(model: model.text.trim(), segments: segments, translate: translate);
    if (!choice.valid(widget.api)) {
      setState(() => invalid = true);
      return;
    }
    Navigator.pop(context, choice);
  }

  @override
  Widget build(BuildContext context) {
    final api = widget.api;
    final colors = Theme.of(context).colorScheme;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(22, 18, 22, 18 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('开启本次语音听译？', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 14),
          Text(
            '${api.name} · ${api.address.origin}',
            style: TextStyle(color: colors.primary, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Text(
            '播放时，Togata 会把当前影片所选音轨按每段最多 8 秒发给上述服务识别。'
            '${translate ? '识别文字也将发给同一服务翻译。' : ''}'
            '服务商可能计费并保留收到的内容。',
            style: const TextStyle(height: 1.5),
          ),
          const SizedBox(height: 8),
          const Text('不使用麦克风，不录制系统声音，听译不另存音频。暂停时停止发送，换片或切换线路后需重新同意。'),
          const SizedBox(height: 18),
          TextField(
            controller: model,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: '识别模型 ID',
              helperText: '服务需支持 audio/transcriptions 接口',
              helperMaxLines: 2,
              errorText: invalid ? '请填写有效的识别模型 ID' : null,
            ),
            onChanged: (_) {
              if (invalid) setState(() => invalid = false);
            },
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: segments,
            title: const Text('使用分句时间戳'),
            subtitle: const Text('需要支持 verbose_json，关闭后按片段显示'),
            onChanged: (value) => setState(() => segments = value == true),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: translate,
            title: const Text('译成简体中文'),
            subtitle: Text(translate ? '翻译模型 · ${api.model}' : '只显示识别原文'),
            onChanged: (value) => setState(() => translate = value == true),
          ),
          const SizedBox(height: 10),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            children: [
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
              FilledButton(onPressed: _accept, child: const Text('同意并开始听译')),
            ],
          ),
        ],
      ),
    );
  }
}
