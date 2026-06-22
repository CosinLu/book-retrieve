import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';
import '../../core/constants/supported_formats.dart';
import '../../core/db/app_database.dart';
import '../../core/exceptions/import_canceled_exception.dart';
import '../../core/index/text_normalizer.dart';
import '../../core/index/index_builder.dart';
import '../../core/parser/book_parser.dart';
import '../../core/parser/parse_progress.dart';
import '../../core/parser/txt_parser.dart';
import '../../core/storage/storage_service.dart';

class ImportService {
  final AppDatabase _db = AppDatabase();
  final StorageService _storage = StorageService();
  final IndexBuilder _index = IndexBuilder();

  ImportService() {
    // StorageService 单例，内部 _ensureInit() 自动处理初始化
  }

  /// 解析阶段超时。TXT 文件解析应在 isolate 中完成，超大文件或异常编码可能卡住，
  /// 因此设置硬上限，避免队列被一本书永久阻塞。
  static const Duration defaultParseTimeout = Duration(seconds: 120);

  /// 测试专用：覆盖解析超时。不要在生产代码中调用。
  @visibleForTesting
  Duration parseTimeoutForTests = defaultParseTimeout;

  /// 默认写入/索引批次大小。单批过大容易阻塞事务，过小则增加事务开销。
  static const int defaultBatchSize = 200;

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
  ///
  /// 流程分阶段：复制文件 → 解析（isolate） → 分批写入正文 → 断点续建索引。
  /// [onProgress] 每进入新阶段或进度变化时回调。
  Future<ImportBookResult> importBook({
    required String filePath,
    String? displayName,
    String? fileType,
    String? bookId,
    String? fileHash,
    void Function(ImportProgress progress)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final stopwatch = Stopwatch()..start();
    void emit(String phase, {
      int totalParagraphs = 0,
      int indexedParagraphs = 0,
      String? errorMessage,
      String? subPhase,
      String? message,
      int totalBytes = 0,
      int processedBytes = 0,
      int totalUnits = 0,
      int processedUnits = 0,
      String unitLabel = '',
    }) {
      if (onProgress != null) {
        onProgress(ImportProgress(
          phase: phase,
          totalParagraphs: totalParagraphs,
          indexedParagraphs: indexedParagraphs,
          errorMessage: errorMessage,
          subPhase: subPhase,
          message: message,
          totalBytes: totalBytes,
          processedBytes: processedBytes,
          totalUnits: totalUnits,
          processedUnits: processedUnits,
          unitLabel: unitLabel,
        ));
      }
    }

    void checkCancel() {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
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

    final effectiveBookId = bookId ?? const Uuid().v4();

    // 2. 复制源文件
    emit(ImportPhase.copying);
    final String destPath;
    try {
      destPath = await _storage.storeSourceFile(filePath, effectiveBookId);
      checkCancel();
    } catch (e) {
      emit(ImportPhase.failed, errorMessage: '源文件复制失败: $e');
      return ImportBookResult(
        bookId: effectiveBookId,
        status: ImportStatus.failed,
        errorMessage: '源文件复制失败: $e',
      );
    }

    // 3. 写入初始书籍记录，状态为 parsing
    final db = await _db.database;
    final initialTitle = displayName ?? _extractTitle(filePath);
    final now = DateTime.now();
    final sourceFile = File(filePath);
    int sourceFileSize = 0;
    int sourceFileMtime = 0;
    String? sourceFileHash;
    try {
      sourceFileSize = await sourceFile.length();
      sourceFileMtime = (await sourceFile.lastModified()).millisecondsSinceEpoch;
    } catch (e) {
      debugPrint('ImportService: failed to get source file metadata: $e');
    }
    try {
      await db.insert('books', {
        'id': effectiveBookId,
        'title': initialTitle,
        'author': null,
        'file_type': ext,
        'source_path': destPath,
        'source_file_name': initialTitle,
        'source_file_size': sourceFileSize,
        'source_file_mtime': sourceFileMtime,
        'source_file_hash': fileHash ?? sourceFileHash,
        'parser_version': TxtParser.version,
        'imported_at': now.millisecondsSinceEpoch,
        'updated_at': now.millisecondsSinceEpoch,
        'chapter_count': 0,
        'paragraph_count': 0,
        'indexed_paragraph_count': 0,
        'storage_bytes': await _storage.fileSize(destPath),
        'import_status': ImportPhase.parsing,
        'import_error': null,
        'normalizer_version': TextNormalizer.version,
      });
      checkCancel();
    } catch (e) {
      await _storage.deleteBookFiles(effectiveBookId);
      final userMessage = _formatDbError(e, fallback: '数据库写入失败');
      emit(ImportPhase.failed, errorMessage: userMessage);
      return ImportBookResult(
        bookId: effectiveBookId,
        status: ImportStatus.failed,
        errorMessage: userMessage,
      );
    }

    // 4. 在 isolate 中解析文件，避免阻塞 UI 主线程
    emit(ImportPhase.parsing);
    ParsedBook? parsed;
    try {
      final sw = Stopwatch()..start();
      parsed = await _parseWithIsolate(
        filePath: destPath,
        displayName: initialTitle,
        onProgress: (progress) => emit(
          ImportPhase.parsing,
          subPhase: progress.subPhase,
          message: progress.message,
          totalBytes: progress.totalBytes,
          processedBytes: progress.processedBytes,
          totalUnits: progress.totalUnits,
          processedUnits: progress.processedUnits,
          unitLabel: progress.unitLabel,
        ),
        shouldCancel: shouldCancel,
        timeout: parseTimeoutForTests,
      );
      debugPrint('ImportService parse took ${sw.elapsedMilliseconds}ms '
          '(${parsed.chapters.length} chapters, '
          '${parsed.chapters.fold<int>(0, (s, c) => s + c.paragraphs.length)} paragraphs)');
      checkCancel();
    } on TimeoutException {
      const userMessage = '解析超时，请检查文件编码或文件内容';
      await _markFailed(effectiveBookId, userMessage);
      emit(ImportPhase.failed, errorMessage: userMessage);
      return ImportBookResult(
        bookId: effectiveBookId,
        title: initialTitle,
        status: ImportStatus.failed,
        errorMessage: userMessage,
      );
    } on ImportCanceledException {
      rethrow;
    } catch (e, stack) {
      await _markFailed(effectiveBookId, '解析失败: $e');
      emit(ImportPhase.failed, errorMessage: '解析失败: $e');
      debugPrint('ImportService parse error: $e\n$stack');
      return ImportBookResult(
        bookId: effectiveBookId,
        title: initialTitle,
        status: ImportStatus.failed,
        errorMessage: '解析失败: $e',
      );
    }

    final totalParagraphs = parsed.chapters
        .fold<int>(0, (sum, c) => sum + c.paragraphs.length);
    final parsedTitle = parsed.title;
    final parsedAuthor = parsed.author;
    final parsedChapterCount = parsed.chapters.length;

    // 5. 更新书籍信息，进入 writing 阶段
    try {
      await db.update(
        'books',
        {
          'title': parsedTitle,
          'author': parsedAuthor,
          'chapter_count': parsedChapterCount,
          'paragraph_count': totalParagraphs,
          'import_status': ImportPhase.writing,
          'import_error': null,
        },
        where: 'id = ?',
        whereArgs: [effectiveBookId],
      );
    } catch (e) {
      await _markFailed(effectiveBookId, '更新书籍信息失败: $e');
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          errorMessage: '更新书籍信息失败: $e');
      return ImportBookResult(
        bookId: effectiveBookId,
        title: parsedTitle,
        author: parsedAuthor,
        chapterCount: parsedChapterCount,
        paragraphCount: totalParagraphs,
        status: ImportStatus.failed,
        errorMessage: '更新书籍信息失败: $e',
      );
    }

    // 6. 分批写入正文
    checkCancel();
    emit(ImportPhase.writing,
        totalParagraphs: totalParagraphs, indexedParagraphs: 0);
    try {
      final sw = Stopwatch()..start();
      await _writeBookContent(
        bookId: effectiveBookId,
        parsed: parsed,
        emit: emit,
        shouldCancel: shouldCancel,
      );
      debugPrint('ImportService writing took ${sw.elapsedMilliseconds}ms');
      checkCancel();
    } on ImportCanceledException {
      rethrow;
    } catch (e) {
      await _markFailed(effectiveBookId, '写入正文失败: $e');
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          errorMessage: '写入正文失败: $e');
      return ImportBookResult(
        bookId: effectiveBookId,
        title: parsedTitle,
        author: parsedAuthor,
        chapterCount: parsedChapterCount,
        paragraphCount: totalParagraphs,
        status: ImportStatus.failed,
        errorMessage: '写入正文失败: $e',
      );
    } finally {
      // 写入完成后尽快释放解析得到的大对象，避免下一本解析时内存叠加。
      parsed = null;
    }

    // 7. 建立索引（断点续建）
    checkCancel();
    final indexResult = await _indexBook(
      bookId: effectiveBookId,
      totalParagraphs: totalParagraphs,
      emit: emit,
      shouldCancel: shouldCancel,
    );

    debugPrint('ImportService total import took ${stopwatch.elapsedMilliseconds}ms');
    return indexResult.copyWith(
      title: parsedTitle,
      author: parsedAuthor,
      chapterCount: parsedChapterCount,
      paragraphCount: totalParagraphs,
    );
  }

  /// 重新解析一本已导入成功的书籍。
  ///
  /// 采用替换式重建：先清理旧数据，再在原 bookId 上重新解析。
  /// 失败后该书状态为 failed，需用户重新导入。
  Future<ImportBookResult> reparseBook({
    required String bookId,
    required String filePath,
    void Function(ImportProgress progress)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final stopwatch = Stopwatch()..start();
    void emit(String phase, {
      int totalParagraphs = 0,
      int indexedParagraphs = 0,
      String? errorMessage,
      String? subPhase,
      String? message,
      int totalBytes = 0,
      int processedBytes = 0,
      int totalUnits = 0,
      int processedUnits = 0,
      String unitLabel = '',
    }) {
      if (onProgress != null) {
        onProgress(ImportProgress(
          phase: phase,
          totalParagraphs: totalParagraphs,
          indexedParagraphs: indexedParagraphs,
          errorMessage: errorMessage,
          subPhase: subPhase,
          message: message,
          totalBytes: totalBytes,
          processedBytes: processedBytes,
          totalUnits: totalUnits,
          processedUnits: processedUnits,
          unitLabel: unitLabel,
        ));
      }
    }

    void checkCancel() {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
    }

    emit(ImportPhase.parsing);

    final db = await _db.database;

    // 1. 清理旧数据
    try {
      await db.transaction((txn) async {
        await txn.delete('paragraph_fts', where: 'book_id = ?', whereArgs: [bookId]);
        await txn.delete('index_progress', where: 'book_id = ?', whereArgs: [bookId]);
        await txn.delete('paragraphs', where: 'book_id = ?', whereArgs: [bookId]);
        await txn.delete('chapters', where: 'book_id = ?', whereArgs: [bookId]);
      });
    } catch (e) {
      emit(ImportPhase.failed, errorMessage: '清理旧数据失败: $e');
      return ImportBookResult(
        bookId: bookId,
        status: ImportStatus.failed,
        errorMessage: '清理旧数据失败: $e',
      );
    }

    // 2. 更新书籍状态为 parsing
    final now = DateTime.now();
    try {
      await db.update(
        'books',
        {
          'import_status': ImportPhase.parsing,
          'import_error': null,
          'chapter_count': 0,
          'paragraph_count': 0,
          'indexed_paragraph_count': 0,
          'updated_at': now.millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
    } catch (e) {
      emit(ImportPhase.failed, errorMessage: '更新书籍状态失败: $e');
      return ImportBookResult(
        bookId: bookId,
        status: ImportStatus.failed,
        errorMessage: '更新书籍状态失败: $e',
      );
    }

    // 3. 在 isolate 中解析文件
    checkCancel();
    ParsedBook? parsed;
    try {
      final sw = Stopwatch()..start();
      parsed = await _parseWithIsolate(
        filePath: filePath,
        displayName: null,
        onProgress: (progress) => emit(
          ImportPhase.parsing,
          subPhase: progress.subPhase,
          message: progress.message,
          totalBytes: progress.totalBytes,
          processedBytes: progress.processedBytes,
          totalUnits: progress.totalUnits,
          processedUnits: progress.processedUnits,
          unitLabel: progress.unitLabel,
        ),
        shouldCancel: shouldCancel,
        timeout: parseTimeoutForTests,
      );
      debugPrint('ImportService reparse parse took ${sw.elapsedMilliseconds}ms '
          '(${parsed.chapters.length} chapters, '
          '${parsed.chapters.fold<int>(0, (s, c) => s + c.paragraphs.length)} paragraphs)');
      checkCancel();
    } on TimeoutException {
      const userMessage = '解析超时，请检查文件编码或文件内容';
      await _markFailed(bookId, userMessage);
      emit(ImportPhase.failed, errorMessage: userMessage);
      return ImportBookResult(
        bookId: bookId,
        status: ImportStatus.failed,
        errorMessage: userMessage,
      );
    } on ImportCanceledException {
      rethrow;
    } catch (e, stack) {
      await _markFailed(bookId, '解析失败: $e');
      emit(ImportPhase.failed, errorMessage: '解析失败: $e');
      debugPrint('ImportService reparse error: $e\n$stack');
      return ImportBookResult(
        bookId: bookId,
        status: ImportStatus.failed,
        errorMessage: '解析失败: $e',
      );
    }

    final totalParagraphs = parsed.chapters
        .fold<int>(0, (sum, c) => sum + c.paragraphs.length);
    final parsedTitle = parsed.title;
    final parsedAuthor = parsed.author;
    final parsedChapterCount = parsed.chapters.length;

    // 4. 更新书籍信息
    try {
      await db.update(
        'books',
        {
          'title': parsedTitle,
          'author': parsedAuthor,
          'chapter_count': parsedChapterCount,
          'paragraph_count': totalParagraphs,
          'import_status': ImportPhase.writing,
          'import_error': null,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
    } catch (e) {
      await _markFailed(bookId, '更新书籍信息失败: $e');
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          errorMessage: '更新书籍信息失败: $e');
      return ImportBookResult(
        bookId: bookId,
        title: parsedTitle,
        author: parsedAuthor,
        chapterCount: parsedChapterCount,
        paragraphCount: totalParagraphs,
        status: ImportStatus.failed,
        errorMessage: '更新书籍信息失败: $e',
      );
    }

    // 5. 分批写入正文
    checkCancel();
    emit(ImportPhase.writing,
        totalParagraphs: totalParagraphs, indexedParagraphs: 0);
    try {
      final sw = Stopwatch()..start();
      await _writeBookContent(
        bookId: bookId,
        parsed: parsed,
        emit: emit,
        shouldCancel: shouldCancel,
      );
      debugPrint('ImportService reparse writing took ${sw.elapsedMilliseconds}ms');
      checkCancel();
    } on ImportCanceledException {
      rethrow;
    } catch (e) {
      await _markFailed(bookId, '写入正文失败: $e');
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          errorMessage: '写入正文失败: $e');
      return ImportBookResult(
        bookId: bookId,
        title: parsedTitle,
        author: parsedAuthor,
        chapterCount: parsedChapterCount,
        paragraphCount: totalParagraphs,
        status: ImportStatus.failed,
        errorMessage: '写入正文失败: $e',
      );
    } finally {
      parsed = null;
    }

    // 6. 建立索引
    checkCancel();
    final indexResult = await _indexBook(
      bookId: bookId,
      totalParagraphs: totalParagraphs,
      emit: emit,
      shouldCancel: shouldCancel,
    );

    debugPrint('ImportService reparse total took ${stopwatch.elapsedMilliseconds}ms');
    return indexResult.copyWith(
      title: parsedTitle,
      author: parsedAuthor,
      chapterCount: parsedChapterCount,
      paragraphCount: totalParagraphs,
    );
  }

  /// 恢复未完成的导入。
  ///
  /// 支持从 parsing / writing / indexing / failed 状态恢复：
  /// - 重新解析源文件（isolate），利用确定性 ID 避免重复段落。
  /// - 已写入的段落会跳过，已建立的索引会跳过。
  /// - 源文件丢失时直接标记为 failed。
  Future<ImportBookResult> resumeImport(
    String bookId, {
    void Function(ImportProgress progress)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    void emit(String phase, {
      int totalParagraphs = 0,
      int indexedParagraphs = 0,
      String? errorMessage,
      String? subPhase,
      String? message,
      int totalBytes = 0,
      int processedBytes = 0,
      int totalUnits = 0,
      int processedUnits = 0,
      String unitLabel = '',
    }) {
      if (onProgress != null) {
        onProgress(ImportProgress(
          phase: phase,
          totalParagraphs: totalParagraphs,
          indexedParagraphs: indexedParagraphs,
          errorMessage: errorMessage,
          subPhase: subPhase,
          message: message,
          totalBytes: totalBytes,
          processedBytes: processedBytes,
          totalUnits: totalUnits,
          processedUnits: processedUnits,
          unitLabel: unitLabel,
        ));
      }
    }

    void checkCancel() {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
    }

    final db = await _db.database;
    final rows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: [bookId],
    );
    if (rows.isEmpty) {
      return ImportBookResult(
        status: ImportStatus.failed,
        errorMessage: '书籍记录不存在',
      );
    }
    final book = rows.first;
    final title = book['title'] as String? ?? '';
    final sourcePath = book['source_path'] as String?;
    final status = book['import_status'] as String?;

    if (sourcePath == null || !File(sourcePath).existsSync()) {
      await _markFailed(bookId, '源文件丢失');
      emit(ImportPhase.failed, errorMessage: '源文件丢失');
      return ImportBookResult(
        bookId: bookId,
        title: title,
        status: ImportStatus.failed,
        errorMessage: '源文件丢失',
      );
    }
    checkCancel();

    // 如果已经在 indexing，直接续建索引
    if (status == ImportPhase.indexing) {
      final total = (book['paragraph_count'] as int?) ?? 0;
      return _indexBook(
        bookId: bookId,
        totalParagraphs: total,
        emit: emit,
        shouldCancel: shouldCancel,
      );
    }

    // 其它状态：重新解析并恢复写入/索引
    emit(ImportPhase.parsing);
    ParsedBook? parsed;
    try {
      final sw = Stopwatch()..start();
      parsed = await _parseWithIsolate(
        filePath: sourcePath,
        displayName: title,
        onProgress: (progress) => emit(
          ImportPhase.parsing,
          subPhase: progress.subPhase,
          message: progress.message,
          totalBytes: progress.totalBytes,
          processedBytes: progress.processedBytes,
          totalUnits: progress.totalUnits,
          processedUnits: progress.processedUnits,
          unitLabel: progress.unitLabel,
        ),
        shouldCancel: shouldCancel,
        timeout: parseTimeoutForTests,
      );
      debugPrint('ImportService resume parse took ${sw.elapsedMilliseconds}ms '
          '(${parsed.chapters.length} chapters, '
          '${parsed.chapters.fold<int>(0, (s, c) => s + c.paragraphs.length)} paragraphs)');
      checkCancel();
    } on TimeoutException {
      const userMessage = '解析超时，请检查文件编码或文件内容';
      await _markFailed(bookId, userMessage);
      emit(ImportPhase.failed, errorMessage: userMessage);
      return ImportBookResult(
        bookId: bookId,
        title: title,
        status: ImportStatus.failed,
        errorMessage: userMessage,
      );
    } on ImportCanceledException {
      rethrow;
    } catch (e, stack) {
      await _markFailed(bookId, '解析失败: $e');
      emit(ImportPhase.failed, errorMessage: '解析失败: $e');
      debugPrint('ImportService resume parse error: $e\n$stack');
      return ImportBookResult(
        bookId: bookId,
        title: title,
        status: ImportStatus.failed,
        errorMessage: '解析失败: $e',
      );
    }

    final totalParagraphs = parsed.chapters
        .fold<int>(0, (sum, c) => sum + c.paragraphs.length);
    final parsedTitle = parsed.title;
    final parsedAuthor = parsed.author;
    final parsedChapterCount = parsed.chapters.length;

    // 检查是否正文已经写完整，只需要续建索引
    final writtenCount = await _countParagraphs(bookId);
    if (writtenCount >= totalParagraphs && totalParagraphs > 0) {
      parsed = null;
      await db.update(
        'books',
        {
          'paragraph_count': totalParagraphs,
          'import_status': ImportPhase.indexing,
          'import_error': null,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
      return _indexBook(
        bookId: bookId,
        totalParagraphs: totalParagraphs,
        emit: emit,
      );
    }

    // 需要继续写入正文
    try {
      await db.update(
        'books',
        {
          'title': parsedTitle,
          'author': parsedAuthor,
          'chapter_count': parsedChapterCount,
          'paragraph_count': totalParagraphs,
          'import_status': ImportPhase.writing,
          'import_error': null,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
    } catch (e) {
      await _markFailed(bookId, '更新书籍信息失败: $e');
      emit(ImportPhase.failed, errorMessage: '更新书籍信息失败: $e');
      return ImportBookResult(
        bookId: bookId,
        title: parsedTitle,
        author: parsedAuthor,
        status: ImportStatus.failed,
        errorMessage: '更新书籍信息失败: $e',
      );
    }

    checkCancel();
    emit(ImportPhase.writing,
        totalParagraphs: totalParagraphs, indexedParagraphs: writtenCount);
    try {
      final sw = Stopwatch()..start();
      await _writeBookContent(
        bookId: bookId,
        parsed: parsed,
        emit: emit,
        skipCount: writtenCount,
        shouldCancel: shouldCancel,
      );
      debugPrint('ImportService resume writing took ${sw.elapsedMilliseconds}ms');
      checkCancel();
    } on ImportCanceledException {
      rethrow;
    } catch (e) {
      await _markFailed(bookId, '写入正文失败: $e');
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          errorMessage: '写入正文失败: $e');
      return ImportBookResult(
        bookId: bookId,
        title: parsedTitle,
        author: parsedAuthor,
        chapterCount: parsedChapterCount,
        paragraphCount: totalParagraphs,
        status: ImportStatus.failed,
        errorMessage: '写入正文失败: $e',
      );
    } finally {
      parsed = null;
    }

    checkCancel();
    return _indexBook(
      bookId: bookId,
      totalParagraphs: totalParagraphs,
      emit: emit,
      shouldCancel: shouldCancel,
    );
  }

  /// 分批写入 chapters 和 paragraphs。
  ///
  /// - 章节使用确定性 ID，段落使用确定性 ID，配合 INSERT OR REPLACE，
  ///   即使重复写入也不会产生重复数据。
  /// - 不预先生成完整 entries 列表，而是按章节/段落流式累积 batch，
  ///   满批即写库并清空 batch，降低内存峰值。
  /// - 归一化分小批次执行，每 20 个段落让出一次事件循环，避免阻塞 UI。
  /// - [skipCount] 可跳过前 N 个段落，用于从 writing 中断处恢复。
  Future<void> _writeBookContent({
    required String bookId,
    required ParsedBook parsed,
    required void Function(String phase, {int totalParagraphs, int indexedParagraphs, String? errorMessage}) emit,
    int skipCount = 0,
    bool Function()? shouldCancel,
  }) async {
    void checkCancel() {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
    }

    final db = await _db.database;
    final totalParagraphs = parsed.chapters
        .fold<int>(0, (sum, c) => sum + c.paragraphs.length);

    checkCancel();

    // 写入/更新 chapters（通常数量不大，可以一次事务）
    await db.transaction((txn) async {
      for (final chapter in parsed.chapters) {
        await txn.insert(
          'chapters',
          {
            'id': _chapterId(bookId, chapter.order),
            'book_id': bookId,
            'title': chapter.title,
            'order_index': chapter.order,
            'source_location': chapter.sourceLocation,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });

    checkCancel();

    var written = 0;
    var remainingSkip = skipCount;
    final batch = <_ParagraphEntry>[];

    for (final chapter in parsed.chapters) {
      final chapterId = _chapterId(bookId, chapter.order);
      for (int i = 0; i < chapter.paragraphs.length; i++) {
        if (remainingSkip > 0) {
          remainingSkip--;
          continue;
        }

        batch.add(_ParagraphEntry(
          chapterId: chapterId,
          chapterOrder: chapter.order,
          paragraphIndex: i,
          text: chapter.paragraphs[i],
          normalizedText: '', // 先占位，后面批量归一化
        ));

        if (batch.length >= defaultBatchSize) {
          checkCancel();
          await _normalizeAndWriteParagraphBatch(
            db, bookId, batch, shouldCancel,
          );
          written += batch.length;
          batch.clear();
          emit(ImportPhase.writing,
              totalParagraphs: totalParagraphs, indexedParagraphs: written + skipCount);
          checkCancel();
          // 每批让出事件循环，避免长时间阻塞 UI
          await Future.delayed(Duration.zero);
        }
      }
    }

    if (batch.isNotEmpty) {
      checkCancel();
      await _normalizeAndWriteParagraphBatch(
        db, bookId, batch, shouldCancel,
      );
      written += batch.length;
      batch.clear();
      emit(ImportPhase.writing,
          totalParagraphs: totalParagraphs, indexedParagraphs: written + skipCount);
      checkCancel();
      await Future.delayed(Duration.zero);
    }

    checkCancel();

    // 写入完成后进入 indexing
    await db.update(
      'books',
      {
        'paragraph_count': totalParagraphs,
        'indexed_paragraph_count': 0,
        'import_status': ImportPhase.indexing,
        'import_error': null,
      },
      where: 'id = ?',
      whereArgs: [bookId],
    );
  }

  /// 对 batch 中的段落分批归一化并写入数据库。
  /// 归一化每 20 个段落后让出一次事件循环，避免长文本 normalize 阻塞 UI。
  Future<void> _normalizeAndWriteParagraphBatch(
    Database db,
    String bookId,
    List<_ParagraphEntry> batch,
    bool Function()? shouldCancel,
  ) async {
    if (batch.isEmpty) return;

    const int normalizeSlice = 20;
    final total = batch.length;
    for (int i = 0; i < total; i++) {
      final entry = batch[i];
      final sw = Stopwatch()..start();
      entry.normalizedText = TextNormalizer.normalize(entry.text);
      final ms = sw.elapsedMilliseconds;
      if (ms > 100) {
        debugPrint('WARNING: TextNormalizer.normalize took ${ms}ms for '
            '${entry.text.length} chars (bookId=$bookId)');
      }
      // 每 20 个归一化后让出一次事件循环
      if ((i + 1) % normalizeSlice == 0 || i == total - 1) {
        await Future.delayed(Duration.zero);
      }
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
    }

    await _writeParagraphBatch(db, bookId, batch);
  }

  /// 建立索引，支持断点续建。
  Future<ImportBookResult> _indexBook({
    required String bookId,
    required int totalParagraphs,
    required void Function(String phase, {int totalParagraphs, int indexedParagraphs, String? errorMessage}) emit,
    bool Function()? shouldCancel,
  }) async {
    void checkCancel() {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
    }

    final db = await _db.database;

    await db.update(
      'books',
      {
        'import_status': ImportPhase.indexing,
        'import_error': null,
      },
      where: 'id = ?',
      whereArgs: [bookId],
    );

    checkCancel();
    emit(ImportPhase.indexing,
        totalParagraphs: totalParagraphs, indexedParagraphs: 0);

    try {
      final sw = Stopwatch()..start();
      await _index.resumeBookIndex(
        bookId,
        onProgress: (indexed, total) {
          emit(ImportPhase.indexing,
              totalParagraphs: total, indexedParagraphs: indexed);
        },
        shouldCancel: shouldCancel,
      );
      debugPrint('ImportService indexing took ${sw.elapsedMilliseconds}ms');
      checkCancel();
    } on ImportCanceledException {
      rethrow;
    } catch (e) {
      await _markFailed(bookId, '索引失败: $e');
      final indexedCount = await _countIndexProgress(bookId);
      final indexError = '索引失败: ${_formatDbError(e, fallback: '索引建立失败')}';
      emit(ImportPhase.failed,
          totalParagraphs: totalParagraphs,
          indexedParagraphs: indexedCount,
          errorMessage: indexError);
      return ImportBookResult(
        bookId: bookId,
        paragraphCount: totalParagraphs,
        indexedParagraphCount: indexedCount,
        status: ImportStatus.failed,
        errorMessage: indexError,
      );
    }

    // 读取最终状态
    final rows = await db.query(
      'books',
      columns: ['indexed_paragraph_count', 'import_status'],
      where: 'id = ?',
      whereArgs: [bookId],
    );
    final finalRow = rows.first;
    final indexedCount = finalRow['indexed_paragraph_count'] as int? ?? 0;
    final finalStatus = finalRow['import_status'] as String? ?? ImportPhase.indexing;

    final success = finalStatus == ImportPhase.ready;
    emit(
      success ? ImportPhase.completed : ImportPhase.failed,
      totalParagraphs: totalParagraphs,
      indexedParagraphs: indexedCount,
      errorMessage: success ? null : '索引未完整完成',
    );

    if (success) {
      await db.update(
        'books',
        {
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
    }

    return ImportBookResult(
      bookId: bookId,
      paragraphCount: totalParagraphs,
      indexedParagraphCount: indexedCount,
      storageBytes: await _storage.fileSize(
        (await db.query('books', columns: ['source_path'], where: 'id = ?', whereArgs: [bookId])).first['source_path'] as String? ?? '',
      ),
      status: success ? ImportStatus.success : ImportStatus.failed,
      errorMessage: success ? null : '索引未完整完成',
    );
  }

  Future<void> _markFailed(String bookId, String error) async {
    final db = await _db.database;
    try {
      await db.update(
        'books',
        {
          'import_status': ImportPhase.failed,
          'import_error': error,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
    } catch (e) {
      debugPrint('ImportService _markFailed error: $e');
    }
  }

  Future<int> _countParagraphs(String bookId) async {
    final db = await _db.database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) as cnt FROM paragraphs WHERE book_id = ?',
      [bookId],
    );
    return rows.first['cnt'] as int? ?? 0;
  }

  Future<int> _countIndexProgress(String bookId) async {
    final db = await _db.database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) as cnt FROM index_progress WHERE book_id = ?',
      [bookId],
    );
    return rows.first['cnt'] as int? ?? 0;
  }

  Future<void> _writeParagraphBatch(
    Database db,
    String bookId,
    List<_ParagraphEntry> batch,
  ) async {
    if (batch.isEmpty) return;
    await db.transaction((txn) async {
      for (final entry in batch) {
        final paragraphId = _paragraphId(bookId, entry.chapterOrder, entry.paragraphIndex);
        await txn.insert(
          'paragraphs',
          {
            'id': paragraphId,
            'book_id': bookId,
            'chapter_id': entry.chapterId,
            'order_index': entry.paragraphIndex,
            'text': entry.text,
            'normalized_text': entry.normalizedText,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  String _extractTitle(String filePath) {
    final name = filePath.split(Platform.pathSeparator).last;
    return name.replaceAll(RegExp(r'\.(txt|TXT)$'), '');
  }

  String _chapterId(String bookId, int chapterOrder) => '${bookId}_c$chapterOrder';

  String _paragraphId(String bookId, int chapterOrder, int paragraphIndex) =>
      '${bookId}_c${chapterOrder}_p$paragraphIndex';
}

/// 解析参数，用于可通信 isolate 传递。
class _ParseIsolateArgs {
  final String filePath;
  final String? displayName;
  final SendPort sendPort;

  _ParseIsolateArgs(this.filePath, {this.displayName, required this.sendPort});
}

/// 在 isolate 中执行 TXT 解析，并通过 [SendPort] 持续上报进度。
void _parseTxtIsolateEntry(_ParseIsolateArgs args) {
  void sendProgress(ParseProgress progress) {
    args.sendPort.send({
      'type': 'progress',
      'progress': progress.toMap(),
    });
  }

  void sendResult(ParsedBook book) {
    // 用 JSON 字符串传递，避免 SendPort 深拷贝大对象导致主 isolate 阻塞。
    final jsonString = jsonEncode(book.toMap());
    args.sendPort.send({
      'type': 'result',
      'json': jsonString,
    });
  }

  void sendError(Object error, StackTrace stack) {
    args.sendPort.send({
      'type': 'error',
      'message': error.toString(),
      'stack': stack.toString(),
    });
  }

  final parser = TxtParser();
  parser
      .parseWithProgress(
        args.filePath,
        displayName: args.displayName,
        onProgress: sendProgress,
      )
      .then(sendResult)
      .catchError(sendError);
}

/// 启动一个可通信 isolate 解析 TXT，支持进度回调、取消与超时。
Future<ParsedBook> _parseWithIsolate({
  required String filePath,
  String? displayName,
  required void Function(ParseProgress progress) onProgress,
  bool Function()? shouldCancel,
  required Duration timeout,
}) async {
  final receivePort = ReceivePort();
  Isolate? isolate;
  Timer? cancelTimer;
  Timer? timeoutTimer;
  StreamSubscription<dynamic>? subscription;

  final completer = Completer<ParsedBook>();
  var canceled = false;

  void cleanup() {
    cancelTimer?.cancel();
    timeoutTimer?.cancel();
    subscription?.cancel();
    receivePort.close();
    isolate?.kill(priority: Isolate.immediate);
    isolate = null;
  }

  try {
    isolate = await Isolate.spawn<_ParseIsolateArgs>(
      _parseTxtIsolateEntry,
      _ParseIsolateArgs(
        filePath,
        displayName: displayName,
        sendPort: receivePort.sendPort,
      ),
      paused: false,
    );
  } catch (e, stack) {
    receivePort.close();
    completer.completeError(Exception('启动解析 isolate 失败: $e'), stack);
    return completer.future;
  }

  subscription = receivePort.listen((message) {
    if (completer.isCompleted) return;
    if (message is! Map<String, dynamic>) return;
    final type = message['type'] as String?;
    switch (type) {
      case 'progress':
        final progressMap = message['progress'];
        if (progressMap is Map<String, dynamic>) {
          onProgress(ParseProgress.fromMap(progressMap));
        }
      case 'result':
        final jsonString = message['json'];
        if (jsonString is String) {
          final sw = Stopwatch()..start();
          final bookMap = jsonDecode(jsonString) as Map<String, dynamic>;
          final ms = sw.elapsedMilliseconds;
          if (ms > 100) {
            debugPrint('WARNING: ParsedBook.fromMap took ${ms}ms for '
                '${jsonString.length} bytes JSON');
          }
          completer.complete(ParsedBook.fromMap(bookMap));
        } else {
          completer.completeError(Exception('isolate 返回了非法结果'));
        }
      case 'error':
        final errorMessage = message['message'] as String? ?? '解析失败';
        final stack = message['stack'] as String?;
        completer.completeError(
          Exception(errorMessage),
          stack != null ? StackTrace.fromString(stack) : null,
        );
    }
  }, onDone: () {
    if (!completer.isCompleted) {
      if (canceled || (shouldCancel?.call() ?? false)) {
        completer.completeError(const ImportCanceledException());
      } else {
        completer.completeError(Exception('解析 isolate 异常退出'));
      }
    }
  });

  // 取消检查：每 100ms 检查一次，一旦请求取消立即 kill isolate。
  cancelTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
    if (canceled) return;
    if (shouldCancel?.call() ?? false) {
      canceled = true;
      isolate?.kill(priority: Isolate.immediate);
      if (!completer.isCompleted) {
        completer.completeError(const ImportCanceledException());
      }
    }
  });

  // 总超时保护。
  timeoutTimer = Timer(timeout, () {
    if (completer.isCompleted) return;
    isolate?.kill(priority: Isolate.immediate);
    completer.completeError(
      TimeoutException('解析超时，请检查文件编码或文件内容', timeout),
    );
  });

  try {
    return await completer.future;
  } finally {
    cleanup();
  }
}

class _ParagraphEntry {
  final String chapterId;
  final int chapterOrder;
  final int paragraphIndex;
  final String text;
  String normalizedText;

  _ParagraphEntry({
    required this.chapterId,
    required this.chapterOrder,
    required this.paragraphIndex,
    required this.text,
    required this.normalizedText,
  });
}

/// 导入阶段常量
class ImportPhase {
  static const String pending = 'pending';
  static const String copying = 'copying';
  static const String parsing = 'parsing';
  static const String writing = 'writing';
  static const String indexing = 'indexing';
  static const String completed = 'completed';
  static const String failed = 'failed';
  static const String canceled = 'canceled';

  /// 导入最终完成状态（与 books.import_status 的 ready 约定一致）
  static const String ready = 'ready';
}

/// 导入进度数据
class ImportProgress {
  final String phase;
  final int totalParagraphs;
  final int indexedParagraphs;
  final String? errorMessage;

  /// parsing 阶段子阶段，如 [ParseSubPhase.detectingChapters]。
  final String? subPhase;

  /// 用户可见的当前进度文案。
  final String? message;

  /// 以下字段用于在 parsing 阶段展示更细粒度进度。
  final int totalBytes;
  final int processedBytes;
  final int totalUnits;
  final int processedUnits;
  final String unitLabel;

  const ImportProgress({
    required this.phase,
    this.totalParagraphs = 0,
    this.indexedParagraphs = 0,
    this.errorMessage,
    this.subPhase,
    this.message,
    this.totalBytes = 0,
    this.processedBytes = 0,
    this.totalUnits = 0,
    this.processedUnits = 0,
    this.unitLabel = '',
  });

  bool get isCompleted => phase == ImportPhase.completed;
  bool get isFailed => phase == ImportPhase.failed;
  bool get isIndeterminate =>
      phase == ImportPhase.pending ||
      phase == ImportPhase.copying ||
      phase == ImportPhase.parsing;

  /// 0.0 ~ 1.0，未知阶段返回 null。
  /// writing 阶段用 indexedParagraphs 表示已写入段落数。
  double? get fraction {
    if (totalParagraphs <= 0) return null;
    if (phase == ImportPhase.writing ||
        phase == ImportPhase.indexing ||
        phase == ImportPhase.completed ||
        phase == ImportPhase.failed) {
      final value = indexedParagraphs / totalParagraphs;
      return value.clamp(0.0, 1.0);
    }
    return null;
  }

  /// parsing 阶段子阶段百分比，例如行扫描进度。
  double? get subFraction {
    if (phase != ImportPhase.parsing) return null;
    if (totalUnits <= 0) return null;
    return (processedUnits / totalUnits).clamp(0.0, 1.0);
  }

  String get phaseLabel {
    switch (phase) {
      case ImportPhase.pending:
        return '等待中';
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

  ImportBookResult copyWith({
    String? title,
    String? author,
    int? chapterCount,
    int? paragraphCount,
  }) {
    return ImportBookResult(
      bookId: bookId,
      title: title ?? this.title,
      author: author ?? this.author,
      chapterCount: chapterCount ?? this.chapterCount,
      paragraphCount: paragraphCount ?? this.paragraphCount,
      indexedParagraphCount: indexedParagraphCount,
      storageBytes: storageBytes,
      status: status,
      errorMessage: errorMessage,
    );
  }
}
