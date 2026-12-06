import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:youtube_downloader/models/video_model.dart';
import 'package:youtube_downloader/services/link_detector.dart';
import 'package:youtube_downloader/services/social/social_common.dart';
import 'package:youtube_downloader/services/social/tiktok_service.dart';
import 'package:youtube_downloader/services/social/instagram_service.dart';
import 'package:youtube_downloader/services/social/facebook_service.dart';

PageResult page(String html, String url, {bool browser = true}) => PageResult(
      html: html,
      finalUrl: url,
      userAgent: desktopUserAgent,
      cookies: const {'tt_chain_token': 'abc'},
      fromBrowser: browser,
    );

void main() {
  group('Распознавание ссылок', () {
    test('TikTok', () {
      for (final u in [
        'https://www.tiktok.com/@user.name/video/7106798200794926362',
        'https://vm.tiktok.com/ZTR45GpSF/',
        'https://vt.tiktok.com/ZSe4FqkKd',
        'https://www.tiktok.com/t/ZTRC5xgJp',
        'tiktok.com/@a/video/123',
        'https://m.tiktok.com/v/7106798200794926362.html',
        'https://www.tiktok.com/embed/v2/7106798200794926362',
      ]) {
        expect(LinkDetector.detect(u), VideoSource.tiktok, reason: u);
      }
      expect(TikTokService.isUrl('https://www.tiktok.com/@user'), false);
      expect(TikTokService.isUrl('https://www.tiktok.com/'), false);
      expect(TikTokService.isUrl('https://nottiktok.com/@a/video/1'), false);
    });

    test('Instagram', () {
      for (final u in [
        'https://www.instagram.com/reel/C9xYz123AbC/',
        'https://www.instagram.com/reels/C9xYz123AbC/',
        'https://www.instagram.com/p/C9xYz123AbC/?igsh=abc',
        'https://instagram.com/tv/CAbc_-123/',
        'https://www.instagram.com/someuser/reel/C9xYz123AbC/',
        'https://www.instagram.com/share/reel/BAbc123',
        'instagr.am/p/C9xYz123AbC',
      ]) {
        expect(LinkDetector.detect(u), VideoSource.instagram, reason: u);
      }
      expect(InstagramService.isUrl('https://www.instagram.com/someuser/'),
          false);
      expect(InstagramService.isUrl('https://www.instagram.com/'), false);
    });

    test('Facebook', () {
      for (final u in [
        'https://www.facebook.com/watch/?v=1234567890',
        'https://www.facebook.com/watch?v=1234567890',
        'https://www.facebook.com/radiokicksfm/videos/3676516585958356/',
        'https://m.facebook.com/page/videos/title/123456/',
        'https://www.facebook.com/reel/1195289147628387',
        'https://www.facebook.com/share/v/1AbCdEfGh/',
        'https://www.facebook.com/share/r/1AbCdEfGh/',
        'https://fb.watch/abcDEF123/',
        'https://www.facebook.com/video.php?v=10204634152394104',
        'https://web.facebook.com/groups/123/permalink/456/',
      ]) {
        expect(LinkDetector.detect(u), VideoSource.facebook, reason: u);
      }
      expect(FacebookService.isUrl('https://www.facebook.com/someone'), false);
      expect(FacebookService.isUrl('https://www.facebook.com/watch/'), false);
    });

    test('Старые источники не сломались', () {
      expect(LinkDetector.detect('https://youtu.be/dQw4w9WgXcQ'),
          VideoSource.youtube);
      expect(LinkDetector.detect('https://vkvideo.ru/video-1_2'),
          VideoSource.vk);
      expect(LinkDetector.detect('https://google.com'), null);
    });

    test('Извлечение из текста «Поделиться»', () {
      expect(
        LinkDetector.extract(
            'Смотри, что нашёл! https://vm.tiktok.com/ZTR45GpSF/ 😂'),
        'https://vm.tiktok.com/ZTR45GpSF/',
      );
      expect(
        LinkDetector.extract(
            'Watch: https://www.instagram.com/reel/C9xYz123AbC/?igsh=x.'),
        'https://www.instagram.com/reel/C9xYz123AbC/?igsh=x',
      );
    });
  });

  group('Вспомогательные функции', () {
    test('jsonUnescape / deepUnescape', () {
      expect(jsonUnescape(r'https:\/\/a.com\/v.mp4?x=1&y=2'),
          'https://a.com/v.mp4?x=1&y=2');
      expect(deepUnescape(r'https:\\\/\\\/a.com\\\/v.mp4'),
          'https://a.com/v.mp4');
    });

    test('extractJsonAt учитывает строки со скобками', () {
      const s = 'xx {"a":"}{[","b":[1,{"c":2}]} tail';
      expect(extractJsonAt(s, 3), {
        'a': '}{[',
        'b': [
          1,
          {'c': 2}
        ]
      });
    });

    test('parseMpd', () {
      const xml = '''<MPD><Period>
<AdaptationSet mimeType="video/mp4">
<Representation id="1" bandwidth="2000000" codecs="avc1.64001F" width="720" height="1280"><BaseURL>https://cdn/v720.mp4?a=1&amp;b=2</BaseURL></Representation>
<Representation id="2" bandwidth="900000" codecs="vp09.00" width="480" height="854"><BaseURL>https://cdn/v480.mp4</BaseURL></Representation>
</AdaptationSet>
<AdaptationSet mimeType="audio/mp4">
<Representation id="3" bandwidth="128000" codecs="mp4a.40.2"><BaseURL>https://cdn/a.m4a</BaseURL></Representation>
</AdaptationSet></Period></MPD>''';
      final reps = parseMpd(xml);
      expect(reps.length, 3);
      expect(reps[0].url, 'https://cdn/v720.mp4?a=1&b=2');
      expect(reps[0].isAvc, true);
      expect(reps[0].height, 1280);
      expect(reps[2].isAudio, true);
    });
  });

  group('Разбор страниц', () {
    test('TikTok: данные видео и статусы', () {
      final data = {
        '__DEFAULT_SCOPE__': {
          'webapp.video-detail': {
            'statusCode': 0,
            'itemInfo': {
              'itemStruct': {
                'id': '7106798200794926362',
                'desc': 'Тестовое видео',
                'author': {'nickname': 'Автор', 'uniqueId': 'author'},
                'video': {
                  'duration': 29,
                  'cover': 'https://p16/cover.jpg',
                  'bitrateInfo': [
                    {
                      'CodecType': 'h264',
                      'Bitrate': 1000,
                      'PlayAddr': {
                        'Width': 1080,
                        'Height': 1920,
                        'DataSize': 5000000,
                        'UrlList': ['https://v16.tiktokcdn.com/a.mp4'],
                      },
                    },
                  ],
                },
              },
            },
          },
        },
      };
      final html = '<html><script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" '
          'type="application/json">${jsonEncode(data)}</script></html>';
      final r = TikTokService.parsePageForTest(
          page(html, 'https://www.tiktok.com/@author/video/7106798200794926362'));
      expect(r.item['id'], '7106798200794926362');

      final priv = jsonEncode({
        '__DEFAULT_SCOPE__': {
          'webapp.video-detail': {'statusCode': 10216}
        }
      });
      expect(
        () => TikTokService.parsePageForTest(page(
            '<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__">$priv</script>',
            'https://www.tiktok.com/@a/video/1')),
        throwsA(isA<SiteException>().having(
            (e) => e.message, 'message', contains('приватное'))),
      );

      // Нет данных при HTTP-запросе — не окончательная ошибка (пробуем браузер)
      expect(
        () => TikTokService.parsePageForTest(
            page('<html></html>', 'https://www.tiktok.com/@a/video/1',
                browser: false)),
        throwsA(isA<SiteException>()
            .having((e) => e.definitive, 'definitive', false)),
      );
    });

    test('Instagram: video_versions, подпись, автор', () {
      const html = r'''<script type="application/json">{"items":[{"code":"C9x",
"caption":{"pk":"1","text":"Мой рилс 😀"},
"user":{"username":"some.user"},
"video_duration":12.5,
"image_versions2":{"candidates":[{"width":640,"height":1136,"url":"https:\/\/scontent\/thumb.jpg"}]},
"video_versions":[{"type":101,"width":720,"height":1280,"url":"https:\/\/scontent\/v720.mp4?a=1&b=2"},
{"type":102,"width":480,"height":854,"url":"https:\/\/scontent\/v480.mp4"}]}]}</script>''';
      final m = InstagramService.parseMainPageForTest(
          page(html, 'https://www.instagram.com/p/C9x/'));
      expect(m.variants.length, 2);
      expect(m.variants.first.url, 'https://scontent/v720.mp4?a=1&b=2');
      expect(m.variants.first.height, 720);
      expect(m.author, 'some.user');
      expect(m.title, 'Мой рилс 😀');
      expect(m.thumbnail, 'https://scontent/thumb.jpg');
      expect(m.duration, 12.5);
    });

    test('Instagram: встраиваемая страница с двойным экранированием', () {
      const html =
          r'''<script>window.__additionalData = "{\"video_url\":\"https:\\\/\\\/scontent\\\/v.mp4?x=1\\u0026y=2\",\"username\":\"u1\"}"</script>''';
      final m = InstagramService.parseEmbedPageForTest(
          page(html, 'https://www.instagram.com/p/C9x/embed/captioned/'));
      expect(m.variants.single.url, 'https://scontent/v.mp4?x=1&y=2');
      expect(m.author, 'u1');
    });

    test('Instagram: страница входа', () {
      expect(
        () => InstagramService.parseMainPageForTest(page('<html>login</html>',
            'https://www.instagram.com/accounts/login/?next=/p/C9x/')),
        throwsA(isA<SiteException>()
            .having((e) => e.message, 'message', contains('вход'))),
      );
    });

    test('Facebook: выбирает ссылки нужного видео, а не рекомендованного', () {
      const html = r'''<meta property="og:title" content="Классное видео | Facebook">
<meta property="og:image" content="https://scontent/thumb.jpg">
<script>{"video":{"id":"999","browser_native_hd_url":"https:\/\/video\/other_hd.mp4"}}</script>
<script>{"video":{"id":"123456","owner":{"__typename":"Page","id":"5","name":"Моя страница"},
"playable_duration_in_ms":61000,
"browser_native_hd_url":"https:\/\/video\/right_hd.mp4?a=1&b=2",
"browser_native_sd_url":"https:\/\/video\/right_sd.mp4"}}</script>''';
      final m = FacebookService.parsePageForTest(
          page(html, 'https://www.facebook.com/page/videos/123456/'));
      final urls = m.variants.map((v) => v.url).toList();
      expect(urls, contains('https://video/right_hd.mp4?a=1&b=2'));
      expect(urls, contains('https://video/right_sd.mp4'));
      expect(urls, isNot(contains('https://video/other_hd.mp4')));
      expect(m.title, 'Классное видео');
      expect(m.author, 'Моя страница');
      expect(m.duration, const Duration(seconds: 61));
    });

    test('Facebook: progressive_url и DASH-манифест', () {
      final mpd = jsonEncode('<MPD><AdaptationSet mimeType="video/mp4">'
          '<Representation bandwidth="3000000" codecs="avc1.640028" width="1920" height="1080">'
          '<BaseURL>https://video/v1080.mp4</BaseURL></Representation></AdaptationSet>'
          '<AdaptationSet mimeType="audio/mp4"><Representation bandwidth="128000" codecs="mp4a.40.5">'
          '<BaseURL>https://video/a.m4a</BaseURL></Representation></AdaptationSet></MPD>');
      final html = '{"id":"777","progressive_urls":[{"progressive_url":'
          '"https:\\/\\/video\\/hd.mp4","failure_reason":null,"metadata":{"quality":"HD"}}],'
          '"manifest_xml":$mpd}';
      final m = FacebookService.parsePageForTest(
          page(html, 'https://www.facebook.com/reel/777'));
      final dash = m.variants.firstWhere((v) => v.audioUrl != null);
      expect(dash.height, 1080);
      expect(dash.audioUrl, 'https://video/a.m4a');
      expect(m.variants.any((v) => v.url == 'https://video/hd.mp4'), true);
    });

    test('Facebook: стена входа без видео', () {
      expect(
        () => FacebookService.parsePageForTest(page(
            '<form id="login_form"></form>',
            'https://www.facebook.com/login/?next=x')),
        throwsA(isA<SiteException>()
            .having((e) => e.message, 'message', contains('входа'))),
      );
    });
  });
}
