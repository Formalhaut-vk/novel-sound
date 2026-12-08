import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../services/fanqie_sms_login_service.dart';
import 'home/home_design.dart';

/// 番茄手机号验证码登录对话框。
///
/// 墨水屏优先：大字号、高对比、按钮够大，输入框只留必要的一个。
/// 流程：填手机号 → 获取验证码 → 填验证码 → 登录。成功后通过
/// [Navigator.pop] 把 cookie 交回调用方。
class FanqieSmsLoginDialog extends StatefulWidget {
  const FanqieSmsLoginDialog({super.key});

  /// 返回登录得到的 cookie；用户取消则返回 null。
  ///
  /// 用 [showGeneralDialog] 而不是 [showDialog]，且 `transitionDuration`
  /// 取零——这是墨水屏上「对话框就是不肯出现」的真正根治办法。
  ///
  /// 原因：`showDialog` 内部是 `DialogRoute`，它的淡入/缩放动画由
  /// `DialogRoute.buildTransitions` 挂在 **builder 外面**。之前把
  /// `TickerMode(enabled: true)` 包在 builder 里的做法，包到的是对话框
  /// **内容**，管不到包在外面的动画控制器——那个控制器被墨水屏专版
  /// `main.dart` 里的全局 `TickerMode(enabled: false)` 冻在起始帧，
  /// 对话框就永远停在 opacity 0，用户只看到输入法弹出来。
  ///
  /// 另外 `pageTransitionsTheme` 里的 `_NoPageTransitionBuilder` 只作用于
  /// `PageRoute`（页面跳转），对 `DialogRoute` 无效，所以这里必须自己指定
  /// 零时长转场。
  static Future<String?> show(BuildContext context) =>
      showGeneralDialog<String>(
        context: context,
        barrierDismissible: false,
        barrierLabel: '番茄账号登录',
        barrierColor: const Color(0x8A000000),
        transitionDuration: Duration.zero,
        pageBuilder: (dialogContext, _, __) => const FanqieSmsLoginDialog(),
      );

  @override
  State<FanqieSmsLoginDialog> createState() => _FanqieSmsLoginDialogState();
}

class _FanqieSmsLoginDialogState extends State<FanqieSmsLoginDialog> {
  final _phone = TextEditingController();
  final _code = TextEditingController();
  final _phoneFocus = FocusNode();
  final _codeFocus = FocusNode();
  final _login = FanqieSmsLogin();

  bool _sending = false;
  bool _submitting = false;
  bool _codeSent = false;
  int _countdown = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _focusPhone();
  }

  /// 对话框画出来之后再聚焦手机号输入框。
  ///
  /// 两帧延迟：第一帧完成对话框的入场布局，第二帧再要焦点，键盘才不会
  /// 抢在对话框出现之前把屏幕顶走。墨水屏上键盘一弹就是一次整屏重排，
  /// 顺序错了用户看到的就是「空的 + 键盘」。
  void _focusPhone() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _phoneFocus.requestFocus();
      });
    });
  }

  @override
  void dispose() {
    _phone.dispose();
    _code.dispose();
    _phoneFocus.dispose();
    _codeFocus.dispose();
    _login.dispose();
    super.dispose();
  }

  /// 重发倒计时。
  ///
  /// 刻意不每秒刷新：墨水屏每秒整块重绘一次文案会留下残影，而且用户真正
  /// 需要知道的只是「什么时候能再点」。所以只在 60 → 30 → 10 → 5 → 0 这些
  /// 节点变一次，其余时间屏上的数字不变，不产生重绘。
  void _startCountdown() {
    int remaining = 60;
    setState(() => _countdown = remaining);
    void tick() {
      if (!mounted) return;
      remaining -= 1;
      // 只在关键节点重绘（见上面的注释）：30 / 10 / 5..0 每秒刷一次，
      // 其余时间屏上数字不变，也就不刷新。
      final shouldRepaint = remaining == 30 || remaining == 10 || remaining <= 5;
      if (shouldRepaint && remaining >= 0) {
        setState(() => _countdown = remaining);
      }
      if (remaining > 0) {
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
    if (!FanqieSmsLogin.isValidPhone(phone)) {
      setState(() => _error = '请输入正确的 11 位手机号');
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
      if (ok) _codeSent = true;
      if (!ok) _error = _login.lastError ?? '验证码发送失败';
    });
    if (ok) {
      // 倒计时必须在 setState 回调之外启动：它自己也要 setState，嵌套调用
      // 会触发 Flutter 的「setState() called during build」断言。
      _startCountdown();
      // 验证码发出后直接把焦点交给验证码框：用户下一步必然是输入那
      // 6 位数字，在墨水屏上多一次点击、多一次整屏刷新都不划算。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _codeFocus.requestFocus();
      });
    }
  }

  Future<void> _submit() async {
    // 防重入：onSubmitted 与「登录」按钮都可能触发，键盘回车连按会发出
    // 两次请求，第二次必然因验证码已消耗而失败，把用户刚成功的登录覆盖
    // 成一条红字错误。
    if (_submitting || _sending) return;
    final phone = _phone.text.trim();
    final code = _code.text.trim();
    if (phone.isEmpty || code.isEmpty) {
      setState(() => _error = '请填写手机号和验证码');
      return;
    }
    if (!RegExp(r'^\d{4,6}$').hasMatch(code)) {
      setState(() => _error = '请输入短信里的 4-6 位验证码');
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
      // 验证码错/过期：把输入框全选，用户直接覆盖输入即可，不用长按删除。
      _codeFocus.requestFocus();
      _code.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _code.text.length,
      );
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
      // 墨水屏设备屏幕小、键盘又弹得高，内容整列很容易超出可用高度。
      // scrollable 让 AlertDialog 内部用可滚动的容器托住内容，而不是
      // 直接 overflow 报黄黑条（真机上黄黑条比看不见更糟）。
      scrollable: true,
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
              focusNode: _phoneFocus,
              keyboardType: TextInputType.phone,
              // 不用 autofocus：它会在对话框入场动画还没走完时就抢焦点唤起
              // 键盘，墨水屏上键盘又大，直接把还没画出来的对话框顶掉。
              // 改成进场后由 [_focusPhone] 延迟聚焦（见 initState）。
              autofocus: false,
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
                      focusNode: _codeFocus,
                      keyboardType: TextInputType.number,
                      maxLength: 6,
                      // 输满 6 位直接提交：验证码固定 6 位，省掉一次点「登录」，
                      // 在墨水屏上就是省掉一次整屏刷新。
                      onSubmitted: (_) => _submit(),
                      style: TextStyle(color: ink, fontSize: 17),
                      decoration: InputDecoration(
                        labelText: '短信验证码',
                        // '' 让框架不画右下角的 "n/6" 计数器：它在墨水屏上会
                        // 一直占着屏，每次输入都触发一次多余的重绘。
                        counterText: '',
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
