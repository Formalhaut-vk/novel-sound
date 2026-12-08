import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class DramaFeaturePreferences {
  DramaFeaturePreferences._();

  static final instance = DramaFeaturePreferences._();
  static const _key = 'drama_feature_enabled';

  /// 本构建只保留小说与漫画：短剧 / 漫剧 / 视频 / 有声漫画 / 听书 一律不放行。
  /// `visible` 恒为 false —— 上游把可见性当总开关，这里直接焊死，
  /// 设置里的开关也就不再提供（见 [setEnabled]）。
  static bool get visible => false;

  static bool allowsKind(String? kind) =>
      kind == 'book' || kind == 'ugc' || kind == 'manga';

  static bool allowsLabel(String label) =>
      const {'小说', '短篇', '推荐', '漫画'}.contains(label.trim());

  final ValueNotifier<bool> enabled = ValueNotifier(false);

  void load(SharedPreferences preferences) {
    enabled.value = false;
  }

  /// 开关已焊死：保留方法签名以免调用方编译失败，但不再真正落盘。
  Future<void> setEnabled(bool value) async {
    enabled.value = false;
  }
}
