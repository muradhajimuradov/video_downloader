import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Ответ запроса, выполненного изнутри WebView.
class VkBrowserResponse {
  final int status;
  final String url;
  final String text;
  VkBrowserResponse(this.status, this.url, this.text);
}

/// Скрытый (headless) WebView — настоящий браузерный движок Android.
///
/// Нужен, когда VK отвечает антибот-проверкой (HTTP 429 → /challenge.html):
/// страница проверки выполняет JavaScript и ставит cookie, после чего VK
/// пускает дальше. Обычный браузер проходит её автоматически, наш HTTP-клиент —
/// нет, поэтому открываем страницу здесь, как это сделал бы пользователь.
class VkBrowser {
  HeadlessInAppWebView? _view;
  InAppWebViewController? _controller;
  String? userAgent;

  /// Открывает страницу и ждёт, пока она загрузится уже после проверки.
  Future<void> open(String url,
      {Duration timeout = const Duration(seconds: 30)}) async {
    final ready = Completer<void>();

    try {
      userAgent = await InAppWebViewController.getDefaultUserAgent();
    } on MissingPluginException {
      throw StateError(
          'Нативная часть WebView не загружена. Полностью остановите приложение '
          'и запустите заново (flutter run / переустановка APK) — Hot Reload '
          'не подключает новые плагины.');
    } catch (_) {
      userAgent = null; // не критично
    }

    _view = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(url)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        mediaPlaybackRequiresUserGesture: true,
        blockNetworkImage: true, // картинки не нужны — быстрее
        cacheEnabled: true,
      ),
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
          'VK не завершил антибот-проверку за ${timeout.inSeconds} с');
    }
  }

  /// HTML текущей страницы.
  Future<String> html() async => await _controller?.getHtml() ?? '';

  /// Глобальная переменная `playerParams` страницы встраиваемого плеера (если есть).
  Future<Map<String, dynamic>?> playerParams() async {
    final r = await _controller?.callAsyncJavaScript(
      functionBody: "return (typeof playerParams !== 'undefined' && playerParams)"
          " ? JSON.stringify(playerParams) : null;",
    );
    final v = r?.value;
    if (v is! String || v.isEmpty) return null;
    final decoded = jsonDecode(v);
    return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
  }

  /// Cookie, которые браузер получил для домена (в т.ч. после проверки).
  Future<Map<String, String>> cookies(String url) async {
    final list = await CookieManager.instance().getCookies(url: WebUri(url));
    return {
      for (final c in list)
        if (c.value != null) c.name: c.value.toString(),
    };
  }

  /// Выполняет fetch() изнутри страницы (те же cookie и origin, что у браузера).
  Future<VkBrowserResponse> fetch(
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
    return VkBrowserResponse(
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
