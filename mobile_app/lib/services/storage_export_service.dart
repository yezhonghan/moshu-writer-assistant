import 'dart:convert';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../models/app_models.dart';

class PickedTextFile {
  final String name;
  final String content;
  PickedTextFile({required this.name, required this.content});
}

class PickedBinaryFile {
  final String name;
  final List<int> bytes;
  PickedBinaryFile({required this.name, required this.bytes});
}

class StorageExportService {
  StorageExportService._();
  static final StorageExportService instance = StorageExportService._();

  Future<String?> pickStorageDirectory() async {
    return FilePicker.getDirectoryPath(dialogTitle: '选择本地存储/导出文件夹');
  }

  /// Auto-detects UTF-8 (with/without BOM), UTF-16 LE/BE, or GBK/GB18030 Chinese novel encodings.
  /// Extracts readable text from `.txt`, `.md`, `.json`, or `.epub` bytes (auto-detecting UTF-8/UTF-16/GBK and EPUB XHTML chapters).
  String extractTextFromFileBytes(String filename, List<int> bytes) {
    final lower = filename.trim().toLowerCase();
    if (lower.endsWith('.epub')) {
      return _extractTextFromEpubBytes(bytes);
    }
    return decodeTextBytes(bytes);
  }

  String _normalizeZipPath(String rawPath) {
    final cleaned = rawPath.replaceAll('\\', '/').split('#').first.split('?').first.trim();
    final norm = p.posix.normalize(cleaned).replaceFirst(RegExp(r'^/+'), '');
    return norm == '.' ? '' : norm;
  }

  String _extractTextFromEpubBytes(List<int> bytes) {
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      final byLowerPath = <String, ArchiveFile>{};
      for (final f in archive.files) {
        if (!f.isFile) continue;
        final key = _normalizeZipPath(f.name).toLowerCase();
        if (key.isNotEmpty) byLowerPath[key] = f;
      }

      ArchiveFile? findEntry(String rawPath) {
        final norm = _normalizeZipPath(rawPath).toLowerCase();
        return byLowerPath[norm];
      }

      final orderedPaths = <String>[];
      final containerFile = findEntry('META-INF/container.xml');
      if (containerFile != null) {
        final cXml = decodeTextBytes(containerFile.content);
        final rootM = RegExp(r'full-path\s*=\s*"([^"]+)"', caseSensitive: false).firstMatch(cXml);
        final opfPath = _normalizeZipPath(rootM?.group(1) ?? '');
        final opfFile = opfPath.isNotEmpty ? findEntry(opfPath) : null;
        if (opfFile != null) {
          final opfDir = opfPath.contains('/') ? opfPath.substring(0, opfPath.lastIndexOf('/') + 1) : '';
          final opfXml = decodeTextBytes(opfFile.content);
          final idToHref = <String, String>{};
          for (final m in RegExp(r'<item\b([^>]+)>', caseSensitive: false).allMatches(opfXml)) {
            final attrs = m.group(1) ?? '';
            final idM = RegExp(r'\bid\s*=\s*"([^"]+)"', caseSensitive: false).firstMatch(attrs);
            final hrefM = RegExp(r'\bhref\s*=\s*"([^"]+)"', caseSensitive: false).firstMatch(attrs);
            final mtM = RegExp(r'\bmedia-type\s*=\s*"([^"]+)"', caseSensitive: false).firstMatch(attrs);
            final id = idM?.group(1) ?? '';
            final href = hrefM?.group(1) ?? '';
            final mt = (mtM?.group(1) ?? '').toLowerCase();
            if (id.isNotEmpty &&
                href.isNotEmpty &&
                (mt.contains('html') || href.toLowerCase().endsWith('.xhtml') || href.toLowerCase().endsWith('.html') || href.toLowerCase().endsWith('.htm'))) {
              final decodedHref = Uri.decodeFull(href);
              final resolved = _normalizeZipPath('$opfDir$decodedHref');
              if (resolved.isNotEmpty) idToHref[id] = resolved;
            }
          }
          for (final m in RegExp(r'<itemref\b[^>]*\bidref\s*=\s*"([^"]+)"', caseSensitive: false).allMatches(opfXml)) {
            final pth = idToHref[m.group(1) ?? ''];
            if (pth != null && pth.isNotEmpty) orderedPaths.add(pth.toLowerCase());
          }
        }
      }

      if (orderedPaths.isEmpty) {
        final htmlKeys = byLowerPath.keys
            .where((k) =>
                (k.endsWith('.xhtml') || k.endsWith('.html') || k.endsWith('.htm')) &&
                !k.endsWith('nav.xhtml') &&
                !k.endsWith('toc.xhtml'))
            .toList()
          ..sort();
        orderedPaths.addAll(htmlKeys);
      }

      final sections = <String>[];
      for (final key in orderedPaths) {
        final entry = byLowerPath[key];
        if (entry == null) continue;
        final rawHtml = decodeTextBytes(entry.content);
        final text = _stripEpubHtml(rawHtml);
        if (text.trim().isNotEmpty) {
          sections.add(text);
        }
      }
      return sections.join('\n\n');
    } catch (_) {
      return '';
    }
  }

  String _stripEpubHtml(String html) {
    var s = html
        .replaceAll(RegExp(r'<head[\s\S]*?</head>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</(?:p|div|h[1-6]|li|tr|section|article|blockquote)>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'");
    s = s.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
      final cp = int.tryParse(m.group(1) ?? '', radix: 16);
      return cp != null ? String.fromCharCode(cp) : '';
    });
    s = s.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final cp = int.tryParse(m.group(1) ?? '');
      return cp != null ? String.fromCharCode(cp) : '';
    });
    final lines = s
        .replaceAll('\r\n', '\n')
        .split('\n')
        .map((l) => l.replaceAll(RegExp(r'[ \t\u00A0]+'), ' ').trim())
        .where((l) => l.isNotEmpty)
        .toList();
    return lines.join('\n');
  }

  String decodeTextBytes(List<int> bytes) {
    if (bytes.isEmpty) return '';
    // UTF-8 BOM
    if (bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3), allowMalformed: true);
    }
    // UTF-16 LE / BE BOM
    if (bytes.length >= 2 &&
        ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
      try {
        return utf16.decode(bytes);
      } catch (_) {}
    }
    // Strict UTF-8 first
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {}
    // GBK / GB2312 (most common encoding for downloaded Chinese .txt novels)
    try {
      return gbk.decode(bytes);
    } catch (_) {}
    // Fallback
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<PickedTextFile?> pickTextFile({List<String> extensions = const ['txt', 'md']}) async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: extensions,
      withData: true,
    );
    if (res == null || res.files.isEmpty) return null;
    final f = res.files.first;
    List<int> rawBytes = const [];
    if (f.bytes != null) {
      rawBytes = f.bytes!;
    } else if (f.path != null) {
      rawBytes = await File(f.path!).readAsBytes();
    }
    return PickedTextFile(name: f.name, content: extractTextFromFileBytes(f.name, rawBytes));
  }

  /// Picks a binary file (e.g. `.json.gz` or `.json` backup) preserving exact raw bytes without UTF-8 corruption.
  Future<PickedBinaryFile?> pickBinaryFile({List<String> extensions = const ['gz', 'json']}) async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: extensions,
      withData: true,
    );
    if (res == null || res.files.isEmpty) return null;
    final f = res.files.first;
    List<int> rawBytes = const [];
    if (f.bytes != null) {
      rawBytes = f.bytes!;
    } else if (f.path != null) {
      rawBytes = await File(f.path!).readAsBytes();
    }
    return PickedBinaryFile(name: f.name, bytes: rawBytes);
  }

  Future<Directory> resolveExportRoot(String? customDirPath) async {
    if (customDirPath != null && customDirPath.trim().isNotEmpty) {
      final dir = Directory(customDirPath.trim());
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
    final appDocs = await getApplicationDocumentsDirectory();
    final fallback = Directory(p.join(appDocs.path, 'moshu_writer_exports'));
    if (!await fallback.exists()) {
      await fallback.create(recursive: true);
    }
    return fallback;
  }

  String _sanitize(String name) {
    final s = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return s.isEmpty ? 'untitled' : s;
  }

  Future<String> exportProjectBundle({
    required NovelProject project,
    required List<Chapter> chapters,
    String? customDirPath,
    bool includeEpub = true,
  }) async {
    final root = await resolveExportRoot(customDirPath);
    final projDir = Directory(p.join(root.path, _sanitize(project.title)));
    final chDir = Directory(p.join(projDir.path, 'chapters'));
    await projDir.create(recursive: true);
    await chDir.create(recursive: true);

    await File(p.join(projDir.path, '00_立项总览.md')).writeAsString(
      '# 《${project.title}》\n\n- 题材：${project.genre}\n- 大纲流派：${project.outlineStyle}\n\n## 核心梗\n${project.logline}\n',
      flush: true,
    );
    if (project.worldBible.isNotEmpty) {
      await File(p.join(projDir.path, '01_世界观设定集.md')).writeAsString(project.worldBible, flush: true);
    }
    if (project.characterMatrix.isNotEmpty) {
      await File(p.join(projDir.path, '02_人物卡与关系网.md')).writeAsString(project.characterMatrix, flush: true);
    }
    if (project.totalOutline.isNotEmpty) {
      await File(p.join(projDir.path, '03_天地双线总纲.md')).writeAsString(project.totalOutline, flush: true);
    }
    if (project.volumeOutlines.isNotEmpty) {
      await File(p.join(projDir.path, '04_分卷故事卡.md')).writeAsString(project.volumeOutlines, flush: true);
    }

    final fullTxt = StringBuffer()
      ..writeln('《${project.title}》')
      ..writeln('题材：${project.genre}')
      ..writeln('====================================\n');

    for (final ch in chapters) {
      final numStr = ch.chapterNum.toString().padLeft(3, '0');
      final safeTitle = _sanitize(ch.title);
      await File(p.join(chDir.path, '第$numStr章_$safeTitle.md')).writeAsString(
        '# ${ch.title}\n\n${ch.outline.isNotEmpty ? '> 章纲：${ch.outline}\n\n' : ''}${ch.content}\n',
        flush: true,
      );
      fullTxt
        ..writeln(ch.title)
        ..writeln()
        ..writeln(ch.content)
        ..writeln('\n------------------------------------\n');
    }

    await File(p.join(projDir.path, '${_sanitize(project.title)}_全本.txt'))
        .writeAsString(fullTxt.toString(), flush: true);

    if (includeEpub) {
      final epubBytes = buildEpubBytes(project, chapters);
      await File(p.join(projDir.path, '${_sanitize(project.title)}.epub'))
          .writeAsBytes(epubBytes, flush: true);
    }

    return projDir.path;
  }

  Future<String> exportConfigJson({
    required Map<String, String> settingsMap,
    String? customDirPath,
  }) async {
    return savePlainTextFile(
      filename: 'moshu_writer_config.json',
      content: const JsonEncoder.withIndent('  ').convert({'app': 'moshu_writer_settings', 'settings': settingsMap}),
      customDirPath: customDirPath,
    );
  }

  Future<String> exportRagBookJsonFile({
    required Map<String, dynamic> data,
    required String title,
    String? customDirPath,
  }) async {
    return savePlainTextFile(
      filename: '${_sanitize(title)}_rag_chunks.json',
      content: const JsonEncoder.withIndent('  ').convert(data),
      customDirPath: customDirPath,
    );
  }

  static const _androidExportChannel = MethodChannel('com.moshu.writer/external_url');

  bool shouldUseAndroidPublicDownloads(String? customDirPath) =>
      _shouldUseAndroidPublicDownloads(customDirPath);

  bool _shouldUseAndroidPublicDownloads(String? customDirPath) {
    if (!Platform.isAndroid) return false;
    final trimmed = (customDirPath ?? '').trim();
    if (trimmed.isEmpty) return true;
    // App-private internal storage paths are invisible to Android File Manager; prefer public Downloads
    if (trimmed.startsWith('/data/user/') || trimmed.startsWith('/data/data/')) return true;
    return false;
  }

  Future<String> savePlainTextFile({
    required String filename,
    required String content,
    String? customDirPath,
  }) async {
    final safeName = filename.replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_').trim();
    final effectiveName = safeName.isEmpty ? 'export.txt' : safeName;

    if (_shouldUseAndroidPublicDownloads(customDirPath)) {
      try {
        final savedPath = await _androidExportChannel.invokeMethod<String>(
          'saveToDownloads',
          {'filename': effectiveName, 'content': content},
        );
        if (savedPath != null && savedPath.trim().isNotEmpty) {
          return savedPath.trim();
        }
        throw Exception('写入公共下载目录失败（返回路径为空）');
      } on MissingPluginException {
        // Non-Android / unit test environment: fall through to local file
      }
    }

    final root = await resolveExportRoot(customDirPath);
    final outFile = File(p.join(root.path, effectiveName));
    await outFile.writeAsString(content, flush: true);
    return outFile.path;
  }

  Future<String> saveBinaryFile({
    required String filename,
    required List<int> bytes,
    String? customDirPath,
  }) async {
    final safeName = filename.replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_').trim();
    final effectiveName = safeName.isEmpty ? 'export.bin' : safeName;

    if (_shouldUseAndroidPublicDownloads(customDirPath)) {
      try {
        final savedPath = await _androidExportChannel.invokeMethod<String>(
          'saveBytesToDownloads',
          {'filename': effectiveName, 'base64': base64Encode(bytes)},
        );
        if (savedPath != null && savedPath.trim().isNotEmpty) {
          return savedPath.trim();
        }
        throw Exception('写入公共下载目录失败（返回路径为空）');
      } on MissingPluginException {
        // Non-Android / unit test environment: fall through to local file
      }
    }

    final root = await resolveExportRoot(customDirPath);
    final outFile = File(p.join(root.path, effectiveName));
    await outFile.writeAsBytes(bytes, flush: true);
    return outFile.path;
  }

  List<int> buildEpubBytes(NovelProject project, List<Chapter> chapters) => _buildEpubBytes(project, chapters);

  Future<String> exportFullBackupJson({
    required Map<String, dynamic> backupData,
    String? customDirPath,
  }) async {
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '')
        .replaceAll('-', '')
        .split('.')
        .first;
    return savePlainTextFile(
      filename: 'moshu_backup_$ts.json',
      content: const JsonEncoder.withIndent('  ').convert(backupData),
      customDirPath: customDirPath,
    );
  }

  /// Exports a Desktop/Web-compatible gzip-compressed Schema v4 full backup (`.json.gz`).
  Future<String> exportFullBackupGz({
    required Map<String, dynamic> backupData,
    String? customDirPath,
  }) async {
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '')
        .replaceAll('-', '')
        .split('.')
        .first;
    final gzBytes = GZipEncoder().encode(utf8.encode(jsonEncode(backupData)));
    return saveBinaryFile(
      filename: 'moshu_full_backup_$ts.json.gz',
      bytes: gzBytes,
      customDirPath: customDirPath,
    );
  }

  List<int> _buildEpubBytes(NovelProject project, List<Chapter> chapters) {
    final archive = Archive();

    void addText(String path, String content, {bool compress = true}) {
      final bytes = utf8.encode(content);
      final file = compress
          ? ArchiveFile(path, bytes.length, bytes)
          : ArchiveFile.noCompress(path, bytes.length, bytes);
      archive.addFile(file);
    }

    addText('mimetype', 'application/epub+zip', compress: false);
    addText(
      'META-INF/container.xml',
      '''<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''',
    );

    final manifestItems = StringBuffer();
    final spineItems = StringBuffer();
    final navPoints = StringBuffer();

    final list = chapters.isEmpty
        ? [
            Chapter(
              projectId: project.id ?? 0,
              chapterNum: 1,
              title: '简介',
              content: project.logline,
              updatedAt: project.updatedAt,
            )
          ]
        : chapters;

    for (int i = 0; i < list.length; i++) {
      final ch = list[i];
      final id = 'ch_${i + 1}';
      final href = '$id.xhtml';
      final paras = ch.content
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .map((l) => '<p>${_xmlEscape(l)}</p>')
          .join('\n');
      addText(
        'OEBPS/$href',
        '''<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>${_xmlEscape(ch.title)}</title></head>
<body><h1>${_xmlEscape(ch.title)}</h1>$paras</body>
</html>''',
      );
      manifestItems.writeln('<item id="$id" href="$href" media-type="application/xhtml+xml"/>');
      spineItems.writeln('<itemref idref="$id"/>');
      navPoints.writeln(
        '<navPoint id="nav_${i + 1}" playOrder="${i + 1}"><navLabel><text>${_xmlEscape(ch.title)}</text></navLabel><content src="$href"/></navPoint>',
      );
    }

    addText(
      'OEBPS/toc.ncx',
      '''<?xml version="1.0" encoding="UTF-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head><meta name="dtb:uid" content="moshu-${project.id ?? 0}"/></head>
  <docTitle><text>${_xmlEscape(project.title)}</text></docTitle>
  <navMap>$navPoints</navMap>
</ncx>''',
    );

    addText(
      'OEBPS/content.opf',
      '''<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="BookId">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>${_xmlEscape(project.title)}</dc:title>
    <dc:language>zh-CN</dc:language>
    <dc:identifier id="BookId">moshu-${project.id ?? 0}</dc:identifier>
  </metadata>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    $manifestItems
  </manifest>
  <spine toc="ncx">$spineItems</spine>
</package>''',
    );

    return ZipEncoder().encode(archive);
  }

  String _xmlEscape(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}
