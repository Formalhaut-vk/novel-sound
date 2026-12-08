import 'package:flutter/services.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../services/app_theme.dart';
import '../services/fanqie_sms_login_service.dart';

/// 番茄手机号验证码登录对话框。
///
/// 墨水屏优先：大字号、高对比、按钮够大，输入框只留必要的一个。
/// 流程：填手机号 → 获取验证码 → 填验证码 → 登录。成功后通过
/// [Navigator.pop] 把 cookie 交回调用方。
class FanqieSmsLoginDialog extends StatefulWidget {
  const FanqieSmsLoginDialog({super.key});

  /// 返回登录得到的 cookie；用户取消则返回 null。
  static Future<String?> show(BuildContext context) =>
      showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const FanqieSmsLoginDialog(),
      );

  @override
  State<FanqieSmsLoginDialog> createState() => _FanqieSmsLoginDialogState();
}

class _FanqieSmsLoginDialogState extends State<FanqieSmsLoginDialog> {
  final _phone = TextEditingController();
  final _code = TextEditingController();
  final _login = FanqieSmsLogin();

  bool _sending = false;
  bool _submitting = false;
  bool _codeSent = false;
  int _countdown = 0;
  String? _error;

  @override
  void dispose() {
    _phone.dispose();
    _code.dispose();
    _login.dispose();
    super.dispose();
  }

  void _startCountdown() {
    setState(() => _countdown = 60);
    void tick() {
      if (!mounted) return;
      setState(() {
        _countdown -= 1;
        if (_countdown <= 0) _countdown = 0;
      });
      if (_countdown > 0) {
        Future.delayed(const Duration(seconds: 1), tick);
      }
    }

    Future.delayed(const Duration(seconds: 1), tick);
  }

  Future<void> _sendCode() async {
    final phone = _phone.text.trim();
    if (phone.isEmpty) {
      setState(() => _error = '请输入手机号');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    final ok = await _login.sendCode(phone);
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (ok) {
        _codeSent = true;
        _startCountdown();
      } else {
        _error = _login.lastError ?? '验证码发送失败';
      }
    });
  }

  Future<void> _submit() async {
    final phone = _phone.text.trim();
    final code = _code.text.trim();
    if (phone.isEmpty || code.isEmpty) {
      setState(() => _error = '请填写手机号和验证码');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final ok = await _login.login(phone, code);
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _submitting = false;
        _error = _login.lastError ?? '登录失败';
      });
      return;
    }
    Navigator.of(context).pop(_login.cookie);
  }

  @override
  Widget build(BuildContext context) {
    final eink = HomePalette.of(context).eink;
    final scheme = Theme.of(context).colorScheme;
    final canvas = eink ? Colors.white : scheme.surface;
    final ink = eink ? Colors.black : scheme.onSurface;
    final accent = eink ? Colors.black : scheme.primary;

    return AlertDialog(
      backgroundColor: canvas,
      title: Text(
        '番茄账号登录',
        style: TextStyle(color: ink, fontSize: 19, fontWeight: FontWeight.w700),
      ),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '仅用于读取你的书架，账号信息不会上传到任何第三方服务器。',
              style: TextStyle(
                color: eink ? Colors.black : scheme.onSurfaceVariant,
                fontSize: 13,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _phone,
              keyboardType: TextInputType.phone,
              autofocus: true,
              style: TextStyle(color: ink, fontSize: 17),
              decoration: InputDecoration(
                labelText: '手机号',
                hintText: '13800138000',
                labelStyle: TextStyle(color: eink ? Colors.black : scheme.onSurfaceVariant),
                hintStyle: TextStyle(color: eink ? Colors.black54 : scheme.onSurfaceVariant),
                filled: true,
                fillColor: eink ? Colors.white : scheme.surfaceContainerHighest,
                border: const OutlineInputBorder(),
                enabledBorder: const OutlineInputBorder(),
                focusedBorder: OutlineInputBorder(
                  borderSide: BorderSide(color: accent, width: 2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            if (_codeSent) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _code,
                      keyboardType: TextInputType.number,
                      style: TextStyle(color: ink, fontSize: 17),
                      decoration: InputDecoration(
                        labelText: '短信验证码',
                        labelStyle: TextStyle(
                          color: eink ? Colors.black : scheme.onSurfaceVariant,
                        ),
                        filled: true,
                        fillColor: eink ? Colors.white : scheme.surfaceContainerHighest,
                        border: const OutlineInputBorder(),
                        enabledBorder: const OutlineInputBorder(),
                        focusedBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: accent, width: 2),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(
                    height: 56,
                    child: OutlinedButton(
                      onPressed: _countdown > 0 || _sending ? null : _sendCode,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: ink,
                        side: BorderSide(color: ink, width: 1.4),
                        shape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.all(Radius.circular(8)),
                        ),
                      ),
                      child: Text(
                        _countdown > 0 ? '${_countdown}s' : '重发',
                        style: const TextStyle(fontSize: 14),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
            ],
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      LucideIcons.triangle_alert,
                      size: 16,
                      color: eink ? Colors.black : scheme.error,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: eink ? Colors.black : scheme.error,
                          fontSize: 13,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _sending || _submitting
                        ? null
                        : () => Navigator.of(context).pop(),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ink,
                      side: BorderSide(color: ink, width: 1.4),
                      minimumSize: const Size.fromHeight(48),
                      shape: const RoundedRectangleBorder(
                        borderRadius: BorderRadius.all(Radius.circular(8)),
                      ),
                    ),
                    child: const Text('取消', style: TextStyle(fontSize: 15)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: (_sending || _submitting)
                        ? null
                        : (_codeSent ? _submit : _sendCode),
                    style: FilledButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: eink ? Colors.white : scheme.onPrimary,
                      minimumSize: const Size.fromHeight(48),
                      shape: const RoundedRectangleBorder(
                        borderRadius: BorderRadius.all(Radius.circular(8)),
                      ),
                    ),
                    child: Text(
                      _sending
                          ? '发送中…'
                          : _submitting
                              ? '登录中…'
                              : _codeSent
                                  ? '登录'
                                  : '获取验证码',
                      style: const TextStyle(fontSize: 15),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
