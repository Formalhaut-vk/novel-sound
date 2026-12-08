import 'dart:io' show Platform, stderr;

import 'services/tablet_preferences.dart';
import 'widgets/tablet_layout.dart';
import 'widgets/liquid_theme_reveal.dart';
import 'services/audio_downloader.dart';
import 'widgets/desktop_app_frame.dart';
import 'widgets/desktop_shell_scope.dart';
import 'services/native_player.dart';
import 'services/desktop_platform.dart';
import 'services/platform_channel.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart'
    show LicenseRegistry, LicenseEntryWithLineBreaks;
import 'package:flutter/services.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import 'dart:async';
import 'dart:convert';

import 'services/core_library_manager.dart';
import 'src/rust/frb_generated.dart';

import 'services/linux_platform.dart';
import 'services/ios_platform.dart';

import 'pages/api_service_page.dart';
import 'pages/audio_page.dart';
import 'pages/cached_books_page.dart';
import 'pages/library_page.dart';
import 'pages/mine_page.dart';
import 'pages/theme_page.dart';
import 'services/app_log.dart';
import 'services/nav_probe.dart';
import 'services/frame_stats.dart';
import 'services/shell_visibility.dart';
import 'services/app_theme.dart';
import 'services/app_theme_style.dart';
import 'services/appearance_prewarm.dart';
import 'services/app_style_tokens.dart';
import 'services/ai_reading/ai_controller.dart';
import 'services/sync/multi_device_sync_service.dart';
import 'services/audio_download_store.dart';
import 'services/audio_floating_routes.dart';
import 'services/drama_cache_preferences.dart';
import 'services/audio_preferences.dart';
import 'services/drama_feature_preferences.dart';
import 'services/player_panel_preferences.dart';
import 'services/player_preferences.dart';
import 'services/pip_service.dart';
import 'services/player_layout_preferences.dart';
import 'services/backend_service.dart';
import 'services/boss_key_preferences.dart';
import 'services/boss_key_service.dart';
import 'services/playback_hotkey_service.dart';
import 'services/network_proxy_preferences.dart';
import 'services/digg_store.dart';
import 'services/legacy_encrypted_hive_migration.dart';
import 'services/drama_channel_preferences.dart';
import 'services/drama_downloader.dart';
import 'services/drama_download_store.dart';
import 'services/fair_memory.dart';
import 'services/connectivity_status.dart';
import 'services/haptic_preferences.dart';
import 'services/library_store.dart';
import 'services/legacy_ui_notice.dart';
import 'services/player_style_config.dart';
import 'services/short_series_font_scale.dart';
import 'services/playlet_share.dart';
import 'services/poster_cache.dart';
import 'services/shelf_group_store.dart';
import 'services/shelf_store.dart';
import 'services/shelf_view_store.dart';
import 'services/secure_key_provider.dart';
import 'services/startup_failure.dart';
import 'services/swipe_guide_store.dart';
import 'services/third_party_licenses.dart';
import 'widgets/lazy_indexed_stack.dart';
import 'widgets/app_ui/app_ui_scope.dart';
import 'widgets/dock_auto_hide.dart';
import 'widgets/shell_dock.dart';
import 'widgets/home/home_design.dart';
import 'widgets/home/home_skeleton.dart';
import 'widgets/home/classic_home_skeleton.dart';

Future<void> main() async {
  // 绑定初始化与 runApp 必须处在同一个 Zone：此前 `ensureInitialized` 在
  // Zone 外、`runApp` 在 `runZonedGuarded` 里，Flutter 每次冷启动都会断言
  // 「Zone mismatch」并把它当成框架异常抛出来（真机 app.log 每次启动一条
  // `[E] framework: Zone mismatch`，2026-10-25），把真正的异常淹没在启动
  // 噪声里。因此整条启动流程收进同一个受保护的 Zone。
  await runZonedGuarded(() async {
    // 冷启动耗时埋点：墨水屏设备上「打开后白屏很久」是个真实且难复现的
    // 体验问题，而首屏到底卡在哪一段（引擎 / 装配 / 本地数据 / 后端 /
    // 首帧光栅化）在真机上只能靠日志判断。这里把每一步的耗时记进 app.log，
    // 用户报「启动慢」时可以直接读出瓶颈，不用猜。
    final bootClock = Stopwatch()..start();
    void markBoot(String stage) {
      AppLog.i('startup', '$stage 耗时 ${bootClock.elapsedMilliseconds}ms');
    }

    WidgetsFlutterBinding.ensureInitialized();
    markBoot('ensureInitialized');
    // Explicitly clear Android's previous auto-enter parameters before playback.
    unawaited(PipService.instance.update(auto: false, width: 16, height: 9));
    unawaited(
      PlayerPreferences.disableAutomaticWindows().catchError(
        (Object error, StackTrace stack) => AppLog.w(
          'startup',
          '清理自动小窗旧设置失败，功能仍强制关闭',
          error: error,
          stack: stack,
        ),
      ),
    );
    // 装配失败不许挡住界面：记一条错误后照常 runApp，各页面自行退化。
    try {
      await _prepareRuntime();
    } catch (error, stack) {
      AppLog.e('main', '启动装配失败，继续挂载界面', error: error, stack: stack);
    }
    markBoot('运行时装配');
    // 首帧主题：本地数据还没读完就画骨架，会让「系统浅色 + 应用内强制深色 /
    // 墨水屏」的用户先闪一整屏浅色。外观偏好只有几个键，读它比整包本地数据
    // 快得多，所以先单独预热一次，再进 runApp。
    //
    // 但这条 I/O 走平台通道，不能无上限地挡住 runApp：超时就用默认值启动，
    // `_loadLocalData` 后面还会再读一次并纠正。
    // 预热预算压到 120ms：外观偏好只有几个键，正常设备几十毫秒内就能读完；
    // 超时即用默认值启动，不再让 runApp 干等。
    await primeWithBudget(const Duration(milliseconds: 120));
    markBoot('外观预热');
    runApp(const ProviderScope(child: FqApp()));
    // 首帧真正光栅化完成的时刻：白屏结束的准确时点。日志里的这一条
    // 与上面的分阶段耗时合起来，能算出用户实际看到的白屏有多久。
    WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) {
      markBoot('首帧光栅化完成');
    }).ignore();
    if (isMacOSDesktop && Platform.environment['FQAPP_MACOS_SMOKE'] == '1') {
      WidgetsBinding.instance.waitUntilFirstFrameRasterized
          .then((_) => stderr.writeln('fqapp: first frame rasterized'))
          .ignore();
    }
  }, (error, stack) => AppLog.e('zone', '未捕获异步异常', error: error, stack: stack));
}

/// `runApp` 之前的运行时装配：桌面窗口回调、应用内日志、分享与 Rust 日志的桥。
/// 这些都不决定界面能不能起来，所以失败只记日志（见 [main]）。
Future<void> _prepareRuntime() async {
  registerPortedUiLicenses();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'sync_storage',
    ], await rootBundle.loadString('assets/licenses/sync_storage.txt'));
  });
  if (isLinuxDesktop) await LinuxPlatform.install();
  if (isWindowsDesktop || isMacOSDesktop) {
    await DesktopPlatform.instance.initialize();
  }
  // iOS 没有原生播放器通道也没有窗口管理器:把 fqapp/native_player 接到
  // 进程内的 media_kit,文件通路接到 Dart 侧实现(见 ios_platform.dart)。
  if (isIOSPlatform) await IosPlatform.install();
  // 应用内日志：接管 debugPrint 与 FlutterError.onError，未处理异步异常由
  // [main] 的 runZonedGuarded 捕获；文件持久化异步开启，失败只退回内存模式。
  AppLog.instance.install();
  unawaited(AppLog.instance.startPersistence());
  // 帧耗时采样（debug/profile）：真机上唯一能拿到 UI/raster 拆分的手段。
  // release 里 install() 直接返回，不产生任何开销。
  FrameStats.install();
  // 短剧分享的「系统分享」走 Android 的 Intent.ACTION_SEND
  //（官方同一条路径）。桥不可用时 PlayletShare 自动降级为复制链接，
  // 不会把失败说成成功。
  // 插件回 false 表示没能调起选择器（没有可分享的应用），必须原样返回：
  // 「调不起来」与「已分享」是两件事。
  SharePlusLite.handler = ({required title, required text}) async {
    final launched = await const AppMethodChannel(
      'fqapp/share',
    ).invokeMethod<bool>('shareText', {'title': title, 'text': text});
    return launched ?? false;
  };
  // Rust 核心日志的读取入口：日志页「Rust」视图读 runtime_dir/rust.log。
  // 核心只在 Android 落盘（桌面/测试构建不装 logger），读不到时页面给空态。
  RustLogSource.reader = BackendService.instance.readRustLog;
  if (isMediaDesktop) {
    DesktopPlatform.instance.beforeClose = LinuxPlatform.beforeClose =
        () async {
          try {
            try {
              await BossKeyService.instance.shutdown();
            } catch (error, stack) {
              AppLog.w('exit', '退出前注销老板键失败', error: error, stack: stack);
            }
            try {
              await PlaybackHotkeyService.instance.shutdown();
            } catch (error, stack) {
              AppLog.w('exit', '退出前注销全局播放快捷键失败', error: error, stack: stack);
            }
            DramaDownloader.instance.pauseAll();
            AudioDownloader.instance.pauseAll();
            await FairMemoryService.instance.flushForExit();
            try {
              if (isMediaDesktop) await NativePlayer.pauseOthers();
            } catch (error, stack) {
              // 退出路径继续往下走，但失败要留痕：否则「关闭后还有声音」无从查起。
              AppLog.w('exit', '退出前暂停播放器失败', error: error, stack: stack);
            }
            try {
              await BackendService.instance.stop();
            } catch (error, stack) {
              AppLog.w('exit', '退出前停止后端失败', error: error, stack: stack);
            }
            await MultiDeviceSyncService.instance.shutdown();
          } finally {
            await Hive.close();
          }
        };
  }
}

Future<void> _initializeLocalData() {
  final initialization = _loadLocalData();
  if (isLinuxDesktop) LinuxPlatform.localDataInitialization = initialization;
  return initialization;
}

Future<void> _loadLocalData() async {
  final dataClock = Stopwatch()..start();
  void markData(String stage) {
    AppLog.i('startup', '$stage 耗时 ${dataClock.elapsedMilliseconds}ms');
  }

  await StartupFailure.run(StartupStage.hive, () => Hive.initFlutter());
  markData('Hive 初始化');
  await StartupFailure.run(StartupStage.hive, LegacyEncryptedHiveMigration.run);
  markData('旧版数据迁移');
  // 以下初始化互相独立（各开各的 box / 各读各的配置），串行等只会把
  // 磁盘 I/O 叠加到冷启动里；并行发起，失败语义与串行时一致：必需项
  // （书架/历史）失败仍使启动失败，可选项各自吞错退化。
  Future<void> optional(Future<void> Function() run) async {
    try {
      await run();
    } catch (error, stack) {
      // 可选项失败时启动照常继续，但必须留下可检索的记录，否则一个永远
      // 打不开的可选 box 会以「某功能默默不生效」的形式表现出来。
      AppLog.w('startup', '可选本地数据初始化失败，已跳过', error: error, stack: stack);
    }
  }

  // SharedPreferences 与主题样式原本串在并行段之后：闸门要等它们依次返回，
  // 冷启动因此多出两轮顺序 I/O。并入并行段后，闸门时长从「两段串行」变成
  // 「取最慢的一段」——等待感来自最慢的那项，不是项数之和（#318）。
  final spFuture = StartupFailure.run(
    StartupStage.sharedPreferences,
    SharedPreferences.getInstance,
  );
  final themeStyleFuture = AppThemeStyleStore.instance.load();

  // 首屏只需要书架页真正会读的那几个 store。其余（播放器配置、AI 缓存、
  // 离线箱、字体档……）对首屏毫无影响，却各自要一次磁盘 I/O —— 在墨水屏
  // 这种慢存储上，把它们并进闸门等于让用户对着白屏多等好几秒。
  //
  // 闸门只等必需项，其余项改成后台补齐：它们失败也只让对应功能退化，
  // 不该拖住首屏。真正需要它们的功能（起播、下载、AI）在被点开之前有
  // 各自的等待逻辑，box 没就绪时那些路径本来就会安全降级。
  final gateFuture = Future.wait<void>([
    // 维护性清扫（老媒体重挂 + 阅读时长裁剪）不参与闸门，见下方
    // `runMaintenance` 的调用：它在首屏之后再跑，这里只要 box 能读。
    StartupFailure.run(
      StartupStage.history,
      () => LibraryStore.instance.init(maintenance: false),
    ),
    StartupFailure.run(StartupStage.shelf, ShelfStore.instance.init),
    optional(ShelfGroupStore.instance.init),
    optional(ShelfViewStore.instance.load),
    spFuture,
    themeStyleFuture,
  ]);

  // 其余可选项在后台慢慢补齐，不参与首屏闸门。
  unawaited(
    Future.wait<void>([
      // Load before interactive pages mount, so a saved opt-out applies at launch.
      optional(HapticPreferences.instance.load),
      // 短剧 feed 的 点赞 也是可选本地数据，与书架同一处理：开箱失败不能让
      // 启动失败，否则一个纯装饰性的集合会拖住短剧页之外的所有功能。
      optional(() async {
        await DiggStore.instance.init();
      }),
      // DiggStore 自己把「不可用」当成「没有点赞」处理（见 _openBox）。
      // 「上滑查看更多视频」的一次性标记同样是可选数据：读不到就当没弹过，
      // 弹一次的语义退化成「本次启动弹一次」也不能拖住启动。
      optional(() async {
        await SwipeGuideStore.instance.init();
      }),
      // SwipeGuideStore 自己把「不可用」当成「未显示」处理。
      // 首页 feed 与榜单的冷启动缓存预热已移除：本构建删掉了书城（首页
      // tab 0）和榜单入口，这两个 box 打开后没有任何页面会读到，纯属在
      // 冷启动里白付两次磁盘 I/O。墨水屏设备的 I/O 本来就慢，这两次开箱
      // 会直接体现在首屏等待上。等哪天恢复首页/榜单，再把预热加回来。
      // 官方播放页开关（PlayerBottomStyleConfig / 清屏反转 / 横屏锁）随同一份
      // 运行时配置读取；读不到就用默认值，不能拖住启动。
      PlayerStyleConfig.load(),
      // 官方播放页字号档（jk3/b 的 SP）同理：读失败回标准档，不拖启动。
      ShortSeriesFontScale.load(),
      // 解码器偏好必须先进内存：`NativePlayer.create` 在起播路径上直接读它，
      // 不能在那里再 await 读盘（见 DecoderPreferenceCache 的说明）。
      optional(DecoderPreferenceCache.load),
      // 播放器独立音量同理：起播与解除静音直接读内存里的档位。
      optional(PlayerPanelPreferences.loadVolumeLevel),
      // 离线缓存的记录箱启动即打开：播放器的离线命中只在 box 就绪时才查
      // （避免运行中途首次 openBox 失败产生游离异步错误）。可选数据，失败
      // 只退化为「本会话不查离线」。
      optional(HiveDramaDownloadStore.instance.warmUp),
      // 听书音频离线记录箱：与短剧箱分开，同样只在就绪时才查离线命中。
      optional(HiveAudioDownloadStore.instance.warmUp),
      // AI 设置/缓存/反馈箱：失败只让 AI 功能退化，不能拖住阅读。
      optional(AiReadingController.instance.init),
      // 平板偏好依赖 SharedPreferences（上面已发起，这里 await 同一个 future）。
      optional(() async => TabletPreferences.instance.load(await spFuture)),
    ]),
  );
  await gateFuture;
  markData('首屏必需数据就绪');
  // 历史记录的维护（老媒体重挂 + 阅读时长裁剪）放到首屏之后：这两件事都
  // 不影响书架此刻显示什么，却在慢存储上要逐个键读写，是冷启动白屏的主要
  // 来源之一。放在这里等于「先把界面给出去，再慢慢收拾」。
  unawaited(optional(LibraryStore.instance.runMaintenance));
  unawaited(optional(AudioPreferences.instance.load));
  // Until the saved profile loads, retain history so a startup write cannot
  // turn old cloud records into deletions.
  LibraryStore.instance.keepHistoryForSync = true;
  // 多端同步的网络或安全存储故障不阻塞本机阅读。旧 WebDAV 配置由统一服务只读接管，绝不在这里启动云端覆盖流程。
  unawaited(
    optional(() async {
      final sync = MultiDeviceSyncService.instance;
      await sync.initialize();
    }),
  );
  // 短剧「边看边往后缓存」的开关与集数：同一条装配链里读，避免播放页
  // 起来时还没加载完、拿默认值把用户关掉的开关又打开。
  unawaited(DramaCachePreferences.instance.load());
  // 桌面端老板键偏好与全局热键监听：可选能力，失败只退化为未启用。
  if (isMediaDesktop) {
    unawaited(
      optional(() async {
        await BossKeyPreferences.instance.load();
        await BossKeyService.instance.initialize();
        await PlaybackHotkeyService.instance.initialize();
      }),
    );
  }
  // 离线缓存的网络门（官方 onNetChangeCheck）：断网/只剩计费链路时
  // 自动暂停下载队列，半成品保留。监听失败只退化为「无自动暂停」。
  try {
    Connectivity().onConnectivityChanged.listen((results) {
      final view = foldConnectivity(results);
      DramaDownloader.instance.updateConnectivity(
        online: view.online,
        metered: view.metered,
      );
      AudioDownloader.instance.updateConnectivity(
        online: view.online,
        metered: view.metered,
      );
    });
  } catch (_) {
    // 监听连通性只为自动暂停下载；拿不到不构成启动失败，但值得留一条记录，
    // 否则「断网没自动暂停」会被当成下载器自己的 bug。
    AppLog.w('startup', '连通性监听注册失败，自动暂停下载不可用');
  }
  // 海报缓存的字节预算清扫：超额时删最旧的图。失败不影响任何页面。
  unawaited(PosterCache.instance.enforceBudget());
  // 小米澎湃 OS 公平运行内存：注册 TRIM/KILL 通道回调。必须在启动时构造，
  // 否则广播到达时 Dart 侧还没有处理函数，原生侧只能按“未处理”回。
  FairMemoryService.instance.init();
  final sp = await spFuture;
  await StartupFailure.run(StartupStage.sharedPreferences, () {
    // Apply the saved visibility before any shell pages mount.
    DramaFeaturePreferences.instance.load(sp);
    // Note: Optional preference schemas cannot block local data startup; see
    // .agents/notes/implemented/bug-fix/2026-09-17-persistent-data-and-web-cancellation.md.
    final savedTheme = sp.get(themeModeKey);
    themeModeNotifier.value = themeModeFromName(
      savedTheme is String ? savedTheme : null,
    );
    // 墨水屏模式与深色模式同为可选偏好：读不到退化为关闭，不拖住启动。
    // 墨水屏专版：恒为 true，不读旧存档。
    einkModeNotifier.value = true;
    // OLED 纯黑与墨水屏互斥；两个旧值同时为 true 时墨水屏优先。
    oledModeNotifier.value = sp.getBool(oledModeKey) ?? false;
    // 本构建不做主题切换动画：偏好读取保留以兼容旧存档，但恒不启用。
    themeTransitionEnabledNotifier.value = false;
    // 播放页布局（短剧上下分屏/左右分栏）同样是可选偏好：读不到退化为
    // 沉浸式，不阻塞启动。
    PlayerLayoutPreferences.load(sp.getString(PlayerLayoutPreferences.key));
    // 短剧分区上次停在哪个频道（官方 SP `last_tab_type`）：同样只读一次，
    // 页面在 initState 同步取用，首帧不会先闪「推荐」。
    DramaChannelPreferences.load(sp);
  });
}

class FqApp extends StatefulWidget {
  const FqApp({
    super.key,
    this.initializer,
    this.backendStarter,
    this.styleStore,
  });

  /// Test seams for the real production tree. Production leaves them null:
  /// startup uses [_initializeLocalData] and the real backend, and appearance
  /// reads the device-wide [AppThemeStyleStore.instance].
  @visibleForTesting
  final Future<void> Function()? initializer;
  @visibleForTesting
  final Future<void> Function()? backendStarter;
  @visibleForTesting
  final AppThemeStyleStore? styleStore;

  @override
  State<FqApp> createState() => _FqAppState();
}

class _FqAppState extends State<FqApp> {
  AppThemeStyleStore get _styleStore =>
      widget.styleStore ?? AppThemeStyleStore.instance;
  // Official tabbar + 18dp applies on every page. Our bottom chrome is a
  // floating dock: 56 high with an 8dp gap in the classic style, 54 high with
  // a 12dp gap in the archive style (issue #478). 72 keeps the floating audio
  // pill clear of both; the desktop shell has no bottom bar.
  final _audioRoutes = AudioFloatingRoutes(
    defaultBottomInset: isWindowsDesktop ? 0 : 72,
  );
  final _desktopRoutes = DesktopRouteObserver();
  // Desktop fullscreen reparents the content; keep the playback owner alive.
  final _audioScopeKey = GlobalKey();
  final _navigatorKey = isMediaDesktop
      ? DesktopPlatform.navigatorKey
      : GlobalKey<NavigatorState>();
  final _localDataReady = Completer<void>();
  bool _lastMaterialEink = einkModeNotifier.value;

  Future<void> _initializeData() async {
    await (widget.initializer ?? _initializeLocalData)();
    if (!_localDataReady.isCompleted) _localDataReady.complete();
  }

  Future<RecentListen?> _loadRecentListenWhenReady() async {
    // Keep the Navigator and playback owner mounted during startup/retries,
    // but read history only after the local stores have opened successfully.
    await _localDataReady.future;
    if (!mounted) return null;
    return loadRecentListen();
  }

  @override
  void dispose() {
    if (!_localDataReady.isCompleted) _localDataReady.complete();
    BackendService.instance.cancelStartupTimeout();
    _audioRoutes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: themeModeNotifier,
      builder: (context, mode, _) {
        return ValueListenableBuilder<bool>(
          valueListenable: einkModeNotifier,
          builder: (context, eink, _) {
            return ValueListenableBuilder<bool>(
              valueListenable: oledModeNotifier,
              builder: (context, oled, _) {
                // 墨水屏强制浅色纯黑白：深色反白在墨水屏上残影最重。
                final effectiveMode = eink ? ThemeMode.light : mode;
                return ListenableBuilder(
                  listenable: Listenable.merge([
                    _styleStore,
                    themeTransitionEnabledNotifier,
                  ]),
                  builder: (context, _) {
                    // E-ink also suppresses the transition when leaving it.
                    final suppressThemeTween =
                        eink ||
                        _lastMaterialEink ||
                        themeTransitionEnabledNotifier.value;
                    _lastMaterialEink = eink;
                    return MaterialApp(
                      navigatorKey: _navigatorKey,
                      navigatorObservers: [
                        _audioRoutes,
                        // 墨水屏下全局停 ticker 后没有动画在跑，框架就不排新帧，
                        // 墨水屏控制器也就不会刷新 —— push 了新页面屏幕上却还是
                        // 旧画面（用户反馈「点了没跳出来、点空白没反应」）。
                        // 这个 observer 在每次路由变化后主动催帧，覆盖所有跳转。
                        if (eink) EinkFrameNudgeObserver(),
                        if (isWindowsDesktop) _desktopRoutes,
                      ],
                      builder: (context, child) {
                        final palette = HomePalette.of(context);
                        // 墨水屏专版：全局停掉所有 ticker。
                        //
                        // Kindle 的安卓 7.1 是纯 CPU 光栅化 + 墨水屏整屏刷新，
                        // 任何逐帧动画（78 处 CircularProgressIndicator 的旋转、
                        // 骨架屏 shimmer、涟漪）都会拖慢响应并留下擦不掉的残影。
                        // TickerMode(enabled: false) 是 Flutter 官方机制：所有
                        // AnimationController 直接停在当前帧，不再排帧，也就不会
                        // 触发重绘——调用点一个都不用改。
                        //
                        // 放在 builder 最外层，覆盖 Navigator、Overlay 与所有
                        // pushed route；非墨水屏外观不启用，行为不变。
                        final playback = AudioPlaybackScope(
                          key: _audioScopeKey,
                          navigatorKey: _navigatorKey,
                          recentListen: _loadRecentListenWhenReady,
                          child: TabletLayout(
                            preference: TabletPreferences.instance.enabled,
                            child: TickerMode(
                              enabled: !eink,
                              child: child ?? const SizedBox.shrink(),
                            ),
                          ),
                        );
                        // One live presentation scope above the root Navigator,
                        // so pushed routes, nested Navigators and every Overlay
                        // entry read the same discrete style. It is installed in
                        // the builder (not in a page) on purpose; see
                        // [AppUiScope].
                        return LiquidThemeReveal(
                          brightness: Theme.of(context).brightness,
                          enabled: themeTransitionEnabledNotifier.value,
                          eink: eink,
                          child: AppUiScope(
                            store: _styleStore,
                            child: AnnotatedRegion<SystemUiOverlayStyle>(
                              // Routes without an AppBar need a live fallback above
                              // the Navigator; the covered root route cannot paint
                              // its style. Reader/video annotations still override
                              // this default.
                              value:
                                  (palette.dark
                                          ? SystemUiOverlayStyle.light
                                          : SystemUiOverlayStyle.dark)
                                      .copyWith(
                                        statusBarColor: palette.canvas,
                                        systemNavigationBarColor:
                                            palette.canvas,
                                        systemNavigationBarDividerColor:
                                            palette.canvas,
                                        systemNavigationBarIconBrightness:
                                            palette.dark
                                            ? Brightness.light
                                            : Brightness.dark,
                                      ),
                              child: AudioFloatingRouteScope(
                                routes: _audioRoutes,
                                child: isWindowsDesktop
                                    ? DesktopAppFrame(child: playback)
                                    : playback,
                              ),
                            ),
                          ),
                        );
                      },
                      title: '什锦铺',
                      debugShowCheckedModeBanner: false,
                      // OLED 纯黑只在深色下生效（浅色时 createTheme 直接忽略）。
                      theme: _theme(
                        Brightness.light,
                        eink: eink,
                        oled: oled,
                        style: _styleStore.value,
                      ),
                      darkTheme: _theme(
                        Brightness.dark,
                        eink: eink,
                        oled: oled,
                        style: _styleStore.value,
                      ),
                      themeMode: effectiveMode,
                      // The old-theme snapshot owns the reveal. Never blend the
                      // live target underneath it; disabled keeps the old path.
                      themeAnimationDuration: suppressThemeTween
                          ? Duration.zero
                          : kThemeAnimationDuration,
                      // 全 App 文案是中文，系统文本菜单（复制/粘贴/全选）与 Material
                      // 内置文案也必须跟着中文：缺 delegates 时一律回退英文（#79）。
                      locale: const Locale('zh', 'CN'),
                      supportedLocales: const [
                        Locale('zh', 'CN'),
                        Locale('en'),
                      ],
                      localizationsDelegates:
                          GlobalMaterialLocalizations.delegates,
                      home: AppBootstrap(
                        backendStarter:
                            widget.backendStarter ??
                            BackendService.instance.start,
                        initializer: _initializeData,
                        child: RootShell(backendStarter: widget.backendStarter),
                      ),
                    );
                  },
                );
              },
            );
          },
        );
      },
    );
  }

  ThemeData _theme(
    Brightness brightness, {
    bool eink = false,
    bool oled = false,
    AppThemeStyle style = AppThemeStyle.archive,
  }) => AppTheme.createTheme(
    brightness,
    einkMode: eink,
    oledMode: oled,
    style: style,
  );
}

/// Opens local data before any page can access LibraryStore's boxes. Failed
/// initialization is retryable without clearing or replacing the user's data.
/// See .agents/notes/implemented/bug-fix/2026-09-17-reviewed-runtime-boundaries.md.
///
/// When [backendStarter] is provided, the backend starts concurrently with
/// local-data init instead of waiting for it (the two chains are independent:
/// the backend only needs the asset bundle + app dir, never Hive/SharedPrefs
/// stores). The backend future is deliberately NOT awaited here: RootShell
/// awaits the same shared future (BackendService.start is idempotent) and
/// owns backend-error UI. When null (widget tests), no backend starts here.
class AppBootstrap extends StatefulWidget {
  final Widget child;
  final Future<void> Function()? initializer;
  final Future<void> Function()? backendStarter;

  const AppBootstrap({
    super.key,
    required this.child,
    this.initializer,
    this.backendStarter,
  });

  @override
  State<AppBootstrap> createState() => _AppBootstrapState();
}

class _AppBootstrapState extends State<AppBootstrap> {
  bool _initializing = false;
  bool _ready = false;
  bool _failed = false;
  StartupStage? _failedStage;
  String _failureDiagnostics = '';
  Future<void>? _backendFuture;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    if (_initializing || _ready) return;
    setState(() {
      _initializing = true;
      _failed = false;
    });
    // Start the backend before awaiting local data (see class doc): the
    // two chains run concurrently; a retry must not start it twice.
    _backendFuture ??= widget.backendStarter?.call();
    // Attach a no-op error handler so a backend failure is never reported
    // as an unhandled async error if RootShell never mounts to await the
    // same future (e.g. local-data init keeps failing). RootShell awaiting
    // the original future still observes the error.
    unawaited(_backendFuture?.then<void>((_) {}, onError: (_) {}));
    try {
      await (widget.initializer ?? _initializeLocalData)();
      if (mounted) setState(() => _ready = true);
    } catch (error, stack) {
      final failure = error is StartupFailure ? error : null;
      AppLog.e(
        'startup',
        '本地数据初始化失败，阶段：${failure?.stage.label ?? '未知'}',
        error: failure?.cause ?? error,
        stack: stack,
      );
      if (mounted) {
        setState(() {
          _failed = true;
          _failedStage = failure?.stage;
          _failureDiagnostics = formatLogLines(
            AppLog.instance.entries
                .where((entry) => entry.tag == 'startup' || entry.tag == 'keys')
                .toList()
                .reversed
                .take(20)
                .toList(),
          );
        });
      }
    } finally {
      _initializing = false;
    }
  }

  void _retry() {
    if (_initializing || _ready) return;
    SecureKeyProvider.instance.retryFailedLoads();
    _initialize();
  }

  Future<void> _copyDiagnostics() async {
    try {
      await Clipboard.setData(ClipboardData(text: _failureDiagnostics));
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已复制诊断，请粘贴到问题反馈中')));
    } on PlatformException {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('复制失败，请重试或长按下方日志复制')));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) return widget.child;
    if (_failed) {
      return Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      LucideIcons.triangle_alert,
                      color: Theme.of(context).colorScheme.error,
                    ),
                    const SizedBox(height: 16),
                    const Text('无法读取本地数据'),
                    const SizedBox(height: 8),
                    Text(
                      _failedStage?.hint ?? '本地数据初始化失败，请重试；若仍失败，请提供应用日志。',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 12,
                      alignment: WrapAlignment.center,
                      children: [
                        OutlinedButton(
                          onPressed: _retry,
                          child: const Text('重试'),
                        ),
                        TextButton(
                          onPressed: _copyDiagnostics,
                          child: const Text('复制诊断'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    const Text('诊断日志（可长按复制）'),
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      height: 240,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surfaceContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: SingleChildScrollView(
                        primary: false,
                        child: SelectableText(
                          _failureDiagnostics,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    // 成功路径不再整屏「转圈 + 文案」：本地数据就绪前用首页骨架占住版式。
    // 骨架屏的价值正是让真卡片落位时不跳，而一句「正在读取本地数据…」配
    // 转圈只会让人读成应用卡住。提示语留给失败路径——那一屏必须说清
    // 「没读到」并给出重试（#318）。
    //
    // 但墨水屏例外：骨架用的是浅灰卡片加 0.6 起跳的淡入，在纯黑白墨水屏上
    // 几乎不可见——用户看到的是一片白，几十秒里既不知道在加载什么，也
    // 没有任何可以点的入口。那种「白屏」比明确写着一行字糟糕得多。所以
    // 墨水屏走静态文字提示：黑底白字，一眼就知道应用在动。
    if (HomePalette.of(context).eink) {
      final scheme = Theme.of(context).colorScheme;
      return Scaffold(
        backgroundColor: Colors.white,
        body: SafeArea(
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '正在读取本地数据…',
                  style: TextStyle(
                    color: Colors.black,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '首次启动需要初始化书架与阅读记录',
                  style: TextStyle(color: Colors.black54, fontSize: 13),
                ),
                const SizedBox(height: 18),
                // 墨水屏上不做任何动画（会留残影），只画一条静态进度条，
                // 让用户知道这不是卡死。
                SizedBox(
                  width: 180,
                  child: Container(
                    height: 3,
                    color: scheme.outlineVariant,
                    alignment: Alignment.centerLeft,
                    child: Container(width: 60, height: 3, color: Colors.black),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Scaffold(
      body: SafeArea(
        child: Semantics(
          // 骨架是纯形状，读屏用户拿不到任何加载提示：旧实现有一句
          // 「正在读取本地数据…」，这里把它降级成无障碍标签——文案不再占屏，
          // 但状态仍然说得出。
          label: '正在读取本地数据…',
          liveRegion: true,
          child: ExcludeSemantics(
            child: CustomScrollView(
              // 滚动物理跟真实首页一致，否则骨架 → 首页时手感会变一次。
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              slivers: [
                SliverToBoxAdapter(
                  // 骨架自带的脉动保留：它在说「还在加载」，而不是界面卡住。
                  //
                  // 代价是「本地数据未就绪」态没有静止的一帧——测试里不能靠
                  // `pumpAndSettle()` 等它停下来（会卡到超时），要用有界推进
                  // 推到目标出现为止（见 test/support/pump_until.dart 的
                  // pumpUntilFound）。
                  child: AppStyleTokens.of(context).isClassic
                      ? const ClassicHomeSkeleton()
                      : const HomeSkeleton(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class RootShell extends StatefulWidget {
  final Future<void> Function()? backendStarter;

  const RootShell({super.key, this.backendStarter});

  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell> with TickerProviderStateMixin {
  /// 本构建只有两个 tab：2 = 书架（默认首页），3 = 我的。
  int _index = 2;
  bool _legacyNoticeScheduled = false;

  /// 页面滑动过渡动画：dock 点击 / 拖动松手 / 页面回调统一经 [_selectTab]
  /// 驱动。页面用 Stack + Transform.translate 按动画值平移（与 PageView
  /// 的滑动观感一致），但挂载时机完全可控——首次访问的目标页先在静止帧
  /// 挂载完，再启动滑动，页面构建不会冻住滑动中的 dock 高亮。
  /// 页面滑动过渡：本构建不做切换动画，控制器恒停在终值，Stack 直接落位。
  late final AnimationController _pageMotion = AnimationController(
    vsync: this,
    duration: Duration.zero,
  )..value = 1;

  /// 首次访问延迟挂载的目标页：静止帧里先挂载（不 Offstage 但 Transform
  /// 放在屏外），挂载帧结束后清除并启动滑动。
  int? _premount;

  /// 预挂载世代令牌：每次实际切换自增，使待执行的预挂载 post-frame 回调
  /// 失效——同帧多次选择时只有最新一次生效，过期回调不得覆盖 _index。
  int _premountGeneration = 0;

  /// 已挂载过的 tab。未访问的页不进 Stack，避免跨多页切换把沿途页面
  /// （短剧视频流等）全部提前挂载。
  final Set<int> _visitedTabs = {2};

  /// 页面 widget 缓存：避免 AnimatedBuilder 每帧重建 widget 对象。
  /// State 由框架保活，缓存的 widget 只是配置描述，不影响主题等
  /// inherited 依赖的正常更新。
  final Map<int, Widget> _tabCache = {};

  /// 底栏滚动自动隐藏状态（对齐 PiliPlus）：body 的用户拖动驱动，
  /// bottomNavigationBar 经 [DockAutoHideSlide] 滑入滑出，切 tab 强制露出。
  ///
  /// 这套接线在 `331c58e0`（PR #429 整合）里整段丢失过，widget 与
  /// dock_auto_hide_test 一直留着、三条壳层用例却被改成了「底栏常驻」
  /// 守卫（#385/#386 也一直开着），于是按“合并事故”恢复。
  ///
  /// 短路探针：
  /// - 桌面平台：Flutter 会把 PointerScrollEvent 转成
  ///   UserScrollNotification，鼠标滚轮每格都让 dock 抖一下；PiliPlus 只有
  ///   Android/iOS，滚轮语义不同，直接禁用。
  /// - 墨水屏：局部刷新代价高，dock 显隐跳变会看到明显残影，完全禁用。
  final DockAutoHide _dockAutoHide = DockAutoHide(
    disabledProbe: () =>
        isWindowsDesktop || isLinuxDesktop || einkModeNotifier.value,
  );

  /// 盖在 RootShell 之上的路由的动画监听：子路由 pop 回 RootShell 时把
  /// dock 强制露出（对齐 PiliPlus 的 didPopNext）。
  /// 约定与 [VideoPlayerChrome] 一致：不引入全局 RouteObserver，而是订阅
  /// 本页的 secondaryAnimation，测试里裸 MaterialApp 也能生效。
  late final DockRouteReveal _dockReveal = DockRouteReveal(_dockAutoHide);

  /// 上一次「重复点击底部首页 tab」的时间，用于 800ms 防抖。
  ///
  /// 官方对重复点击用 `throttleFirst(800L, MILLISECONDS)`
  /// 底部 tab 被选中。重复点当前 tab 时回到首页顶部。
  ///
  /// 官方把它放在底部栏而不是页内：`onBottomTabRepeatClick()` 转发到当前
  /// fragment，最终是 `scrollToPosition(0)`（BookshelfVideoTabFragment.java:247）。
  /// 首页头部是普通 sliver（不是折叠 AppBar），把 offset 归零即等价，吸顶的
  /// 分类栏会自己重新吸住。
  void _selectTab(int index) {
    // 只有书架（2）与我的（3）两个 tab；书城与短剧已从本构建移除。
    if (index != 2 && index != 3) return;
    // 点击响应埋点：墨水屏上「点什么都要等一下」是用户最直接的体感，
    // 但它在真机上无法靠猜定位。这里记下「点击时刻 → 目标页真正画出来」
    // 的耗时，分成三段以便区分瓶颈：
    //   tap→setState   = Dart 侧决策与触发重建
    //   setState→frame = 该页 layout+paint 的时间
    // 数字进 app.log（release 也写），用户报慢时可以直接读出来。
    final tapClock = Stopwatch()..start();
    // 切 tab 是「回到入口」的明确动作：dock 收起时用户够不到它，必须在
    // 这类操作里无条件露出（与 DockAutoHide.reveal 的约定一致）。
    _dockAutoHide.reveal();
    if (index != _index) {
      FrameStats.mark('shell tab $index');
      // 先广播可见性：页面据此暂停/恢复播放器与定时器，不靠 TickerMode 翻转
      // 触发整页重建。
      shellVisibleTab.value = index;
      // 任何实际切换都使待执行的预挂载回调失效，防止过期回调覆盖新选择。
      final generation = ++_premountGeneration;
      if (_visitedTabs.contains(index) ||
          einkModeNotifier.value ||
          MediaQuery.disableAnimationsOf(context)) {
        // 已访问过 / eink / 减弱动态效果：目标页已挂载（或不需要动画），
        // 直接切换，不走预挂载帧。
        final from = _currentPage();
        final beforeSetState = tapClock.elapsedMilliseconds;
        setState(() {
          _index = index;
          _premount = null;
          _visitedTabs.add(index);
        });
        _startPageMotion(from, index);
        _logTabSwitch(tapClock, beforeSetState, index);
        return;
      }
      // 首次访问：先在静止帧把目标页挂载完（不 Offstage 但 Transform
      // 放在屏外，页面还停在旧 tab、dock 高亮未动），挂载帧结束后再
      // 同步启动页面滑动与 dock 弹簧。页面构建的开销发生在动画开始前
      // 而不是滑动中段，dock 高亮不会被冻结在中途项上再跳变。
      setState(() {
        _visitedTabs.add(index);
        _premount = index;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || generation != _premountGeneration) return;
        final from = _currentPage();
        setState(() {
          _index = index;
          _premount = null;
        });
        _startPageMotion(from, index);
      });
      return;
    }
    // 书架没有「重复点击回顶」需求（原逻辑只服务首页 feed）。
  }

  /// 本构建不做页面切换动画：直接落位到目标页，不启动控制器。
  void _startPageMotion(double from, int index) {
    _pageMotion.value = 1;
  }

  /// 记录一次切 tab 的耗时：点击 → 重建触发 → 目标页首帧画完。
  ///
  /// 分两段写日志（而不是等首帧后合成一条），是因为如果首帧永远等不到，
  /// 至少还能看到「重建触发了」，从而区分「点了没反应」和「画得慢」。
  void _logTabSwitch(Stopwatch clock, int beforeSetState, int index) {
    AppLog.i(
      'ui',
      '切到 tab $index：点击→重建 ${beforeSetState}ms',
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      AppLog.i(
        'ui',
        '切到 tab $index：点击→首帧 ${clock.elapsedMilliseconds}ms',
      );
    });
  }

  /// 当前显示的页码（无动画，恒等于 [_index]）。
  double _currentPage() => _index.toDouble();

  Widget _tabChild(int index) =>
      _tabCache.putIfAbsent(index, () => _buildTabChild(index));

  Widget _buildTabChild(int index) {
    switch (index) {
      case 2:
        // 只保留书架：书城（首页 tab 0）与短剧（tab 1）已从本构建移除，
        // 页面栈里不再有它们的构造分支。
        return LibraryPage(onBrowse: null, onFindDrama: null);
      default:
        return const MinePage();
    }
  }

  String? _backendError;

  @override
  void initState() {
    super.initState();
    // 短剧频道在推荐（视频流）与浅色页之间切换时，悬浮 dock 和系统导航栏
    // 要跟着换肤，所以停在壳层的 build 里监听。
    // 墨水屏切换后重建壳层:部分子组件据此降级动效。
    einkModeNotifier.addListener(_onEinkModeChanged);
    // 初始可见页：页面据此决定是否暂停播放器/定时器。
    shellVisibleTab.value = _index;
    DramaFeaturePreferences.instance.enabled.addListener(
      _onDramaFeatureChanged,
    );
    _startBackend();
    _prewarmInactiveTab();
  }

  /// 首屏稳定后把「我的」页提前挂到 Offstage 里备着。
  ///
  /// 墨水屏上切 tab 的卡顿几乎全部来自「首次访问要从头构建整页」：MinePage
  /// 有 500 多行、十几张卡片，Kindle 那种 CPU 要把它们全部 layout 一遍才会
  /// 出现第一帧，用户看到的就是「点了没反应，一两秒后才跳过去」。
  ///
  /// 这里在首屏真正画完之后再把它挂出来（两帧延迟，确保不与首屏抢帧），
  /// 用户点「我的」时页面已经构建好，只是从 Offstage 翻到前台，几乎瞬时。
  /// 失败或未挂载就什么都不做——预热是纯优化，不该影响任何功能。
  void _prewarmInactiveTab() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 再等一帧：首帧绘制、后端启动的首批回调都挤在这一帧里，预热放到
      // 下一帧之后再插入，避免把「打开就能看到书架」这件事拖慢。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _visitedTabs.contains(3)) return;
        setState(() => _visitedTabs.add(3));
      });
    });
  }

  void _onEinkModeChanged() {
    // 墨水屏开启时 dock 必须常驻（见 _dockAutoHide 的 disabledProbe）：
    // 切換前若正处于收起态，不主动 reveal 就会永远停在屏幕外。
    if (einkModeNotifier.value) _dockAutoHide.reveal();
    if (mounted) setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 子路由（详情页等）pop 回 RootShell 时把 dock 强制露出：离开前 dock
    // 可能已被滚动手势收起，但用户直觉上认为「回到入口页 dock 应该可见」。
    _dockReveal.attach(context);
  }

  /// 壳层 body 冒泡上来的用户拖动 → 底栏收起/露出。
  ///
  /// 横轴（频道 pager、卡片横排）由控制器忽略；平台与墨水屏的短路在
  /// disabledProbe 里。返回 false 让通知继续上冒，不影响既有消费者。
  bool _onShellUserScroll(UserScrollNotification notification) {
    _dockAutoHide.handleUserScroll(notification);
    return false;
  }

  void _onDramaFeatureChanged() {
    // 短剧开关在本构建里恒为关闭，已无可切换的状态；保留空实现以免监听器
    // 注册点编译失败。
  }

  Future<void> _startBackend() async {
    setState(() {
      _backendError = null;
    });
    // 后端启动耗时单独记一条：它在 Kindle 上要解压 Rust 核心资产并拉起
    // 进程，是冷启动里最可能超时的环节。它与首帧是并行的，所以这条日志
    // 能区分「后端慢但没挡住界面」和「后端慢且界面被卡住」。
    final backendClock = Stopwatch()..start();
    try {
      await (widget.backendStarter ?? BackendService.instance.start)();
      AppLog.i(
        'startup',
        '后端启动完成 耗时 ${backendClock.elapsedMilliseconds}ms',
      );
      if (Platform.isIOS && const bool.fromEnvironment('FQAPP_IOS_SMOKE')) {
        // Report only after the real backend is healthy and RootShell has drawn.
        await WidgetsBinding.instance.endOfFrame;
        await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
        if (mounted) {
          stderr.writeln(
            'FQAPP_IOS_SMOKE ${jsonEncode({'version': CoreLibraryManager.instance.currentState.version, 'hash': RustLib.instance.rustContentHash, 'backendHealthy': BackendService.instance.isRunning, 'rootShellRendered': true})}',
          );
        }
      }
      // 成功路径不再有整屏闸门，界面不需要为此重建；只有失败才要换屏。
      if (mounted) _scheduleLegacyUiNotice();
    } catch (e) {
      if (mounted) {
        setState(() {
          _backendError = '$e';
        });
      }
    }
  }

  void _scheduleLegacyUiNotice() {
    if (_legacyNoticeScheduled) return;
    _legacyNoticeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_maybeShowLegacyUiNotice());
    });
  }

  Future<void> _maybeShowLegacyUiNotice() async {
    if (!mounted || !await LegacyUiNotice.shouldShow()) return;
    if (!mounted) return;
    // Mark before showing: if the process is killed while the dialog is on
    // screen, the next launch must not show it again.
    await LegacyUiNotice.markSeen();
    if (!mounted) return;
    final goToTheme = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('界面UI已升级'),
        content: const Text('新版默认使用档案界面。想继续使用经典界面，可以到「设置 → 主题」切换。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('知道了'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('去设置'),
          ),
        ],
      ),
    );
    if (!mounted || goToTheme != true) return;
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const ThemePage()));
  }

  Future<void> _resetProxyAndRetry() async {
    setState(() => _backendError = null);
    try {
      await NetworkProxyPreferences.instance.save(const NetworkProxyConfig());
      if (mounted) await _startBackend();
    } catch (_) {
      if (mounted) setState(() => _backendError = '代理配置保存失败，请重试。');
    }
  }

  @override
  void dispose() {
    einkModeNotifier.removeListener(_onEinkModeChanged);
    DramaFeaturePreferences.instance.enabled.removeListener(
      _onDramaFeatureChanged,
    );
    _dockReveal.detach();
    _dockAutoHide.dispose();
    _pageMotion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 后端起不来时保留整屏错误页：原因、重试与服务面板入口都必须在。
    // 本地服务没起来时用户仍要能进离线阅读、查服务面板、或重置代理再试
    // （#318 只动成功路径的等待提示）。
    if (_backendError != null) return _backendFailureView(context);
    // 成功路径不再整屏遮罩：壳层与首页立刻出现，本地服务在后台静默启动，
    // 等待反馈交给首页自己的骨架。核心就绪后数据直接落位，用户无需重试
    // （传输层会把启动期间的请求排队到核心就绪为止）。
    if (isWindowsDesktop) {
      return ValueListenableBuilder<int>(
        valueListenable: desktopTab,
        builder: (context, index, _) {
          AudioFloatingRouteScope.configure(context, hidden: true);
          return LazyIndexedStack(
            index: index,
            children: [
              LibraryPage(onBrowse: null, onFindDrama: null),
              const MinePage(),
            ],
          );
        },
      );
    }
    final tablet = TabletLayout.activeOf(context);
    AudioFloatingRouteScope.configure(
      context,
      hidden: true,
      bottomInset: tablet ? 0 : null,
    );
    final palette = HomePalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // 短剧视频流已从本构建移除：不存在「dock 压在黑底视频上」的场景，
    // 状态栏与系统导航栏一律跟随主题。
    final lightSystemIcons = isDark;
    return Scaffold(
      extendBody: true,
      // 状态栏图标亮度挂在壳层、按选中 tab 切换：短剧页是黑底视频流（官方
      // SeriesMallFragment 的透明顶栏直接压在 feed 上），深色图标在黑底上
      // 整条状态栏都看不见，必须浅色；其余三页浅色底用深色。样式放壳层而不是
      // 各页内部，是因为 IndexedStack 里未选中的页不参与绘制，页内
      // AnnotatedRegion 切走后会残留上一个页的样式。
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        value:
            (lightSystemIcons
                    ? SystemUiOverlayStyle.light
                    : SystemUiOverlayStyle.dark)
                .copyWith(
                  // 状态栏显式铺成画布色：透明状态栏在 Android 10+ 会被系统
                  // 叠一层对比度黑纱，奶白画布会被压成灰带。
                  statusBarColor: palette.canvas,
                  systemNavigationBarColor: palette.canvas,
                  systemNavigationBarDividerColor: palette.canvas,
                  systemNavigationBarIconBrightness: lightSystemIcons
                      ? Brightness.light
                      : Brightness.dark,
                ),
        // 底栏滚动自动隐藏（对齐 PiliPlus）：把用户拖动方向递送给控制器。
        // 弹层与上层路由不在本壳层子树、通知不会经过这里，不会被误触发。
        child: Row(
          children: [
            if (tablet)
              TabletNavigation(
                selected: _index,
                onSelected: _selectTab,
                showDrama: false,
              ),
            Expanded(
              key: const ValueKey('root-tab-content'),
              child: ClipRect(
                child: NotificationListener<UserScrollNotification>(
                  onNotification: _onShellUserScroll,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final width = constraints.maxWidth;
                      return AnimatedBuilder(
                        animation: _pageMotion,
                        builder: (context, _) {
                          final page = _currentPage();
                          return Stack(
                            key: const ValueKey('root-page-stack'),
                            fit: StackFit.expand,
                            children: [
                              for (final i in const [2, 3])
                                if (_visitedTabs.contains(i))
                                  KeyedSubtree(
                                    key: ValueKey('root-tab-$i'),
                                    child: Offstage(
                                      key: ValueKey('root-tab-offstage-$i'),
                                      // 静止时只显示当前页；预挂载帧额外显示目标页
                                      // （Transform 放在屏外，完成 layout 但不显示）；
                                      // 动画中显示视口范围内的页（旧页滑出 + 新页滑入）。
                                      offstage:
                                          !(i == _index ||
                                              i == _premount ||
                                              (_pageMotion.isAnimating &&
                                                  (i - page).abs() < 1)),
                                      child: Transform.translate(
                                        offset: Offset((i - page) * width, 0),
                                        // RepaintBoundary 把页面内容缓存为独立图层：
                                        // 动画期间 Transform 只移动图层（GPU 合成），
                                        // 不触发页面内容的逐帧 repaint。
                                        child: RepaintBoundary(
                                          child: TickerMode(
                                            enabled: i == _index,
                                            child: _tabChild(i),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                            ],
                          );
                        },
                      );
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      // 上游 Wenku8 GlassDock：胶囊、拖动预览和液态玻璃选中区；短剧视频流
      // 与 OLED 纯黑下改用同色静态底板，不对每帧变化的画面做实时折射。
      //
      // DockAutoHideSlide 把底栏包成“下滚收起 / 上滑露出”（PiliPlus 同参：
      // 500ms 强调三段曲线）。收起只平移不改变槽位高度（extendBody 下内容
      // 本来就画在 dock 下方），滚动位置与安全区都不因它变化。
      bottomNavigationBar: tablet
          ? null
          : DockAutoHideSlide(
              hide: _dockAutoHide,
              // 墨水屏已通过 disabledProbe 完全禁用收起；此处只保证进入 eink 时
              // reveal 回正的过渡零帧落位，不跑 500ms 残影。
              reduceMotion: einkModeNotifier.value,
              child: ShellDock(
                selectedIndex: _index,
                onSelected: _selectTab,
                // 短剧视频流已移除：不存在「dock 压在黑底视频上」的场景。
                overVideo: false,
                staticMaterial: shellDockStaticMaterial(overVideo: false),
              ),
            ),
    );
  }

  /// 后端启动失败时的整屏错误页。
  ///
  /// 失败路径必须说清原因并留下重试与服务面板入口：本地服务没起来时，用户
  /// 仍要能进离线阅读、查服务面板、或重置代理后再试。成功路径不再显示这层
  /// 整屏提示（#318），所以这里是唯一还会整屏接管的地方。
  Widget _backendFailureView(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  LucideIcons.triangle_alert,
                  color: Theme.of(context).colorScheme.error,
                ),
                const SizedBox(height: 16),
                const Text('启动失败'),
                TextButton.icon(
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const CachedBooksPage()),
                  ),
                  icon: const Icon(LucideIcons.download),
                  label: const Text('离线阅读'),
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Text(
                    _backendError ?? '',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12, color: Colors.red),
                  ),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: _startBackend,
                  child: const Text('重试'),
                ),
                TextButton.icon(
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const ApiServicePage()),
                  ),
                  icon: const Icon(LucideIcons.settings),
                  label: const Text('服务面板'),
                ),
                if (isWindowsDesktop || isLinuxDesktop)
                  TextButton(
                    onPressed: _resetProxyAndRetry,
                    child: Text(isLinuxDesktop ? '重置代理为默认连接并重试' : '重置代理为直连并重试'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
