import 'package:flutter/material.dart';

import '../../app/app_services.dart';
import '../../app/hub_control.dart';
import '../../app/saved_servers.dart';
import '../../app/server_probe.dart';
import '../../app/voice_intent.dart';
import '../../app/voice_search.dart';
import '../../l10n/l10n.dart';
import '../focus/focus_zone.dart';
import '../theme/tokens.dart';
import '../widgets/common.dart';
import '../widgets/media_row.dart';

/// 设置 → 诊断 → 「模拟语音搜索」。
///
/// 真实链路是「小爱听懂 → hub 排队 → 客户端轮询执行」。这里跳过前两步，
/// 用 [parseVoiceIntent] 把打字的句子变成同样的 `{action, arg}`，再交给
/// [HubControl.simulate]，走的是和真实语音完全相同的那条执行路径——所以
/// 在这里点「执行」看到的结果，就是客厅里说那句话会发生的事。
///
/// 顶部的服务选择可以指向别的已登录服务：那种情况下走 [ServerProbe] 的
/// 只读查询，只把「能不能搜到」验证出来，不碰当前登录的服务。
class VoiceSimPage extends StatefulWidget {
  const VoiceSimPage({super.key});

  @override
  State<VoiceSimPage> createState() => _VoiceSimPageState();
}

class _VoiceSimPageState extends State<VoiceSimPage> {
  final _controller = TextEditingController();
  final _field = FocusNode(debugLabel: 'voice-sim');

  String _parsed = '';
  String _reply = '';
  bool _busy = false;

  /// 选中服务的 [SavedServer.serverKey]；null 表示跟随当前会话。
  String? _selectedKey;

  /// 跨服务查询的结果（顺序与语音编号一致：电影在前、剧集在后）。
  List<ProbeHit> _remote = const [];

  static const _examples = [
    '搜索 宝可梦',
    '播放第三个',
    '继续播放 玫瑰战争',
    '继续播放第二个',
    '下一集',
    '快进30秒',
    '音量20',
    '在放什么',
  ];

  @override
  void dispose() {
    _controller.dispose();
    _field.dispose();
    super.dispose();
  }

  /// 当前会话对应的服务条目；登录过的服务列表里应该有它，没有的话用主机名兜底。
  _ServiceOption _currentOption(AppServices services, L10n l10n) {
    final session = services.janus.session;
    final key = SavedServer.keyOf('${session.serverUrl}', session.kind);
    final saved = services.servers.items.where((s) => s.serverKey == key).firstOrNull;
    if (saved != null) return _ServiceOption(key: key, label: saved.name);
    final host = session.serverUrl.authority;
    return _ServiceOption(key: key, label: host.isEmpty ? l10n.voiceSearchTitle : host);
  }

  List<_ServiceOption> _options(AppServices services, L10n l10n) {
    final current = _currentOption(services, l10n);
    return [
      current,
      for (final server in services.servers.items)
        if (server.serverKey != current.key)
          _ServiceOption(key: server.serverKey, label: server.name, server: server),
    ];
  }

  _ServiceOption? _selected(AppServices services, L10n l10n) {
    final options = _options(services, l10n);
    final key = _selectedKey ?? options.first.key;
    return options.where((o) => o.key == key).firstOrNull ?? options.first;
  }

  bool _isRemote(AppServices services, L10n l10n) {
    final option = _selected(services, l10n);
    return option != null && option.server != null;
  }

  void _select(_ServiceOption option) {
    setState(() {
      _selectedKey = option.key;
      _remote = const [];
      _reply = '';
      _parsed = '';
    });
    _field.requestFocus();
  }

  Future<void> _run([String? preset]) async {
    final text = (preset ?? _controller.text).trim();
    if (text.isEmpty || _busy) return;
    if (preset != null) _controller.text = preset;
    final intent = parseVoiceIntent(text);
    final services = AppServicesScope.read(context);
    final l10n = context.l10n;
    final option = _selected(services, l10n);

    setState(() {
      _busy = true;
      _parsed = intent?.toString() ?? '—';
      _reply = '';
    });

    if (option != null && option.server != null) {
      await _runRemote(services, l10n, option.server!, intent, text);
      return;
    }

    final reply = await HubControl.instance.simulate(text);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _reply = reply;
      _remote = const [];
    });
  }

  /// 选中的不是当前服务：只做搜索验证。播放/进度类指令在这里没有意义，
  /// 因为 [playItem] 用的是当前会话的服务器。
  Future<void> _runRemote(
    AppServices services,
    L10n l10n,
    SavedServer server,
    VoiceIntent? intent,
    String text,
  ) async {
    if (intent == null) {
      setState(() {
        _busy = false;
        _reply = '没听懂：$text';
      });
      return;
    }
    final index = indexFrom(intent.arg);
    if (index != null) {
      final hit = index >= 1 && index <= _remote.length ? _remote[index - 1] : null;
      setState(() {
        _busy = false;
        _reply = hit == null
            ? l10n.voiceSimCrossEmpty(server.name, intent.arg)
            : l10n.voiceSimCrossBlind(hit.name, server.name);
      });
      return;
    }
    if (intent.action != 'search' && intent.action != 'play') {
      setState(() {
        _busy = false;
        _reply = l10n.voiceSimCrossOnly;
      });
      return;
    }

    setState(() => _reply = l10n.voiceSimCrossSearching(server.name));
    try {
      final items = await ServerProbe.instance.search(
        server,
        intent.arg,
        like: services.janus.session,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _remote = items;
        _reply = items.isEmpty
            ? l10n.voiceSimCrossEmpty(server.name, intent.arg)
            : l10n.voiceSimCrossCount(server.name, items.length);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _remote = const [];
        _reply = l10n.voiceSimCrossFailed(server.name, _short(e));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final services = AppServicesScope.read(context);
    return Scaffold(
      backgroundColor: Zc.background,
      body: FocusZone(
        debugLabel: 'voice-sim',
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(contentLeft, 70, 160, 140),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.record_voice_over_rounded, size: 40, color: Zc.accent),
              const SizedBox(width: 18),
              Text(l10n.voiceSimTitle, style: Zt.headline),
            ]),
            const SizedBox(height: 14),
            Text(l10n.voiceSimHint, style: Zt.body.copyWith(color: Zc.textMuted)),
            const SizedBox(height: 26),
            Text(l10n.voiceSimService, style: Zt.caption.copyWith(color: Zc.textFaint)),
            const SizedBox(height: 12),
            ListenableBuilder(
              listenable: services.servers,
              builder: (context, _) {
                final options = _options(services, l10n);
                final selected = _selected(services, l10n);
                return Wrap(spacing: 12, runSpacing: 12, children: [
                  for (final option in options)
                    TvButton(
                      label: option.label,
                      icon: option.server == null ? Icons.dns_rounded : Icons.storage_rounded,
                      primary: option.key == selected?.key,
                      onSelect: () => _select(option),
                    ),
                ]);
              },
            ),
            if (_isRemote(services, l10n)) ...[
              const SizedBox(height: 14),
              Text(
                l10n.voiceSimCrossHint(_selected(services, l10n)?.label ?? ''),
                style: Zt.caption.copyWith(color: Zc.request),
              ),
            ],
            const SizedBox(height: 26),
            Row(children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
                  decoration: BoxDecoration(
                    color: Zc.surface,
                    borderRadius: BorderRadius.circular(40),
                    border: Border.all(color: Zc.outline, width: 2),
                  ),
                  child: TextField(
                    controller: _controller,
                    focusNode: _field,
                    autofocus: true,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _run(),
                    style: Zt.title.copyWith(fontWeight: FontWeight.w500),
                    cursorColor: Zc.accent,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: l10n.voiceSimField,
                      hintStyle: Zt.title.copyWith(color: Zc.textFaint, fontWeight: FontWeight.w400),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 20),
              TvButton(label: l10n.voiceSimRun, icon: Icons.play_arrow_rounded, primary: true, onSelect: _run),
            ]),
            const SizedBox(height: 26),
            Text(l10n.voiceSimExamples, style: Zt.caption.copyWith(color: Zc.textFaint)),
            const SizedBox(height: 12),
            Wrap(spacing: 12, runSpacing: 12, children: [
              for (final example in _examples)
                TvButton(label: example, collapsed: true, onSelect: () => _run(example)),
            ]),
            const SizedBox(height: 34),
            _row(l10n.voiceSimParsed, _parsed.isEmpty ? '—' : _parsed),
            const SizedBox(height: 10),
            _row(l10n.voiceSimResult, _reply.isEmpty ? '—' : _reply),
            const SizedBox(height: 10),
            _row(
              l10n.voiceSimHits,
              _remote.isNotEmpty ? '${_remote.length}' : '${VoiceSearchSession.instance.hits.length}',
            ),
            if (_busy) ...[
              const SizedBox(height: 26),
              const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 3)),
            ],
            if (_remote.isNotEmpty) ...[
              const SizedBox(height: 30),
              _remoteList(l10n),
            ],
            const SizedBox(height: 30),
            Text(l10n.voiceSimNote, style: Zt.caption.copyWith(color: Zc.textFaint)),
          ]),
        ),
      ),
    );
  }

  /// 跨服务结果只列文字：海报要走目标服务的 token，这里显示不出来；编号和
  /// 语音界面一致，方便对照「第几个是哪一部」。
  Widget _remoteList(L10n l10n) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(l10n.voiceSimRemoteResults, style: Zt.caption.copyWith(color: Zc.textFaint)),
      const SizedBox(height: 12),
      for (var i = 0; i < _remote.length; i++)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            Container(
              width: 30,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(color: Zc.accent, borderRadius: BorderRadius.circular(9)),
              child: Text(
                '${i + 1}',
                style: Zt.caption.copyWith(color: Colors.white, fontWeight: FontWeight.w800, height: 1),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                _remote[i].name,
                style: Zt.body,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              [
                _remote[i].isSeries ? l10n.shows : l10n.movies,
                if (_remote[i].year != null) '${_remote[i].year}',
              ].join(' · '),
              style: Zt.caption.copyWith(color: Zc.textFaint),
            ),
          ]),
        ),
    ]);
  }

  /// 服务端报错常把整页 HTML 塞进 message 里，界面上只留开头一段。
  static String _short(Object error) {
    final text = '$error'.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text.length > 160 ? '${text.substring(0, 160)}…' : text;
  }

  Widget _row(String label, String value) {
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      SizedBox(width: 150, child: Text(label, style: Zt.body.copyWith(color: Zc.textMuted))),
      Expanded(child: Text(value, style: Zt.body)),
    ]);
  }
}

/// 服务选择器里的一项。当前会话那一项 [server] 为 null，代表「跟随会话」。
@immutable
class _ServiceOption {
  const _ServiceOption({required this.key, required this.label, this.server});

  final String key;
  final String label;
  final SavedServer? server;
}
