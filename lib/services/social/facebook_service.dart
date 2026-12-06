import 'package:flutter/foundation.dart' show visibleForTesting;
import '../../models/video_model.dart';
import 'social_common.dart';

/// Публичные видео Facebook (видео страниц, Watch, Reels, ссылки fb.watch).
class FacebookService {
  final PageFetcher _fetcher = PageFetcher();

  static const _hosts = ['facebook.com', 'fb.watch', 'fb.com'];

  static bool _accept(Uri uri) {
    final host = uri.host.toLowerCase();
    final p = uri.path;
    final q = uri.query;
    if (host.endsWith('fb.watch')) return RegExp(r'^/[\w-]+').hasMatch(p);
    return RegExp(r'^/watch/?$').hasMatch(p) && q.contains('v=') ||
        RegExp(r'^/watch/live').hasMatch(p) ||
        RegExp(r'/videos/(?:[^/]+/)?\d+').hasMatch(p) ||
        RegExp(r'^/reel/\d+').hasMatch(p) ||
        RegExp(r'^/share/(?:v|r)/[\w-]+').hasMatch(p) ||
        RegExp(r'^/(?:video/)?video\.php').hasMatch(p) ||
        RegExp(r'^/(?:story|permalink)\.php').hasMatch(p) ||
        RegExp(r'/posts/[\w-]+').hasMatch(p) ||
        RegExp(r'^/groups/[^/]+/(?:permalink|posts)/').hasMatch(p);
  }

  static String? extractUrl(String text) => findLink(text, _hosts, _accept);
  static bool isUrl(String text) => extractUrl(text) != null;

  static String? _videoId(String url) {
    for (final re in [
      RegExp(r'/videos/(?:[^/?#]+/)?(\d+)'),
      RegExp(r'[?&](?:v|video_id)=(\d+)'),
      RegExp(r'/reel/(\d+)'),
    ]) {
      final m = re.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  Future<VideoDetailsModel> fetchVideoDetails(String rawUrl) async {
    var link = withScheme(extractUrl(rawUrl) ?? rawUrl.trim());
    link = link.replaceFirst(
        RegExp(r'://(?:m|mbasic|web|touch)\.facebook\.com/'),
        '://www.facebook.com/');

    final media = await _fetcher.fetch<FbMediaData>(
      link,
      cookieUrl: 'https://www.facebook.com',
      waitForJs: "(function(){const h=document.documentElement.innerHTML;"
          "return h.includes('progressive_url')||h.includes('playable_url')"
          "||h.includes('browser_native_')||h.includes('manifest_xml')"
          "||!!document.getElementById('login_form');})()",
      parse: _parsePage,
    );
    return _buildDetails(media);
  }

  @visibleForTesting
  static FbMediaData parsePageForTest(PageResult page) => _parsePage(page);

  static FbMediaData _parsePage(PageResult page) {
    final html = page.html;
    final videoId = _videoId(page.finalUrl) ?? _videoId(html.substring(
        0, html.length < 20000 ? html.length : 20000));

    // Позиции упоминаний нужного видео. На странице бывают и рекомендованные
    // видео, поэтому берём ссылки, идущие ПОСЛЕ ID нужного (в JSON Facebook
    // "id" стоит в начале объекта видео), а ближе всего к нему.
    final anchors = <int>[];
    if (videoId != null) {
      for (final m in RegExp('"$videoId"').allMatches(html)) {
        anchors.add(m.start);
      }
    }
    int distance(int pos) {
      if (anchors.isEmpty) return pos; // без ID — первое вхождение
      var after = 1 << 30;
      var any = 1 << 30;
      for (final a in anchors) {
        if (a <= pos && pos - a < after) after = pos - a;
        final d = (pos - a).abs();
        if (d < any) any = d;
      }
      // Ссылки до первого упоминания ID — запасной вариант
      return after < (1 << 30) ? after : (1 << 20) + any;
    }

    const str = r'"((?:[^"\\]|\\.)*)"';
    final candidates = <String, (String, int)>{}; // качество → (url, дистанция)
    void consider(String quality, String rawUrl, int pos) {
      final url = jsonUnescape(rawUrl);
      if (!url.startsWith('http') || url.contains('.mpd')) return;
      final d = distance(pos);
      final old = candidates[quality];
      if (old == null || d < old.$2) candidates[quality] = (url, d);
    }

    for (final m in RegExp('"progressive_url":$str[^}]{0,300}?"quality":"(HD|SD)"')
        .allMatches(html)) {
      consider(m.group(2)!, m.group(1)!, m.start);
    }
    for (final (key, q) in const [
      ('browser_native_hd_url', 'HD'),
      ('playable_url_quality_hd', 'HD'),
      ('browser_native_sd_url', 'SD'),
      ('playable_url', 'SD'),
    ]) {
      for (final m in RegExp('"$key":$str').allMatches(html)) {
        consider(q, m.group(1)!, m.start);
      }
    }

    // DASH-манифест: раздельные видео/звук, обычно до 1080p
    String? manifest;
    var manifestDist = 1 << 30;
    for (final key in const [
      'manifest_xml',
      'dash_manifest_xml_string',
      'dash_manifest',
    ]) {
      for (final m in RegExp('"$key":$str').allMatches(html)) {
        final d = distance(m.start);
        if (d < manifestDist) {
          manifestDist = d;
          manifest = m.group(1);
        }
      }
    }

    final variants = <VideoVariant>[];
    String? audioUrl;
    if (manifest != null) {
      var xml = jsonUnescape(manifest);
      if (xml.startsWith('%3C')) xml = Uri.decodeComponent(xml);
      final reps = parseMpd(xml);
      final audio = reps.where((r) => r.isAudio).toList()
        ..sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
      if (audio.isNotEmpty) {
        audioUrl = audio.first.url;
        final videos = reps.where((r) => !r.isAudio).toList();
        final avc = videos.where((r) => r.isAvc).toList();
        for (final r in (avc.isNotEmpty ? avc : videos)) {
          final w = r.width, h = r.height;
          variants.add(VideoVariant(
            url: r.url,
            height: (w != null && h != null) ? (w < h ? w : h) : h,
            audioUrl: audioUrl,
            bitrate: r.bandwidth,
          ));
        }
      }
    }
    for (final e in candidates.entries) {
      variants.add(VideoVariant(url: e.value.$1, note: e.key));
    }

    if (variants.isEmpty) {
      final path = Uri.tryParse(page.finalUrl)?.path ?? '';
      if (path.contains('/login') || html.contains('id="login_form"')) {
        throw SiteException(
          'Facebook показывает это видео только после входа в аккаунт '
          '(видео не публичное или ограничено по возрасту).',
          definitive: page.fromBrowser,
        );
      }
      throw SiteException('На странице Facebook не найдено видео.',
          definitive: page.fromBrowser);
    }

    // Метаданные
    String? nearest(RegExp re) {
      String? best;
      var bestD = 1 << 30;
      for (final m in re.allMatches(html)) {
        final d = distance(m.start);
        if (d < bestD) {
          bestD = d;
          best = jsonUnescape(m.group(1)!);
        }
      }
      return best;
    }

    var title = metaContent(html, 'og:title') ??
        RegExp(r'<title[^>]*>(.*?)</title>', dotAll: true)
            .firstMatch(html)
            ?.group(1);
    title = title != null
        ? htmlUnescape(title).replaceFirst(RegExp(r'\s*\|\s*Facebook\s*$'), '')
        : null;
    if (title == null || title.trim().isEmpty || title.trim() == 'Facebook') {
      title = metaContent(html, 'og:description');
    }

    final author = nearest(RegExp(
            '"owner":\\{"__typename":"(?:User|Page)"[^{}]*?"name":$str')) ??
        nearest(RegExp('"ownerName":$str'));

    final durMs = RegExp(r'"playable_duration_in_ms":(\d+)').firstMatch(html);
    final durS = RegExp(r'"length_in_second":([\d.]+)').firstMatch(html);
    Duration? duration;
    if (durMs != null) {
      duration = Duration(milliseconds: int.parse(durMs.group(1)!));
    } else if (durS != null) {
      duration =
          Duration(milliseconds: (double.parse(durS.group(1)!) * 1000).round());
    }

    return FbMediaData(
      page: page,
      variants: variants,
      audioUrl: audioUrl,
      title: title,
      author: author,
      thumbnail: metaContent(html, 'og:image') ??
          nearest(RegExp('"preferred_thumbnail":\\{"image":\\{"uri":$str')),
      duration: duration,
      videoId: videoId ?? '',
    );
  }

  Future<VideoDetailsModel> _buildDetails(FbMediaData m) async {
    // yt-dlp: с «браузерным» UA Facebook ограничивает скорость скачивания
    const headers = <String, String>{
      'User-Agent': 'facebookexternalhit/1.1',
      'Referer': 'https://www.facebook.com/',
    };
    final options = await buildDirectOptions(
      idPrefix: 'fb',
      variants: m.variants,
      headers: headers,
      fetcher: _fetcher,
      audioOnlyUrl: m.audioUrl,
    );
    final author = (m.author ?? '').isNotEmpty ? m.author! : 'Facebook';
    return VideoDetailsModel(
      id: 'fb${m.videoId}',
      title: shortTitle(m.title, 'Facebook видео ${m.videoId}'.trim()),
      author: author,
      duration: m.duration,
      thumbnailUrl: m.thumbnail ?? '',
      webpageUrl: m.page.finalUrl,
      options: options,
      source: VideoSource.facebook,
    );
  }

  void dispose() => _fetcher.dispose();
}

class FbMediaData {
  final PageResult page;
  final List<VideoVariant> variants;
  final String? audioUrl;
  final String? title;
  final String? author;
  final String? thumbnail;
  final Duration? duration;
  final String videoId;

  FbMediaData({
    required this.page,
    required this.variants,
    this.audioUrl,
    this.title,
    this.author,
    this.thumbnail,
    this.duration,
    required this.videoId,
  });
}
