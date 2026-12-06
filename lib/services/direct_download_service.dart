import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/video_model.dart';
import 'download_service.dart' show ProgressCallback;
import 'history_service.dart';
import 'storage_service.dart';
import 'vk_service.dart';

/// Скачивание по прямым ссылкам (VK, TikTok, Instagram, Facebook):
/// готовый MP4, раздельные видео+звук (DASH) или HLS.
/// Полностью независим от загрузчика YouTube.
class DirectDownloadService {
  HttpClient _client = _newClient();
  Map<String, String> _headers = const {};
  bool _isCancelled = false;
  StreamSubscription<List<int>>? _currentSubscription;
  Completer<void>? _currentCompleter;
  File? _currentActiveFile;

  static HttpClient _newClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..userAgent = VkService.userAgent;

  static const _cancelMessage = "Загрузка отменена пользователем";

  void cancel() {
    _isCancelled = true;
    _currentSubscription?.cancel();
    _currentSubscription = null;
    final c = _currentCompleter;
    if (c != null && !c.isCompleted) c.completeError(Exception(_cancelMessage));
    _client.close(force: true);
    FFmpegKit.cancel();
    try {
      if (_currentActiveFile != null && _currentActiveFile!.existsSync()) {
        _currentActiveFile!.deleteSync();
      }
    } catch (_) {}
  }

  void _checkCancelled() {
    if (_isCancelled) throw Exception(_cancelMessage);
  }

  Future<String> startDownload({
    required VideoDetailsModel video,
    required DownloadOption option,
    required ProgressCallback onProgress,
  }) async {
    _isCancelled = false;
    _client.close(force: true);
    _client = _newClient();

    final url = option.directUrl;
    if (url == null) throw Exception("Нет ссылки на файл видео");

    // Заголовки, с которыми сайт отдаёт файл (у VK — свои по умолчанию)
    _headers = option.httpHeaders ??
        const {
          'User-Agent': VkService.userAgent,
          'Referer': 'https://vk.com/',
        };

    try {
      await WakelockPlus.enable();
    } catch (_) {}

    final tempFiles = <File>[];

    try {
      await StorageService.requestStoragePermission();

      final downloadDir = await StorageService.getDownloadDirectory();
      final sanitizedTitle = StorageService.sanitizeFileName(video.title);
      final finalFilePath =
          "${downloadDir.path}/$sanitizedTitle.${option.extension}";
      final tempDir = await StorageService.getTempDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;

      onProgress(DownloadProgressData(
        percent: 0.0,
        statusMessage: "Подготовка к загрузке...",
      ));

      final isAudio = option.isAudioOnly;
      // Доля прогресса, отводимая под скачивание (остальное — FFmpeg)
      void scaledProgress(DownloadProgressData p) =>
          onProgress(p.copyWith(percent: p.percent * 0.9));

      // ---- 1. Скачивание ---------------------------------------------------
      String? videoSource; // локальный файл с видео(+звуком)
      String? audioSource; // отдельная аудиодорожка (DASH или HLS)
      final quality = option.height != null ? " (${option.height}p)" : "";

      if (!option.isHls && !isAudio && option.directAudioUrl != null) {
        // DASH: видео и звук отдельными файлами → слияние FFmpeg
        final v = "${tempDir.path}/dl_v_$stamp.mp4";
        final a = "${tempDir.path}/dl_a_$stamp.m4a";
        tempFiles..add(File(v))..add(File(a));
        await _downloadFile(
          url: url,
          targetPath: v,
          statusPrefix: "Загрузка видеопотока$quality",
          onProgress: (p) => onProgress(p.copyWith(percent: p.percent * 0.8)),
        );
        _checkCancelled();
        await _downloadFile(
          url: option.directAudioUrl!,
          targetPath: a,
          statusPrefix: "Загрузка аудиодорожки",
          onProgress: (p) =>
              onProgress(p.copyWith(percent: 80 + p.percent * 0.1)),
        );
        videoSource = v;
        audioSource = a;
      } else if (!option.isHls && !isAudio) {
        // Готовый MP4 — сразу в итоговый файл
        await _downloadFile(
          url: url,
          targetPath: finalFilePath,
          statusPrefix: "Загрузка видео$quality",
          onProgress: onProgress,
        );
      } else if (!option.isHls) {
        final tmp = "${tempDir.path}/vk_src_$stamp.mp4";
        tempFiles.add(File(tmp));
        await _downloadFile(
          url: url,
          targetPath: tmp,
          statusPrefix: "Загрузка исходного файла",
          onProgress: scaledProgress,
        );
        videoSource = tmp;
      } else {
        final r = await _downloadHls(
          masterUrl: url,
          tempPrefix: "${tempDir.path}/vk_hls_$stamp",
          tempFiles: tempFiles,
          audioOnly: isAudio,
          onProgress: scaledProgress,
        );
        videoSource = r.$1;
        audioSource = r.$2;
      }

      _checkCancelled();

      // ---- 2. Обработка FFmpeg (если нужна) ------------------------------
      if (videoSource != null || audioSource != null) {
        final List<String> args;
        final String status;
        if (option.type == DownloadOptionType.audioMp3) {
          status = "Конвертация в MP3 через FFmpeg...";
          args = [
            '-y', '-i', audioSource ?? videoSource!,
            '-vn', '-ar', '44100', '-ac', '2', '-b:a', '192k',
            finalFilePath,
          ];
        } else if (option.type == DownloadOptionType.audioM4a) {
          status = "Извлечение аудиодорожки через FFmpeg...";
          args = [
            '-y', '-i', audioSource ?? videoSource!,
            '-vn', '-c:a', 'copy',
            finalFilePath,
          ];
        } else {
          status = "Сборка MP4 через FFmpeg...";
          args = [
            '-y',
            '-i', videoSource!,
            if (audioSource != null) ...['-i', audioSource],
            if (audioSource != null) ...['-map', '0:v:0', '-map', '1:a:0'],
            '-c', 'copy',
            '-movflags', '+faststart',
            finalFilePath,
          ];
        }

        onProgress(DownloadProgressData(
          percent: 92.0,
          speedText: "--",
          etaText: "--:--",
          statusMessage: status,
        ));

        final session = await FFmpegKit.executeWithArguments(args);
        final returnCode = await session.getReturnCode();
        _checkCancelled();
        if (!ReturnCode.isSuccess(returnCode)) {
          final logs = await session.getLogsAsString();
          throw Exception("Ошибка обработки FFmpeg: $logs");
        }
      }

      final finalFile = File(finalFilePath);
      final finalSize = await finalFile.length();

      await HistoryService.addHistory(HistoryItem(
        id: "${video.id}_${DateTime.now().millisecondsSinceEpoch}",
        title: video.title,
        author: video.author,
        filePath: finalFilePath,
        fileSize: finalSize,
        downloadDate: DateTime.now(),
        thumbnailUrl: video.thumbnailUrl,
        isAudio: option.isAudioOnly,
      ));

      onProgress(DownloadProgressData(
        percent: 100.0,
        speedText: "-- МБ/с",
        downloadedText: formatBytes(finalSize),
        totalText: formatBytes(finalSize),
        etaText: "00:00",
        statusMessage: "Загрузка успешно завершена!",
        isDone: true,
        savedFilePath: finalFilePath,
      ));

      return finalFilePath;
    } catch (e) {
      onProgress(DownloadProgressData(
        percent: 0.0,
        isError: true,
        errorMessage:
            _isCancelled ? "Загрузка отменена пользователем." : e.toString(),
        statusMessage: _isCancelled ? "Загрузка отменена." : "Ошибка загрузки.",
      ));
      rethrow;
    } finally {
      for (final f in tempFiles) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      try {
        await WakelockPlus.disable();
      } catch (_) {}
    }
  }

  // ---------------------------------------------------------------------------
  // Скачивание одного файла с прогрессом
  // ---------------------------------------------------------------------------

  Future<HttpClientResponse> _open(String url, {String? range}) async {
    final req = await _client.getUrl(Uri.parse(url));
    _headers.forEach(req.headers.set);
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    final res = await req.close();
    if (res.statusCode != 200 && res.statusCode != 206) {
      await res.drain<void>();
      throw HttpException(res.statusCode == 403
          ? "Сервер отказал в доступе к файлу (403). Ссылка могла устареть — "
              "проанализируйте видео заново."
          : "Сервер ответил кодом ${res.statusCode}");
    }
    return res;
  }

  Future<void> _downloadFile({
    required String url,
    required String targetPath,
    required String statusPrefix,
    required ProgressCallback onProgress,
  }) async {
    final targetFile = File(targetPath);
    _currentActiveFile = targetFile;
    if (await targetFile.exists()) await targetFile.delete();

    final res = await _open(url);
    final totalBytes = res.contentLength > 0 ? res.contentLength : 0;
    final output = targetFile.openWrite();

    int downloaded = 0;
    final stopwatch = Stopwatch()..start();
    int lastBytes = 0;
    int lastMs = 0;
    double speed = 0;

    final completer = Completer<void>();
    _currentCompleter = completer;

    _currentSubscription = res.listen(
      (chunk) {
        output.add(chunk);
        downloaded += chunk.length;

        final ms = stopwatch.elapsedMilliseconds;
        if (ms - lastMs >= 400) {
          speed = (downloaded - lastBytes) / ((ms - lastMs) / 1000.0);
          lastBytes = downloaded;
          lastMs = ms;
        }

        final percent = totalBytes > 0 ? downloaded / totalBytes * 100.0 : 0.0;
        final eta =
            speed > 0 ? ((totalBytes - downloaded) / speed).round() : 0;

        onProgress(DownloadProgressData(
          percent: percent.clamp(0.0, 100.0),
          speedText: formatSpeed(speed),
          downloadedText: formatBytes(downloaded),
          totalText: formatBytes(totalBytes),
          etaText: formatEta(eta),
          statusMessage: totalBytes > 0
              ? "$statusPrefix: ${percent.toStringAsFixed(1)}%"
              : "$statusPrefix: ${formatBytes(downloaded)}",
        ));
      },
      onDone: () async {
        await output.flush();
        await output.close();
        if (!completer.isCompleted) completer.complete();
      },
      onError: (Object err) async {
        await output.close();
        if (!completer.isCompleted) completer.completeError(err);
      },
      cancelOnError: true,
    );

    try {
      await completer.future;
    } catch (_) {
      try {
        await output.close();
      } catch (_) {}
      rethrow;
    } finally {
      _currentSubscription = null;
      _currentCompleter = null;
      _currentActiveFile = null;
    }
  }

  // ---------------------------------------------------------------------------
  // HLS (запасной вариант, если VK не отдал готовые MP4)
  // ---------------------------------------------------------------------------

  Future<String> _getText(String url) async {
    final res = await _open(url);
    return utf8.decoder.bind(res).join();
  }

  static Map<String, String> _attrs(String line) {
    final out = <String, String>{};
    final re = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');
    for (final m in re.allMatches(line)) {
      var v = m.group(2)!;
      if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
        v = v.substring(1, v.length - 1);
      }
      out[m.group(1)!] = v;
    }
    return out;
  }

  /// Скачивает HLS. Возвращает (файл видео, файл отдельного аудио или null).
  Future<(String?, String?)> _downloadHls({
    required String masterUrl,
    required String tempPrefix,
    required List<File> tempFiles,
    required bool audioOnly,
    required ProgressCallback onProgress,
  }) async {
    var playlistUrl = masterUrl;
    String? audioPlaylistUrl;
    var text = await _getText(masterUrl);

    if (text.contains('#EXT-X-STREAM-INF')) {
      final base = Uri.parse(masterUrl);
      final lines = const LineSplitter().convert(text);

      // Аудио-рендишены
      final audioGroups = <String, List<Map<String, String>>>{};
      for (final l in lines) {
        if (l.startsWith('#EXT-X-MEDIA:')) {
          final a = _attrs(l);
          if (a['TYPE'] == 'AUDIO' && a['URI'] != null) {
            audioGroups.putIfAbsent(a['GROUP-ID'] ?? '', () => []).add(a);
          }
        }
      }

      // Варианты: при скачивании видео — лучший, для аудио — самый лёгкий
      Map<String, String>? best;
      String? bestUri;
      for (var i = 0; i < lines.length; i++) {
        if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
        final a = _attrs(lines[i]);
        var j = i + 1;
        while (j < lines.length &&
            (lines[j].trim().isEmpty || lines[j].startsWith('#'))) {
          j++;
        }
        if (j >= lines.length) break;
        final bw = int.tryParse(a['BANDWIDTH'] ?? '') ?? 0;
        final bestBw = int.tryParse(best?['BANDWIDTH'] ?? '') ?? 0;
        if (best == null || (audioOnly ? bw < bestBw : bw > bestBw)) {
          best = a;
          bestUri = lines[j].trim();
        }
      }
      if (bestUri == null) throw Exception("Пустой HLS-плейлист VK");
      playlistUrl = base.resolve(bestUri).toString();

      final group = audioGroups[best?['AUDIO'] ?? ''];
      if (group != null && group.isNotEmpty) {
        final chosen = group.firstWhere((a) => a['DEFAULT'] == 'YES',
            orElse: () => group.first);
        audioPlaylistUrl = base.resolve(chosen['URI']!).toString();
      }
      text = await _getText(playlistUrl);
    }

    final videoSegments = _parseMediaPlaylist(text, playlistUrl);
    final audioSegments = audioPlaylistUrl != null
        ? _parseMediaPlaylist(await _getText(audioPlaylistUrl), audioPlaylistUrl)
        : <_Segment>[];

    final skipVideo = audioOnly && audioSegments.isNotEmpty;
    final total =
        (skipVideo ? 0 : videoSegments.length) + audioSegments.length;
    final progress = _SegmentProgress(total, onProgress);

    String? videoPath;
    if (!skipVideo) {
      videoPath = "$tempPrefix-v.${_extFor(videoSegments)}";
      tempFiles.add(File(videoPath));
      await _downloadSegments(videoSegments, videoPath, progress);
    }
    String? audioPath;
    if (audioSegments.isNotEmpty) {
      audioPath = "$tempPrefix-a.${_extFor(audioSegments)}";
      tempFiles.add(File(audioPath));
      await _downloadSegments(audioSegments, audioPath, progress);
    }
    return (videoPath, audioPath);
  }

  static String _extFor(List<_Segment> segs) {
    if (segs.isEmpty) return 'ts';
    if (segs.first.isInit) return 'mp4';
    final p = Uri.parse(segs.first.url).path.toLowerCase();
    return (p.endsWith('.m4s') || p.endsWith('.mp4')) ? 'mp4' : 'ts';
  }

  List<_Segment> _parseMediaPlaylist(String text, String playlistUrl) {
    final base = Uri.parse(playlistUrl);
    final segs = <_Segment>[];
    final lastEnd = <String, int>{};
    int? pendingLen;
    int? pendingOff;

    (int, int?) parseRange(String r) {
      final parts = r.split('@');
      return (int.parse(parts[0]), parts.length > 1 ? int.parse(parts[1]) : null);
    }

    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-KEY')) {
        final method = _attrs(line)['METHOD'] ?? 'NONE';
        if (method != 'NONE') {
          throw Exception(
              "Это видео VK защищено шифрованием (DRM) и не может быть скачано.");
        }
      } else if (line.startsWith('#EXT-X-MAP')) {
        final a = _attrs(line);
        final url = base.resolve(a['URI']!).toString();
        int? len, off;
        if (a['BYTERANGE'] != null) {
          final r = parseRange(a['BYTERANGE']!);
          len = r.$1;
          off = r.$2 ?? 0;
        }
        segs.add(_Segment(url, len, off, isInit: true));
      } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
        final r = parseRange(line.substring('#EXT-X-BYTERANGE:'.length));
        pendingLen = r.$1;
        pendingOff = r.$2;
      } else if (!line.startsWith('#')) {
        final url = base.resolve(line).toString();
        int? off;
        if (pendingLen != null) {
          off = pendingOff ?? lastEnd[url] ?? 0;
          lastEnd[url] = off + pendingLen;
        }
        segs.add(_Segment(url, pendingLen, off));
        pendingLen = null;
        pendingOff = null;
      }
    }
    if (segs.where((s) => !s.isInit).isEmpty) {
      throw Exception("HLS-плейлист VK не содержит сегментов");
    }
    return segs;
  }

  Future<void> _downloadSegments(
      List<_Segment> segs, String targetPath, _SegmentProgress progress) async {
    final file = File(targetPath);
    _currentActiveFile = file;
    final sink = file.openWrite();
    try {
      for (final s in segs) {
        _checkCancelled();
        List<int>? data;
        for (var attempt = 1; data == null; attempt++) {
          try {
            final res = await _open(s.url,
                range: s.length != null
                    ? 'bytes=${s.offset}-${s.offset! + s.length! - 1}'
                    : null);
            final b = BytesBuilder(copy: false);
            await for (final chunk in res) {
              _checkCancelled();
              b.add(chunk);
              progress.addBytes(chunk.length);
            }
            data = b.takeBytes();
          } catch (e) {
            if (_isCancelled || attempt >= 3) rethrow;
            await Future<void>.delayed(Duration(milliseconds: 500 * attempt));
          }
        }
        sink.add(data);
        if (!s.isInit) progress.segmentDone();
      }
      await sink.flush();
    } finally {
      await sink.close();
      _currentActiveFile = null;
    }
  }

  void dispose() {
    _client.close(force: true);
  }
}

class _Segment {
  final String url;
  final int? length;
  final int? offset;
  final bool isInit;
  _Segment(this.url, this.length, this.offset, {this.isInit = false});
}

class _SegmentProgress {
  final int total;
  final ProgressCallback onProgress;
  final Stopwatch _sw = Stopwatch()..start();
  int done = 0;
  int bytes = 0;
  int _lastBytes = 0;
  int _lastMs = 0;
  double _speed = 0;

  _SegmentProgress(this.total, this.onProgress);

  void addBytes(int n) {
    bytes += n;
    final ms = _sw.elapsedMilliseconds;
    if (ms - _lastMs >= 400) {
      _speed = (bytes - _lastBytes) / ((ms - _lastMs) / 1000.0);
      _lastBytes = bytes;
      _lastMs = ms;
      _emit();
    }
  }

  void segmentDone() {
    done++;
    _emit();
  }

  void _emit() {
    final percent = total > 0 ? done / total * 100.0 : 0.0;
    final estTotal = done > 0 ? (bytes / done * total).round() : 0;
    final eta = _speed > 0 && estTotal > bytes
        ? ((estTotal - bytes) / _speed).round()
        : 0;
    onProgress(DownloadProgressData(
      percent: percent.clamp(0.0, 100.0),
      speedText: formatSpeed(_speed),
      downloadedText: formatBytes(bytes),
      totalText: estTotal > 0 ? "~${formatBytes(estTotal)}" : "Н/Д",
      etaText: formatEta(eta),
      statusMessage:
          "Загрузка HLS-потока: сегмент $done из $total (${percent.toStringAsFixed(1)}%)",
    ));
  }
}
