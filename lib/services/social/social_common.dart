import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../models/video_model.dart';
import '../site_browser.dart';

/// Десктопный Chrome: сайты отдают ему полную страницу со всеми данными видео.
const String desktopUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/// Ошибка, которую показываем пользователю как есть.
///
/// [definitive] = true — видео точно недоступно (приватное, удалено), и
/// пробовать браузер бессмысленно. false — возможно, простой HTTP-запрос
/// просто не пустили, и браузер справится.
class SiteException implements Exception {
  final String message;
  final bool definitive;
  SiteException(this.message, {this.definitive = true});

  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// Поиск ссылок в тексте
// ---------------------------------------------------------------------------

/// Находит в [text] первую ссылку на один из [hosts] (поддомены допускаются),
/// для которой [accept] вернёт true. Возвращает ссылку без хвостовой пунктуации.
String? findLink(
  String text,
  List<String> hosts,
  bool Function(Uri uri) accept,
) {
  if (text.trim().isEmpty) return null;
  final hostAlt = hosts.map(RegExp.escape).join('|');
  final re = RegExp(
    '(?:https?://)?(?<![a-z0-9.-])(?:[a-z0-9-]+\\.)*(?:$hostAlt)(?:/[^\\s<>"]*)?',
    caseSensitive: false,
  );
  for (final m in re.allMatches(text)) {
    final link = m.group(0)!.replaceFirst(RegExp(r'[.,;:!?)\]]+$'), '');
    final uri = Uri.tryParse(
        link.toLowerCase().startsWith('http') ? link : 'https://$link');
    if (uri != null && accept(uri)) return link;
  }
  return null;
}

String withScheme(String link) =>
    link.toLowerCase().startsWith('http') ? link : 'https://$link';

// ---------------------------------------------------------------------------
// Разбор данных со страниц
// ---------------------------------------------------------------------------

/// Раскодирует строку, взятую из JSON без кавычек (`https:\/\/...&...`).
String jsonUnescape(String s) {
  try {
    return jsonDecode('"$s"') as String;
  } catch (_) {
    return s
        .replaceAll(r'\/', '/')
        .replaceAll(r'&', '&')
        .replaceAll(r'<', '<')
        .replaceAll(r'>', '>')
        .replaceAll(r'\"', '"');
  }
}

/// Раскодирует строку, экранированную несколько раз (бывает во встраиваемых
/// страницах Instagram: `https:\\\/\\\/...`).
String deepUnescape(String s) {
  var prev = s;
  for (var i = 0; i < 4; i++) {
    final next = jsonUnescape(prev.replaceAll(r'\\', r'\'));
    if (next == prev) break;
    prev = next;
  }
  return prev;
}

/// Вырезает JSON-объект или массив, начинающийся с позиции [start]
/// (где стоит `{` или `[`), с учётом вложенности и строк, и разбирает его.
dynamic extractJsonAt(String text, int start) {
  if (start < 0 || start >= text.length) return null;
  final open = text[start];
  if (open != '{' && open != '[') return null;
  var depth = 0;
  var inString = false;
  for (var i = start; i < text.length; i++) {
    final ch = text.codeUnitAt(i);
    if (inString) {
      if (ch == 0x5C) {
        i++; // пропускаем экранированный символ
      } else if (ch == 0x22) {
        inString = false;
      }
      continue;
    }
    if (ch == 0x22) {
      inString = true;
    } else if (ch == 0x7B || ch == 0x5B) {
      depth++;
    } else if (ch == 0x7D || ch == 0x5D) {
      depth--;
      if (depth == 0) {
        try {
          return jsonDecode(text.substring(start, i + 1));
        } catch (_) {
          return null;
        }
      }
    }
  }
  return null;
}

/// JSON-значение после ключа `"key":` (объект или массив), первое вхождение
/// начиная с [from].
dynamic jsonValueAfterKey(String text, String key, {int from = 0}) {
  final idx = text.indexOf('"$key":', from);
  if (idx < 0) return null;
  var p = idx + key.length + 3;
  while (p < text.length && text[p] == ' ') {
    p++;
  }
  return extractJsonAt(text, p);
}

/// Содержимое `<meta property="og:..." content="...">`.
String? metaContent(String html, String name) {
  final n = RegExp.escape(name);
  final patterns = [
    RegExp('<meta[^>]+(?:property|name)="$n"[^>]+content="([^"]*)"',
        caseSensitive: false),
    RegExp('<meta[^>]+content="([^"]*)"[^>]+(?:property|name)="$n"',
        caseSensitive: false),
  ];
  for (final p in patterns) {
    final m = p.firstMatch(html);
    if (m != null && m.group(1)!.trim().isNotEmpty) {
      return htmlUnescape(m.group(1)!.trim());
    }
  }
  return null;
}

String htmlUnescape(String s) {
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

/// Делает из описания поста короткое название файла/карточки.
String shortTitle(String? text, String fallback) {
  final t = (text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (t.isEmpty) return fallback;
  return t.length > 100 ? '${t.substring(0, 100).trimRight()}…' : t;
}

// ---------------------------------------------------------------------------
// DASH-манифест (MPD): видео и звук отдельными файлами
// ---------------------------------------------------------------------------

class MpdRepresentation {
  final String url;
  final bool isAudio;
  final int? width;
  final int? height;
  final int bandwidth;
  final String codecs;

  MpdRepresentation({
    required this.url,
    required this.isAudio,
    this.width,
    this.height,
    required this.bandwidth,
    required this.codecs,
  });

  bool get isAvc => codecs.startsWith('avc');
}

/// Простой разбор MPD: берём только представления с `<BaseURL>` (целый файл),
/// чего достаточно для Facebook и Instagram.
List<MpdRepresentation> parseMpd(String xml, {String? baseUrl}) {
  final out = <MpdRepresentation>[];
  final attrRe = RegExp(r'([\w:-]+)="([^"]*)"');
  Map<String, String> attrs(String s) =>
      {for (final m in attrRe.allMatches(s)) m.group(1)!: m.group(2)!};

  final setRe =
      RegExp(r'<AdaptationSet([^>]*)>(.*?)</AdaptationSet>', dotAll: true);
  final repRe = RegExp(
      r'<Representation([^>]*?)(?:/>|>(.*?)</Representation>)',
      dotAll: true);
  final baseRe = RegExp(r'<BaseURL[^>]*>([^<]+)</BaseURL>');

  for (final set in setRe.allMatches(xml)) {
    final setAttrs = attrs(set.group(1)!);
    for (final rep in repRe.allMatches(set.group(2)!)) {
      final a = {...setAttrs, ...attrs(rep.group(1)!)};
      final inner = rep.group(2) ?? '';
      final b = baseRe.firstMatch(inner);
      if (b == null) continue;
      var url = htmlUnescape(b.group(1)!.trim());
      if (baseUrl != null && !url.startsWith('http')) {
        url = Uri.parse(baseUrl).resolve(url).toString();
      }
      final mime = (a['mimeType'] ?? a['contentType'] ?? '').toLowerCase();
      out.add(MpdRepresentation(
        url: url,
        isAudio: mime.contains('audio'),
        width: int.tryParse(a['width'] ?? ''),
        height: int.tryParse(a['height'] ?? ''),
        bandwidth: int.tryParse(a['bandwidth'] ?? '') ?? 0,
        codecs: (a['codecs'] ?? '').toLowerCase(),
      ));
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Загрузка страниц: HTTP, а при неудаче — скрытый браузер
// ---------------------------------------------------------------------------

class PageResult {
  final String html;
  final String finalUrl;
  final String userAgent;
  final Map<String, String> cookies;
  final bool fromBrowser;

  PageResult({
    required this.html,
    required this.finalUrl,
    required this.userAgent,
    required this.cookies,
    required this.fromBrowser,
  });

  String get cookieHeader =>
      cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
}

class PageFetcher {
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);
  final Map<String, String> _cookies = {};

  /// Загружает [url] и передаёт страницу в [parse].
  /// Сначала простой HTTP (быстро); если [parse] не нашёл данных —
  /// открываем страницу в скрытом браузере.
  ///
  /// [waitForJs] — JS-условие, которого ждём в браузере (данные появились).
  /// [cookieUrl] — с какого домена брать cookie браузера для скачивания.
  Future<T> fetch<T>(
    String url, {
    required FutureOr<T> Function(PageResult page) parse,
    String? waitForJs,
    String? cookieUrl,
    bool tryHttp = true,
    Map<String, String> httpHeaders = const {},
  }) async {
    final errors = <String>[];

    if (tryHttp) {
      try {
        final page = await httpGet(url, headers: httpHeaders);
        return await parse(page);
      } on SiteException catch (e) {
        if (e.definitive) rethrow;
        errors.add('HTTP: $e');
      } catch (e) {
        errors.add('HTTP: $e');
      }
    }

    final browser = SiteBrowser();
    try {
      await browser.open(url, userAgentOverride: desktopUserAgent);
      if (waitForJs != null) {
        await browser.waitFor(waitForJs);
      }
      final finalUrl = await browser.currentUrl();
      final cookies = <String, String>{};
      try {
        cookies.addAll(await browser.cookies(
            cookieUrl ?? Uri.parse(finalUrl).origin));
      } catch (_) {}
      final page = PageResult(
        html: await browser.html(),
        finalUrl: finalUrl.isNotEmpty ? finalUrl : url,
        userAgent: browser.userAgent ?? desktopUserAgent,
        cookies: cookies,
        fromBrowser: true,
      );
      return await parse(page);
    } on SiteException {
      rethrow;
    } catch (e) {
      errors.add('Браузер: $e');
      throw SiteException(
          'Не удалось получить данные видео.\n${errors.join('\n')}');
    } finally {
      await browser.dispose();
    }
  }

  /// GET с ручной обработкой редиректов (чтобы собрать cookie с каждого шага).
  Future<PageResult> httpGet(String url,
      {Map<String, String> headers = const {}}) async {
    var uri = Uri.parse(withScheme(url));
    for (var hop = 0; hop < 8; hop++) {
      final req = await _client.getUrl(uri);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, desktopUserAgent);
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8');
      req.headers.set(HttpHeaders.acceptLanguageHeader, 'ru-RU,ru;q=0.9,en;q=0.8');
      headers.forEach(req.headers.set);
      if (_cookies.isNotEmpty) {
        req.headers.set(HttpHeaders.cookieHeader,
            _cookies.entries.map((e) => '${e.key}=${e.value}').join('; '));
      }
      final res = await req.close().timeout(const Duration(seconds: 20));
      for (final c in res.cookies) {
        _cookies[c.name] = c.value;
      }
      if (res.isRedirect) {
        final loc = res.headers.value(HttpHeaders.locationHeader);
        await res.drain<void>();
        if (loc == null) break;
        uri = uri.resolve(loc);
        continue;
      }
      if (res.statusCode >= 400) {
        await res.drain<void>();
        throw HttpException('HTTP ${res.statusCode}', uri: uri);
      }
      final bytes = await res
          .fold<BytesBuilder>(BytesBuilder(copy: false), (b, d) => b..add(d))
          .then((b) => b.takeBytes());
      return PageResult(
        html: utf8.decode(bytes, allowMalformed: true),
        finalUrl: uri.toString(),
        userAgent: desktopUserAgent,
        cookies: Map.of(_cookies),
        fromBrowser: false,
      );
    }
    throw const HttpException('Слишком много перенаправлений');
  }

  /// Размер файла по HEAD-запросу (0, если узнать не удалось).
  Future<int> contentLength(String url, Map<String, String> headers) async {
    try {
      final req = await _client.headUrl(Uri.parse(url));
      headers.forEach(req.headers.set);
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
}

// ---------------------------------------------------------------------------
// Сборка вариантов скачивания
// ---------------------------------------------------------------------------

/// Один вариант качества видео.
class VideoVariant {
  final String url;
  final int? height; // для вертикальных видео — меньшая сторона
  final int? sizeBytes;
  final String? audioUrl; // если звук отдельно (DASH)
  final String? note; // «HD», «SD», «HEVC»...
  final int bitrate;

  VideoVariant({
    required this.url,
    this.height,
    this.sizeBytes,
    this.audioUrl,
    this.note,
    this.bitrate = 0,
  });
}

const Map<int, String> resolutionNames = {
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

/// Превращает варианты в список для выбора качества (+ аудио-варианты).
Future<List<DownloadOption>> buildDirectOptions({
  required String idPrefix,
  required List<VideoVariant> variants,
  required Map<String, String> headers,
  required PageFetcher fetcher,
  String? audioOnlyUrl,
  int? audioOnlySize,
}) async {
  if (variants.isEmpty) {
    throw SiteException('В этом посте нет видео, доступного для скачивания.');
  }

  // Убираем дубли: на одну высоту — лучший вариант (со встроенным звуком
  // предпочтительнее, затем больший битрейт)
  final byKey = <String, VideoVariant>{};
  for (final v in variants) {
    final key = v.height?.toString() ?? (v.note ?? v.url);
    final old = byKey[key];
    final sameKind = (old?.audioUrl == null) == (v.audioUrl == null);
    if (old == null ||
        (old.audioUrl != null && v.audioUrl == null) ||
        (sameKind && v.bitrate > old.bitrate)) {
      byKey[key] = v;
    }
  }
  final list = byKey.values.toList()
    ..sort((a, b) {
      final ha = a.height ?? (a.note == 'HD' ? 720 : 360);
      final hb = b.height ?? (b.note == 'HD' ? 720 : 360);
      return hb.compareTo(ha);
    });

  // Недостающие размеры — HEAD-запросами параллельно
  final sizes = await Future.wait(list.map((v) async {
    if (v.sizeBytes != null && v.sizeBytes! > 0) return v.sizeBytes!;
    final video = await fetcher.contentLength(v.url, headers);
    if (v.audioUrl == null || video == 0) return video;
    return video + await fetcher.contentLength(v.audioUrl!, headers);
  }));

  final options = <DownloadOption>[];
  for (var i = 0; i < list.length; i++) {
    final v = list[i];
    final size = sizes[i];
    final name = v.height != null
        ? (resolutionNames[v.height] ?? '${v.height}p')
        : (v.note == 'HD' ? 'HD' : v.note == 'SD' ? 'SD' : 'Видео');
    final extra = v.height != null && v.note != null ? ' ${v.note}' : '';
    final sizeStr = size > 0 ? ' • ~${formatBytes(size)}' : '';
    options.add(DownloadOption(
      id: '${idPrefix}_${v.height ?? v.note ?? i}',
      label: '$name$extra • MP4$sizeStr',
      type: v.audioUrl != null
          ? DownloadOptionType.mergedVideoAudio
          : DownloadOptionType.muxedVideo,
      height: v.height,
      approxSizeBytes: size > 0 ? size : null,
      extension: 'mp4',
      directUrl: v.url,
      directAudioUrl: v.audioUrl,
      httpHeaders: headers,
    ));
  }

  // Источник для аудио: чистая аудиодорожка, иначе самый лёгкий файл со звуком
  String? audioSource = audioOnlyUrl;
  int? audioSize = audioOnlySize;
  if (audioSource == null) {
    for (var i = list.length - 1; i >= 0; i--) {
      if (list[i].audioUrl == null) {
        audioSource = list[i].url;
        audioSize = sizes[i] > 0 ? sizes[i] : null;
        break;
      }
    }
    audioSource ??= list.last.audioUrl;
  }

  if (audioSource != null) {
    options.add(DownloadOption(
      id: '${idPrefix}_audio_m4a',
      label: '🎵 Только аудио (M4A / AAC — без перекодирования)',
      type: DownloadOptionType.audioM4a,
      approxSizeBytes: audioSize,
      extension: 'm4a',
      directUrl: audioSource,
      httpHeaders: headers,
    ));
    options.add(DownloadOption(
      id: '${idPrefix}_audio_mp3',
      label: '🎵 Только аудио (MP3 192 kbps)',
      type: DownloadOptionType.audioMp3,
      approxSizeBytes: audioSize,
      extension: 'mp3',
      directUrl: audioSource,
      httpHeaders: headers,
    ));
  }
  return options;
}
