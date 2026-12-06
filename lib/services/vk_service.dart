import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/video_model.dart';
import 'site_browser.dart';

/// Ссылка на конкретное видео VK: `<ownerId>_<videoId>`.
class VkVideoRef {
  final String ownerId; // может быть отрицательным (видео сообщества)
  final String videoId;
  final String? listId; // параметр list=... (нужен для некоторых видео)
  final String? hash; // параметр hash=... из встраиваемого плеера

  const VkVideoRef({
    required this.ownerId,
    required this.videoId,
    this.listId,
    this.hash,
  });

  String get fullId => '${ownerId}_$videoId';
}

/// Ошибка, которую стоит показать пользователю как есть.
class VkException implements Exception {
  final String message;
  VkException(this.message);

  @override
  String toString() => message;
}

/// VK ответил антибот-проверкой (HTTP 429 / редирект на /challenge.html).
class _VkChallenge implements Exception {
  @override
  String toString() => 'VK вернул антибот-проверку (429)';
}

/// Получение информации о публичных видео ВКонтакте (vk.com, vk.ru, vkvideo.ru).
///
/// Использует те же публичные страницы, что и веб-плеер VK
/// (аналогично экстрактору yt-dlp), без авторизации — поэтому работают
/// только видео с открытым доступом.
class VkService {
  static const String userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);

  final Map<String, String> _cookies = {};

  /// После прохождения проверки в WebView берём его User-Agent,
  /// чтобы VK видел тот же «браузер», которому выдал cookie.
  String _userAgent = userAgent;

  // ---------------------------------------------------------------------------
  // Распознавание ссылок
  // ---------------------------------------------------------------------------

  /// Любая ссылка на домены VK (с протоколом или без).
  static final RegExp _vkLinkRegex = RegExp(
    r'(?:https?://)?(?<![a-z0-9.-])(?:[a-z0-9-]+\.)*(?:vk\.com|vk\.ru|vkvideo\.ru)/[^\s<>"]+',
    caseSensitive: false,
  );

  /// `video-123_456` / `clip123_456` в пути или в параметре z=...
  static final RegExp _videoIdRegex = RegExp(
    r'(?:video|clip)(-?\d+)_(\d+)',
    caseSensitive: false,
  );

  /// Возвращает распознанное видео или null, если это не ссылка на видео VK.
  static VkVideoRef? parseVkLink(String text) {
    final link = extractVkUrl(text);
    if (link == null) return null;
    return _parseRef(link);
  }

  static VkVideoRef? _parseRef(String link) {
    final withScheme =
        link.toLowerCase().startsWith('http') ? link : 'https://$link';
    final uri = Uri.tryParse(withScheme);
    if (uri == null) return null;

    final query = _safeQuery(uri);
    final listId = query['list'];

    // Встраиваемый плеер: video_ext.php?oid=-1&id=2&hash=...
    if (uri.path.toLowerCase().contains('video_ext.php')) {
      final oid = query['oid'];
      final id = query['id'];
      if (oid != null &&
          id != null &&
          RegExp(r'^-?\d+$').hasMatch(oid) &&
          RegExp(r'^\d+$').hasMatch(id)) {
        return VkVideoRef(
          ownerId: oid,
          videoId: id,
          listId: listId,
          hash: query['hash'],
        );
      }
      return null;
    }

    // Сначала ищем в z=... (открытое поверх ленты/стены видео), затем в пути
    final candidates = <String>[
      if (query['z'] != null) query['z']!,
      Uri.decodeComponent(uri.path),
    ];
    for (final c in candidates) {
      final m = _videoIdRegex.firstMatch(c);
      if (m != null) {
        return VkVideoRef(
          ownerId: m.group(1)!,
          videoId: m.group(2)!,
          listId: listId,
        );
      }
    }
    return null;
  }

  static Map<String, String> _safeQuery(Uri uri) {
    try {
      return uri.queryParameters;
    } catch (_) {
      return const {};
    }
  }

  /// Это ссылка именно на видео/клип VK?
  static bool isVkUrl(String text) {
    if (text.trim().isEmpty) return false;
    return parseVkLink(text) != null;
  }

  /// Вытаскивает ссылку на видео VK из произвольного текста
  /// (например, из сообщения, отправленного через «Поделиться»).
  static String? extractVkUrl(String text) {
    if (text.trim().isEmpty) return null;
    for (final m in _vkLinkRegex.allMatches(text.trim())) {
      var link = m.group(0)!;
      // Убираем знаки препинания, прилипшие к концу ссылки
      link = link.replaceFirst(RegExp(r'[.,;:!?)\]]+$'), '');
      if (_parseRef(link) != null) return link;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Получение информации о видео
  // ---------------------------------------------------------------------------

  Future<VideoDetailsModel> fetchVideoDetails(String rawUrl) async {
    final link = extractVkUrl(rawUrl) ?? rawUrl.trim();
    final ref = parseVkLink(link);
    if (ref == null) {
      throw VkException('Не удалось распознать ссылку на видео VK.');
    }

    Map<String, dynamic>? params;
    Map<String, dynamic> mvData = const {};
    final errors = <String>[];
    var sawChallenge = false;

    // 1. Обычные HTTP-запросы (быстро, если VK не включил антибот-проверку)
    Future<bool> tryHttp() async {
      try {
        final r = await _fetchViaAlVideo(ref);
        params = r.$1;
        mvData = r.$2;
        return true;
      } on VkException {
        rethrow; // Видео точно недоступно (приватное, удалено и т.п.)
      } on _VkChallenge {
        sawChallenge = true;
        errors.add('al_video: антибот-проверка');
      } catch (e) {
        errors.add('al_video: $e');
      }
      for (final host in const ['vk.com', 'vkvideo.ru']) {
        try {
          params = await _fetchViaEmbed(ref, host);
          return true;
        } on VkException {
          rethrow;
        } on _VkChallenge {
          sawChallenge = true;
          errors.add('embed($host): антибот-проверка');
        } catch (e) {
          errors.add('embed($host): $e');
        }
      }
      return false;
    }

    var ok = await tryHttp();

    // 2. VK показал антибот-проверку — проходим её в скрытом браузере
    if (!ok && sawChallenge) {
      final browser = SiteBrowser();
      try {
        final r = await _fetchViaBrowser(ref, browser, errors);
        if (r != null) {
          params = r.$1;
          mvData = r.$2;
          ok = true;
        }
      } on VkException {
        rethrow;
      } catch (e) {
        errors.add('browser: $e');
      } finally {
        await browser.dispose();
      }
    }

    final result = params;
    if (!ok || result == null) {
      throw VkException(
        'Не удалось получить данные видео VK. Возможно, видео закрыто '
        'настройками приватности или VK временно ограничил запросы.\n'
        '${errors.join('\n')}',
      );
    }
    return _finish(ref, link, result, mvData);
  }

  /// Проходит антибот-проверку в WebView и получает параметры плеера.
  Future<(Map<String, dynamic>, Map<String, dynamic>)?> _fetchViaBrowser(
    VkVideoRef ref,
    SiteBrowser browser,
    List<String> errors,
  ) async {
    final embedUrl = Uri.https('vk.com', '/video_ext.php', {
      'oid': ref.ownerId,
      'id': ref.videoId,
      if (ref.hash != null) 'hash': ref.hash!,
    }).toString();

    await browser.open(embedUrl);

    // а) Параметры плеера прямо со страницы, открытой в браузере
    try {
      final ppJson = await browser.evalString(
          "return (typeof playerParams !== 'undefined' && playerParams)"
          " ? JSON.stringify(playerParams) : null;");
      final pp = ppJson != null ? jsonDecode(ppJson) : null;
      final list = pp is Map ? pp['params'] : null;
      if (list is List && list.isNotEmpty && list.first is Map) {
        return (Map<String, dynamic>.from(list.first as Map), <String, dynamic>{});
      }
      final html = await browser.html();
      final reason = _detectErrorInHtml(html);
      if (reason != null) throw VkException(reason);
      final fromHtml = _tryParsePlayerParams(html);
      if (fromHtml != null) return (fromHtml, <String, dynamic>{});
    } on VkException {
      rethrow;
    } catch (e) {
      errors.add('browser page: $e');
    }

    // б) Берём cookie, полученные браузером, и повторяем HTTP-запросы
    try {
      for (final host in const ['https://vk.com', 'https://vkvideo.ru']) {
        _cookies.addAll(await browser.cookies(host));
      }
      if (browser.userAgent != null && browser.userAgent!.isNotEmpty) {
        _userAgent = browser.userAgent!;
      }
    } catch (_) {}
    try {
      return await _fetchViaAlVideo(ref);
    } on VkException {
      rethrow;
    } catch (e) {
      errors.add('al_video (после проверки): $e');
    }

    // в) Последний вариант — запрос изнутри самого браузера
    final body = Uri(queryParameters: {
      'act': 'show',
      'al': '1',
      'video': ref.fullId,
      if (ref.listId != null) 'list': ref.listId!,
    }).query;
    final res = await browser.fetch(
      'https://vk.com/al_video.php?act=show',
      method: 'POST',
      headers: {
        'Content-Type': 'application/x-www-form-urlencoded',
        'X-Requested-With': 'XMLHttpRequest',
      },
      body: body,
    );
    if (res.status != 200) {
      throw StateError('al_video из браузера: HTTP ${res.status}');
    }
    return _parseAlVideo(res.text);
  }

  Future<VideoDetailsModel> _finish(VkVideoRef ref, String link,
      Map<String, dynamic> params, Map<String, dynamic> mvData) async {

    if (params['live'] == 2 || params['live'] == '2') {
      throw VkException('Прямые трансляции VK пока не поддерживаются.');
    }

    return _buildDetails(ref, link, params, mvData);
  }

  /// Запрос `al_video.php?act=show` — возвращает параметры плеера и mvData.
  Future<(Map<String, dynamic>, Map<String, dynamic>)> _fetchViaAlVideo(
      VkVideoRef ref) async {
    final endpoint = Uri.parse('https://vk.com/al_video.php');
    final body = <String, String>{
      'act': 'show',
      'al': '1',
      'video': ref.fullId,
      if (ref.listId != null) 'list': ref.listId!,
    };

    final text = await _request(
      endpoint,
      method: 'POST',
      form: body,
      headers: {
        'X-Requested-With': 'XMLHttpRequest',
        'Referer': 'https://vk.com/video${ref.fullId}',
        'Origin': 'https://vk.com',
      },
    );
    return _parseAlVideo(text);
  }

  /// Разбор ответа al_video.php → (параметры плеера, mvData).
  (Map<String, dynamic>, Map<String, dynamic>) _parseAlVideo(String text) {
    final jsonStart = text.indexOf('{');
    if (jsonStart < 0) throw const FormatException('Ответ не содержит JSON');
    final decoded = jsonDecode(text.substring(jsonStart));
    if (decoded is! Map || decoded['payload'] is! List) {
      throw const FormatException('Неожиданный формат ответа');
    }

    final payload = decoded['payload'] as List;
    final code = payload.isNotEmpty ? payload[0].toString() : '';
    final inner = payload.length > 1 && payload[1] is List
        ? payload[1] as List
        : const [];

    if (code == '3') {
      throw VkException(
          'Видео доступно только авторизованным пользователям VK (не публичное).');
    }
    if (code == '8') {
      final msg = inner.isNotEmpty ? _cleanHtml(inner[0].toString()) : '';
      throw VkException(
          msg.isNotEmpty ? 'VK: $msg' : 'Видео VK недоступно.');
    }

    final opts = inner.isNotEmpty && inner.last is Map
        ? Map<String, dynamic>.from(inner.last as Map)
        : <String, dynamic>{};
    final player = opts['player'];
    final mv = opts['mvData'] is Map
        ? Map<String, dynamic>.from(opts['mvData'] as Map)
        : <String, dynamic>{};

    if (player is Map &&
        player['params'] is List &&
        (player['params'] as List).isNotEmpty) {
      return (
        Map<String, dynamic>.from((player['params'] as List).first as Map),
        mv,
      );
    }

    // Нет параметров плеера — пытаемся понять причину по HTML
    final html = inner.isNotEmpty ? inner.first.toString() : '';
    final reason = _detectErrorInHtml(html);
    if (reason != null) throw VkException(reason);
    throw const FormatException('В ответе нет параметров плеера');
  }

  /// Страница `video_ext.php` — содержит `var playerParams = {...};`
  Future<Map<String, dynamic>> _fetchViaEmbed(
      VkVideoRef ref, String host) async {
    final uri = Uri.https(host, '/video_ext.php', {
      'oid': ref.ownerId,
      'id': ref.videoId,
      if (ref.hash != null) 'hash': ref.hash!,
    });
    final html = await _request(uri, headers: {'Referer': 'https://$host/'});

    final params = _tryParsePlayerParams(html);
    if (params == null) {
      final reason = _detectErrorInHtml(html);
      if (reason != null) throw VkException(reason);
      throw const FormatException('На странице плеера нет playerParams');
    }
    return params;
  }

  static Map<String, dynamic>? _tryParsePlayerParams(String html) {
    final m = RegExp(
            r'var\s+playerParams\s*=\s*(\{.+?\})\s*;\s*(?:\n|var\s|</script>)')
        .firstMatch(html);
    if (m == null) return null;
    final decoded = jsonDecode(m.group(1)!);
    final list = decoded is Map ? decoded['params'] : null;
    if (list is! List || list.isEmpty || list.first is! Map) return null;
    return Map<String, dynamic>.from(list.first as Map);
  }

  static String? _detectErrorInHtml(String html) {
    if (html.isEmpty) return null;
    const known = <String, String>{
      'изъята из публичного доступа':
          'Видео изъято из публичного доступа по жалобе правообладателя.',
      'removed from public access':
          'Видео изъято из публичного доступа по жалобе правообладателя.',
      'Please log in': 'Видео доступно только авторизованным пользователям VK.',
      'Войдите на сайт': 'Видео доступно только авторизованным пользователям VK.',
      'Видео временно недоступно': 'Видео VK временно недоступно.',
      'Access denied': 'Доступ к видео ограничен автором (приватное видео).',
      'Доступ запрещён': 'Доступ к видео ограничен автором (приватное видео).',
      'its author has been blocked': 'Автор видео заблокирован.',
      'автор был заблокирован': 'Автор видео заблокирован.',
      'has been deleted': 'Видео было удалено.',
      'Видеозапись была удалена': 'Видео было удалено.',
      'not available in your region': 'Видео недоступно в вашем регионе.',
      'недоступно в вашем регионе': 'Видео недоступно в вашем регионе.',
    };
    for (final e in known.entries) {
      if (html.contains(e.key)) return e.value;
    }
    final msg = RegExp(r'<div[^>]+id="video_ext_msg"[^>]*>(.+?)</div>',
            dotAll: true)
        .firstMatch(html);
    if (msg != null) {
      final t = _cleanHtml(msg.group(1)!);
      if (t.isNotEmpty) return 'VK: $t';
    }
    return null;
  }

  Future<VideoDetailsModel> _buildDetails(
    VkVideoRef ref,
    String link,
    Map<String, dynamic> params,
    Map<String, dynamic> mvData,
  ) async {
    // Прогрессивные MP4 (видео + звук уже в одном файле): url240, url720, cache1080...
    final Map<int, String> mp4ByHeight = {};
    final heightKey = RegExp(r'^(url|cache)(\d+)$');
    params.forEach((key, value) {
      final m = heightKey.firstMatch(key);
      if (m == null || value is! String || !value.startsWith('http')) return;
      final h = int.parse(m.group(2)!);
      // url* приоритетнее cache*
      if (m.group(1) == 'url' || !mp4ByHeight.containsKey(h)) {
        mp4ByHeight[h] = value;
      }
    });

    // HLS как запасной вариант
    String? hlsUrl;
    for (final key in const ['hls', 'hls_ondemand', 'hls_onlyaudio']) {
      final v = params[key];
      if (v is String && v.startsWith('http')) {
        hlsUrl = v;
        break;
      }
    }
    if (hlsUrl == null) {
      for (final e in params.entries) {
        if (e.key.startsWith('hls') &&
            e.key != 'hls_live_playback' &&
            e.value is String &&
            (e.value as String).startsWith('http')) {
          hlsUrl = e.value as String;
          break;
        }
      }
    }

    if (mp4ByHeight.isEmpty && hlsUrl == null) {
      throw VkException(
          'VK не отдал ссылки на файл видео. Скорее всего, видео не публичное.');
    }

    // Размеры файлов узнаём параллельно HEAD-запросами (не критично, если не выйдет)
    final heights = mp4ByHeight.keys.toList()..sort((a, b) => b.compareTo(a));
    final sizes = await Future.wait(
      heights.map((h) => _contentLength(mp4ByHeight[h]!)),
    );
    final sizeByHeight = <int, int>{
      for (var i = 0; i < heights.length; i++) heights[i]: sizes[i],
    };

    const resNames = {
      4320: "8K UHD (4320p)",
      2160: "4K UHD (2160p)",
      1440: "2K QHD (1440p)",
      1080: "Full HD (1080p)",
      720: "HD (720p)",
      480: "480p",
      360: "360p",
      240: "240p",
      144: "144p",
    };

    final options = <DownloadOption>[];
    for (final h in heights) {
      final size = sizeByHeight[h] ?? 0;
      final sizeStr = size > 0 ? ' • ~${formatBytes(size)}' : '';
      options.add(DownloadOption(
        id: 'vk_mp4_$h',
        label: '${resNames[h] ?? '${h}p'} • MP4$sizeStr',
        type: DownloadOptionType.muxedVideo,
        height: h,
        approxSizeBytes: size > 0 ? size : null,
        extension: 'mp4',
        directUrl: mp4ByHeight[h],
      ));
    }

    if (options.isEmpty && hlsUrl != null) {
      options.add(DownloadOption(
        id: 'vk_hls',
        label: 'Лучшее доступное качество (HLS-поток)',
        type: DownloadOptionType.muxedVideo,
        extension: 'mp4',
        directUrl: hlsUrl,
        isHls: true,
      ));
    }

    // Аудио берём из самого лёгкого MP4 (звуковая дорожка во всех качествах одна)
    final audioFromMp4 = heights.isNotEmpty ? heights.last : null;
    final audioUrl =
        audioFromMp4 != null ? mp4ByHeight[audioFromMp4]! : hlsUrl!;
    final audioIsHls = audioFromMp4 == null;
    final audioSourceSize =
        audioFromMp4 != null ? sizeByHeight[audioFromMp4] : null;

    options.add(DownloadOption(
      id: 'vk_audio_m4a',
      label: '🎵 Только аудио (M4A / AAC — без перекодирования)',
      type: DownloadOptionType.audioM4a,
      approxSizeBytes: audioSourceSize,
      extension: 'm4a',
      directUrl: audioUrl,
      isHls: audioIsHls,
    ));
    options.add(DownloadOption(
      id: 'vk_audio_mp3',
      label: '🎵 Только аудио (MP3 192 kbps)',
      type: DownloadOptionType.audioMp3,
      approxSizeBytes: audioSourceSize,
      extension: 'mp3',
      directUrl: audioUrl,
      isHls: audioIsHls,
    ));

    final title = _firstString([params['md_title'], mvData['title']]) ??
        'VK видео ${ref.fullId}';
    final author =
        _firstString([params['md_author'], mvData['authorName']]) ?? 'VK';
    final durationSec = _toInt(params['duration']) ?? _toInt(mvData['duration']);
    final thumb = _firstString([
          params['jpg'],
          params['thumb'],
          mvData['thumb'],
        ]) ??
        '';

    return VideoDetailsModel(
      id: 'vk${ref.fullId}',
      title: _unescapeHtml(title),
      author: _unescapeHtml(author),
      duration: durationSec != null ? Duration(seconds: durationSec) : null,
      thumbnailUrl: thumb,
      webpageUrl: link,
      options: options,
      source: VideoSource.vk,
    );
  }

  // ---------------------------------------------------------------------------
  // HTTP
  // ---------------------------------------------------------------------------

  Future<String> _request(
    Uri uri, {
    String method = 'GET',
    Map<String, String>? form,
    Map<String, String> headers = const {},
  }) async {
    final req = await _client.openUrl(method, uri);
    req.followRedirects = method == 'GET';
    req.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    req.headers.set(HttpHeaders.acceptLanguageHeader, 'ru-RU,ru;q=0.9,en;q=0.8');
    headers.forEach(req.headers.set);
    if (_cookies.isNotEmpty) {
      req.headers.set(HttpHeaders.cookieHeader,
          _cookies.entries.map((e) => '${e.key}=${e.value}').join('; '));
    }
    if (form != null) {
      req.headers.contentType = ContentType(
          'application', 'x-www-form-urlencoded',
          charset: 'utf-8');
      req.write(Uri(queryParameters: form).query);
    }

    final res = await req.close().timeout(const Duration(seconds: 20));
    for (final c in res.cookies) {
      _cookies[c.name] = c.value;
    }

    final location = res.headers.value(HttpHeaders.locationHeader) ?? '';
    final redirectedTo =
        res.redirects.isNotEmpty ? res.redirects.last.location.toString() : '';
    if (res.statusCode == 429 ||
        location.contains('challenge') ||
        redirectedTo.contains('challenge')) {
      await res.drain<void>();
      throw _VkChallenge();
    }
    if (res.statusCode >= 400) {
      await res.drain<void>();
      throw HttpException('HTTP ${res.statusCode}', uri: uri);
    }

    final bytes = await res
        .fold<BytesBuilder>(BytesBuilder(copy: false), (b, d) => b..add(d))
        .then((b) => b.takeBytes());
    final charset = res.headers.contentType?.charset?.toLowerCase() ?? '';
    if (charset.contains('1251')) return decodeCp1251(bytes);
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return decodeCp1251(bytes);
    }
  }

  Future<int> _contentLength(String url) async {
    try {
      final req = await _client.headUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.refererHeader, 'https://vk.com/');
      req.headers.set(HttpHeaders.userAgentHeader, _userAgent);
      final res = await req.close().timeout(const Duration(seconds: 6));
      await res.drain<void>();
      return res.contentLength > 0 ? res.contentLength : 0;
    } catch (_) {
      return 0;
    }
  }

  void dispose() {
    _client.close(force: true);
  }

  // ---------------------------------------------------------------------------
  // Утилиты
  // ---------------------------------------------------------------------------

  static String? _firstString(List<dynamic> values) {
    for (final v in values) {
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
    return null;
  }

  static int? _toInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  static String _cleanHtml(String html) {
    return _unescapeHtml(html
            .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
            .replaceAll(RegExp(r'<[^>]+>'), ''))
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static String _unescapeHtml(String s) {
    return s
        .replaceAllMapped(RegExp(r'&#(\d+);'),
            (m) => String.fromCharCode(int.parse(m.group(1)!)))
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'),
            (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)))
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&');
  }
}

/// VK местами отвечает в windows-1251 — в Dart нет встроенного декодера.
String decodeCp1251(List<int> bytes) {
  const high = [
    0x0402, 0x0403, 0x201A, 0x0453, 0x201E, 0x2026, 0x2020, 0x2021, //
    0x20AC, 0x2030, 0x0409, 0x2039, 0x040A, 0x040C, 0x040B, 0x040F,
    0x0452, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0xFFFD, 0x2122, 0x0459, 0x203A, 0x045A, 0x045C, 0x045B, 0x045F,
    0x00A0, 0x040E, 0x045E, 0x0408, 0x00A4, 0x0490, 0x00A6, 0x00A7,
    0x0401, 0x00A9, 0x0404, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x0407,
    0x00B0, 0x00B1, 0x0406, 0x0456, 0x0491, 0x00B5, 0x00B6, 0x00B7,
    0x0451, 0x2116, 0x0454, 0x00BB, 0x0458, 0x0405, 0x0455, 0x0457,
  ];
  final sb = StringBuffer();
  for (final b in bytes) {
    if (b < 0x80) {
      sb.writeCharCode(b);
    } else if (b < 0xC0) {
      sb.writeCharCode(high[b - 0x80]);
    } else {
      sb.writeCharCode(0x0410 + (b - 0xC0)); // А..я
    }
  }
  return sb.toString();
}
