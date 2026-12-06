import 'package:flutter/foundation.dart' show visibleForTesting;
import '../../models/video_model.dart';
import 'social_common.dart';

/// Публичные видео Instagram (Reels, посты с видео, IGTV).
class InstagramService {
  final PageFetcher _fetcher = PageFetcher();

  static const _hosts = ['instagram.com', 'instagr.am'];

  static bool _accept(Uri uri) {
    final p = uri.path;
    return RegExp(r'^/(?:[\w.]+/)?(?:p|reels?|tv)/[\w-]+').hasMatch(p) ||
        RegExp(r'^/share/(?:reel|p|r|v)?/?[\w-]+').hasMatch(p);
  }

  static String? extractUrl(String text) => findLink(text, _hosts, _accept);
  static bool isUrl(String text) => extractUrl(text) != null;

  static String? _shortcode(String url) =>
      RegExp(r'/(?:p|reels?|tv)/([\w-]+)').firstMatch(url)?.group(1);

  Future<VideoDetailsModel> fetchVideoDetails(String rawUrl) async {
    final link = withScheme(extractUrl(rawUrl) ?? rawUrl.trim());
    final code = _shortcode(link);
    final pageUrl =
        code != null ? 'https://www.instagram.com/p/$code/' : link; // share/...

    IgMediaData media;
    try {
      media = await _fetcher.fetch<IgMediaData>(
        pageUrl,
        cookieUrl: 'https://www.instagram.com',
        waitForJs: "document.documentElement.innerHTML.includes('video_versions')"
            " || location.pathname.startsWith('/accounts/login')",
        parse: _parseMainPage,
      );
    } on SiteException catch (e) {
      // Запасной путь — встраиваемая версия поста (чаще отдаётся без входа)
      if (code == null) rethrow;
      try {
        media = await _fetcher.fetch<IgMediaData>(
          'https://www.instagram.com/p/$code/embed/captioned/',
          cookieUrl: 'https://www.instagram.com',
          waitForJs: "document.documentElement.innerHTML.includes('video_url')",
          parse: _parseEmbedPage,
        );
      } catch (_) {
        throw e; // показываем исходную, более понятную ошибку
      }
    }
    return _buildDetails(media);
  }

  @visibleForTesting
  static IgMediaData parseMainPageForTest(PageResult page) =>
      _parseMainPage(page);

  static IgMediaData _parseMainPage(PageResult page) {
    final path = Uri.tryParse(page.finalUrl)?.path ?? '';
    final html = page.html;

    final idx = html.indexOf('"video_versions":');
    if (idx < 0) {
      if (path.startsWith('/accounts/login')) {
        throw SiteException(
          'Instagram требует вход в аккаунт. Пост закрыт, либо превышен '
          'лимит анонимных просмотров — попробуйте позже.',
          definitive: false,
        );
      }
      if (html.contains('"is_video":false') ||
          (html.contains('"media_type":1') &&
              !html.contains('"media_type":2'))) {
        throw SiteException('В этом посте Instagram нет видео (только фото).',
            definitive: page.fromBrowser);
      }
      throw SiteException('Instagram не отдал данные видео.',
          definitive: false);
    }

    final versions = jsonValueAfterKey(html, 'video_versions', from: idx);
    final variants = <VideoVariant>[];
    if (versions is List) {
      for (final v in versions) {
        if (v is! Map || v['url'] is! String) continue;
        final w = (v['width'] as num?)?.toInt();
        final h = (v['height'] as num?)?.toInt();
        variants.add(VideoVariant(
          url: v['url'] as String,
          height: (w != null && h != null) ? (w < h ? w : h) : null,
        ));
      }
    }

    // DASH (часто есть качество выше, чем у готовых MP4)
    String? audioUrl;
    final dashIdx = html.indexOf('"video_dash_manifest":"', idx > 2000 ? idx - 2000 : 0);
    if (dashIdx >= 0) {
      final m = RegExp(r'"video_dash_manifest":"((?:[^"\\]|\\.)*)"')
          .matchAsPrefix(html, dashIdx);
      if (m != null) {
        final reps = parseMpd(jsonUnescape(m.group(1)!));
        audioUrl = _bestAudio(reps);
        if (audioUrl != null) {
          variants.addAll(_dashVariants(reps, audioUrl));
        }
      }
    }

    return IgMediaData(
      page: page,
      variants: variants,
      audioUrl: audioUrl,
      title: _caption(html, idx),
      author: _nearString(html, 'username', idx),
      thumbnail: _thumbnail(html, idx),
      duration: _num(html, 'video_duration', idx),
      code: _shortcode(page.finalUrl) ?? '',
    );
  }

  @visibleForTesting
  static IgMediaData parseEmbedPageForTest(PageResult page) =>
      _parseEmbedPage(page);

  static IgMediaData _parseEmbedPage(PageResult page) {
    final html = page.html;
    final m = RegExp(r'\\*"video_url\\*"\s*:\s*\\*"(.*?)\\*"').firstMatch(html);
    if (m == null) {
      throw SiteException('Во встраиваемой версии поста нет видео.',
          definitive: page.fromBrowser);
    }
    final url = deepUnescape(m.group(1)!);
    if (!url.startsWith('http')) {
      throw SiteException('Не удалось разобрать ссылку на видео Instagram.');
    }
    final userM = RegExp(r'\\*"username\\*"\s*:\s*\\*"([\w.]+)').firstMatch(html);
    return IgMediaData(
      page: page,
      variants: [VideoVariant(url: url)],
      title: metaContent(html, 'og:title') ??
          RegExp(r'class="Caption"[^>]*>(.*?)</div>', dotAll: true)
              .firstMatch(html)
              ?.group(1)
              ?.replaceAll(RegExp(r'<[^>]+>'), ' '),
      author: userM?.group(1),
      thumbnail: metaContent(html, 'og:image'),
      code: _shortcode(page.finalUrl) ?? '',
    );
  }

  static String? _bestAudio(List<MpdRepresentation> reps) {
    final audio = reps.where((r) => r.isAudio).toList()
      ..sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
    return audio.isNotEmpty ? audio.first.url : null;
  }

  static List<VideoVariant> _dashVariants(
      List<MpdRepresentation> reps, String audioUrl) {
    final out = <VideoVariant>[];
    for (final r in reps.where((r) => !r.isAudio && r.isAvc)) {
      final w = r.width, h = r.height;
      out.add(VideoVariant(
        url: r.url,
        height: (w != null && h != null) ? (w < h ? w : h) : h,
        audioUrl: audioUrl,
        bitrate: r.bandwidth,
      ));
    }
    return out;
  }

  /// Строковое значение ключа, ближайшее к позиции [near].
  static String? _nearString(String html, String key, int near) {
    String? best;
    var bestDist = 1 << 30;
    for (final m in RegExp('"$key":"((?:[^"\\\\]|\\\\.)*)"').allMatches(html)) {
      final d = (m.start - near).abs();
      if (d < bestDist) {
        bestDist = d;
        best = jsonUnescape(m.group(1)!);
      }
    }
    return best;
  }

  static String? _caption(String html, int near) {
    String? best;
    var bestDist = 1 << 30;
    final re = RegExp(r'"caption":\{[^{}]*?"text":"((?:[^"\\]|\\.)*)"');
    for (final m in re.allMatches(html)) {
      final d = (m.start - near).abs();
      if (d < bestDist) {
        bestDist = d;
        best = jsonUnescape(m.group(1)!);
      }
    }
    return best ?? metaContent(html, 'og:title');
  }

  static String? _thumbnail(String html, int near) {
    final re = RegExp(r'"image_versions2":\{"candidates":\[\{[^{}]*?"url":"((?:[^"\\]|\\.)*)"');
    String? best;
    var bestDist = 1 << 30;
    for (final m in re.allMatches(html)) {
      final d = (m.start - near).abs();
      if (d < bestDist) {
        bestDist = d;
        best = jsonUnescape(m.group(1)!);
      }
    }
    return best ?? metaContent(html, 'og:image');
  }

  static double? _num(String html, String key, int near) {
    double? best;
    var bestDist = 1 << 30;
    for (final m in RegExp('"$key":([\\d.]+)').allMatches(html)) {
      final d = (m.start - near).abs();
      if (d < bestDist) {
        bestDist = d;
        best = double.tryParse(m.group(1)!);
      }
    }
    return best;
  }

  Future<VideoDetailsModel> _buildDetails(IgMediaData m) async {
    final headers = <String, String>{
      'User-Agent': m.page.userAgent,
      'Referer': 'https://www.instagram.com/',
    };
    final options = await buildDirectOptions(
      idPrefix: 'ig',
      variants: m.variants,
      headers: headers,
      fetcher: _fetcher,
      audioOnlyUrl: m.audioUrl,
    );
    final author = (m.author ?? '').isNotEmpty ? m.author! : 'Instagram';
    return VideoDetailsModel(
      id: 'ig${m.code}',
      title: shortTitle(m.title, 'Instagram видео от $author'),
      author: author,
      duration: m.duration != null
          ? Duration(milliseconds: (m.duration! * 1000).round())
          : null,
      thumbnailUrl: m.thumbnail ?? '',
      webpageUrl: m.page.finalUrl,
      options: options,
      source: VideoSource.instagram,
    );
  }

  void dispose() => _fetcher.dispose();
}

class IgMediaData {
  final PageResult page;
  final List<VideoVariant> variants;
  final String? audioUrl;
  final String? title;
  final String? author;
  final String? thumbnail;
  final double? duration;
  final String code;

  IgMediaData({
    required this.page,
    required this.variants,
    this.audioUrl,
    this.title,
    this.author,
    this.thumbnail,
    this.duration,
    required this.code,
  });
}
