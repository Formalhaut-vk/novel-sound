import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../models/media_item.dart';
import '../../services/app_theme.dart';
import '../../services/poster_cache.dart';
import '../home/home_archive.dart' show einkCoverFilter;
import '../wenku/wenku_archive.dart' show ArchiveDesign;
import '../wenku/wenku_theme.dart' show WenkuTheme;

/// The cover pipeline shared by the archive carousel, the shelf tiles and the
/// existing `bookshelf_card` cards. It keeps fqapp's single poster cache,
/// file/svg local covers and the e-ink grayscale treatment.
///
/// Upstream `NovelCover` loads through `LegacyCover`/`LocalBookMedia`
/// (`W/lib/app_ui.dart:1531-1748`). Those are a second cache; fqapp maps the
/// remote path to `PosterCache` and the local path to direct file reads.

bool isRemoteCover(String value) {
  final lower = value.toLowerCase();
  return lower.startsWith('http://') || lower.startsWith('https://');
}

/// Decoded pixel width for a logical [width], matching the upstream cap.
int shelfCoverDecodeWidth(double width, double devicePixelRatio) =>
    (width * devicePixelRatio).ceil().clamp(1, 1536);

/// The [ImageProvider] used for remote and raster file covers.
///
/// SVG covers cannot be decoded by `Image`; [ShelfCoverImage] renders those
/// with `SvgPicture.file`.
///
/// Throws [ArgumentError] when [url] is empty or names an `.svg`: callers that
/// handle arbitrary covers must use [ShelfCoverImage] (which branches first),
/// or check [isRemoteCover]/the extension themselves. Never call this for a
/// blank placeholder.
ImageProvider<Object> shelfCoverImageProvider(
  String url,
  double width,
  double devicePixelRatio,
) {
  final value = url.trim();
  final decodeWidth = shelfCoverDecodeWidth(width, devicePixelRatio);
  if (isRemoteCover(value)) {
    // 与 [ShelfCoverImage] 的 CachedNetworkImage(memCacheWidth) 保持同一个
    // provider 形状：磁盘缓存键只看 URL，内存缓存键才会带上解码宽度。
    // 直接用 `maxWidth:` 会改掉磁盘键，预热写进去的文件显示时再下一遍。
    return ResizeImage.resizeIfNeeded(
      decodeWidth,
      null,
      CachedNetworkImageProvider(value, cacheManager: PosterCache.instance),
    );
  }
  if (value.isEmpty || _isSvgPath(value)) {
    throw ArgumentError.value(
      url,
      'url',
      'No image provider for an empty or SVG cover',
    );
  }
  return ResizeImage.resizeIfNeeded(decodeWidth, null, FileImage(File(value)));
}

/// Warms the poster for [url] at the same resolution the face will use.
/// Local covers and SVGs are skipped: there is no cache entry to warm.
Future<void> precacheShelfCover(
  BuildContext context,
  String url,
  double width, {
  double? devicePixelRatio,
}) async {
  final value = url.trim();
  if (!isRemoteCover(value)) return;
  final ratio = devicePixelRatio ?? MediaQuery.devicePixelRatioOf(context);
  try {
    await precacheImage(
      shelfCoverImageProvider(value, width, ratio),
      context,
      onError: (_, _) {},
    );
  } catch (_) {
    // The visible face keeps its normal error/retry path.
  }
}

File? _coverFile(String value) {
  final path = value.toLowerCase().startsWith('file://')
      ? Uri.tryParse(value)?.toFilePath() ?? ''
      : value;
  return path.isEmpty ? null : File(path);
}

bool _isSvgPath(String value) {
  final path = value.toLowerCase().startsWith('file://')
      ? Uri.tryParse(value)?.path ?? value
      : value;
  return path.toLowerCase().endsWith('.svg');
}

/// Archive fallback face for books without a usable cover.
///
/// Matches upstream `NovelCover`'s fallback (`W/lib/app_ui.dart:1624-1662`
/// with the `accent` container at `:1714-1733`): a flat `#202020` plate, the
/// shared 3dp cover radius, `width * .11` padding, a white `width * .16` title
/// and a `width * .085` author. No per-kind tint: decisions #10 asks for the
/// upstream archive look on every shelf surface.
/// 墨水屏线条封面：白底 + 黑色细线框 + 黑色书名，不加载任何位图。
///
/// 墨水屏上灰阶封面会量化成脏斑并留下残影，且每张封面都要下载 + 解码，
/// 在墨水屏设备上是白等。这里完全不发网络请求、不解码图片，只画线框和
/// 文字——列表滚动零解码开销，也不会有残影。
///
/// 视觉约定与 [ShelfCoverFallback] 对齐（同样的圆角、内边距、字号比例），
/// 只是把实心色块换成描边，保证书架在两种模式下排版完全一致。
class EinkLineCover extends StatelessWidget {
  const EinkLineCover({
    super.key,
    required this.item,
    required this.width,
    required this.height,
  });

  final MediaItem item;
  final double width, height;

  static const Key coverKey = Key('eink-line-cover');

  @override
  Widget build(BuildContext context) {
    final title = item.title.trim();
    final author = item.author.trim();
    // 细线宽度随封面尺寸走，小封面不至于被 0.6 的线糊成一个黑块。
    final hairline = width < 40 ? 0.8 : 1.0;
    return SizedBox(
      key: coverKey,
      width: width,
      height: height,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(ArchiveDesign.coverRadius),
          border: Border.all(color: Colors.black, width: hairline),
        ),
        child: Padding(
          padding: EdgeInsets.all(width * .1),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text(
                title.isEmpty ? '未命名作品' : title,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                textScaler: TextScaler.noScaling,
                style: TextStyle(
                  color: Colors.black,
                  fontWeight: FontWeight.w600,
                  fontSize: width * .15,
                  height: 1.25,
                ),
              ),
              if (author.isNotEmpty) ...[
                SizedBox(height: width * .05),
                Text(
                  author,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    color: Colors.black,
                    fontSize: width * .085,
                    height: 1.2,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class ShelfCoverFallback extends StatelessWidget {
  const ShelfCoverFallback({
    super.key,
    required this.item,
    required this.width,
    required this.height,
  });
  final MediaItem item;
  final double width, height;

  static const Key coverKey = Key('shelf-cover-fallback');

  @override
  Widget build(BuildContext context) {
    final title = item.title.trim();
    return SizedBox(
      key: coverKey,
      width: width,
      height: height,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(ArchiveDesign.coverRadius),
        child: ColoredBox(
          color: WenkuTheme.accent,
          child: Padding(
            padding: EdgeInsets.all(width * .11),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Text(
                  title.isEmpty ? '未命名作品' : title,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: width * .16,
                    height: 1.25,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  item.author.trim(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: .75),
                    fontSize: width * .085,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Renders one shelf cover: remote posters through [PosterCache], local
/// raster files, SVG files, the e-ink grayscale filter and a caller-provided
/// fallback.
class ShelfCoverImage extends StatelessWidget {
  const ShelfCoverImage({
    super.key,
    required this.item,
    required this.width,
    required this.height,
    this.fallback,
    this.fit = BoxFit.cover,
    this.radius = 0,
    this.decodeWidth,
  });
  final MediaItem item;
  final double width, height;
  final Widget? fallback;
  final BoxFit fit;
  final double radius;
  final int? decodeWidth;

  @override
  Widget build(BuildContext context) {
    // 墨水屏：只画线条，不发任何图片请求、不解码位图（见 [EinkLineCover]）。
    // 放在最前面拦截，远程封面 / 本地文件 / SVG 三条分支都不会走到。
    if (einkModeNotifier.value) {
      return EinkLineCover(item: item, width: width, height: height);
    }
    final placeholder = fallback ?? _fallback();
    final value = item.cover.trim();
    final decode =
        decodeWidth ??
        shelfCoverDecodeWidth(width, MediaQuery.devicePixelRatioOf(context));
    final Widget art;
    if (value.isEmpty) {
      art = placeholder;
    } else if (isRemoteCover(value)) {
      art = CachedNetworkImage(
        cacheManager: PosterCache.instance,
        imageUrl: value,
        fit: fit,
        memCacheWidth: decode,
        fadeInDuration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 120),
        placeholder: (_, _) => placeholder,
        errorWidget: (_, _, _) => placeholder,
      );
    } else {
      final file = _coverFile(value);
      if (file == null) {
        art = placeholder;
      } else if (_isSvgPath(value)) {
        art = SvgPicture.file(
          file,
          fit: fit,
          placeholderBuilder: (_) => placeholder,
        );
      } else {
        art = Image.file(
          file,
          fit: fit,
          cacheWidth: decode,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => placeholder,
        );
      }
    }
    Widget result = SizedBox(width: width, height: height, child: art);
    if (einkModeNotifier.value) {
      result = ColorFiltered(colorFilter: einkCoverFilter, child: result);
    }
    if (radius > 0) {
      result = ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: result,
      );
    }
    return result;
  }

  Widget _fallback() =>
      ShelfCoverFallback(item: item, width: width, height: height);
}
