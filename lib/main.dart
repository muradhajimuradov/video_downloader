import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'models/video_model.dart';
import 'services/youtube_service.dart';
import 'services/download_service.dart';
import 'services/vk_service.dart';
import 'services/direct_download_service.dart';
import 'services/link_detector.dart';
import 'services/video_splitter.dart';
import 'services/social/tiktok_service.dart';
import 'services/social/instagram_service.dart';
import 'services/social/facebook_service.dart';
import 'services/storage_service.dart';
import 'services/history_service.dart';
import 'theme/app_theme.dart';
import 'widgets/header_widget.dart';
import 'widgets/url_input_card.dart';
import 'widgets/video_info_card.dart';
import 'widgets/quality_selector_card.dart';
import 'widgets/storage_card.dart';
import 'widgets/download_progress_card.dart';
import 'widgets/download_history_sheet.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const YouTubeDownloaderApp());
}

class YouTubeDownloaderApp extends StatelessWidget {
  const YouTubeDownloaderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Video Downloader',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.darkTheme,
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  static const MethodChannel _shareChannel =
      MethodChannel('com.example.youtube_downloader/share');

  final TextEditingController _urlController = TextEditingController();
  final YouTubeService _ytService = YouTubeService();
  final DownloadService _downloadService = DownloadService();
  final VkService _vkService = VkService();
  final TikTokService _tiktokService = TikTokService();
  final InstagramService _instagramService = InstagramService();
  final FacebookService _facebookService = FacebookService();
  // Загрузчик по прямым ссылкам — для всех сайтов, кроме YouTube
  final DirectDownloadService _directDownloadService = DirectDownloadService();
  final VideoSplitter _splitter = VideoSplitter();
  // Галочка «нарезать на части по 30 сек» и идёт ли нарезка сейчас
  bool _splitForStatus = false;
  bool _isSplitting = false;

  bool _isAnalyzing = false;
  bool _isDownloading = false;
  VideoDetailsModel? _videoDetails;
  DownloadOption? _selectedOption;
  DownloadProgressData? _downloadProgress;

  String _savePath = '';
  int _historyCount = 0;
  String _lastCheckedClipboard = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initApp();
    _initShareReceiver();
  }

  void _initShareReceiver() {
    // 1. Проверяем, было ли приложение запущено через кнопку "Поделиться"
    _checkInitialSharedText();

    // 2. Слушаем события "Поделиться", если приложение уже открыто в фоне
    _shareChannel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedTextReceived') {
        final text = call.arguments as String?;
        if (text != null && mounted) {
          _handleSharedContent(text);
        }
      }
    });
  }

  Future<void> _checkInitialSharedText() async {
    try {
      final sharedText =
          await _shareChannel.invokeMethod<String>('getInitialSharedText');
      if (sharedText != null && sharedText.isNotEmpty && mounted) {
        _handleSharedContent(sharedText);
      }
    } catch (_) {}
  }

  void _handleSharedContent(String text) {
    final extractedUrl = LinkDetector.extract(text);
    if (extractedUrl != null && extractedUrl.isNotEmpty) {
      _urlController.text = extractedUrl;
      _analyzeUrl(extractedUrl);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _urlController.dispose();
    _ytService.dispose();
    _downloadService.dispose();
    _vkService.dispose();
    _tiktokService.dispose();
    _instagramService.dispose();
    _facebookService.dispose();
    _directDownloadService.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkClipboard();
    }
  }

  Future<void> _initApp() async {
    // Получаем путь сохранения
    final dir = await StorageService.getDownloadDirectory();
    setState(() {
      _savePath = dir.path;
    });

    _refreshHistoryCount();

    // Проверяем буфер обмена при первом запуске через небольшую задержку
    Future.delayed(const Duration(milliseconds: 400), _checkClipboard);
  }

  Future<void> _refreshHistoryCount() async {
    final list = await HistoryService.getHistory();
    if (mounted) {
      setState(() {
        _historyCount = list.length;
      });
    }
  }

  Future<void> _checkClipboard() async {
    try {
      final clipboardData = await Clipboard.getData(Clipboard.kTextPlain);
      final text = clipboardData?.text?.trim() ?? '';
      if (text.isNotEmpty &&
          text != _lastCheckedClipboard &&
          LinkDetector.detect(text) != null &&
          _urlController.text.trim().isEmpty) {
        _lastCheckedClipboard = text;
        if (mounted) {
          _urlController.text = text;
          _analyzeUrl(text);
        }
      }
    } catch (_) {}
  }

  Future<void> _analyzeUrl([String? directUrl]) async {
    final url = (directUrl ?? _urlController.text).trim();
    if (url.isEmpty) return;

    final source = LinkDetector.detect(url);

    if (source == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Пожалуйста, введите ссылку на видео YouTube, VK, '
              'TikTok, Instagram или Facebook.'),
        ),
      );
      return;
    }

    if (source != VideoSource.youtube) {
      await _analyzeOtherUrl(url, source);
      return;
    }

    setState(() {
      _isAnalyzing = true;
      _downloadProgress = null;
    });

    // Скрываем клавиатуру
    FocusScope.of(context).unfocus();

    try {
      final details = await _ytService.fetchVideoDetails(url);

      // Выбираем рекомендуемое качество по умолчанию: 1080p, затем 720p, либо первое доступное
      DownloadOption? defaultOption;
      if (details.options.isNotEmpty) {
        defaultOption = details.options.firstWhere(
          (o) => o.type == DownloadOptionType.mergedVideoAudio && o.height == 1080,
          orElse: () => details.options.firstWhere(
            (o) => o.type == DownloadOptionType.mergedVideoAudio && o.height == 720,
            orElse: () => details.options.first,
          ),
        );
      }

      setState(() {
        _videoDetails = details;
        _selectedOption = defaultOption;
        _isAnalyzing = false;
      });
    } catch (e) {
      setState(() {
        _isAnalyzing = false;
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка анализа видео: ${e.toString()}'),
            backgroundColor: const Color(0xFFEF4444),
          ),
        );
      }
    }
  }

  /// Анализ ссылок VK, TikTok, Instagram, Facebook.
  Future<void> _analyzeOtherUrl(String url, VideoSource source) async {
    setState(() {
      _isAnalyzing = true;
      _downloadProgress = null;
    });
    FocusScope.of(context).unfocus();

    try {
      final details = await switch (source) {
        VideoSource.vk => _vkService.fetchVideoDetails(url),
        VideoSource.tiktok => _tiktokService.fetchVideoDetails(url),
        VideoSource.instagram => _instagramService.fetchVideoDetails(url),
        VideoSource.facebook => _facebookService.fetchVideoDetails(url),
        VideoSource.youtube => _ytService.fetchVideoDetails(url),
      };

      // По умолчанию: 1080p, затем 720p, затем лучшее из ≤1080p, иначе первое
      final videos =
          details.options.where((o) => !o.isAudioOnly).toList();
      DownloadOption? defaultOption;
      for (final h in const [1080, 720]) {
        defaultOption ??= videos.where((o) => o.height == h).firstOrNull;
      }
      defaultOption ??= videos
          .where((o) => o.height != null && o.height! <= 1080)
          .firstOrNull;
      defaultOption ??= details.options.firstOrNull;

      setState(() {
        _videoDetails = details;
        _selectedOption = defaultOption;
        _isAnalyzing = false;
      });
    } catch (e) {
      setState(() {
        _isAnalyzing = false;
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Ошибка анализа видео ${LinkDetector.label(source)}: ${e.toString()}'),
            backgroundColor: const Color(0xFFEF4444),
          ),
        );
      }
    }
  }

  void _onAudioTrackChanged(AudioTrackModel? newTrack) {
    if (_videoDetails == null || newTrack == null) return;
    final updatedOptions =
        _ytService.updateOptionsForAudioTrack(_videoDetails!, newTrack);

    DownloadOption? newSelectedOption;
    if (_selectedOption != null) {
      newSelectedOption = updatedOptions.firstWhere(
        (o) => o.id == _selectedOption!.id,
        orElse: () => updatedOptions.first,
      );
    } else {
      newSelectedOption = updatedOptions.first;
    }

    setState(() {
      _videoDetails = _videoDetails!.copyWith(
        options: updatedOptions,
        selectedAudioTrack: newTrack,
      );
      _selectedOption = newSelectedOption;
    });
  }

  Future<void> _startDownload() async {
    if (_videoDetails == null || _selectedOption == null) return;

    setState(() {
      _isDownloading = true;
      _downloadProgress = DownloadProgressData(
        percent: 0.0,
        statusMessage: 'Подготовка к загрузке...',
      );
    });

    void onProgress(DownloadProgressData progress) {
      if (mounted) {
        setState(() {
          _downloadProgress = progress;
        });
      }
    }

    final video = _videoDetails!;
    final option = _selectedOption!;
    final splitRequested = _splitForStatus && !option.isAudioOnly;

    try {
      final String savedPath;
      if (video.source != VideoSource.youtube) {
        savedPath = await _directDownloadService.startDownload(
          video: video,
          option: option,
          onProgress: onProgress,
        );
      } else {
        savedPath = await _downloadService.startDownload(
          video: video,
          option: option,
          onProgress: onProgress,
        );
      }

      // Нарезка на части по 30 сек (отдельный шаг после скачивания)
      var message = 'Видео успешно загружено!';
      if (splitRequested && mounted) {
        message = await _splitDownloadedVideo(video, savedPath, onProgress);
      }

      _refreshHistoryCount();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(message),
            backgroundColor: AppColors.accentGreen,
          ),
        );
      }
    } catch (e) {
      // Ошибка обрабатывается внутри сервиса и обновляет прогресс
    } finally {
      if (mounted) {
        setState(() {
          _isDownloading = false;
        });
      }
    }
  }

  /// Режет скачанное видео на части по 30 секунд и добавляет их в историю.
  /// Возвращает текст итогового уведомления. Исходное видео сохраняется.
  Future<String> _splitDownloadedVideo(
    VideoDetailsModel video,
    String savedPath,
    void Function(DownloadProgressData) onProgress,
  ) async {
    const seconds = 30;
    _isSplitting = true;
    onProgress(DownloadProgressData(
      percent: 0,
      speedText: '--',
      etaText: '--:--',
      statusMessage: 'Нарезка на части по $seconds сек...',
    ));

    try {
      final parts = await _splitter.split(
        savedPath,
        seconds: seconds,
        onProgress: (p) => onProgress(DownloadProgressData(
          percent: p,
          speedText: '--',
          etaText: '--:--',
          statusMessage:
              'Нарезка на части по $seconds сек: ${p.toStringAsFixed(0)}%',
        )),
      );

      if (parts.length <= 1) {
        onProgress(DownloadProgressData(
          percent: 100,
          statusMessage: 'Видео короче $seconds сек — нарезка не нужна',
          isDone: true,
          savedFilePath: savedPath,
        ));
        return 'Видео загружено (оно короче $seconds сек, нарезка не нужна)';
      }

      var total = 0;
      for (var i = 0; i < parts.length; i++) {
        final size = await File(parts[i]).length();
        total += size;
        await HistoryService.addHistory(HistoryItem(
          id: '${video.id}_part${i + 1}_${DateTime.now().millisecondsSinceEpoch}',
          title: '${video.title} (часть ${i + 1} из ${parts.length})',
          author: video.author,
          filePath: parts[i],
          fileSize: size,
          downloadDate: DateTime.now(),
          thumbnailUrl: video.thumbnailUrl,
          isAudio: false,
        ));
      }

      onProgress(DownloadProgressData(
        percent: 100,
        speedText: '--',
        downloadedText: formatBytes(total),
        totalText: formatBytes(total),
        etaText: '00:00',
        statusMessage: 'Готово: ${parts.length} частей по $seconds сек',
        isDone: true,
        savedFilePath: savedPath,
        partPaths: parts,
      ));
      return 'Видео загружено и нарезано на ${parts.length} частей';
    } catch (e) {
      onProgress(DownloadProgressData(
        percent: 0,
        isError: true,
        errorMessage: e.toString(),
        statusMessage: 'Видео скачано, но нарезать не удалось',
        savedFilePath: savedPath,
      ));
      rethrow;
    } finally {
      _isSplitting = false;
    }
  }

  void _cancelDownload() {
    if (_isSplitting) {
      _splitter.cancel();
    } else if (_videoDetails != null &&
        _videoDetails!.source != VideoSource.youtube) {
      _directDownloadService.cancel();
    } else {
      _downloadService.cancel();
    }
    setState(() {
      _isDownloading = false;
    });
  }

  void _clearUrl() {
    _urlController.clear();
    setState(() {
      _videoDetails = null;
      _selectedOption = null;
      _downloadProgress = null;
    });
  }

  /// Галочка «Разделить на части по 30 сек» (для статуса WhatsApp).
  Widget _buildSplitOption() {
    return Card(
      child: CheckboxListTile(
        value: _splitForStatus,
        onChanged: _isDownloading
            ? null
            : (v) => setState(() => _splitForStatus = v ?? false),
        activeColor: AppColors.accentGreen,
        controlAffinity: ListTileControlAffinity.leading,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Text(
          'Разделить на части по 30 сек',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: AppColors.textPrimary,
          ),
        ),
        subtitle: const Text(
          'Для статуса WhatsApp. Полное видео тоже сохранится.',
          style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
        ),
        secondary: const Icon(Icons.content_cut_rounded,
            color: AppColors.accentGreen),
      ),
    );
  }

  void _openHistorySheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => DownloadHistorySheet(
        onHistoryChanged: _refreshHistoryCount,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: [
          HeaderWidget(
            onOpenHistory: _openHistorySheet,
            historyCount: _historyCount,
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
              physics: const BouncingScrollPhysics(),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  UrlInputCard(
                    controller: _urlController,
                    isLoading: _isAnalyzing,
                    onAnalyze: () => _analyzeUrl(),
                    onClear: _clearUrl,
                    onUrlPasted: (url) {
                      setState(() {});
                    },
                  ),
                  if (_videoDetails != null) ...[
                    const SizedBox(height: 14),
                    VideoInfoCard(video: _videoDetails!),
                    const SizedBox(height: 14),
                    QualitySelectorCard(
                      options: _videoDetails!.options,
                      selectedOption: _selectedOption,
                      onChanged: (opt) {
                        setState(() {
                          _selectedOption = opt;
                        });
                      },
                      audioTracks: _videoDetails!.audioTracks,
                      selectedAudioTrack: _videoDetails!.selectedAudioTrack,
                      onAudioTrackChanged: _onAudioTrackChanged,
                      isDownloading: _isDownloading,
                    ),
                    if (_selectedOption != null &&
                        !_selectedOption!.isAudioOnly) ...[
                      const SizedBox(height: 14),
                      _buildSplitOption(),
                    ],
                    const SizedBox(height: 14),
                    StorageCard(savePath: _savePath),
                    const SizedBox(height: 16),
                    SizedBox(
                      height: 52,
                      child: ElevatedButton.icon(
                        onPressed: _isDownloading ? null : _startDownload,
                        icon: const Icon(Icons.download_rounded, size: 22),
                        label: Text(
                          _selectedOption?.isAudioOnly == true
                              ? 'Скачать аудио'
                              : 'Скачать видео',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (_downloadProgress != null) ...[
                    const SizedBox(height: 16),
                    DownloadProgressCard(
                      progress: _downloadProgress!,
                      isDownloading: _isDownloading,
                      onCancel: _cancelDownload,
                    ),
                  ],
                  const SizedBox(height: 40),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
