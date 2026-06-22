import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:gbk_codec/gbk_codec.dart' show gbk_bytes;
import '../../core/exceptions/import_canceled_exception.dart';
import 'book_parser.dart';
import 'parse_progress.dart';

/// TXT 文件解析器。
///
/// 性能设计要点：
/// 1. 章节识别只做轻量判断，且仅对短行做正则匹配，避免超长正文行触发回溯。
/// 2. 段落切分使用 [List<String>] 缓冲，避免循环中 `+=` 拼接导致 O(n²)。
/// 3. 解析阶段不做 [TextNormalizer.normalize]，归一化延迟到写入数据库阶段进行，
///    避免解析 isolate 过重。
/// 4. 通过 [onProgress] 实时回传子阶段进度。
class TxtParser implements BookParser {
  /// 解析器版本号，用于重新解析时判断是否需要重建。
  static const String version = '1.0.0';

  // 仅对长度不超过此值的行尝试章节匹配，避免超长正文行触发复杂正则。
  static const int _maxChapterLineLength = 80;

  // 单个段落最大字符数，超过则强制切分，避免后续索引/搜索出现超大段落。
  static const int _maxParagraphLength = 2000;

  // 章节标题正则：简单、可控、无回溯风险。
  // 支持：第 123 回 / 第 一二三 回 / 第 123 章 起程 / 第一卷 起程 等。
  // 使用固定分组 (\s+.*)? 匹配可选标题后缀，避免 .* 在整行上回溯。
  static final RegExp _chapterPattern = RegExp(
    r'^第[0-9一二三四五六七八九十百千万零〇两]+[回篇章节卷](\s+.*)?$',
    multiLine: false,
  );
  static final RegExp _volumePattern = RegExp(
    r'^卷[0-9一二三四五六七八九十百千万零〇两]+(\s+.*)?$',
    multiLine: false,
  );
  static final RegExp _specialTitlePattern = RegExp(
    r'^(楔子|序章|序言|前言|引子|尾声|后记|附录|番外)(\s+.*)?$',
    multiLine: false,
  );

  @override
  Future<ParsedBook> parse(String filePath, {String? displayName}) async {
    return parseWithProgress(filePath, displayName: displayName);
  }

  /// 带进度回调的 TXT 解析。
  Future<ParsedBook> parseWithProgress(
    String filePath, {
    String? displayName,
    void Function(ParseProgress progress)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    void emit(ParseProgress progress) {
      onProgress?.call(progress);
    }

    void checkCancel() {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
    }

    final fileName = filePath.split(Platform.pathSeparator).last;
    final totalStopwatch = Stopwatch()..start();

    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('File not found: $filePath');
    }

    debugPrint('TxtParser parse start: file=$fileName');

    // 1. 读取文件
    emit(const ParseProgress(
      subPhase: ParseSubPhase.readingFile,
      message: '正在读取文件…',
    ));
    final readStopwatch = Stopwatch()..start();
    final fileSize = await file.length();
    final bytes = await file.readAsBytes();
    readStopwatch.stop();
    debugPrint('TxtParser read bytes took ${readStopwatch.elapsedMilliseconds}ms, '
        'size=${_formatBytes(fileSize)}');
    emit(ParseProgress(
      subPhase: ParseSubPhase.readingFile,
      message: '已读取 ${_formatBytes(fileSize)}',
      totalBytes: fileSize,
      processedBytes: fileSize,
    ));
    checkCancel();

    // 2. 识别编码
    emit(const ParseProgress(
      subPhase: ParseSubPhase.detectingEncoding,
      message: '正在识别文本编码…',
    ));
    final detectStopwatch = Stopwatch()..start();
    final encoding = _detectEncoding(bytes);
    detectStopwatch.stop();
    debugPrint('TxtParser detect encoding=$encoding '
        'took ${detectStopwatch.elapsedMilliseconds}ms, BOM=${_hasBom(bytes)}');
    emit(ParseProgress(
      subPhase: ParseSubPhase.detectingEncoding,
      message: '编码识别完成：$encoding',
      totalBytes: fileSize,
      processedBytes: fileSize,
    ));
    checkCancel();

    // 3. 解码文本
    emit(const ParseProgress(
      subPhase: ParseSubPhase.decoding,
      message: '正在解码文本…',
    ));
    final decodeStopwatch = Stopwatch()..start();
    final content = _decodeContent(bytes, encoding);
    decodeStopwatch.stop();
    debugPrint('TxtParser decode took ${decodeStopwatch.elapsedMilliseconds}ms, '
        'chars=${content.length}');
    emit(ParseProgress(
      subPhase: ParseSubPhase.decoding,
      message: '已读取 ${_formatBytes(_approximateByteLength(content))} 文本',
      totalBytes: fileSize,
      processedBytes: fileSize,
    ));
    checkCancel();

    // 4. 拆分行并扫描章节 / 切分段落
    final splitLinesStopwatch = Stopwatch()..start();
    final lines = content.split('\n');
    final totalLines = lines.length;
    splitLinesStopwatch.stop();
    debugPrint('TxtParser split lines took ${splitLinesStopwatch.elapsedMilliseconds}ms, '
        'lines=$totalLines');

    emit(ParseProgress(
      subPhase: ParseSubPhase.scanningLines,
      message: '开始扫描文本… $totalLines 行',
      totalUnits: totalLines,
      processedUnits: 0,
      unitLabel: '行',
    ));

    final chapterDetectStopwatch = Stopwatch()..start();
    final List<_TempChapter> tempChapters = [];
    final List<String> currentParagraphs = [];
    String currentTitle = '';
    int order = 0;
    final List<String> pendingLines = [];
    int pendingLength = 0;
    int processedLines = 0;
    bool foundChapterTitle = false;

    // 进度上报间隔：至少 1000 行，或约 5% 行数，取较小值，且不超过总行数。
    final reportInterval = _progressInterval(totalLines);

    void flushPendingParagraph() {
      if (pendingLines.isEmpty) return;
      final text = pendingLines.join();
      currentParagraphs.add(text);
      pendingLines.clear();
      pendingLength = 0;
    }

    void forceFlushIfTooLong(String line) {
      // 若当前缓冲已很长，先 flush，避免单个段落无限膨胀。
      if (pendingLength > 0 && pendingLength + line.length > _maxParagraphLength) {
        flushPendingParagraph();
      }
    }

    void addLine(String line) {
      // 如果单行本身就超长，直接切分后作为独立段落
      if (line.length > _maxParagraphLength) {
        flushPendingParagraph();
        final splits = _splitLongText(line);
        for (final part in splits) {
          currentParagraphs.add(part);
        }
        return;
      }
      forceFlushIfTooLong(line);
      pendingLines.add(line);
      pendingLength += line.length;
    }

    void saveCurrentChapter() {
      if (currentTitle.isEmpty && currentParagraphs.isEmpty) return;
      tempChapters.add(_TempChapter(
        title: currentTitle.isEmpty ? '正文' : currentTitle,
        order: order,
        paragraphs: List<String>.of(currentParagraphs),
      ));
      order++;
      currentTitle = '';
      currentParagraphs.clear();
    }

    for (final rawLine in lines) {
      processedLines++;
      final line = rawLine.trim();
      if (line.isEmpty) {
        flushPendingParagraph();
        continue;
      }

      // 章节识别：仅对短行做轻量判断。
      if (line.length <= _maxChapterLineLength && _isChapterTitle(line)) {
        foundChapterTitle = true;
        flushPendingParagraph();
        saveCurrentChapter();
        currentTitle = line;
        continue;
      }

      addLine(line);

      if (processedLines % reportInterval == 0 || processedLines == totalLines) {
        emit(ParseProgress(
          subPhase: ParseSubPhase.detectingChapters,
          message: '正在识别章节… $processedLines / $totalLines 行',
          totalUnits: totalLines,
          processedUnits: processedLines,
          unitLabel: '行',
        ));
        checkCancel();
      }
    }

    // 收尾：若识别到章节标题则保存最后一章，否则走兜底逻辑。
    if (foundChapterTitle) {
      flushPendingParagraph();
      saveCurrentChapter();
    }
    chapterDetectStopwatch.stop();

    // 5. 段落切分 / 默认章节兜底
    final splitStopwatch = Stopwatch()..start();
    if (!foundChapterTitle) {
      // 没有识别到任何章节标题，整本书作为一个默认章节。
      // 每行非空文本作为一个段落，超长行按中文标点或固定长度切分。
      emit(ParseProgress(
        subPhase: ParseSubPhase.splittingParagraphs,
        message: '正在切分段落…',
        totalUnits: totalLines,
        processedUnits: 0,
        unitLabel: '行',
      ));
      final defaultParagraphs = <String>[];
      int fallbackProcessed = 0;
      for (final rawLine in lines) {
        fallbackProcessed++;
        final text = rawLine.trim();
        if (text.isEmpty) continue;
        // 超长行切分，避免单段过大阻塞后续索引
        if (text.length > _maxParagraphLength) {
          defaultParagraphs.addAll(_splitLongText(text));
        } else {
          defaultParagraphs.add(text);
        }
        if (fallbackProcessed % reportInterval == 0 || fallbackProcessed == totalLines) {
          emit(ParseProgress(
            subPhase: ParseSubPhase.splittingParagraphs,
            message: '正在切分段落… $fallbackProcessed / $totalLines 行',
            totalUnits: totalLines,
            processedUnits: fallbackProcessed,
            unitLabel: '行',
          ));
          checkCancel();
        }
      }
      tempChapters.add(_TempChapter(
        title: '正文',
        order: 0,
        paragraphs: defaultParagraphs,
      ));
    } else {
      emit(ParseProgress(
        subPhase: ParseSubPhase.splittingParagraphs,
        message: '正在切分段落… ${tempChapters.length} 章节',
        totalUnits: tempChapters.length,
        processedUnits: tempChapters.length,
        unitLabel: '章节',
      ));
    }
    splitStopwatch.stop();

    final chapters = tempChapters
        .map((c) => ParsedChapter(
              title: c.title,
              order: c.order,
              paragraphs: c.paragraphs,
            ))
        .toList();

    final paragraphCount = chapters.fold<int>(0, (sum, c) => sum + c.paragraphs.length);
    debugPrint('TxtParser detect chapters took '
        '${chapterDetectStopwatch.elapsedMilliseconds}ms, chapters=${chapters.length}');
    debugPrint('TxtParser split paragraphs took ${splitStopwatch.elapsedMilliseconds}ms, '
        'paragraphs=$paragraphCount');

    emit(const ParseProgress(
      subPhase: ParseSubPhase.completed,
      message: '解析完成',
    ));

    totalStopwatch.stop();
    debugPrint('TxtParser parse done took ${totalStopwatch.elapsedMilliseconds}ms, '
        'file=$fileName, size=${_formatBytes(fileSize)}, lines=$totalLines, '
        'chapters=${chapters.length}, paragraphs=$paragraphCount');

    return ParsedBook(
      title: displayName ?? _extractTitle(filePath),
      author: null,
      chapters: chapters,
    );
  }

  /// 识别文件编码，返回人类可读的编码名称。
  String _detectEncoding(List<int> bytes) {
    if (_hasBom(bytes)) {
      return 'utf-8-bom';
    }
    try {
      utf8.decode(bytes, allowMalformed: false);
      return 'utf-8';
    } catch (_) {
      try {
        gbk_bytes.decode(bytes);
        return 'gbk';
      } catch (_) {
        return 'utf-8-fallback';
      }
    }
  }

  bool _hasBom(List<int> bytes) {
    return bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF;
  }

  /// 根据编码名称解码字节。
  String _decodeContent(List<int> bytes, String encoding) {
    if (encoding == 'utf-8-bom') {
      return utf8.decode(bytes.sublist(3));
    }
    if (encoding == 'gbk') {
      return gbk_bytes.decode(bytes);
    }
    if (encoding == 'utf-8-fallback') {
      return utf8.decode(bytes, allowMalformed: true);
    }
    return utf8.decode(bytes, allowMalformed: false);
  }

  String _extractTitle(String filePath) {
    final name = filePath.split(Platform.pathSeparator).last;
    return name.replaceAll(RegExp(r'\.(txt|TXT)$'), '');
  }

  bool _isChapterTitle(String line) {
    if (line.length > _maxChapterLineLength) return false;
    if (_chapterPattern.hasMatch(line)) return true;
    if (_volumePattern.hasMatch(line)) return true;
    if (_specialTitlePattern.hasMatch(line)) return true;
    return false;
  }

  static int _progressInterval(int total) {
    if (total <= 0) return 1;
    final fivePercent = total ~/ 20;
    if (fivePercent > 0 && fivePercent < 1000) return fivePercent;
    if (fivePercent >= 1000) return 1000;
    return total;
  }

  static int _approximateByteLength(String text) {
    var bytes = 0;
    for (final rune in text.runes) {
      bytes += rune <= 0x7F ? 1 : (rune <= 0x7FF ? 2 : 3);
    }
    return bytes;
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  /// 将超长文本按中文标点或固定长度切分，确保每段不超过 [_maxParagraphLength]。
  static List<String> _splitLongText(String text) {
    final result = <String>[];
    final buffer = StringBuffer();
    // 中文切分标点：句号、逗号、分号、冒号、问号、叹号
    const splitPunctuation = '。，；：？！';

    for (final rune in text.runes) {
      final char = String.fromCharCode(rune);
      buffer.write(char);
      if (splitPunctuation.contains(char) && buffer.length >= _maxParagraphLength ~/ 4) {
        result.add(buffer.toString().trim());
        buffer.clear();
      } else if (buffer.length >= _maxParagraphLength) {
        // 没找到标点但已超长，强制截断
        result.add(buffer.toString().trim());
        buffer.clear();
      }
    }
    if (buffer.isNotEmpty) {
      result.add(buffer.toString().trim());
    }
    // 兜底：如果某个片段仍然超长（极少见），直接截断
    final finalResult = <String>[];
    for (final part in result) {
      if (part.length > _maxParagraphLength) {
        for (int i = 0; i < part.length; i += _maxParagraphLength) {
          final end = (i + _maxParagraphLength).clamp(0, part.length);
          final slice = part.substring(i, end).trim();
          if (slice.isNotEmpty) finalResult.add(slice);
        }
      } else {
        finalResult.add(part);
      }
    }
    return finalResult.isEmpty ? [text.substring(0, _maxParagraphLength).trim()] : finalResult;
  }
}

class _TempChapter {
  final String title;
  final int order;
  final List<String> paragraphs;

  _TempChapter({
    required this.title,
    required this.order,
    required this.paragraphs,
  });
}
