// 墨水屏设备上「点了之后反应很慢 / 点了 UI 不出来」的两件事：
// 一是诊断，二是催帧。
//
// ## 为什么需要催帧
//
// 墨水屏专版在 [main.dart] 里用 `TickerMode(enabled: false)` 全局停掉了动画
// （Kindle 是纯 CPU 光栅化，逐帧动画又慢又留残影）。副作用是：没有任何
// AnimationController 在跑，框架就不会主动排新帧；而墨水屏控制器只在收到
// 新帧时才刷新屏幕。于是一次 `Navigator.push` 虽然真的把页面插进去了，
// 屏幕上却还是上一页的样子——用户看到的是「点了没反应」，接着在那块
// 「空白」上继续点，自然什么也点不到。
//
// 阅读器里早已用了 `WidgetsBinding.instance.ensureVisualUpdate()` 解决同类
// 问题（见 reader_page_navigation.dart），但那只覆盖阅读器。这里把同样的
// 处理放到所有导航上。
//
// ## 为什么需要计时
//
// 催帧能让画面出来，但「特别慢」仍需量化。这里分三段打点，日志统一走
// `ui` tag，与切 tab 的埋点同源：
//
//   tap   → push 调用（点击回调里有没有同步重活）
//   push  → 目标页首帧（路由插入 + 页面构建 + 布局 + 光栅化）
import 'dart:async';

import 'package:flutter/widgets.dart';

import 'app_log.dart';

/// 包一层 [Navigator.push]：催一次帧，并记录导航各段耗时。
///
/// [label] 只用于日志可读性，建议写页面名或入口名。
Future<T?> pushProbed<T>(
  BuildContext context,
  Route<T> route, {
  required String label,
  Stopwatch? clock,
}) {
  final watch = clock ?? (Stopwatch()..start());
  final result = Navigator.of(context).push<T>(route);
  nudgeFrame();
  AppLog.i('ui', '$label：点击→push ${watch.elapsedMilliseconds}ms');
  // 首帧之后的回调即「页面已经画出来了」；再记一次总时长。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    AppLog.i('ui', '$label：点击→首帧 ${watch.elapsedMilliseconds}ms');
  });
  return result;
}

/// 包一层 [Navigator.pop]：回来后同样催帧。
///
/// 返回上一页时旧页面一直挂着（只是被新页盖住），没有动画就不会重绘，
/// 墨水屏会停在「新页已经消失、旧页还没画」的中间状态。
///
/// 注意：Dart 不允许位置参数和命名参数混用，这里 `result` 用命名参数
/// `result`，调用方写 `popProbed(context, result: x, label: 'y')`。
void popProbed<T>(BuildContext context, {T? result, String? label}) {
  Navigator.of(context).pop<T>(result);
  nudgeFrame();
  if (label != null) AppLog.i('ui', '$label：pop 返回到上一页');
}

/// 请求一帧，并在首帧之后再催一次。
///
/// 墨水屏的整屏刷新有延迟，只催一次容易停在「新内容已渲染、屏幕还没换」
/// 的中间状态，所以首帧回调里再催一次。
void nudgeFrame() {
  WidgetsBinding.instance
    ..ensureVisualUpdate()
    ..addPostFrameCallback((_) {
      WidgetsBinding.instance.ensureVisualUpdate();
    });
}

/// 在点击回调最开始调用一次，得到贯穿整个导航的秒表。
///
/// 单独抽出来是为了让「点击发生」和「push 发生」之间可能的同步阻塞
/// （比如点击处理里先读了一次磁盘）也能被算进总时长。
Stopwatch startTapClock() => Stopwatch()..start();

/// 挂在 `MaterialApp.navigatorObservers` 上，覆盖**所有**路由变化。
///
/// 这是催帧的主保险：不管哪个页面用什么方式跳转（`Navigator.push`、
/// `showDialog`、`showModalBottomSheet`、命名路由），只要路由栈变了就催一帧。
/// 逐入口单独改容易漏，这里一次覆盖。
class EinkFrameNudgeObserver extends NavigatorObserver {
  /// 每次路由变化都重新计时的秒表。
  ///
  /// 早先的实现只在 `didPush` 里 reset，导致 `didPop` 打出来的是「上一次
  /// 路由变化到这次 pop」的间隔——用户在一页上停了 50 秒，日志就记
  /// `路由pop:50675ms`，看起来像 pop 花了 50 秒，完全是误导。现在
  /// `didPop` 自己也 reset，并且用独立秒表量「pop → 上一页首帧」。
  final Stopwatch _clock = Stopwatch();
  final Stopwatch _popClock = Stopwatch();

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _clock
      ..reset()
      ..start();
    // 首帧后记录「push 到首帧」的间隔；再催一帧确保墨水屏真的换画面。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ms = _clock.elapsedMilliseconds;
      _clock.reset();
      WidgetsBinding.instance.ensureVisualUpdate();
      AppLog.i('ui', '路由push首帧：${ms}ms（${route.settings.name ?? route.runtimeType}）');
    });
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _clock.reset();
    _popClock
      ..reset()
      ..start();
    // 墨水屏上 TickerMode(false) 让没有任何东西排帧，`ensureVisualUpdate()`
    // 只保证「下一帧会被安排」。如果这一次没赶上，秒表就会一直走，日志里
    // 打出 `路由pop：11482ms` 这种数字——看起来像 pop 花了 11 秒，实际是
    // 一直在等一个永远不会自己到来的帧。
    //
    // 连续催两次：一次立刻、一次在微任务之后。第二次能覆盖「第一次催帧时
    // 路由栈还没稳定」的情况。
    WidgetsBinding.instance.ensureVisualUpdate();
    scheduleMicrotask(() {
      WidgetsBinding.instance.ensureVisualUpdate();
    });
    // 真正要量的是「退回上一页后，上一页多久重新画出来」。上一页的
    // State 一直挂着，pop 触发的重建才是慢的来源，与 pop 调用本身无关。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ms = _popClock.elapsedMilliseconds;
      _popClock.reset();
      WidgetsBinding.instance.ensureVisualUpdate();
      // 超过 1 秒的 pop 值得单独标出来，方便和「真的卡了」区分。
      final tag = ms > 1000 ? '（偏慢）' : '';
      AppLog.i('ui', '路由pop首帧：${ms}ms$tag（退回 ${previousRoute?.settings.name ?? previousRoute?.runtimeType ?? "?"}）');
    });
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    _clock.reset();
    WidgetsBinding.instance.ensureVisualUpdate();
    AppLog.i('ui', '路由replace：已完成');
  }
}
