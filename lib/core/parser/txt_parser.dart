import 'dart:convert';
import 'dart:io';
import 'package:gbk_codec/gbk_codec.dart' show gbk_bytes;
import 'book_parser.dart';

class TxtParser implements BookParser {
  // 常见中文章节标题正则
  static final RegExp _chapterPattern = RegExp(
    r'^(\s*)(第[一二三四五六七八九十百千零\d]+[回篇章节卷]|楔子|序章|序言|前言|番外|附录|后记)(\s*[:：\.\s])?\s*(.*)$',
    multiLine: true,
  );

  static final RegExp _numericChapterPattern = RegExp(
    r'^(\s*)(第\d+章|第\d+回|第\d+篇|第\d+卷|Chapter\s+\d+)(\s*[:：\.\s])?\s*(.*)$',
    multiLine: true,
  );

  @override
  Future<ParsedBook> parse(String filePath, {String? displayName}) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('File not found: $filePath');
    }

    final String content = await _readFileWithEncodingFallback(file);

    final String title = displayName ?? _extractTitle(filePath);
    final chapters = _splitChapters(content);

    return ParsedBook(
      title: title,
      author: null, // TXT 通常没有作者元数据
      chapters: chapters,
    );
  }

  /// 读取文件内容，自动尝试 UTF-8 和 GBK 编码
  Future<String> _readFileWithEncodingFallback(File file) async {
    final bytes = await file.readAsBytes();

    // 1. 检查 UTF-8 BOM
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3));
    }

    // 2. 尝试 UTF-8 解码
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      // UTF-8 解码失败，继续尝试其他编码
    }

    // 3. 尝试 GBK 解码（中文 Windows 常见编码）
    // 使用 gbk_bytes 以正确处理双字节 GBK 序列。
    try {
      return gbk_bytes.decode(bytes);
    } catch (_) {
      // GBK 解码也失败
    }

    // 4. 最后 fallback：UTF-8 允许 malformed（可能产生乱码，但至少不会崩溃）
    return utf8.decode(bytes, allowMalformed: true);
  }

  String _extractTitle(String filePath) {
    final name = filePath.split(Platform.pathSeparator).last;
    return name.replaceAll(RegExp(r'\.(txt|TXT)$'), '');
  }

  List<ParsedChapter> _splitChapters(String content) {
    final lines = content.split('\n');
    final List<ParsedChapter> chapters = [];
    List<String> currentParagraphs = [];
    String currentTitle = '';
    int order = 0;

    String buffer = '';
    for (final rawLine in lines) {
      final line = rawLine.trimRight();
      if (line.isEmpty) {
        if (buffer.isNotEmpty) {
          currentParagraphs.add(buffer.trim());
          buffer = '';
        }
        continue;
      }

      // 检测是否是章节标题
      if (_isChapterTitle(line)) {
        // 保存当前章节
        if (currentTitle.isNotEmpty || currentParagraphs.isNotEmpty) {
          if (buffer.isNotEmpty) {
            currentParagraphs.add(buffer.trim());
            buffer = '';
          }
          chapters.add(ParsedChapter(
            title: currentTitle.isEmpty ? '正文' : currentTitle,
            order: order,
            paragraphs: List.from(currentParagraphs),
          ));
          order++;
        }
        currentTitle = line.trim();
        currentParagraphs = [];
        buffer = '';
        continue;
      }

      buffer += line;
    }

    // 处理最后一章
    if (buffer.isNotEmpty) {
      currentParagraphs.add(buffer.trim());
    }
    if (currentTitle.isNotEmpty || currentParagraphs.isNotEmpty) {
      chapters.add(ParsedChapter(
        title: currentTitle.isEmpty ? '正文' : currentTitle,
        order: order,
        paragraphs: List.from(currentParagraphs),
      ));
    }

    // 如果没有识别到任何章节，整本书作为一个默认章节
    if (chapters.isEmpty) {
      final paragraphs = content
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      chapters.add(ParsedChapter(
        title: '正文',
        order: 0,
        paragraphs: paragraphs,
      ));
    }

    return chapters;
  }

  bool _isChapterTitle(String line) {
    final trimmed = line.trim();
    if (_chapterPattern.hasMatch(trimmed)) return true;
    if (_numericChapterPattern.hasMatch(trimmed)) return true;
    return false;
  }
}
