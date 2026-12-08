// 番茄扫码登录：拿二维码 → 设备上画出来 → 轮询扫码结果 → 换 cookie。
//
// 为什么墨水屏专版优先走这条路：
//   Kindle 上短信验证码登录是个对话框，而对话框依赖 DialogRoute 的淡入动画、
//   Overlay 插入和键盘焦点管理——墨水屏专版为了防残影全局 `TickerMode(false)`，
//   这一整套机制都不可靠（真机上反复出现「只弹输入法、看不到界面」）。
//   扫码登录把交互搬到手机上：设备这边只需要**画一张静态图片**，
//   不碰动画、不碰键盘、不碰对话框，是墨水屏最擅长的负载。
//
// 协议（实测于 2026-12，与短信登录同一套 passport 体系）：
//   POST /passport/web/get_qrcode/
//        query: aid=2503&language=zh&account_sdk_source=web 等
//        body:  aid=2503&language=zh&qrcode_index=0&qrcode_type=0&next=<url>
//        → data.qrcode    base64 编码的 PNG 图片（**不是**二维码字符串）
//        → data.token     轮询时要带上的令牌
//        → data.expire_time 过期时间戳（秒）
//        → data.copywriting 官方提示文案（要求用「抖音 APP」扫码）
//   POST /passport/web/check_qrconnect/
//        query: aid=2503&account_sdk_source=web&language=zh
//        body:  token=<token>&aid=2503&next=<url>
//        → data.status    "new"(未扫) / "scan"(已扫待确认) / "confirm"(已确认)
//        → 确认后响应里下发 Set-Cookie(sessionid)，即登录成功
//
// 两个坑，都是真机踩出来的：
//   1. `get_qrcode` 的 body 少了 `next` 会直接返回 error_code=3「缺少参数」，
//      query 里少了 `account_sdk_source=web` 也一样——两者缺一不可。
//   2. `qrcode` 是 base64 PNG。最初按「二维码字符串 + 本地 QR 编码器」实现是
//      错的，服务端已经渲染好了图，直接解码成字节流给 Image.memory 最省事，
//      也不必引入 qr_flutter（少一个依赖、少一份 CI 风险）。
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'app_log.dart';

/// 扫码登录服务。
///
/// 用法：
/// ```dart
/// final login = FanqieQrLogin();
/// final qr = await login.requestQrCode();   // 拿到 PNG 字节 + token
/// // ... 把 qr.imageBytes 用 Image.memory 画出来 ...
/// final ok = await login.waitForScan(qr);   // 等用户扫完
/// if (ok) cookie = login.cookie;
/// ```
class FanqieQrLogin {
  FanqieQrLogin({http.Client? client}) : _client = client ?? http.Client();

  static const _origin = 'https://fanqienovel.com';
  static const _aid = '2503';

  /// 扫码确认后 passport 会跳转回这个地址，接口把它当作必填参数。
  static const _next = 'https://fanqienovel.com';

  final http.Client _client;

  /// 登录成功后的 cookie（`k=v; k2=v2` 形式），可直接交给采集服务。
  String? cookie;

  /// 最近一次的人话错误。
  String? lastError;

  /// 轮询间隔。扫码确认通常发生在几秒内，2 秒一次既能及时响应，
  /// 又不会把 Kindle 的老网络栈压出超时。
  static const pollInterval = Duration(seconds: 2);

  /// 二维码有效期。服务端一般给 3-5 分钟，这里留 4 分钟就停止轮询，
  /// 让用户重新点一次，而不是对着一个必然失败的码干等。
  static const qrLifetime = Duration(minutes: 4);

  /// 请求一张新二维码。
  ///
  /// 返回 null 表示失败，原因见 [lastError]。
  Future<FanqieQrCode?> requestQrCode() async {
    lastError = null;
    cookie = null;
    final result = await _post(
      '/passport/web/get_qrcode/',
      _form({
        'aid': _aid,
        'language': 'zh',
        'qrcode_index': '0',
        'qrcode_type': '0',
        'next': _next,
      }),
    );
    if (result.errorCode != 0) {
      lastError = _describe(result.errorCode, result.description);
      return null;
    }
    final image = result.qrcode;
    final token = result.token;
    if (image == null || image.isEmpty || token == null || token.isEmpty) {
      AppLog.w('fanqie', '扫码接口返回了空二维码或空 token');
      lastError = '获取二维码失败，请重试';
      return null;
    }
    try {
      return FanqieQrCode(
        imageBytes: base64Decode(image),
        token: token,
        hint: result.copywritingHint,
        expiresAt: result.expireTime,
      );
    } on FormatException catch (error) {
      AppLog.w('fanqie', '二维码图片解码失败', error: error);
      lastError = '二维码图片损坏，请重试';
      return null;
    }
  }

  /// 轮询直到用户扫码确认，或超时/失败。
  ///
  /// 成功时 [cookie] 已填好，返回 true。
  /// [onScanned] 在检测到「已扫码但尚未确认」时回调一次，页面可以据此
  /// 把提示从「请用抖音 App 扫码」换成「已扫码，请在手机上确认」——
  /// 墨水屏重绘慢，状态文案能让用户知道设备还在等他。
  Future<bool> waitForScan(
    FanqieQrCode code, {
    Duration? timeout,
    void Function()? onScanned,
    /// 返回 true 表示应当停止轮询（页面已关闭 / 用户取消）。
    Future<bool> Function()? shouldStop,
  }) async {
    lastError = null;
    final deadline = DateTime.now().add(timeout ?? qrLifetime);
    var scanned = false;

    while (DateTime.now().isBefore(deadline)) {
      // 页面被关掉 / 用户点了取消时提前退出，别让轮询在后台空转。
      if (shouldStop != null && await shouldStop()) {
        lastError = '已取消';
        return false;
      }
      final result = await _post(
        '/passport/web/check_qrconnect/',
        _form({'token': code.token, 'aid': _aid, 'next': _next}),
      );

      // 确认成功后 passport 才下发 sessionid——以 cookie 为准，status 只做提示。
      if (result.errorCode == 0 && _applyCookies(result)) return true;

      switch (result.status) {
        case 'scan':
        case 'scanned':
          // 已扫码、待确认：只提示一次，不重复刷屏（墨水屏整屏刷新很贵）。
          if (!scanned) {
            scanned = true;
            onScanned?.call();
          }
        case 'confirm':
        case 'confirmed':
        case 'success':
          // 已确认但这一次响应没带 cookie（偶发），下一轮再取。
          break;
        case 'expired':
        case 'timeout':
        case 'invalid':
          lastError = '二维码已过期，请重新获取';
          return false;
        default:
          // 'new' 或未知状态：继续等。
          break;
      }

      // 服务端给了绝对过期时间就以它为准，避免对着死码空转。
      final expiresAt = code.expiresAt;
      if (expiresAt != null && DateTime.now().isAfter(expiresAt)) {
        lastError = '二维码已过期，请重新获取';
        return false;
      }
      await Future<void>.delayed(pollInterval);
    }
    lastError = '等待超时，请重新获取二维码';
    return false;
  }

  /// 把响应里的 Set-Cookie 落到 [cookie]。
  bool _applyCookies(_Result result) {
    final jar = result.cookies;
    if (jar.isEmpty) return false;
    final hasSession = jar.any(
      (c) =>
          const {'sessionid', 'sessionid_ss', 'sid_tt'}.contains(c.name) &&
          c.value.isNotEmpty,
    );
    if (!hasSession) return false;
    cookie = jar.map((c) => '${c.name}=${c.value}').join('; ');
    AppLog.i('fanqie', '扫码登录成功，已取得登录凭证');
    return true;
  }

  String _form(Map<String, String> fields) =>
      fields.entries.map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}').join('&');

  Future<_Result> _post(String path, String body) async {
    final uri = Uri.parse('$_origin$path').replace(
      queryParameters: const {
        'passport_jssdk_version': '3.0.16',
        'passport_jssdk_type': 'normal',
        'aid': _aid,
        'language': 'zh',
        // 缺了这个 get_qrcode 会直接返回「缺少参数」。
        'account_sdk_source': 'web',
      },
    );
    try {
      final response = await _client
          .post(
            uri,
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (Linux; Android 7.1.2; KFJWI) AppleWebKit/537.36 '
                      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
              'Referer': '$_origin/',
              'Origin': _origin,
              'Accept': 'application/json, text/plain, */*',
              'Content-Type': 'application/x-www-form-urlencoded',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        return _Result(
          errorCode: -1,
          description: '服务器返回异常（${response.statusCode}），请稍后重试',
        );
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      final data = decoded is Map ? decoded['data'] : null;
      final code = data is Map ? data['error_code'] : null;
      return _Result(
        errorCode: code is int ? code : -1,
        description: data is Map && data['description'] is String
            ? data['description'] as String
            : null,
        cookies: _parseSetCookie(response.headers['set-cookie']),
        qrcode: data is Map ? data['qrcode']?.toString() : null,
        token: data is Map ? data['token']?.toString() : null,
        status: data is Map ? data['status']?.toString() : null,
        copywritingHint: data is Map
            ? _plainHint(data['copywriting']?.toString())
            : null,
        expireTime: data is Map ? _epochSeconds(data['expire_time']) : null,
      );
    } on TimeoutException {
      return _Result(errorCode: -1, description: '网络超时，请检查网络后重试');
    } catch (error) {
      AppLog.w('fanqie', '扫码登录请求失败：$path', error: error);
      return _Result(errorCode: -1, description: '网络连接失败，请检查网络后重试');
    }
  }

  /// `copywriting` 是一段 JSON 字符串，里面夹着 `[color=red]...[/]` 标记。
  /// 墨水屏只需要一句能读的话，把标记剥掉、优先取 desc。
  static String? _plainHint(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final text = decoded['desc'] ?? decoded['title'];
        if (text is String && text.isNotEmpty) return _stripMarkup(text);
      }
    } on FormatException {
      // 不是 JSON 就当成纯文本处理。
    }
    return _stripMarkup(raw);
  }

  static String _stripMarkup(String text) =>
      text.replaceAll(RegExp(r'\[/?[^\]]*\]'), '').trim();

  static DateTime? _epochSeconds(Object? value) {
    final seconds = value is int ? value : int.tryParse('${value ?? ''}');
    if (seconds == null || seconds <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  }

  /// 从 Set-Cookie 头取出登录 cookie（与短信登录共用同一套解析规则）。
  List<_Cookie> _parseSetCookie(String? header) {
    if (header == null || header.isEmpty) return const [];
    final out = <_Cookie>[];
    for (final raw in _splitSetCookieHeader(header)) {
      final first = raw.split(';').first.trim();
      final eq = first.indexOf('=');
      if (eq <= 0) continue;
      final name = first.substring(0, eq).trim();
      final value = first.substring(eq + 1).trim();
      if (value.isEmpty) continue;
      if (const {
        'sessionid',
        'sessionid_ss',
        'sid_tt',
        'sid_guard',
      }.contains(name)) {
        out.add(_Cookie(name, value));
      }
    }
    return out;
  }

  /// http 包把多行 Set-Cookie 拼成一行，而 Expires 里本身含逗号，不能直接切。
  List<String> _splitSetCookieHeader(String header) {
    final pieces = header.split(',');
    final out = <String>[];
    final buffer = StringBuffer();
    for (final piece in pieces) {
      final trimmed = piece.trim();
      final startsNew = RegExp(r'^[A-Za-z0-9_-]+=').hasMatch(trimmed);
      if (startsNew && buffer.isNotEmpty) {
        out.add(buffer.toString());
        buffer.clear();
      }
      if (buffer.isNotEmpty) buffer.write(', ');
      buffer.write(trimmed);
    }
    if (buffer.isNotEmpty) out.add(buffer.toString());
    return out;
  }

  /// 把 passport 的错误码翻成人话。
  String _describe(int code, String? description) {
    final local = switch (code) {
      3 => '接口参数不完整，请反馈此问题',
      7 => '请求过于频繁，请稍后再试',
      22 => '应用标识无效，请反馈此问题',
      _ => null,
    };
    if (local != null) return local;
    if (description != null && description.isNotEmpty) return description;
    return '获取二维码失败（错误码 $code）';
  }
}

/// 一张待扫码的二维码。
class FanqieQrCode {
  const FanqieQrCode({
    required this.imageBytes,
    required this.token,
    this.hint,
    this.expiresAt,
  });

  /// 服务端渲染好的二维码 PNG 字节，直接交给 `Image.memory` 画。
  final List<int> imageBytes;

  /// 轮询扫码结果时带的令牌。
  final String token;

  /// 官方提示文案（已剥掉颜色标记），例如「请使用抖音 APP 扫码验证」。
  final String? hint;

  /// 服务端给的过期时刻，null 表示没给。
  final DateTime? expiresAt;
}

class _Cookie {
  const _Cookie(this.name, this.value);
  final String name;
  final String value;
}

class _Result {
  _Result({
    required this.errorCode,
    this.description,
    this.cookies = const [],
    this.qrcode,
    this.token,
    this.status,
    this.copywritingHint,
    this.expireTime,
  });

  final int errorCode;
  final String? description;
  final List<_Cookie> cookies;

  /// base64 编码的 PNG。
  final String? qrcode;
  final String? token;
  final String? status;
  final String? copywritingHint;
  final DateTime? expireTime;
}
