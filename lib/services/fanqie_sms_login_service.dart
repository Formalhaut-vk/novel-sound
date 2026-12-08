import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'app_log.dart';

/// 番茄短信验证码登录（passport web SDK，纯 HTTP，不依赖 WebView）。
///
/// 为什么不用内嵌 WebView：Kindle 的 WebView 是裁剪过的 Silk 引擎，番茄登录页
/// 依赖三个字节风控 SDK（sdk-glue / runtime / secsdk），在老引擎上直接白屏。
/// 验证码登录的协议本身是纯 HTTP：不渲染页面，只发短信、收验证码、换 cookie。
///
/// 协议（实测于 2026-12）：
///   POST /passport/web/send_code/
///        ?passport_jssdk_version=3.0.16&passport_jssdk_type=normal
///        &aid=2503&language=zh&account_sdk_source=web
///        body: mix_mode=1&mobile=<混淆手机号>&type=3731&is6Digits=1&fixed_mix_mode=1
///   POST /passport/web/sms_login/
///        body: mix_mode=1&mobile=<混淆手机号>&code=<混淆验证码>
///   → 成功后响应头带 Set-Cookie（sessionid / sessionid_ss / sid_tt），
///     这正是本地后端 /api/v1/account/fanqie/* 需要的凭证。
///
/// 两个容易踩空的点：
///   1. `aid=2503` 是番茄小说的应用 ID，缺了会返回 error_code 22「非法应用」。
///   2. `mobile` 和 `code` 都被混淆：UTF-8 字节逐个 XOR 0x05 后转小写 hex，
///      手机号还要带国家码前缀，形如 "+86 13800138000"。
class FanqieSmsLogin {
  FanqieSmsLogin({http.Client? client}) : _client = client ?? http.Client();

  static const _origin = 'https://fanqienovel.com';
  static const _aid = '2503';
  static const _loginPage = '$_origin/main/writer/login';

  final http.Client _client;

  /// 登录成功后拿到的 cookie（`k=v; k2=v2` 形式）。
  String? cookie;

  /// 最近一次请求的人话错误。
  String? lastError;

  /// 手机号格式校验：番茄只接受中国大陆 11 位手机号，别的号码发出去
  /// 要么被服务端判非法、要么白等一条不会到达的短信。前置拦掉比等接口
  /// 返回错误码快得多，也给用户一句能立刻改的提示。
  static bool isValidPhone(String phone) =>
      RegExp(r'^1[3-9]\d{9}$').hasMatch(phone.replaceAll(RegExp(r'[^0-9]'), ''));

  Future<bool> sendCode(String phone, {String? countryCode}) async {
    lastError = null;
    if (!isValidPhone(phone)) {
      lastError = '请输入正确的 11 位手机号';
      return false;
    }
    final body = _form({
      'mix_mode': '1',
      'mobile': _obfuscate(_normalizePhone(phone, countryCode)),
      'type': '3731',
      'is6Digits': '1',
      'fixed_mix_mode': '1',
    });
    final result = await _post('/passport/web/send_code/', body);
    if (result.errorCode != 0) {
      lastError = _describe(result.errorCode, result.description);
      return false;
    }
    return true;
  }

  /// 用短信验证码登录。成功时 [cookie] 会被填上。
  Future<bool> login(String phone, String code, {String? countryCode}) async {
    lastError = null;
    if (!isValidPhone(phone)) {
      lastError = '请输入正确的 11 位手机号';
      return false;
    }
    if (!RegExp(r'^\d{4,6}$').hasMatch(code.replaceAll(RegExp(r'[^0-9]'), ''))) {
      lastError = '请输入短信里的验证码';
      return false;
    }
    final body = _form({
      'mix_mode': '1',
      'mobile': _obfuscate(_normalizePhone(phone, countryCode)),
      // 验证码同样要先洗掉非数字：用户在短信里复制时常带上空格或换行，
      // 直接混淆进去会让服务端判「格式不对」，而不是「验证码错误」。
      'code': _obfuscate(code.replaceAll(RegExp(r'[^0-9]'), '')),
      'type': '3731',
      'is6Digits': '1',
      'fixed_mix_mode': '1',
    });
    final result = await _post('/passport/web/sms_login/', body);
    if (result.errorCode != 0) {
      final code0 = result.errorCode;
      lastError = _describe(code0, result.description);
      // 3052 / 3053 是验证码本身的问题：清掉旧 cookie，避免把半截登录态
      // 带给后端；用户重填验证码即可继续，不需要重发短信。
      if (code0 == 3052 || code0 == 3053) cookie = null;
      return false;
    }
    final jar = result.cookies;
    if (jar.isEmpty) {
      lastError = '登录成功但未取得登录凭证，请重试';
      return false;
    }
    cookie = jar
        .map((c) => '${c.name}=${c.value}')
        .join('; ');
    // 后端只认这三个之一，缺了说明拿到的不是完整登录态。
    final hasSession = jar.any(
      (c) => const {'sessionid', 'sessionid_ss', 'sid_tt'}.contains(c.name) &&
          c.value.isNotEmpty,
    );
    if (!hasSession) {
      lastError = '未取得有效登录态（缺少 sessionid）';
      cookie = null;
      return false;
    }
    return true;
  }

  /// 手机号统一成番茄要的形式："+86 13800138000"。
  ///
  /// 番茄用空格分隔国家码与号码，而不是常见的 "+8613800138000"。
  String _normalizePhone(String phone, String? countryCode) {
    final digits = phone.replaceAll(RegExp(r'[^0-9]'), '');
    final cc = countryCode ?? _guessCountryCode(phone);
    return '+$cc $digits';
  }

  String _guessCountryCode(String phone) {
    final trimmed = phone.trim();
    if (trimmed.startsWith('+')) {
      final rest = trimmed.substring(1);
      // 中国大陆是 +86，其余按 1 位国家码猜太冒险，默认 86。
      return rest.startsWith('86') ? '86' : '86';
    }
    return '86';
  }

  /// passport 的字段混淆：UTF-8 字节逐个 XOR 0x05，再转小写 hex。
  static String _obfuscate(String value) {
    final bytes = utf8.encode(value);
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write((b ^ 0x05).toRadixString(16));
    }
    return sb.toString();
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
      // 墨水屏设备的网络栈经常在域名解析或 TLS 握手上卡住且不会主动失败，
      // 不设上限就会一直停在「发送中…」。15 秒是能容忍的上限：正常 1-3 秒
      // 内就该返回，超时给一句能行动的提示，比无限等好。
      final response = await _client
          .post(
            uri,
            headers: const {
              'User-Agent':
                  'Mozilla/5.0 (Linux; Android 7.1.2; KFJWI) AppleWebKit/537.36 '
                      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
              'Referer': '$_origin/main/writer/login',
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
      final description = data is Map ? data['description'] : null;
      return _Result(
        errorCode: code is int ? code : -1,
        description: description is String ? description : null,
        cookies: _parseSetCookie(response.headers['set-cookie']),
      );
    } on TimeoutException {
      return _Result(
        errorCode: -1,
        description: '网络超时，请检查网络后重试',
      );
    } catch (error) {
      // 原始异常串（SocketException / HandshakeException 等）对用户没有
      // 任何意义，只会把技术噪音当成失败原因显示出来。统一翻成可行动的
      // 一句话，原文只进日志。
      AppLog.w('fanqie', '验证码登录请求失败：$path', error: error);
      return _Result(
        errorCode: -1,
        description: '网络连接失败，请检查网络后重试',
      );
    }
  }

  /// 从 Set-Cookie 响应头里取出登录 cookie。
  ///
  /// 字节的 passport 会把 sessionid 放在多个 host 上（fanqienovel.com /
  /// .snssdk.com）。http 包把多行 Set-Cookie 用逗号拼成了一行，而 cookie 的
  /// Expires 属性里本身就有逗号，所以不能简单按逗号切。这里按「每条 cookie
  /// 都以 name=value 开头」来还原：逗号后紧跟属性名=值且不像日期的，就是新
  /// 一条 cookie 的开头，否则它只是 Expires 里的逗号。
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
      if (const {'sessionid', 'sessionid_ss', 'sid_tt', 'sid_guard'}.contains(name)) {
        out.add(_Cookie(name, value));
      }
    }
    return out;
  }

  /// 把合并后的 Set-Cookie 头还原成一条条 cookie。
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

  /// 把字节的错误码翻成人话。
  ///
  /// 已知错误码优先用本地中文话术：字节的 `description` 常是英文短句
  /// （"invalid parameter"、"user not exist"）或干脆空串，直接显示出来
  /// 比「验证码不正确」难懂得多。只有本地没有对应码时才回退到服务端描述。
  String _describe(int code, String? description) {
    final local = switch (code) {
      7 => '请求过于频繁，请稍后再试',
      22 => '应用标识无效，请反馈此问题',
      3052 => '验证码不正确',
      3053 => '验证码已过期，请重新获取',
      3054 => '该手机号暂未注册番茄账号',
      3055 => '手机号格式不正确',
      3122 => '请求过于频繁，请稍后再试',
      _ => null,
    };
    if (local != null) return local;
    if (description != null && description.isNotEmpty) return description;
    return '登录失败（错误码 $code）';
  }

  void dispose() => _client.close();
}

class _Cookie {
  _Cookie(this.name, this.value);
  final String name;
  final String value;
}

class _Result {
  _Result({
    required this.errorCode,
    this.description,
    this.cookies = const [],
  });
  final int errorCode;
  final String? description;
  final List<_Cookie> cookies;
}
