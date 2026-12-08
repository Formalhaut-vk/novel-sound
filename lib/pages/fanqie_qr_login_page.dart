// 番茄扫码登录页：在设备上画出一张二维码，用户用番茄/抖音 App 扫一下。
//
// 设计要点（全部围绕 Kindle 的墨水屏特性）：
//
//   1. **没有动画**。不用 DialogRoute、不用 ModalBottomSheet、不用任何
//      AnimationController。全局 `TickerMode(false)` 对这里没有任何影响，
//      因为页面本身就只是一次静态绘制。
//   2. **没有键盘**。整页不需要输入任何东西，不会出现「键盘弹出把内容顶掉」。
//   3. **状态文案代替转圈**。墨水屏上旋转的 CircularProgressIndicator 又慢
//      又留残影，这里用几行会变化的文字表达「等待扫码 / 已扫码待确认 /
//      成功 / 失败」，只在状态真的变了才 setState 重绘。
//   4. 服务端直接返回 base64 PNG，这里解码成字节流交给 Image.memory 画。
//      比本地 QR 编码器简单得多，也少一个依赖。
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../services/app_log.dart';
import '../services/fanqie_qr_login_service.dart';
import '../widgets/home/home_design.dart';

/// 扫码登录页。成功时通过 `Navigator.pop` 把 cookie 交回调用方。
class FanqieQrLoginPage extends StatefulWidget {
  const FanqieQrLoginPage({super.key});

  /// 返回登录得到的 cookie；用户返回则 null。
  static Future<String?> show(BuildContext context) =>
      Navigator.of(context).push<String>(
        MaterialPageRoute<String>(builder: (_) => const FanqieQrLoginPage()),
      );

  @override
  State<FanqieQrLoginPage> createState() => _FanqieQrLoginPageState();
}

enum _Stage { loading, waiting, scanned, failed }

class _FanqieQrLoginPageState extends State<FanqieQrLoginPage> {
  final _login = FanqieQrLogin();
  FanqieQrCode? _code;
  _Stage _stage = _Stage.loading;
  String? _error;

  /// 页面还活着才继续轮询；用户按返回时立刻停，不在后台空转。
  bool _alive = true;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _alive = false;
    super.dispose();
  }

  Future<void> _start() async {
    if (mounted) {
      setState(() {
        _stage = _Stage.loading;
        _error = null;
      });
    }
    final code = await _login.requestQrCode();
    if (!mounted) return;
    if (code == null) {
      setState(() {
        _stage = _Stage.failed;
        _error = _login.lastError ?? '获取二维码失败';
      });
      return;
    }
    setState(() {
      _code = code;
      _stage = _Stage.waiting;
    });
    unawaited(_poll(code));
  }

  Future<void> _poll(FanqieQrCode code) async {
    final ok = await _login.waitForScan(
      code,
      onScanned: () {
        if (!mounted || _stage != _Stage.waiting) return;
        setState(() => _stage = _Stage.scanned);
      },
      shouldStop: () async => !_alive,
    );
    if (!mounted || !_alive) return;
    if (ok) {
      AppLog.i('fanqie', '扫码登录完成，返回 cookie 给调用方');
      Navigator.of(context).pop(_login.cookie);
      return;
    }
    setState(() {
      _stage = _Stage.failed;
      _error = _login.lastError ?? '登录失败';
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    // 墨水屏恒为纯黑白；非墨水屏外观沿用主题色，行为不变。
    final ink = palette.eink ? Colors.black : palette.ink;
    final canvas = palette.eink ? Colors.white : palette.canvas;

    return Scaffold(
      backgroundColor: canvas,
      appBar: AppBar(
        backgroundColor: canvas,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          tooltip: '返回',
          icon: Icon(LucideIcons.chevron_left),
          color: ink,
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          '番茄扫码登录',
          style: TextStyle(
            color: ink,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        centerTitle: true,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _statusLine(palette, ink),
              const SizedBox(height: 18),
              _qrPanel(palette, ink),
              const SizedBox(height: 18),
              _steps(ink),
              const SizedBox(height: 20),
              if (_stage == _Stage.failed)
                _retryButton(ink)
              else
                const SizedBox(height: 48),
            ],
          ),
        ),
      ),
    );
  }

  /// 状态一行话。只在状态变化时重绘，不跑任何 ticker。
  Widget _statusLine(HomePalette palette, Color ink) {
    final text = switch (_stage) {
      _Stage.loading => '正在获取二维码…',
      _Stage.waiting => '请用抖音 App 扫码',
      _Stage.scanned => '已扫码，请在手机上点「确认登录」',
      _Stage.failed => _error ?? '登录失败',
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        border: Border.all(color: ink, width: 1.2),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(color: ink, fontSize: 15, height: 1.4),
      ),
    );
  }

  Widget _qrPanel(HomePalette palette, Color ink) {
    final code = _code;
    // 二维码区域固定尺寸：墨水屏上尺寸跳变会触发整屏重排，留白比精确
    // 自适应更重要。240 在 6 寸屏上仍有余量，也够手机摄像头识别。
    const size = 240.0;
    return Center(
      child: Container(
        width: size + 24,
        height: size + 24,
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border.all(color: ink, width: 1.4),
          borderRadius: BorderRadius.circular(8),
        ),
        padding: const EdgeInsets.all(12),
        child: code == null
            ? Center(
                child: Text(
                  _stage == _Stage.loading ? '…' : '暂无二维码',
                  style: TextStyle(color: ink, fontSize: 15),
                ),
              )
            : Image.memory(
                Uint8List.fromList(code.imageBytes),
                width: size,
                height: size,
                // 二维码本身就是纯黑白位图；关掉滤波，让每个模块保持硬边，
                // 墨水屏放大时不会糊成一团灰。
                filterQuality: FilterQuality.none,
                gaplessPlayback: true,
                // 图片解码完成不会触发动画，是墨水屏最安全的画法。
                errorBuilder: (_, _, _) => Center(
                  child: Text(
                    '二维码显示失败',
                    style: TextStyle(color: ink, fontSize: 15),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _steps(Color ink) {
    // 服务端明确要求用「抖音 App」扫码验证（番茄自己的扫码入口不一定有），
    // 所以把抖音放第一位，番茄小说作为备选。
    final lines = <String>[
      '1. 打开手机上的抖音 App（番茄小说也行）',
      '2. 点右上角「扫一扫」',
      '3. 对准上面的二维码，然后在手机上点「确认登录」',
      if (_code?.hint case final hint? when hint.isNotEmpty) '提示：$hint',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in lines)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              line,
              style: TextStyle(color: ink, fontSize: 13, height: 1.6),
            ),
          ),
      ],
    );
  }

  Widget _retryButton(Color ink) {
    return SizedBox(
      height: 48,
      child: OutlinedButton(
        onPressed: _start,
        style: OutlinedButton.styleFrom(
          foregroundColor: ink,
          side: BorderSide(color: ink, width: 1.4),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
          ),
        ),
        child: const Text('重新获取二维码', style: TextStyle(fontSize: 15)),
      ),
    );
  }
}
