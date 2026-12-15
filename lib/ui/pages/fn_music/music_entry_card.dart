import 'package:flutter/material.dart';

import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import 'music_paper_background.dart';

/// 首页顶部一行四张入口卡：漫游 / 收藏 / 最近播放 / 最近添加。
///
/// 版式照飞牛音乐网页版首页 `grid-cols-4 gap-4 pt-3`：四等分列、卡片高度
/// 240（宽度较小时按 224:240 的比例收窄），圆角 12，左下角 15px 白色半粗
/// 标签，图标 72px 居中（上移 16px），选中时整卡轻微放大并加白色描边。
class MusicEntryCard extends StatelessWidget {
  const MusicEntryCard({
    super.key,
    required this.title,
    required this.icon,
    required this.variant,
    required this.onSelect,
    this.onPlay,
    this.mosaicUrls = const [],
    this.mosaicHeaders = const {},
  });

  /// 卡片标签（漫游 / 收藏 / 最近播放 / 最近添加）。
  final String title;

  /// 图标（网页版是 inline SVG 或字体图标，这里用观感对齐的 Material 图标）。
  final IconData icon;

  /// 背景变体：null = 漫游（专辑封面拼贴）；其余三张用动态着色器背景。
  final MusicCardVariant? variant;

  final VoidCallback onSelect;

  /// 右下角播放圆钮（网页版悬停时出现）；为空则只显示标签。
  final VoidCallback? onPlay;

  /// 漫游卡拼贴用的封面（首页已加载的专辑封面，至少 4 张才有意义）。
  final List<String> mosaicUrls;
  final Map<String, String> mosaicHeaders;

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      onSelect: onSelect,
      builder: (context, focused) {
        return AnimatedScale(
          scale: focused ? 1.04 : 1,
          duration: Zm.fast,
          curve: Zm.curve,
          child: AnimatedContainer(
            duration: Zm.fast,
            curve: Zm.curve,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: focused ? 0.42 : 0.26),
                  blurRadius: focused ? 40 : 24,
                  offset: const Offset(0, 30),
                  spreadRadius: focused ? 2 : 0,
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _Background(
                    variant: variant,
                    mosaicUrls: mosaicUrls,
                    mosaicHeaders: mosaicHeaders,
                  ),
                  // 底部压暗，保证左下角白字在亮背景上也读得清。
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.transparent,
                          Colors.black.withValues(alpha: 0.26),
                        ],
                        stops: const [0.55, 1],
                      ),
                    ),
                  ),
                  // 图标：网页版 `-translate-y-4`（上移 16px）居中。
                  Align(
                    alignment: const Alignment(0, -0.35),
                    child: Icon(
                      icon,
                      size: 72,
                      color: Colors.white.withValues(alpha: 0.5),
                    ),
                  ),
                  Positioned(
                    left: 20,
                    bottom: 20,
                    right: 12,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                              height: 1.2,
                              shadows: [
                                Shadow(color: Colors.black54, blurRadius: 6),
                              ],
                            ),
                          ),
                        ),
                        if (onPlay != null) _PlayGlyph(onTap: onPlay!),
                      ],
                    ),
                  ),
                  // 选中态描边：与首页其它卡片的聚焦反馈一致。
                  AnimatedContainer(
                    duration: Zm.fast,
                    curve: Zm.curve,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: focused ? 0.85 : 0),
                        width: 2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

enum MusicCardVariant { favorites, recent, recentlyAdded }

class _Background extends StatelessWidget {
  const _Background({
    required this.variant,
    required this.mosaicUrls,
    required this.mosaicHeaders,
  });

  final MusicCardVariant? variant;
  final List<String> mosaicUrls;
  final Map<String, String> mosaicHeaders;

  @override
  Widget build(BuildContext context) {
    switch (variant) {
      case MusicCardVariant.favorites:
        return const MusicPaperBackground(style: MusicPaperStyle.favorites);
      case MusicCardVariant.recent:
        return const MusicPaperBackground(style: MusicPaperStyle.recent);
      case MusicCardVariant.recentlyAdded:
        return const MusicPaperBackground(style: MusicPaperStyle.recentlyAdded);
      case null:
        return _RoamMosaic(urls: mosaicUrls, headers: mosaicHeaders);
    }
  }
}

/// 漫游卡的封面拼贴：网页版把已载入的专辑封面洗牌铺成 mosaic。这里用首页
/// 已加载的专辑封面铺满 4 格；没有封面时退回暖色渐变。
class _RoamMosaic extends StatelessWidget {
  const _RoamMosaic({required this.urls, required this.headers});

  final List<String> urls;
  final Map<String, String> headers;

  @override
  Widget build(BuildContext context) {
    if (urls.length < 4) {
      return const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF2B1B5A), Color(0xFF6A3FA0), Color(0xFF1F3B73)],
          ),
        ),
      );
    }
    return GridView.builder(
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 2),
      itemCount: 4,
      itemBuilder: (context, i) => Image.network(
        urls[i % urls.length],
        fit: BoxFit.cover,
        headers: headers,
        errorBuilder: (_, _, _) => const ColoredBox(color: Color(0xFF2A1E4A)),
      ),
    );
  }
}

class _PlayGlyph extends StatelessWidget {
  const _PlayGlyph({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '播放',
      child: Incognito(
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.18),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.play_arrow_rounded, size: 22, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

/// 让播放圆钮不再抢焦点：TV 遥控的操作只走整卡一个焦点。
class Incognito extends StatelessWidget {
  const Incognito({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(canRequestFocus: false, child: child);
}
