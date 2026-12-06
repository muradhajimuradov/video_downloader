import 'package:flutter/foundation.dart' show visibleForTesting;
import 'dart:convert';

import '../../models/video_model.dart';
import 'social_common.dart';

/// Публичные видео TikTok (логика по образцу экстрактора yt-dlp).
class TikTokService {
  final PageFetcher _fetcher = PageFetcher();

  static const _hosts = ['tiktok.com'];

  static bool _accept(Uri uri) {
    final host = uri.host.toLowerCase();
    final path = uri.path;
    // Короткие ссылки: vm.tiktok.com/XXXX, vt.tiktok.com/XXXX
    if (host.startsWith('vm.') || host.startsWith('vt.')) {
      return RegExp(r'^/\w+').hasMatch(path);
    }
    return RegExp(r'^/@[\w.-]+/video/\d+').hasMatch(path) ||
        RegExp(r'^/t/\w+').hasMatch(path) ||
        RegExp(r'^/(?:embed(?:/v2)?|v)/\d+').hasMatch(path) ||
        RegExp(r'^/share/video/\d+').hasMatch(path);
  }

  static String? extractUrl(String text) => findLink(text, _hosts, _accept);
  static bool isUrl(String text) => extractUrl(text) != null;

  static String? _videoIdFrom(String url) =>
      RegExp(r'/(?:video|embed(?:/v2)?|v)/(\d+)').firstMatch(url)?.group(1);

  Future<VideoDetailsModel> fetchVideoDetails(String rawUrl) async {
    final link = withScheme(extractUrl(rawUrl) ?? rawUrl.trim());

    // embed/v → обычная страница видео
    final directId = _videoIdFrom(link);
    final pageUrl = directId != null && !link.contains('/@')
        ? 'https://www.tiktok.com/@_/video/$directId'
        : link;

    final item = await _fetcher.fetch<TikTokPageData>(
      pageUrl,
      cookieUrl: 'https://www.tiktok.com',
      waitForJs:
          "document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__')",
      parse: _parsePage,
    );
    return _buildDetails(item);
  }

  @visibleForTesting
  static TikTokPageData parsePageForTest(PageResult page) => _parsePage(page);

  static TikTokPageData _parsePage(PageResult page) {
    if (Uri.tryParse(page.finalUrl)?.path.startsWith('/login') ?? false) {
      throw SiteException('TikTok требует вход в аккаунт для этого видео.',
          definitive: page.fromBrowser);
    }

    final m = RegExp(
      r'<script[^>]+id="__UNIVERSAL_DATA_FOR_REHYDRATION__"[^>]*>(.*?)</script>',
      dotAll: true,
    ).firstMatch(page.html);
    if (m == null) {
      throw SiteException('TikTok не отдал данные страницы.', definitive: false);
    }

    final data = jsonDecode(m.group(1)!);
    final scope = data is Map ? data['__DEFAULT_SCOPE__'] : null;
    final detail = scope is Map ? scope['webapp.video-detail'] : null;
    if (detail is! Map) {
      throw SiteException('На странице нет данных видео TikTok.',
          definitive: false);
    }

    final status = (detail['statusCode'] as num?)?.toInt() ?? 0;
    if (status == 10216 || status == 10222) {
      throw SiteException(
          'Это видео TikTok приватное (или аккаунт закрыт) — скачать нельзя.');
    }
    if (status == 10204) {
      throw SiteException('TikTok заблокировал доступ к видео с вашего IP.');
    }
    if (status != 0) {
      throw SiteException(
          'Видео TikTok недоступно (код $status). Возможно, оно удалено.',
          definitive: page.fromBrowser);
    }

    final itemStruct = (detail['itemInfo'] as Map?)?['itemStruct'];
    if (itemStruct is! Map) {
      throw SiteException('TikTok не вернул описание видео.', definitive: false);
    }
    final item = Map<String, dynamic>.from(itemStruct);

    if (item['imagePost'] != null) {
      throw SiteException(
          'Это фото-пост (слайд-шоу), а не видео — такие посты не поддерживаются.');
    }
    if (item['video'] is! Map) {
      if (item['isContentClassified'] == true) {
        throw SiteException(
            'TikTok показывает это видео только после входа (18+).');
      }
      throw SiteException('В этом посте TikTok нет видео.');
    }

    return TikTokPageData(item, page);
  }

  Future<VideoDetailsModel> _buildDetails(TikTokPageData t) async {
    final item = t.item;
    final video = Map<String, dynamic>.from(item['video'] as Map);
    final page = t.page;

    // Для скачивания с CDN TikTok нужны cookie страницы и тот же User-Agent
    final headers = <String, String>{
      'User-Agent': page.userAgent,
      'Referer': 'https://www.tiktok.com/',
      if (page.cookies.isNotEmpty) 'Cookie': page.cookieHeader,
    };

    bool usable(String url) {
      final u = Uri.tryParse(url);
      if (u == null || !url.startsWith('http')) return false;
      if (u.host == 'www.tiktok.com') return false; // нерабочие ссылки
      if (u.path.endsWith('/media-video-hvc1/')) return false; // без звука
      return true;
    }

    final h264 = <VideoVariant>[];
    final other = <VideoVariant>[];
    for (final b in (video['bitrateInfo'] as List? ?? const [])) {
      if (b is! Map || b['PlayAddr'] is! Map) continue;
      final play = b['PlayAddr'] as Map;
      final urls = (play['UrlList'] as List? ?? const [])
          .whereType<String>()
          .where(usable)
          .toList();
      if (urls.isEmpty) continue;

      final codec = '${b['CodecType'] ?? ''} ${play['UrlKey'] ?? ''}'.toLowerCase();
      if (codec.contains('bytevc2')) continue; // пока нигде не воспроизводится

      final w = (play['Width'] as num?)?.toInt();
      final h = (play['Height'] as num?)?.toInt();
      final short = (w != null && h != null) ? (w < h ? w : h) : null;

      final variant = VideoVariant(
        url: urls.first,
        height: short ?? _heightFromKey(play['UrlKey']?.toString()),
        sizeBytes: (play['DataSize'] as num?)?.toInt(),
        bitrate: (b['Bitrate'] as num?)?.toInt() ?? 0,
        note: codec.contains('h264') ? null : 'HEVC',
      );
      (codec.contains('h264') ? h264 : other).add(variant);
    }

    // H.264 воспроизводится везде; HEVC — только если H.264 нет
    final variants = h264.isNotEmpty ? h264 : other;

    final playAddr = video['playAddr'];
    if (variants.isEmpty && playAddr is String && usable(playAddr)) {
      final w = (video['width'] as num?)?.toInt();
      final h = (video['height'] as num?)?.toInt();
      variants.add(VideoVariant(
        url: playAddr,
        height: (w != null && h != null) ? (w < h ? w : h) : null,
      ));
    }

    final options = await buildDirectOptions(
      idPrefix: 'tt',
      variants: variants,
      headers: headers,
      fetcher: _fetcher,
    );

    final author = item['author'];
    final authorName = author is Map
        ? (author['nickname'] ?? author['uniqueId'])?.toString()
        : item['author']?.toString();
    final id = item['id']?.toString() ?? '';

    return VideoDetailsModel(
      id: 'tt$id',
      title: shortTitle(item['desc']?.toString(), 'TikTok видео $id'),
      author: authorName != null && authorName.isNotEmpty
          ? authorName
          : 'TikTok',
      duration: (video['duration'] as num?) != null
          ? Duration(seconds: (video['duration'] as num).toInt())
          : null,
      thumbnailUrl: (video['cover'] ?? video['originCover'] ?? '').toString(),
      webpageUrl: page.finalUrl,
      options: options,
      source: VideoSource.tiktok,
    );
  }

  static int? _heightFromKey(String? key) {
    final m = RegExp(r'_(\d{3,4})p_').firstMatch(key ?? '');
    final v = m != null ? int.parse(m.group(1)!) : null;
    return v == 540 ? 576 : v;
  }

  void dispose() => _fetcher.dispose();
}

class TikTokPageData {
  final Map<String, dynamic> item;
  final PageResult page;
  TikTokPageData(this.item, this.page);
}
