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
    return PickedTextFile(name: f.name, content: decodeTextBytes(rawBytes));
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
    final root = await resolveExportRoot(customDirPath);
    final outFile = File(p.join(root.path, 'moshu_writer_config.json'));
    await outFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert({'app': 'moshu_writer_settings', 'settings': settingsMap}),
      flush: true,
    );
    return outFile.path;
  }

  Future<String> exportRagBookJsonFile({
    required Map<String, dynamic> data,
    required String title,
    String? customDirPath,
  }) async {
    final root = await resolveExportRoot(customDirPath);
    final outFile = File(p.join(root.path, '${_sanitize(title)}_rag_chunks.json'));
    await outFile.writeAsString(const JsonEncoder.withIndent('  ').convert(data), flush: true);
    return outFile.path;
  }

  static const _androidExportChannel = MethodChannel('com.moshu.writer/external_url');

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
    final root = await resolveExportRoot(customDirPath);
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '')
        .replaceAll('-', '')
        .split('.')
        .first;
    final outFile = File(p.join(root.path, 'moshu_backup_$ts.json'));
    await outFile.writeAsString(const JsonEncoder.withIndent('  ').convert(backupData), flush: true);
    return outFile.path;
  }

  /// Exports a Desktop/Web-compatible gzip-compressed Schema v3 full backup (`.json.gz`).
  Future<String> exportFullBackupGz({
    required Map<String, dynamic> backupData,
    String? customDirPath,
  }) async {
    final root = await resolveExportRoot(customDirPath);
    final ts = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '')
        .replaceAll('-', '')
        .split('.')
        .first;
    final outFile = File(p.join(root.path, 'moshu_full_backup_$ts.json.gz'));
    final gzBytes = GZipEncoder().encode(utf8.encode(jsonEncode(backupData)));
    await outFile.writeAsBytes(gzBytes, flush: true);
    return outFile.path;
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
