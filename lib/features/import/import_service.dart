import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:uuid/uuid.dart';
import '../../core/constants/supported_formats.dart';
import '../../core/db/app_database.dart';
import '../../core/models/paragraph.dart';
import '../../core/parser/book_parser.dart';
import '../../core/parser/txt_parser.dart';
import '../../core/index/text_normalizer.dart';
import '../../core/index/index_builder.dart';
import '../../core/storage/storage_service.dart';

class ImportService {
  final AppDatabase _db = AppDatabase();
  final StorageService _storage = StorageService();
  final IndexBuilder _index = IndexBuilder();

  ImportService() {
    // StorageService 单例，内部 _ensureInit() 自动处理初始化
  }

  /// 将数据库异常转换为用户可读的简短提示，同时把详细错误输出到日志。
  String _formatDbError(Object error, {String fallback = '数据库写入失败'}) {
    final message = error.toString().toLowerCase();
    debugPrint('ImportService DB error detail: $error');
    if (message.contains('no column named') ||
        message.contains('sqlitedatabaseexception') ||
        message.contains('syntax error') ||
        message.contains('has no column named')) {
      return '数据库升级失败，请重启 App 后重试';
    }
    if (message.contains('disk full') || message.contains('database is full')) {
      return '存储空间不足，导入失败';
    }
    return fallback;
  }

  /// 导入一本书，返回导入结果。
  /// 导入流程分阶段：复制文件 → 解析 → 事务写入 DB → 建立索引。
  /// [onProgress] 每进入新阶段或索引进度变化时回调。
  Future<ImportBookResult> importBook({
    required String filePath,
    String? displayName,
    String? fileType,
    void Function(ImportProgress progress)? onProgress,
  }) async {
    void emit(String phase, {
      int totalParagraphs = 0,
      int indexedParagraphs = 0,
      String? errorMessage,
    }) {
      if (onProgress != null) {
        onProgress(ImportProgress(
          phase: phase,
          totalParagraphs: totalParagraphs,
          indexedParagraphs: indexedParagraphs,
          errorMessage: errorMessage,
        ));
      }
    }

    // 1. 校验文件类型
    final ext = fileType ?? extension(filePath).toLowerCase().replaceFirst('.', '');
    if (!SupportedBookFormats.isSupported(ext)) {
      emit(ImportPhase.failed, errorMessage:
          '不支持的文件类型: $ext。当前仅支持 ${SupportedBookFormats.displayLabel}');
      return ImportBookResult(
        status: ImportStatus.failed,
        errorMessage: '不支持的文件类型: $ext。当前仅支持 ${SupportedBookFormats.displayLabel}',
      );
    }

    final bookId = const Uuid().v4();

    emit(ImportPhase.copying);
    final String destPath;
    try {
      destPath = await _storage.storeSourceFile(filePath, bookId);
    } catch (e) {
      emit(ImportPhase.failed, errorMessage: '源文件复制失败: $e');
      return ImportBookResult(
        status: ImportStatus.failed,
        errorMessage: '源文件复制失败: $e',
      );
    }

    // 2. 解析文件
    final BookParser parser;
    if (ext == 'txt') {
      parser = TxtParser();
    } else {
      // 未来扩展: epub/pdf/docx 等
      await _storage.deleteBookFiles(bookId);
      emit(ImportPhase.failed, errorMessage: '解析器未实现: $ext');
      return ImportBookResult(
        status: ImportStatus.failed,
        errorMessage: '解析器未实现: $ext',
      );
    }

    emit(ImportPhase.parsing);
    late final ParsedBook parsed;
    try {
      parsed = await parser.parse(destPath, displayName: displayName);
    } catch (e) {
      await _storage.deleteBookFiles(bookId);
      emit(ImportPhase.failed, errorMessage: '解析失败: $e');
      return ImportBookResult(
        status: ImportStatus.failed,
        errorMessage: '解析失败: $e',
      );
    }

    // 解析完成后即可知道总段落数
    final totalParagraphs = parsed.chapters
        .fold<int>(0, (sum, c) => sum + c.paragraphs.length);

    // 3. 数据库事务写入正文
    final db = await _db.database;
    emit(ImportPhase.writing, totalParagraphs: totalParagraphs);
    try {
      await db.transaction((txn) async {
        // 写入 books
        await txn.insert('books', {
          'id': bookId,
          'title': parsed.title,
          'author': parsed.author,
          'file_type': ext,
          'source_path': destPath,
          'imported_at': DateTime.now().millisecondsSinceEpoch,
          'chapter_count': parsed.chapters.length,
          'paragraph_count': 0,
          'indexed_paragraph_count': 0,
          'storage_bytes': await _storage.fileSize(destPath),
          'import_status': 'indexing',
          'import_error': null,
          'normalizer_version': TextNormalizer.version,
        });

        // 写入 chapters 和 paragraphs
        for (final chapter in parsed.chapters) {
          final chapterId = const Uuid().v4();
          await txn.insert('chapters', {
            'id': chapterId,
            'book_id': bookId,
            'title': chapter.title,
            'order_index': chapter.order,
            'source_location': chapter.sourceLocation,
          });

          for (int i = 0; i < chapter.paragraphs.length; i++) {
            final paragraphId = const Uuid().v4();
            final text = chapter.paragraphs[i];
            final normalized = TextNormalizer.normalize(text);
            final paragraph = Paragraph(
              id: paragraphId,
              bookId: bookId,
              chapterId: chapterId,
              orderIndex: i,
              text: text,
              normalizedText: normalized,
            );
            await txn.insert('paragraphs', paragraph.toMap());
          }
        }

        // 更新段落计数
        await txn.update(
          'books',
          {'paragraph_count': totalParagraphs},
          where: 'id = ?',
          whereArgs: [bookId],
        );
      });
    } catch (e) {
      // 事务失败 → 回滚，books/chapters/paragraphs 均未写入
      await _storage.deleteBookFiles(bookId);
      final userMessage = _formatDbError(e, fallback: '数据库写入失败');
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          errorMessage: userMessage);
      return ImportBookResult(
        status: ImportStatus.failed,
        errorMessage: userMessage,
      );
    }

    // 4. 建立 FTS 索引（事务外，可断点续建）
    emit(ImportPhase.indexing, totalParagraphs: totalParagraphs);
    try {
      await _index.resumeBookIndex(
        bookId,
        onProgress: (indexed, total) {
          emit(ImportPhase.indexing,
              totalParagraphs: total,
              indexedParagraphs: indexed);
        },
      );
    } catch (e) {
      // 索引失败，正文已入库，标记状态允许后续续建
      await db.update(
        'books',
        {
          'import_status': 'failed',
          'import_error': '索引失败: $e',
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
      final rows = await db.query(
        'books',
        columns: ['indexed_paragraph_count'],
        where: 'id = ?',
        whereArgs: [bookId],
      );
      final indexedCount = rows.firstOrNull?['indexed_paragraph_count'] as int? ?? 0;
      final indexError = '索引失败: ${_formatDbError(e, fallback: '索引建立失败')}';
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          indexedParagraphs: indexedCount,
          errorMessage: indexError);
      return ImportBookResult(
        bookId: bookId,
        title: parsed.title,
        author: parsed.author,
        chapterCount: parsed.chapters.length,
        paragraphCount: totalParagraphs,
        indexedParagraphCount: indexedCount,
        storageBytes: await _storage.fileSize(destPath),
        status: ImportStatus.failed,
        errorMessage: indexError,
      );
    }

    // 5. 导入成功，读取最终状态
    final rows = await db.query(
      'books',
      columns: ['indexed_paragraph_count', 'import_status'],
      where: 'id = ?',
      whereArgs: [bookId],
    );
    final finalRow = rows.first;
    final indexedCount = finalRow['indexed_paragraph_count'] as int? ?? 0;
    final finalStatus = finalRow['import_status'] as String? ?? 'indexing';

    final success = finalStatus == 'ready';
    emit(
      success ? ImportPhase.completed : ImportPhase.failed,
      totalParagraphs: totalParagraphs,
      indexedParagraphs: indexedCount,
      errorMessage: success ? null : '索引未完整完成',
    );

    return ImportBookResult(
      bookId: bookId,
      title: parsed.title,
      author: parsed.author,
      chapterCount: parsed.chapters.length,
      paragraphCount: totalParagraphs,
      indexedParagraphCount: indexedCount,
      storageBytes: await _storage.fileSize(destPath),
      status: success ? ImportStatus.success : ImportStatus.failed,
      errorMessage: success ? null : '索引未完整完成',
    );
  }
}

/// 导入阶段常量
class ImportPhase {
  static const String copying = 'copying';
  static const String parsing = 'parsing';
  static const String writing = 'writing';
  static const String indexing = 'indexing';
  static const String completed = 'completed';
  static const String failed = 'failed';
}

/// 导入进度数据
class ImportProgress {
  final String phase;
  final int totalParagraphs;
  final int indexedParagraphs;
  final String? errorMessage;

  const ImportProgress({
    required this.phase,
    this.totalParagraphs = 0,
    this.indexedParagraphs = 0,
    this.errorMessage,
  });

  bool get isCompleted => phase == ImportPhase.completed;
  bool get isFailed => phase == ImportPhase.failed;
  bool get isIndeterminate =>
      phase == ImportPhase.copying ||
      phase == ImportPhase.parsing ||
      phase == ImportPhase.writing;

  /// 0.0 ~ 1.0，未知阶段返回 null
  double? get fraction {
    if (totalParagraphs <= 0) return null;
    if (phase == ImportPhase.indexing ||
        phase == ImportPhase.completed ||
        phase == ImportPhase.failed) {
      final value = indexedParagraphs / totalParagraphs;
      return value.clamp(0.0, 1.0);
    }
    return null;
  }

  String get phaseLabel {
    switch (phase) {
      case ImportPhase.copying:
        return '复制文件中';
      case ImportPhase.parsing:
        return '解析文本中';
      case ImportPhase.writing:
        return '写入正文中';
      case ImportPhase.indexing:
        return '建立索引中';
      case ImportPhase.completed:
        return '导入完成';
      case ImportPhase.failed:
        return '导入失败';
      default:
        return '导入中';
    }
  }

  String get progressLabel {
    if (isFailed) {
      return errorMessage ?? '导入失败';
    }
    if (fraction != null) {
      final percent = (fraction! * 100).toStringAsFixed(1);
      return '$phaseLabel：$indexedParagraphs / $totalParagraphs（$percent%）';
    }
    return phaseLabel;
  }
}

/// 导入状态枚举
class ImportStatus {
  static const String success = 'success';
  static const String failed = 'failed';
  static const String indexing = 'indexing';
}

class ImportBookResult {
  final String? bookId;
  final String? title;
  final String? author;
  final int chapterCount;
  final int paragraphCount;
  final int indexedParagraphCount;
  final int storageBytes;
  final String status;
  final String? errorMessage;

  ImportBookResult({
    this.bookId,
    this.title,
    this.author,
    this.chapterCount = 0,
    this.paragraphCount = 0,
    this.indexedParagraphCount = 0,
    this.storageBytes = 0,
    required this.status,
    this.errorMessage,
  });
}
