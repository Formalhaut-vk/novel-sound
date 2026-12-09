// 把日志「传到一台我能看的服务器」，而不是让用户自己找文件、再想办法发出来。
//
// ## 为什么需要这个
//
// 墨水屏上的问题几乎都只能靠真机日志解释：`路由push首帧：29133ms` 这一行
// 直接指出了根因（等帧，不是渲染慢）。但让用户在 Kindle 上找到导出的 TXT、
// 再想办法传出来，几乎不可能——那台设备没有文件管理器，也没有微信。
//
// 所以「上传」必须是 App 内的一个按钮：打包 → POST → 得到一个可复查的编号。
//
// ## 设计取舍
//
//   - **地址不写死**：服务可能部署在任意地方，写死就成了「改了服务就得发版」。
//     用户在设置里填一次，存在 SharedPreferences，长期有效。
//   - **上传失败不静默**：网络不通、地址错、token 错，都必须原样告诉用户，
//     否则「我明明点了上传」会变成第二个迷。
//   - **不带敏感内容**：只传日志文本与最基本的设备/版本标识；不给任何账号
//     信息、cookie、书架内容。日志本身由 AppLog 记录，出问题的行都在里面。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, SocketException;

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../app_log.dart';

/// 上传时附带的版本号。
///
/// 故意不 import `pages/about_page.dart`：服务层不该依赖 UI 页面，否则
/// about → settings → log_viewer → 本文件 会绕成一个环，Dart 虽然容忍
/// 循环 import，但构建顺序会变得不可预测。这里是第二份来源，需要与
/// `AboutPage.versionText` 一起改——`test/about_version_test.dart` 已经在
/// 校验 about 那一份与 pubspec 一致，改动时一并更新即可。
const _appVersion = '1.0.207 (212)';

/// 上传结果。成功时带回服务端分配的文件名，方便用户回来说「我传的是第几份」。
class LogUploadResult {
  const LogUploadResult.success(this.remoteName) : error = null;
  const LogUploadResult.failure(this.error) : remoteName = null;

  final String? remoteName;
  final String? error;

  bool get ok => error == null;
}

/// 日志上传的地址、凭据与载荷构造。
///
/// 地址与 token 存在本地偏好里，由设置页写入；没有配置时上传入口直接给出
/// 「先填地址」的明确提示，而不是发一个注定失败的请求。
class LogUploader {
  LogUploader({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  static const urlKey = 'log_upload_url';
  static const tokenKey = 'log_upload_token';
  static const lastResultKey = 'log_upload_last';

  /// 与 [urlKey] 一致的服务端默认值；留空表示「还没配」。
  static String _url = '';
  static String _token = '';

  static String get url => _url;
  static String get token => _token;
  static bool get configured => _url.trim().isNotEmpty;

  /// 启动时读一次，之后内存里就能同步取用（上传按钮要立刻判断可用性）。
  static Future<void> load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      _url = sp.getString(urlKey) ?? '';
      _token = sp.getString(tokenKey) ?? '';
    } catch (error, stack) {
      // 读偏好失败只意味着「上传暂时不可用」，不该拖住启动。
      AppLog.w('logup', '读取日志上传配置失败', error: error, stack: stack);
    }
  }

  static Future<void> save({required String url, String token = ''}) async {
    _url = url.trim();
    _token = token.trim();
    final sp = await SharedPreferences.getInstance();
    await sp.setString(urlKey, _url);
    await sp.setString(tokenKey, _token);
  }

  /// 上一次上传的结果（文件名或错误），给设置页回显用——墨水屏上 SnackBar
  /// 一闪而过，用户往往没看清。
  static Future<String?> lastResult() async {
    try {
      final sp = await SharedPreferences.getInstance();
      return sp.getString(lastResultKey);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _remember(String value) async {
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setString(lastResultKey, value);
    } catch (_) {
      // 仅用于回显，写失败无所谓。
    }
  }

  /// 上传一份导出的日志快照。
  ///
  /// [text] 由调用方用 [LogExportSnapshot] / [CombinedLogExportSnapshot] 生成，
  /// 这样「导出到文件」和「上传到服务器」用的是同一份内容，不会出现两种口径。
  Future<LogUploadResult> upload({
    required String text,
    required String fileName,
    String note = '',
  }) async {
    final target = _url.trim();
    if (target.isEmpty) {
      return const LogUploadResult.failure('还没有填写日志上传地址');
    }
    final uri = Uri.tryParse(target);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return const LogUploadResult.failure('上传地址格式不对，应以 http:// 或 https:// 开头');
    }

    final payload = <String, dynamic>{
      'device': _deviceLabel(),
      'app': 'fqapp-eink',
      'version': _appVersion,
      'note': note,
      'fileName': fileName,
      'text': text,
    };

    try {
      final response = await _client
          .post(
            uri,
            headers: {
              'content-type': 'application/json; charset=utf-8',
              if (_token.trim().isNotEmpty)
                'authorization': 'Bearer ${_token.trim()}',
            },
            body: utf8.encode(jsonEncode(payload)),
          )
          .timeout(const Duration(seconds: 30));

      if (response.statusCode != 200) {
        final detail = _briefError(response.body);
        AppLog.w('logup', '上传失败 HTTP ${response.statusCode}: $detail');
        final message = '服务器返回 ${response.statusCode}${detail.isEmpty ? '' : '：$detail'}';
        await _remember(message);
        return LogUploadResult.failure(message);
      }

      final body = jsonDecode(utf8.decode(response.bodyBytes));
      final name = body is Map ? body['name']?.toString() : null;
      final shown = name ?? '已收到';
      AppLog.i('logup', '日志上传成功：$shown（${utf8.encode(text).length} 字节）');
      await _remember('已上传：$shown');
      return LogUploadResult.success(shown);
    } on TimeoutException {
      const message = '上传超时，请检查网络或换一个地址';
      await _remember(message);
      return const LogUploadResult.failure(message);
    } on SocketException catch (error) {
      final message = '连不上服务器：${error.message}';
      AppLog.w('logup', '日志上传网络错误', error: error);
      await _remember(message);
      return LogUploadResult.failure(message);
    } catch (error, stack) {
      final message = '上传失败：$error';
      AppLog.w('logup', '日志上传异常', error: error, stack: stack);
      await _remember(message);
      return LogUploadResult.failure(message);
    }
  }

  /// 设备标识只用于「这几份日志来自同一台机器」，不含任何可识别个人的信息。
  ///
  /// 墨水屏排查里最有用的恰恰是「同一台设备换版本前后」的对比，所以哪怕只有
  /// 系统名 + 屏幕尺寸也值得带上。
  static String _deviceLabel() {
    final os = Platform.operatingSystem;
    final version = Platform.operatingSystemVersion;
    // 系统版本字符串在安卓上很长（含内核摘要），只留前两段。
    final short = version.split(' ').take(1).join(' ');
    return '$os $short';
  }

  /// 服务端返回的错误体可能是一整页 JSON，截断到一句能读的话。
  static String _briefError(String body) {
    if (body.isEmpty) return '';
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] != null) {
        return decoded['error'].toString();
      }
    } catch (_) {
      // 不是 JSON 就当纯文本处理。
    }
    final oneLine = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return oneLine.length > 160 ? '${oneLine.substring(0, 160)}…' : oneLine;
  }

  void dispose() => _client.close();
}
