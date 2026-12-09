// 「日志上传」设置页。
//
// 只有一个目的：让用户在设备上一次性填好上传地址，之后在日志页点「上传日志」
// 就能直接发出去，不必每次想「传到哪」。
//
// ## 墨水屏取舍
//
//   - 两个输入框需要键盘。这是整个 App 里少数几个必须打字的地方——但它是
//     一次性配置，填完就不再碰。键盘弹出会顶掉内容，所以整页用可滚动布局，
//     并把输入框放在第一屏靠上的位置。
//   - 不做自动保存：填完点「保存」才落盘。墨水屏上「边打字边写盘」既慢
//     又容易在退出时留下半截配置。
//   - 提供一个「测试连接」，避免填完地址却不知道通不通——那是最容易
//     让用户以为功能坏了的点。
import 'dart:async';

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../services/app_log.dart';
import '../services/logging/log_export.dart';
import '../services/logging/log_uploader.dart';
import '../services/logging/log_models.dart';
import '../widgets/app_ui/app_ui_scope.dart';
import '../widgets/home/home_design.dart';
import '../widgets/settings/settings_archive_page.dart';

class LogUploadSettingsPage extends StatefulWidget {
  const LogUploadSettingsPage({super.key});

  @override
  State<LogUploadSettingsPage> createState() => _LogUploadSettingsPageState();
}

class _LogUploadSettingsPageState extends State<LogUploadSettingsPage> {
  late final TextEditingController _url;
  late final TextEditingController _token;
  String? _status;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _url = TextEditingController(text: LogUploader.url);
    _token = TextEditingController(text: LogUploader.token);
    // 配置在 main.dart 里随启动读过一次；这里再读一次是兜底：启动那次可能
    // 还没完成（它是 unawaited 的），而用户直接点进来时输入框该是有值的。
    if (!LogUploader.configured) unawaited(_reload());
    unawaited(_loadLast());
  }

  Future<void> _reload() async {
    await LogUploader.load();
    if (!mounted) return;
    if (_url.text.isEmpty) _url.text = LogUploader.url;
    if (_token.text.isEmpty) _token.text = LogUploader.token;
  }

  Future<void> _loadLast() async {
    final last = await LogUploader.lastResult();
    if (mounted && last != null && _status == null) {
      setState(() => _status = '上次：$last');
    }
  }

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final url = _url.text.trim();
    if (url.isEmpty) {
      setState(() => _status = '地址不能为空');
      return;
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      setState(() => _status = '地址要以 http:// 或 https:// 开头');
      return;
    }
    setState(() => _busy = true);
    try {
      await LogUploader.save(url: url, token: _token.text);
      if (!mounted) return;
      setState(() => _status = '已保存，可以在「运行日志 → 上传日志」里直接上传了');
      _message('已保存');
    } catch (error, stack) {
      AppLog.w('logup', '保存上传配置失败', error: error, stack: stack);
      if (mounted) setState(() => _status = '保存失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 发一份只有一行的小日志，确认地址、token、网络三者都对。
  ///
  /// 用真实的上传通道而不是 GET：服务端的鉴权和解析逻辑都在 POST 上，
  /// 用 HEAD/GET 探活会给出「通」的假象。
  Future<void> _test() async {
    final url = _url.text.trim();
    if (url.isEmpty) {
      setState(() => _status = '先填地址');
      return;
    }
    if (!LogUploader.configured || LogUploader.url != url) {
      await LogUploader.save(url: url, token: _token.text);
      if (!mounted) return;
    }
    setState(() {
      _busy = true;
      _status = '正在测试…';
    });
    final uploader = LogUploader();
    try {
      final probe = LogExportSnapshot(
        source: LogSource.app,
        entries: [
          LogEntry(
            time: DateTime.now(),
            level: LogLevel.info,
            tag: 'logup',
            message: '设置页测试连接',
          ),
        ],
        time: DateTime.now(),
      );
      final result = await uploader.upload(
        text: probe.text(all: false),
        fileName: probe.fileName,
        note: '设置页测试连接',
      );
      if (!mounted) return;
      setState(() {
        _status = result.ok ? '连接正常，服务器返回：${result.remoteName}' : '连接失败：${result.error}';
      });
    } finally {
      uploader.dispose();
      if (mounted) setState(() => _busy = false);
    }
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final classic = AppUiScope.isClassic(context);

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 说清「为什么需要这个」：用户不该猜。
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Text(
            '填一次就长期有效。之后在「运行日志 → 上传日志」里，'
            'App 会把应用日志和核心日志一起发到这台服务器，你可以在浏览器里看。',
            style: TextStyle(fontSize: 13, height: 1.65, color: palette.muted),
          ),
        ),
        _Field(
          controller: _url,
          label: '上传地址',
          hint: 'https://你的服务地址/api/logs',
          keyboardType: TextInputType.url,
        ),
        _Field(
          controller: _token,
          label: '访问口令（可选）',
          hint: '服务端设了 LOGDROP_TOKEN 就填这里',
          obscure: true,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 46,
                  child: FilledButton(
                    onPressed: _busy ? null : _save,
                    child: const Text('保存'),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: SizedBox(
                  height: 46,
                  child: OutlinedButton(
                    onPressed: _busy ? null : _test,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: palette.ink,
                      side: BorderSide(color: palette.line, width: 1.2),
                    ),
                    child: const Text('测试连接'),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_status != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                border: Border.all(color: palette.line, width: 1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                _status!,
                style: TextStyle(fontSize: 13, height: 1.55, color: palette.ink),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          child: Text(
            '说明：上传只会发送日志文本、系统名和版本号，'
            '不会发送账号、Cookie 或书架内容。日志内容与你在此页看到的完全一致。',
            style: TextStyle(fontSize: 12, height: 1.6, color: palette.muted),
          ),
        ),
      ],
    );

    return SettingsArchivePage(
      title: '日志上传',
      code: 'SYSTEM / LOG UPLOAD',
      child: Padding(
        padding: EdgeInsets.only(
          top: MediaQuery.paddingOf(context).top +
              (classic ? 0 : FrostedHeader.toolbarHeight),
        ),
        child: SafeArea(
          top: false,
          child: ListView(
            key: const ValueKey('log-upload-settings'),
            padding: EdgeInsets.zero,
            children: [body],
          ),
        ),
      ),
    );
  }
}

/// 一个带标签的输入框。标签在框外，避免墨水屏上浮动 label 折行错位。
class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.label,
    required this.hint,
    this.keyboardType,
    this.obscure = false,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final TextInputType? keyboardType;
  final bool obscure;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: palette.ink,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: controller,
            keyboardType: keyboardType,
            obscureText: obscure,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(fontSize: 14),
            decoration: InputDecoration(
              hintText: hint,
              hintStyle: TextStyle(fontSize: 13, color: palette.muted),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 13,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: palette.line, width: 1),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: palette.line, width: 1),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide(color: palette.ink, width: 1.4),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
