import 'package:flutter/material.dart';

import '../models/video_model.dart';
import 'social/facebook_service.dart';
import 'social/instagram_service.dart';
import 'social/tiktok_service.dart';
import 'vk_service.dart';
import 'youtube_service.dart';

/// Определяет, ссылка на какой сервис находится в тексте.
class LinkDetector {
  /// Источник ссылки в [text] или null, если ссылка не распознана.
  static VideoSource? detect(String text) {
    final t = text.trim();
    if (t.isEmpty) return null;
    if (YouTubeService.isYouTubeUrl(t)) return VideoSource.youtube;
    if (VkService.isVkUrl(t)) return VideoSource.vk;
    if (TikTokService.isUrl(t)) return VideoSource.tiktok;
    if (InstagramService.isUrl(t)) return VideoSource.instagram;
    if (FacebookService.isUrl(t)) return VideoSource.facebook;
    return null;
  }

  /// Вытаскивает поддерживаемую ссылку из произвольного текста
  /// (например, из сообщения, присланного через «Поделиться»).
  static String? extract(String text) {
    if (text.trim().isEmpty) return null;
    return YouTubeService.extractYouTubeUrl(text) ??
        VkService.extractVkUrl(text) ??
        TikTokService.extractUrl(text) ??
        InstagramService.extractUrl(text) ??
        FacebookService.extractUrl(text);
  }

  static String label(VideoSource source) => switch (source) {
        VideoSource.youtube => 'YouTube',
        VideoSource.vk => 'VK',
        VideoSource.tiktok => 'TikTok',
        VideoSource.instagram => 'Instagram',
        VideoSource.facebook => 'Facebook',
      };

  static Color color(VideoSource source) => switch (source) {
        VideoSource.youtube => const Color(0xFFFF0033),
        VideoSource.vk => const Color(0xFF0077FF),
        VideoSource.tiktok => const Color(0xFF25F4EE),
        VideoSource.instagram => const Color(0xFFE1306C),
        VideoSource.facebook => const Color(0xFF1877F2),
      };

  static IconData icon(VideoSource source) => switch (source) {
        VideoSource.youtube => Icons.smart_display_rounded,
        VideoSource.vk => Icons.ondemand_video_rounded,
        VideoSource.tiktok => Icons.music_video_rounded,
        VideoSource.instagram => Icons.camera_alt_rounded,
        VideoSource.facebook => Icons.facebook_rounded,
      };
}
