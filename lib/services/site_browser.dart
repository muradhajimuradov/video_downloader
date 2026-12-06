import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Ответ запроса, выполненного изнутри WebView.
class BrowserResponse {
  final int status;
  final String url;
  final String text;
  BrowserResponse(this.status, this.url, this.text);
}

/// Скрытый (headless) WebView — настоящий браузерный движок Android.
///
/// Нужен для сайтов, которые не отдают данные простым HTTP-запросам:
/// антибот-проверки VK/TikTok, JS-страницы Instagram/Facebook. Страница
/// открывается так же, как её открыл бы пользователь в браузере.
class SiteBrowser {
  HeadlessInAppWebView? _view;
  InAppWebViewController? _controller;

  /// User-Agent, с которым реально работает WebView (нужен для повторных
  /// HTTP-запросов и скачивания с теми же cookie).
  String? userAgent;

  /// Открывает страницу и ждёт её загрузки (страницы проверки пропускаются).
  /// [userAgentOverride] — например, десктопный Chrome, чтобы сайт отдал
  /// полную версию страницы, а не мобильную.
  Future<void> open(
    String url, {
    String? userAgentOverride,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final ready = Completer<void>();

    try {
      userAgent = userAgentOverride ??
          await InAppWebViewController.getDefaultUserAgent();
    } on MissingPluginException {
      throw StateError(
          'Нативная часть WebView не загружена. Полностью остановите приложение '
          'и запустите заново (flutter run / переустановка APK) — Hot Reload '
          'не подключает новые плагины.');
    } catch (_) {
      userAgent = null; // не критично
    }

    final settings = InAppWebViewSettings(
      javaScriptEnabled: true,
      mediaPlaybackRequiresUserGesture: true,
      blockNetworkImage: true, // картинки не нужны — быстрее
      cacheEnabled: true,
    );
    if (userAgentOverride != null) settings.userAgent = userAgentOverride;

    _view = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(url)),
      initialSettings: settings,
      onWebViewCreated: (c) => _controller = c,
      onLoadStop: (c, loadedUrl) {
        final path = loadedUrl?.path ?? '';
        // Пока висим на странице проверки — ждём её редиректа
        if (path.contains('challenge')) return;
        if (!ready.isCompleted) ready.complete();
      },
    );

    await _view!.run();
    try {
      await ready.future.timeout(timeout);
    } on TimeoutException {
      throw TimeoutException(
          'Страница не загрузилась за ${timeout.inSeconds} с');
    }
  }

  /// Ждёт, пока JS-выражение [condition] станет истинным (страница может
  /// догружать данные или перезагружаться после проверки).
  Future<bool> waitFor(String condition,
      {Duration timeout = const Duration(seconds: 15)}) async {
    final sw = Stopwatch()..start();
    while (sw.elapsed < timeout) {
      try {
        final r = await _controller?.callAsyncJavaScript(
            functionBody: 'return !!($condition);');
        if (r?.value == true) return true;
      } catch (_) {
        // Страница в процессе навигации — пробуем ещё раз
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    return false;
  }

  /// Выполняет JS (тело функции с `return`) и возвращает строку или null.
  Future<String?> evalString(String functionBody) async {
    final r = await _controller?.callAsyncJavaScript(functionBody: functionBody);
    final v = r?.value;
    return v is String ? v : null;
  }

  /// HTML текущей страницы.
  Future<String> html() async => await _controller?.getHtml() ?? '';

  /// Адрес, на котором оказалась страница после всех редиректов.
  Future<String> currentUrl() async =>
      (await _controller?.getUrl())?.toString() ?? '';

  /// Cookie, которые браузер получил для домена (в т.ч. после проверки).
  Future<Map<String, String>> cookies(String url) async {
    final list = await CookieManager.instance().getCookies(url: WebUri(url));
    return {
      for (final c in list)
        if (c.value != null) c.name: c.value.toString(),
    };
  }

  /// Выполняет fetch() изнутри страницы (те же cookie и origin, что у браузера).
  Future<BrowserResponse> fetch(
    String url, {
    String method = 'GET',
    Map<String, String> headers = const {},
    String? body,
  }) async {
    final c = _controller;
    if (c == null) throw StateError('WebView не открыт');

    final result = await c.callAsyncJavaScript(
      functionBody: '''
        const r = await fetch(url, {
          method: method,
          headers: headers,
          body: body,
          credentials: 'include',
        });
        const text = await r.text();
        return JSON.stringify({status: r.status, url: r.url, text: text});
      ''',
      arguments: {
        'url': url,
        'method': method,
        'headers': headers,
        'body': body,
      },
    );

    if (result == null) throw StateError('WebView не вернул результат');
    if (result.error != null) throw StateError('WebView: ${result.error}');
    final decoded = jsonDecode(result.value as String) as Map<String, dynamic>;
    return BrowserResponse(
      (decoded['status'] as num).toInt(),
      decoded['url'] as String? ?? url,
      decoded['text'] as String? ?? '',
    );
  }

  Future<void> dispose() async {
    try {
      await _view?.dispose();
    } catch (_) {}
    _view = null;
    _controller = null;
  }
}
