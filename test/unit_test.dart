import 'package:flutter_test/flutter_test.dart';
import 'package:youtube_downloader/models/video_model.dart';
import 'package:youtube_downloader/services/youtube_service.dart';
import 'package:youtube_downloader/services/vk_service.dart';

void main() {
  group('Formatters & Validators', () {
    test('formatBytes formats properly', () {
      expect(formatBytes(0), 'Н/Д');
      expect(formatBytes(1024), '1.0 КБ');
      expect(formatBytes(1024 * 1024 * 15.5), '15.5 МБ');
    });

    test('formatDuration formats properly', () {
      expect(formatDuration(const Duration(seconds: 45)), '00:45');
      expect(formatDuration(const Duration(minutes: 3, seconds: 20)), '03:20');
      expect(formatDuration(const Duration(hours: 1, minutes: 12, seconds: 5)), '01:12:05');
    });

    test('YouTube URL regex works accurately', () {
      expect(YouTubeService.isYouTubeUrl('https://www.youtube.com/watch?v=dQw4w9WgXcQ'), true);
      expect(YouTubeService.isYouTubeUrl('https://youtu.be/dQw4w9WgXcQ'), true);
      expect(YouTubeService.isYouTubeUrl('https://youtube.com/shorts/abcdef12345'), true);
      expect(YouTubeService.isYouTubeUrl('https://m.youtube.com/watch?v=dQw4w9WgXcQ'), true);
      expect(YouTubeService.isYouTubeUrl('https://google.com'), false);
      expect(YouTubeService.isYouTubeUrl('not a url'), false);
    });

    test('VK URL detection works', () {
      const valid = [
        'https://vk.com/video-77521_162222515',
        'https://vk.com/video205387401_165548505',
        'https://m.vk.com/video-22822305_456242110',
        'https://vkvideo.ru/video-18403220_456239696',
        'https://vk.ru/video-220754053_456242564',
        'https://vksport.vkvideo.ru/video-124096712_456240773',
        'https://vk.com/clip30014565_456240946',
        'https://vk.com/videos-77521?z=video-77521_162222515%2Fclub77521',
        'http://vk.com/feed?z=video-43215063_166094326%2Fbb50cacd3177146d7a',
        'https://vk.com/video_ext.php?oid=-77521&id=162222515&hash=87b046504ccd8bfa',
        'vk.com/video-77521_162222515',
      ];
      for (final u in valid) {
        expect(VkService.isVkUrl(u), true, reason: u);
      }
      expect(VkService.isVkUrl('https://vk.com/durov'), false);
      expect(VkService.isVkUrl('https://vk.com/video'), false);
      expect(VkService.isVkUrl('https://www.youtube.com/watch?v=dQw4w9WgXcQ'), false);
      expect(VkService.isVkUrl('https://notvk.com/video-1_2'), false);
    });

    test('VK link parsing and extraction', () {
      final ref = VkService.parseVkLink(
          'Смотри: https://vk.com/videos-77521?z=video-77521_162222515%2Fclub77521 !');
      expect(ref?.fullId, '-77521_162222515');

      final ext = VkService.parseVkLink(
          'https://vk.com/video_ext.php?oid=-77521&id=162222515&hash=abc');
      expect(ext?.fullId, '-77521_162222515');
      expect(ext?.hash, 'abc');

      final list = VkService.parseVkLink(
          'https://vk.com/video-93049196_456239755?list=ln-cBjJ7S4jYYx3ADnmDT');
      expect(list?.listId, 'ln-cBjJ7S4jYYx3ADnmDT');

      expect(
          VkService.extractVkUrl('Видео: https://vkvideo.ru/video-1_2.'),
          'https://vkvideo.ru/video-1_2');
    });

    test('cp1251 decoding', () {
      expect(decodeCp1251([0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x20, 0xA8, 0xB8]),
          'Привет Ёё');
    });
  });
}
