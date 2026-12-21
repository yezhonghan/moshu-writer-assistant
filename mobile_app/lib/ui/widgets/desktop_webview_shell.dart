import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/local_desktop_bridge_server.dart';
import '../theme/app_theme.dart';

/// Full-screen Android WebView hosting the exact Desktop React frontend (`frontend/dist`)
/// served locally by [LocalDesktopBridgeServer] (100% offline, zero PC required).
/// Used exclusively on Android large screens (>= 840dp); phones (< 840dp) keep native Flutter UI.
class DesktopWebViewShell extends StatefulWidget {
  const DesktopWebViewShell({super.key});

  @override
  State<DesktopWebViewShell> createState() => _DesktopWebViewShellState();
}

class _DesktopWebViewShellState extends State<DesktopWebViewShell> {
  String? _serverUrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    try {
      final url = await LocalDesktopBridgeServer.instance.ensureStarted();
      if (!mounted) return;
      setState(() {
        _serverUrl = url;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final bg = AppTheme.canvasOf(context);
    final ink = AppTheme.inkOf(context);
    final muted = AppTheme.mutedOf(context);

    if (_error != null) {
      return Scaffold(
        backgroundColor: bg,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('桌面工作台本地桥接启动失败', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: ink)),
                const SizedBox(height: 8),
                Text(_error!, style: TextStyle(fontSize: 12, color: muted), textAlign: TextAlign.center),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: _boot,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('重试启动'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final url = _serverUrl;
    if (url == null) {
      return Scaffold(
        backgroundColor: bg,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(strokeWidth: 2.2),
              const SizedBox(height: 14),
              Text('正在启动本地离线工作台...', style: TextStyle(fontSize: 13, color: muted)),
            ],
          ),
        ),
      );
    }

    if (Platform.isAndroid) {
      return Scaffold(
        backgroundColor: bg,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, cons) {
              final dpWidth = cons.maxWidth.round();
              final uri = Uri.parse(url).replace(queryParameters: {'vw': '$dpWidth'}).toString();
              return AndroidView(
                viewType: 'com.moshu.writer/desktop_webview',
                creationParams: {'url': uri},
                creationParamsCodec: const StandardMessageCodec(),
              );
            },
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: bg,
      body: Center(
        child: Text('本地离线桌面工作台已就绪：$url', style: TextStyle(fontSize: 13, color: ink)),
      ),
    );
  }
}
