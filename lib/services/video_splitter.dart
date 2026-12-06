import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';

/// Нарезка готового видео на части фиксированной длины
/// (например, по 30 секунд — для статуса WhatsApp).
///
/// Видео перекодируется (H.264 + AAC) с ключевыми кадрами ровно на
/// границах частей: при простом копировании потоков FFmpeg режет только по
/// существующим ключевым кадрам, и части выходили бы по 31–35 секунд —
/// WhatsApp такие обрезает.
class VideoSplitter {
  int? _sessionId;
  bool _cancelled = false;

  void cancel() {
    _cancelled = true;
    final id = _sessionId;
    if (id != null) FFmpegKit.cancel(id);
  }

  /// Длительность видео в секундах (null, если узнать не удалось).
  static Future<double?> durationOf(String path) async {
    try {
      final session = await FFprobeKit.getMediaInformation(path);
      final d = session.getMediaInformation()?.getDuration();
      return d != null ? double.tryParse(d) : null;
    } catch (_) {
      return null;
    }
  }

  /// Режет [inputPath] на части по [seconds] секунд.
  /// Части кладутся в папку рядом с исходником: «<название> (по 30 сек)».
  /// [onProgress] получает проценты 0..100.
  /// Если видео короче одной части — возвращает [inputPath] без изменений.
  Future<List<String>> split(
    String inputPath, {
    int seconds = 30,
    required void Function(double percent) onProgress,
  }) async {
    _cancelled = false;
    final duration = await durationOf(inputPath);
    if (duration != null && duration <= seconds + 0.5) {
      return [inputPath];
    }

    final input = File(inputPath);
    final name = input.uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;

    final outDir = Directory('${input.parent.path}/$base (по $seconds сек)');
    if (await outDir.exists()) {
      // Старые части от прошлой нарезки этого же видео — удаляем
      await for (final f in outDir.list()) {
        if (f is File && f.path.endsWith('.mp4')) await f.delete();
      }
    } else {
      await outDir.create(recursive: true);
    }

    // В шаблоне сегментов «%» — спецсимвол, экранируем его в названии
    final safeBase = base.replaceAll('%', '%%');
    // Режем с запасом 0,1 с: иначе первая часть выходит 30,03 с (на кадр
    // длиннее), и WhatsApp предлагает её обрезать
    final cut = (seconds - 0.1).toStringAsFixed(1);
    final pattern = '${outDir.path}/$safeBase - часть %02d.mp4';

    final args = <String>[
      '-y',
      '-i', inputPath,
      '-map', '0:v:0',
      '-map', '0:a:0?',
      // Не больше 1080 по меньшей стороне: быстрее, а WhatsApp всё равно сжимает
      '-vf',
      "scale='if(gt(iw,ih),-2,min(1080,iw))':'if(gt(iw,ih),min(1080,ih),-2)'",
      '-c:v', 'libx264',
      '-preset', 'veryfast',
      '-crf', '23',
      '-pix_fmt', 'yuv420p',
      '-force_key_frames', 'expr:gte(t,n_forced*$cut)',
      '-c:a', 'aac',
      '-b:a', '128k',
      '-f', 'segment',
      '-segment_time', cut,
      '-segment_start_number', '1',
      '-reset_timestamps', '1',
      '-segment_format', 'mp4',
      '-segment_format_options', 'movflags=+faststart',
      pattern,
    ];

    final done = Completer<void>();
    final session = await FFmpegKit.executeWithArgumentsAsync(
      args,
      (s) async {
        final code = await s.getReturnCode();
        if (_cancelled || ReturnCode.isCancel(code)) {
          done.completeError(Exception('Нарезка отменена'));
        } else if (ReturnCode.isSuccess(code)) {
          done.complete();
        } else {
          final logs = await s.getLogsAsString();
          final tail = logs.length > 600 ? logs.substring(logs.length - 600) : logs;
          done.completeError(Exception('Ошибка нарезки видео: $tail'));
        }
      },
      null,
      (stats) {
        if (duration != null && duration > 0) {
          final p = stats.getTime() / 1000.0 / duration * 100.0;
          onProgress(p.clamp(0.0, 99.0));
        }
      },
    );
    _sessionId = session.getSessionId();

    try {
      await done.future;
    } catch (_) {
      // Не оставляем недорезанные части
      try {
        if (await outDir.exists()) await outDir.delete(recursive: true);
      } catch (_) {}
      rethrow;
    } finally {
      _sessionId = null;
    }

    final parts = <String>[];
    await for (final f in outDir.list()) {
      if (f is File && f.path.endsWith('.mp4')) parts.add(f.path);
    }
    parts.sort();
    onProgress(100);
    return parts;
  }
}
