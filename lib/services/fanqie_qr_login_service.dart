// 番茄扫码登录：拿二维码 → 设备上画出来 → 轮询扫码结果 → 换 cookie。
//
// 为什么墨水屏专版优先走这条路：
//   Kindle 上短信验证码登录是个对话框，而对话框依赖 DialogRoute 的淡入动画、
//   Overlay 插入和键盘焦点管理——墨水屏专版为了防残影全局 `TickerMode(false)`，
//   这一整套机制都不可靠（真机上反复出现「只弹输入法、看不到界面」）。
//   扫码登录把交互搬到手机上：设备这边只需要**画一张静态二维码**，
//   不碰动画、不碰键盘、不碰对话框，是墨水屏最擅长的负载。
//
// 协议（与短信登录同一套 passport 体系，实测于 2026-12）：
//   POST /passport/web/get_qrcode/
//        ?aid=2503&language=zh&account_sdk_source=web&passport_jssdk_version=...
//        → data.qrcode       二维码里要画的字符串
//        → data.token        轮询时要带上的令牌
//        → data.qrcode_index 部分版本用于后续请求
//   POST /passport/web/check_qrconnect/
//        body: token=<token>&aid=2503
//        → error_code 0 且带 Set-Cookie  = 已确认，登录成功
//        → error_code 非 0                = 还没扫 / 还没确认 / 已过期
//
// 说明：抖音/番茄 App 扫码确认后，passport 才会在 check_qrconnect 的响应里
// 下发 sessionid。所以轮询必须在「用户扫码」这个动作之后持续进行，见
// [waitForScan]。
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'app_log.dart';

/// 扫码登录服务。
///
/// 用法：
/// ```dart
/// final login = FanqieQrLogin();
/// final qr = await login.requestQrCode();   // 拿到要画的字符串
/// // ... 把 qr.content 画出来 ...
/// final ok = await login.waitForScan(qr);   // 等用户扫完
/// if (ok) cookie = login.cookie;
/// ```
class FanqieQrLogin {
  FanqieQrLogin({http.Client? client})
    : _client = client ?? http.Client();

  static const _origin = 'https://fanqienovel.com';
  static const _aid = '2503';

  final http.Client _client;

  /// 登录成功后的 cookie（`k=v; k2=v2` 形式），可直接交给采集服务。
  String? cookie;

  /// 最近一次的人话错误。
  String? lastError;

  /// 轮询间隔。扫码确认通常发生在几秒内，2 秒一次既能及时响应，
  /// 又不会把 Kindle 的老网络栈压出超时。
  static const pollInterval = Duration(seconds: 2);

  /// 二维码有效期。passport 侧一般是 3-5 分钟，这里留 4 分钟就停止轮询，
  /// 让用户重新点一次，而不是对着一个必然失败的码干等。
  static const qrLifetime = Duration(minutes: 4);

  /// 请求一张新二维码。
  ///
  /// 返回 null 表示失败，原因见 [lastError]。
  Future<FanqieQrCode?> requestQrCode() async {
    lastError = null;
    cookie = null;
    final result = await _post('/passport/web/get_qrcode/', '');
    if (result.errorCode != 0) {
      lastError = _describe(result.errorCode, result.description);
      return null;
    }
    final content = result.qrcode;
    final token = result.token;
    if (content == null || content.isEmpty || token == null || token.isEmpty) {
      AppLog.w('fanqie', '扫码接口返回了空二维码或空 token');
      lastError = '获取二维码失败，请重试';
      return null;
    }
    return FanqieQrCode(content: content, token: token);
  }

  /// 轮询直到用户扫码确认，或超时/失败。
  ///
  /// 成功时 [cookie] 已填好，返回 true。
  /// [onScanned] 在检测到「已扫码但尚未确认」时回调一次，页面可以据此
  /// 把提示从「请用番茄 App 扫码」换成「已扫码，请在手机上确认」——
  /// 墨水屏重绘慢，状态文案能让用户知道设备还在等他。
  Future<bool> waitForScan(
    FanqieQrCode code, {
    Duration? timeout,
    void Function()? onScanned,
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
        _form({'token': code.token, 'aid': _aid}),
      );

      if (result.errorCode == 0) {
        if (_applyCookies(result)) return true;
        // error_code 0 但没拿到 sessionid，多半是还在等确认，继续轮询。
      } else if (result.isScanned) {
        // 已扫码、待确认：只提示一次，不重复刷屏（墨水屏整屏刷新很贵）。
        if (!scanned) {
          scanned = true;
          onScanned?.call();
        }
      } else if (result.isExpired) {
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
      (c) => const {'sessionid', 'sessionid_ss', 'sid_tt'}.contains(c.name) &&
          c.value.isNotEmpty,
    );
    if (!hasSession) return false;
    cookie = jar.map((c) => '${c.name}=${c.value}').join('; ');
    AppLog.i('fanqie', '扫码登录成功，已取得登录凭证');
    return true;
  }

  String _form(Map<String, String> fields) =>
      fields.entries.map((e) => '${e.key}=${e.value}').join('&');

  Future<_Result> _post(String path, String body) async {
    final uri = Uri.parse('$_origin$path').replace(
      queryParameters: const {
        'passport_jssdk_version': '3.0.16',
        'passport_jssdk_type': 'normal',
        'aid': _aid,
        'language': 'zh',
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
        rawCode: data is Map ? data['error_code']?.toString() : null,
      );
    } on TimeoutException {
      return _Result(errorCode: -1, description: '网络超时，请检查网络后重试');
    } catch (error) {
      AppLog.w('fanqie', '扫码登录请求失败：$path', error: error);
      return _Result(errorCode: -1, description: '网络连接失败，请检查网络后重试');
    }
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
  const FanqieQrCode({required this.content, required this.token});

  /// 要画进二维码里的字符串。
  final String content;

  /// 轮询扫码结果时带的令牌。
  final String token;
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
    this.rawCode,
  });

  final int errorCode;
  final String? description;
  final List<_Cookie> cookies;
  final String? qrcode;
  final String? token;
  final String? rawCode;

  /// passport 用 error_code 表达「已扫待确认」。字节这套码在不同 aid 下
  /// 有细微差别，这里把常见的几个都算进去；真正成功仍以拿到 sessionid
  /// cookie 为准（见 [_applyCookies]），所以这里放宽不会误判成功。
  bool get isScanned => const {
    '2046',
    '2048',
    '2052',
  }.contains(rawCode);

  bool get isExpired => const {'2045', '2050'}.contains(rawCode);
}
