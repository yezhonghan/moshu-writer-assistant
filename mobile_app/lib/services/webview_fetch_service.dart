import 'dart:async';
import 'package:flutter/services.dart';

class WebViewEvalResult {
  final String result;
  final String cookie;
  final String finalUrl;
  final String userAgent;
  final bool reused;

  const WebViewEvalResult({
    required this.result,
    required this.cookie,
    required this.finalUrl,
    this.userAgent = '',
    this.reused = false,
  });
}

class WebViewDomResult {
  final String html;
  final String cookie;
  final String finalUrl;
  final String userAgent;

  const WebViewDomResult({
    required this.html,
    required this.cookie,
    required this.finalUrl,
    this.userAgent = '',
  });
}

/// Android native Chromium WebView offscreen DOM & Cookie fetcher.
/// Replaces desktop headless Edge/Chrome (`browser_dump_dom`) for bypassing WAF/JS rendering
/// on Qidian & Fanqie, while remaining 100% safe/no-op in non-Android unit test environments.
class WebViewFetchService {
  WebViewFetchService._();
  static final WebViewFetchService instance = WebViewFetchService._();

  static const _channel = MethodChannel('com.moshu.writer/webview_fetch');

  static const String desktopChromeUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36';
  static const String mobileChromeUa =
      'Mozilla/5.0 (Linux; Android 14; OPPO Pad 4 Pro) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Mobile Safari/537.36';

  String _runtimeDesktopUa = desktopChromeUa;
  String _runtimeMobileUa = mobileChromeUa;

  String get effectiveDesktopUa => _runtimeDesktopUa;
  String get effectiveMobileUa => _runtimeMobileUa;

  final Map<String, String> _cookieCache = {};
  final Map<String, DateTime> _cookieCacheTs = {};
  Future<void> _serialLock = Future.value();

  String _hostKey(String url) {
    try {
      final host = Uri.parse(url).host.toLowerCase();
      if (host.endsWith('qidian.com')) return 'qidian.com';
      if (host.endsWith('fanqienovel.com')) return 'fanqienovel.com';
      return host;
    } catch (_) {
      return '';
    }
  }

  String getCachedCookie(String url) {
    final k = _hostKey(url);
    if (k.isEmpty) return '';
    final ts = _cookieCacheTs[k];
    if (ts == null || DateTime.now().difference(ts).inMinutes > 25) {
      return '';
    }
    return _cookieCache[k] ?? '';
  }

  void setCachedCookie(String url, String cookie) {
    final k = _hostKey(url);
    final c = cookie.trim();
    if (k.isEmpty || c.isEmpty) return;
    _cookieCache[k] = c;
    _cookieCacheTs[k] = DateTime.now();
  }

  String extractCsrfToken(String cookieHeader) {
    if (cookieHeader.isEmpty) return '';
    final m = RegExp(r'(?:^|;\s*)_csrfToken=([^;\s]+)').firstMatch(cookieHeader);
    return m?.group(1)?.trim() ?? '';
  }

  Future<String> getSystemCookies(String url) async {
    try {
      final res = await _channel.invokeMethod<String>('getCookies', {'url': url});
      final ck = (res ?? '').trim();
      if (ck.isNotEmpty) setCachedCookie(url, ck);
      return ck;
    } catch (_) {
      return getCachedCookie(url);
    }
  }

  /// Fetch rendered HTML and WebView cookies for [url] using a serialized offscreen Android WebView.
  /// Returns null gracefully if running outside Android (e.g. unit tests / desktop).
  Future<WebViewDomResult?> fetchDom(
    String url, {
    String readyJs = '',
    int timeoutMs = 18000,
    String? userAgent,
  }) async {
    final completer = Completer<WebViewDomResult?>();
    final prev = _serialLock;
    final nextDone = Completer<void>();
    _serialLock = nextDone.future;

    await prev;
    try {
      final raw = await _channel
          .invokeMapMethod<String, dynamic>(
            'fetchDom',
            {
              'url': url,
              'readyJs': readyJs,
              'timeoutMs': timeoutMs,
              'userAgent': userAgent ?? desktopChromeUa,
            },
          )
          .timeout(Duration(milliseconds: timeoutMs + 4000));
      if (raw == null) {
        completer.complete(null);
      } else {
        final html = (raw['html'] ?? '').toString();
        final cookie = (raw['cookie'] ?? '').toString();
        final finalUrl = (raw['finalUrl'] ?? url).toString();
        final ua = (raw['userAgent'] ?? '').toString().trim();
        if (ua.isNotEmpty) {
          if (ua.contains('Windows NT')) {
            _runtimeDesktopUa = ua;
          } else {
            _runtimeMobileUa = ua;
          }
        }
        if (cookie.isNotEmpty) {
          setCachedCookie(url, cookie);
          setCachedCookie(finalUrl, cookie);
        }
        completer.complete(WebViewDomResult(html: html, cookie: cookie, finalUrl: finalUrl, userAgent: ua));
      }
    } on MissingPluginException {
      completer.complete(null);
    } catch (_) {
      completer.complete(null);
    } finally {
      nextDone.complete();
    }
    return completer.future;
  }

  /// Evaluate an async JavaScript expression inside a warm Android Chromium WebView at [url]
  /// (used for Fanqie in-page signed `window.fetch('/api/author/search/search_book/v1?...')`).
  Future<WebViewEvalResult?> evalInPage(
    String url, {
    required String js,
    String warmKey = 'fanqie_search',
    int timeoutMs = 14000,
    String? userAgent,
  }) async {
    final completer = Completer<WebViewEvalResult?>();
    final prev = _serialLock;
    final nextDone = Completer<void>();
    _serialLock = nextDone.future;

    await prev;
    try {
      final raw = await _channel
          .invokeMapMethod<String, dynamic>(
            'evalInPage',
            {
              'url': url,
              'js': js,
              'warmKey': warmKey,
              'timeoutMs': timeoutMs,
              'userAgent': userAgent ?? 'desktop',
            },
          )
          .timeout(Duration(milliseconds: timeoutMs + 4000));
      if (raw == null) {
        completer.complete(null);
      } else {
        final resultStr = (raw['result'] ?? '').toString();
        final cookie = (raw['cookie'] ?? '').toString();
        final finalUrl = (raw['finalUrl'] ?? url).toString();
        final ua = (raw['userAgent'] ?? '').toString().trim();
        final reused = raw['reused'] == true;
        if (ua.isNotEmpty) {
          if (ua.contains('Windows NT')) {
            _runtimeDesktopUa = ua;
          } else {
            _runtimeMobileUa = ua;
          }
        }
        if (cookie.isNotEmpty) {
          setCachedCookie(url, cookie);
          setCachedCookie(finalUrl, cookie);
        }
        completer.complete(WebViewEvalResult(
          result: resultStr,
          cookie: cookie,
          finalUrl: finalUrl,
          userAgent: ua,
          reused: reused,
        ));
      }
    } on MissingPluginException {
      completer.complete(null);
    } catch (_) {
      completer.complete(null);
    } finally {
      nextDone.complete();
    }
    return completer.future;
  }
}
