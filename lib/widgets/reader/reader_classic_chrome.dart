// Classic reader chrome. Chapter scrubbing only previews locally; the reader
// loads and persists the target once, on release.
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../services/reader_preferences.dart';
import 'reader_classic_listening_controls.dart';
import 'reader_listen_capsule.dart';
import 'reader_theme.dart';

class ReaderClassicToolbar extends StatelessWidget {
  const ReaderClassicToolbar({
    super.key,
    required this.preset,
    required this.showCache,
    required this.showComments,
    required this.inShelf,
    required this.onBack,
    required this.onCache,
    required this.onComments,
    required this.onShelf,
    required this.onShare,
    required this.onMore,
  });

  final ReaderThemePreset preset;
  final bool showCache;
  final bool showComments;
  final bool inShelf;
  final VoidCallback onBack;
  final VoidCallback onCache;
  final VoidCallback onComments;
  final VoidCallback onShelf;
  final VoidCallback? onShare;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) => Material(
    key: const ValueKey('reader-classic-toolbar'),
    color: preset.panelColor,
    surfaceTintColor: Colors.transparent,
    child: SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: LayoutBuilder(
          builder: (context, bounds) => SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: math.max(bounds.maxWidth, 352),
              child: Row(
                children: [
                  _action(
                    'reader-back-entry',
                    LucideIcons.arrow_left,
                    '返回书籍',
                    onBack,
                  ),
                  Expanded(
                    child: TextButton(
                      key: const ValueKey('reader-shelf-button'),
                      onPressed: onShelf,
                      style: TextButton.styleFrom(
                        foregroundColor: preset.textColor,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        minimumSize: const Size(48, 48),
                      ),
                      child: Text(
                        inShelf ? '已加书架' : '加入书架',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 16),
                      ),
                    ),
                  ),
                  if (showCache)
                    _action(
                      'reader-cache',
                      LucideIcons.download,
                      '缓存',
                      onCache,
                    ),
                  if (showComments)
                    _action(
                      'reader-toolbar-chapter-comments',
                      LucideIcons.message_circle,
                      '本章评论',
                      onComments,
                    ),
                  if (onShare != null)
                    _action(
                      'reader-share',
                      LucideIcons.share,
                      '分享书籍链接',
                      onShare,
                    ),
                  _action(
                    'reader-classic-more',
                    LucideIcons.ellipsis_vertical,
                    '更多阅读操作',
                    onMore,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _action(
    String key,
    IconData icon,
    String label,
    VoidCallback? onTap,
  ) => IconButton(
    key: ValueKey(key),
    tooltip: label,
    onPressed: onTap,
    constraints: const BoxConstraints.tightFor(width: 48, height: 48),
    icon: Icon(
      icon,
      size: 24,
      color: onTap == null ? preset.mutedTextColor : preset.textColor,
    ),
  );
}

class ReaderClassicControls extends StatefulWidget {
  const ReaderClassicControls({
    super.key,
    required this.preset,
    required this.chapterIndex,
    required this.chapterCount,
    required this.chapterTitleAt,
    required this.onPrevious,
    required this.onNext,
    required this.onSeekEnd,
    required this.onDirectory,
    required this.onAppearance,
    required this.onSearch,
    required this.onAutoTurn,
    required this.onReplace,
    required this.onListen,
    required this.onSettings,
    required this.onAi,
    this.autoTurnActive = false,
    this.playback,
    this.aiLabel = 'AI 校对',
  });

  final ReaderThemePreset preset;
  final int chapterIndex;
  final int chapterCount;
  final String Function(int index) chapterTitleAt;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final ValueChanged<int> onSeekEnd;
  final VoidCallback onDirectory;
  final VoidCallback onAppearance;
  final VoidCallback? onSearch;
  final VoidCallback onAutoTurn;
  final VoidCallback onReplace;
  final VoidCallback? onListen;
  final VoidCallback onSettings;
  final bool autoTurnActive;
  final ReaderMenuPlayback? playback;
  final VoidCallback onAi;
  final String aiLabel;

  @override
  State<ReaderClassicControls> createState() => _ReaderClassicControlsState();
}

class _ReaderClassicControlsState extends State<ReaderClassicControls> {
  double? _seek;
  final _bubble = OverlayPortalController();
  final _bubbleLink = LayerLink();

  @override
  void didUpdateWidget(ReaderClassicControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playback == null &&
        widget.playback != null &&
        _seek != null) {
      _seek = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _bubble.hide();
      });
    }
    if (_seek != null &&
        (oldWidget.chapterIndex != widget.chapterIndex ||
            oldWidget.chapterCount != widget.chapterCount)) {
      _seek = null;
      _bubble.hide();
    }
  }

  double get _seekMax => math.max(0, widget.chapterCount - 1).toDouble();
  double get _seekValue =>
      (_seek ?? widget.chapterIndex.toDouble()).clamp(0, _seekMax);
  int get _seekIndex => _seekValue.round();

  void _commitSeek(double value) {
    final target = value.round().clamp(0, _seekMax.toInt());
    _bubble.hide();
    setState(() => _seek = null);
    widget.onSeekEnd(target);
  }

  @override
  Widget build(BuildContext context) {
    final preset = widget.preset;
    return Theme(
      data: preset.theme(Theme.of(context)),
      child: OverlayPortal(
        controller: _bubble,
        overlayChildBuilder: (context) => Positioned(
          width: math.min(280, MediaQuery.sizeOf(context).width - 48),
          child: CompositedTransformFollower(
            link: _bubbleLink,
            showWhenUnlinked: false,
            targetAnchor: Alignment.topCenter,
            followerAnchor: Alignment.bottomCenter,
            offset: const Offset(0, -12),
            child: IgnorePointer(
              child: Material(
                key: const ValueKey('reader-classic-seek-preview'),
                color: preset.textColor.withValues(alpha: .86),
                borderRadius: BorderRadius.circular(40),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 12,
                  ),
                  child: Text(
                    '${widget.chapterCount <= 1 ? 0 : (_seekValue / _seekMax * 100).round()}%\n${widget.chapterCount == 0 ? '' : widget.chapterTitleAt(_seekIndex)}',
                    textAlign: TextAlign.center,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: preset.backgroundColor,
                      fontSize: 14,
                      height: 1.5,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        child: CompositedTransformTarget(
          link: _bubbleLink,
          child: _AnimatedContentHeight(
            duration:
                preset.isEink ||
                    MediaQuery.disableAnimationsOf(context) ||
                    MediaQuery.accessibleNavigationOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 220),
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(16),
              ),
              // 墨水屏专版：不做实时模糊。Kindle 是纯 CPU 光栅化，sigma 12 的
              // 高斯模糊每帧都要重算整块背景，翻页时明显掉帧。sigma 归零后
              // BackdropFilter 等于直通，不产生离屏模糊开销；面板底色同时改为
              // 不透明（墨水屏呈现不了半透明叠加）。
              child: BackdropFilter(
                filter: ImageFilter.blur(
                  sigmaX: preset.isEink ? 0 : 12,
                  sigmaY: preset.isEink ? 0 : 12,
                ),
                child: Material(
                  key: const ValueKey('reader-classic-controls-panel'),
                  color: preset.isEink
                      ? preset.panelColor
                      : preset.panelColor.withValues(alpha: .86),
                  surfaceTintColor: Colors.transparent,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(context).height * .62,
                    ),
                    child: SingleChildScrollView(
                      child: SafeArea(
                        top: false,
                        minimum: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.playback case final playback?)
                              ReaderClassicListeningControls(
                                preset: preset,
                                playback: playback,
                              )
                            else
                              _chapterSeek(preset),
                            _actions(),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _chapterSeek(ReaderThemePreset preset) {
    final count = widget.chapterCount;
    final enabled = count > 1;
    final index = _seekIndex;
    return Row(
      children: [
        IconButton(
          key: const ValueKey('reader-classic-previous-chapter'),
          tooltip: '上一章',
          onPressed: widget.onPrevious,
          style: IconButton.styleFrom(
            foregroundColor: preset.textColor,
            disabledForegroundColor: preset.mutedTextColor,
            minimumSize: const Size(48, 48),
          ),
          icon: const Icon(LucideIcons.chevron_first, size: 24),
        ),
        Expanded(
          child: Semantics(
            key: const ValueKey('reader-classic-chapter-seek-semantics'),
            label: '整书选章',
            value: count == 0 ? '没有章节' : '第 ${index + 1} 章 / 共 $count 章',
            increasedValue: count == 0
                ? null
                : '第 ${(index + 2).clamp(1, count)} 章 / 共 $count 章',
            decreasedValue: count == 0
                ? null
                : '第 ${index.clamp(1, count)} 章 / 共 $count 章',
            slider: true,
            enabled: enabled,
            onIncrease: enabled && index < count - 1
                ? () => _commitSeek(_seekValue + 1)
                : null,
            onDecrease: enabled && index > 0
                ? () => _commitSeek(_seekValue - 1)
                : null,
            child: ExcludeSemantics(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 20,
                  activeTrackColor: preset.mutedTextColor.withValues(
                    alpha: .25,
                  ),
                  inactiveTrackColor: preset.mutedTextColor.withValues(
                    alpha: .08,
                  ),
                  thumbColor: preset.panelColor,
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 12,
                    elevation: 3,
                  ),
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 18,
                  ),
                  showValueIndicator: ShowValueIndicator.never,
                  trackShape: const RoundedRectSliderTrackShape(),
                ),
                child: Slider(
                  key: const ValueKey('reader-chapter-seek'),
                  min: 0,
                  max: _seekMax,
                  value: _seekValue,
                  onChangeStart: enabled
                      ? (value) {
                          setState(() => _seek = value);
                          _bubble.show();
                        }
                      : null,
                  onChanged: enabled
                      ? (value) => setState(() => _seek = value)
                      : null,
                  onChangeEnd: enabled ? _commitSeek : null,
                ),
              ),
            ),
          ),
        ),
        IconButton(
          key: const ValueKey('reader-classic-next-chapter'),
          tooltip: '下一章',
          onPressed: widget.onNext,
          style: IconButton.styleFrom(
            foregroundColor: preset.textColor,
            disabledForegroundColor: preset.mutedTextColor,
            minimumSize: const Size(48, 48),
          ),
          icon: const Icon(LucideIcons.chevron_last, size: 24),
        ),
      ],
    );
  }

  Widget _actions() => Column(
    key: const ValueKey('reader-classic-actions'),
    children: [
      Row(
        key: const ValueKey('reader-classic-action-row'),
        children: [
          _action(
            'reader-full-search-entry',
            LucideIcons.search,
            '搜索',
            widget.onSearch,
          ),
          _action(
            'reader-auto-turn-entry',
            LucideIcons.circle_play,
            '自动',
            widget.onAutoTurn,
            selected: widget.autoTurnActive,
          ),
          _action(
            'reader-replace-entry',
            LucideIcons.replace,
            '替换',
            widget.onReplace,
          ),
          _action(
            'reader-ai',
            LucideIcons.sparkles,
            widget.aiLabel,
            widget.onAi,
          ),
        ],
      ),
      Row(
        key: const ValueKey('reader-classic-action-row-secondary'),
        children: [
          _action(
            'reader-catalogue-entry',
            LucideIcons.list,
            '目录',
            widget.onDirectory,
          ),
          _action(
            'reader-classic-listen-entry',
            LucideIcons.headphones,
            '朗读',
            widget.onListen,
            selected: widget.playback != null,
          ),
          _action(
            'reader-settings',
            LucideIcons.a_large_small,
            '界面',
            widget.onAppearance,
          ),
          _action(
            'reader-more-settings-entry',
            LucideIcons.settings,
            '设置',
            widget.onSettings,
          ),
        ],
      ),
    ],
  );

  Widget _action(
    String key,
    IconData icon,
    String label,
    VoidCallback? onTap, {
    bool selected = false,
  }) => Expanded(
    child: _ClassicAction(
      key: ValueKey(key),
      icon: icon,
      label: label,
      onTap: onTap,
      selected: selected,
    ),
  );
}

class _AnimatedContentHeight extends StatefulWidget {
  const _AnimatedContentHeight({required this.duration, required this.child});

  final Duration duration;
  final Widget child;

  @override
  State<_AnimatedContentHeight> createState() => _AnimatedContentHeightState();
}

class _AnimatedContentHeightState extends State<_AnimatedContentHeight> {
  double? _height;
  Size? _measured;

  void _measure(Size size) {
    if (size == _measured) return;
    _measured = size;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _height = size.height);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_height == null) {
      return _MeasureSize(onSize: _measure, child: widget.child);
    }
    return AnimatedContainer(
      duration: widget.duration,
      height: _height,
      alignment: Alignment.bottomCenter,
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.bottomCenter,
          minHeight: 0,
          maxHeight: double.infinity,
          child: _MeasureSize(onSize: _measure, child: widget.child),
        ),
      ),
    );
  }
}

class _MeasureSize extends SingleChildRenderObjectWidget {
  const _MeasureSize({required this.onSize, required super.child});

  final ValueChanged<Size> onSize;

  @override
  _RenderMeasureSize createRenderObject(BuildContext context) =>
      _RenderMeasureSize(onSize);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderMeasureSize renderObject,
  ) {
    renderObject.onSize = onSize;
  }
}

class _RenderMeasureSize extends RenderProxyBox {
  _RenderMeasureSize(this.onSize);

  ValueChanged<Size> onSize;
  Size? _reported;

  @override
  void performLayout() {
    super.performLayout();
    if (size == _reported) return;
    _reported = size;
    onSize(size);
  }
}

class _ClassicAction extends StatelessWidget {
  const _ClassicAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.selected = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    child: TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(
        foregroundColor: selected
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.onSurface,
        backgroundColor: selected
            ? Theme.of(context).colorScheme.primary.withValues(alpha: .12)
            : null,
        minimumSize: const Size(48, 60),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 24),
          const SizedBox(height: 3),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, height: 1.2),
          ),
        ],
      ),
    ),
  );
}
