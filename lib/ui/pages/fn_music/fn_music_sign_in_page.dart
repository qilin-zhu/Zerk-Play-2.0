import 'package:flutter/material.dart';

import '../../../app/app_services.dart';
import '../../../l10n/l10n.dart';
import '../../focus/focus_zone.dart';
import '../../theme/tokens.dart';
import '../../widgets/common.dart';

/// 飞牛音乐登录：服务器地址 + 飞牛音乐独立账号（密码登录）。
///
/// 音乐与影视会话彼此独立：影视走 Janus（trimemedia），音乐只认
/// `music-token`。TV 上没有浏览器跳 OAuth 的合理路径，M2 只做账号密码；
/// NAS OAuth（`auth-login`）留给后续有内嵌 WebView 需求时再接。
class FnMusicSignInPage extends StatefulWidget {
  const FnMusicSignInPage({super.key});

  @override
  State<FnMusicSignInPage> createState() => _FnMusicSignInPageState();
}

class _FnMusicSignInPageState extends State<FnMusicSignInPage> {
  final _server = TextEditingController();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _server.dispose();
    _user.dispose();
    _pass.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final services = AppServicesScope.read(context);
    try {
      await services.signInMusic(
        server: _server.text.trim(),
        username: _user.text.trim(),
        password: _pass.text,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      backgroundColor: Zc.background,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Form(
            key: _formKey,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(l10n.musicConnectTitle, style: Zt.title),
              const SizedBox(height: 8),
              Text(l10n.musicConnectHint, style: Zt.caption.copyWith(color: Zc.textMuted)),
              const SizedBox(height: 32),
              _Field(
                controller: _server,
                label: l10n.serverAddress,
                hint: '192.168.31.18:5666',
                autofocus: true,
                validator: (v) => (v ?? '').trim().isEmpty ? l10n.musicServerRequired : null,
              ),
              _Field(
                controller: _user,
                label: l10n.username,
                validator: (v) => (v ?? '').trim().isEmpty ? l10n.musicAccountRequired : null,
              ),
              _Field(
                controller: _pass,
                label: l10n.password,
                obscure: true,
                onSubmit: _submit,
                validator: (v) => (v ?? '').isEmpty ? l10n.musicPasswordRequired : null,
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: Zt.caption.copyWith(color: Zc.danger)),
              ],
              const SizedBox(height: 24),
              TvButton(
                label: _busy ? '…' : l10n.signIn,
                icon: Icons.login_rounded,
                onSelect: _submit,
                autofocus: false,
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// 输入框。与 sign_in_page 的 `_Field` 同一套观感：聚焦白描边，失焦暗底。
class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.label,
    this.hint,
    this.obscure = false,
    this.autofocus = false,
    this.onSubmit,
    this.validator,
  });

  final TextEditingController controller;
  final String label;
  final String? hint;
  final bool obscure;
  final bool autofocus;
  final VoidCallback? onSubmit;
  final String? Function(String?)? validator;

  @override
  Widget build(BuildContext context) {
    final focus = FocusNode();
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: _FocusBorder(
        focus: focus,
        child: TextFormField(
          focusNode: focus,
          autofocus: autofocus,
          controller: controller,
          obscureText: obscure,
          autocorrect: false,
          enableSuggestions: false,
          validator: validator,
          style: Zt.label.copyWith(fontSize: 26, fontWeight: FontWeight.w500),
          cursorColor: Zc.accent,
          textInputAction: onSubmit == null ? TextInputAction.next : TextInputAction.done,
          onFieldSubmitted: (_) => onSubmit != null ? onSubmit!() : ZoneNavigator.move(TraversalDirection.down),
          decoration: InputDecoration(
            border: InputBorder.none,
            labelText: label,
            hintText: hint,
            labelStyle: Zt.caption.copyWith(fontSize: 20),
            hintStyle: Zt.caption.copyWith(fontSize: 22),
          ),
        ),
      ),
    );
  }
}

class _FocusBorder extends StatefulWidget {
  const _FocusBorder({required this.focus, required this.child});

  final FocusNode focus;
  final Widget child;

  @override
  State<_FocusBorder> createState() => _FocusBorderState();
}

class _FocusBorderState extends State<_FocusBorder> {
  @override
  void initState() {
    super.initState();
    widget.focus.addListener(_changed);
  }

  @override
  void dispose() {
    widget.focus.removeListener(_changed);
    widget.focus.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final focused = widget.focus.hasFocus;
    return AnimatedContainer(
      duration: Zm.fast,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
      decoration: BoxDecoration(
        color: focused ? Zc.surfaceTop : Zc.surfaceHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: focused ? Colors.white : Zc.outline, width: focused ? 2.5 : 1.5),
      ),
      child: widget.child,
    );
  }
}
