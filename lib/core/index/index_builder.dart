import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../db/app_database.dart';
import '../exceptions/import_canceled_exception.dart';
import '../models/paragraph.dart';
import 'text_normalizer.dart';
import 'ngram_tokenizer.dart';

/// 负责把段落写入全文索引。索引粒度必须是段落，
/// 每条索引保存 paragraph_id, book_id, chapter_id，
/// 并支持按书删除索引和后续重建索引。
class IndexBuilder {
  final AppDatabase _db = AppDatabase();
  static const int defaultBatchSize = 50;

  /// 将段落列表批量写入 FTS 索引表。
  /// 按 [defaultBatchSize] 分批，每批内再按 20 段一子批让出事件循环，避免阻塞 UI。
  Future<void> indexParagraphs(List<Paragraph> paragraphs) async {
    final db = await _db.database;
    for (var start = 0; start < paragraphs.length; start += defaultBatchSize) {
      final requestedEnd = start + defaultBatchSize;
      final end = requestedEnd > paragraphs.length ? paragraphs.length : requestedEnd;
      await _indexParagraphBatch(db, paragraphs.sublist(start, end));
      // 每批让出事件循环，避免长时间阻塞 UI
      await Future.delayed(Duration.zero);
    }
  }

  /// 删除指定书籍的所有 FTS 索引行和进度记录
  Future<int> deleteBookIndex(String bookId) async {
    final db = await _db.database;
    return db.transaction((txn) async {
      final deleted = await txn.delete(
        'paragraph_fts',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );
      await txn.delete(
        'index_progress',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );
      return deleted;
    });
  }

  /// 重建整本书的索引（先删后插）
  Future<void> rebuildBookIndex(String bookId, List<Paragraph> paragraphs) async {
    final db = await _db.database;
    await db.transaction((txn) async {
      await txn.delete(
        'index_progress',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );
      await txn.delete(
        'paragraph_fts',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );
    });
    await indexParagraphs(paragraphs);
    await _refreshBookIndexState(bookId);
  }

  /// 重新归一化并重建整本书的索引。
  ///
  /// 当 [TextNormalizer.version] 变化时调用。支持分批处理：
  /// 1. 首次调用时清空该书的 FTS 索引与 index_progress，状态设为 indexing。
  /// 2. 每次处理最多 [maxBatches] 批未索引段落；null 表示全部处理。
  /// 3. 全部段落处理完成后，更新 [books.normalizer_version] 与 import_status = ready。
  ///
  /// 返回本次调用实际索引的段落数。
  Future<int> rebuildBookNormalizedIndex(
    String bookId, {
    int batchSize = defaultBatchSize,
    int? maxBatches,
    void Function(int indexed, int total)? onProgress,
  }) async {
    final db = await _db.database;
    const currentVersion = TextNormalizer.version;

    // 若已是最新版本且已完成，则无需重建。
    final bookRows = await db.query(
      'books',
      columns: ['import_status', 'normalizer_version'],
      where: 'id = ?',
      whereArgs: [bookId],
    );
    if (bookRows.isEmpty) return 0;
    final book = bookRows.first;
    final status = book['import_status'] as String?;
    final version = book['normalizer_version'] as String?;

    if (status == 'ready' && version == currentVersion) {
      return 0;
    }

    // 首次进入重建流程时，清空旧索引与进度，避免旧版归一化数据污染结果。
    if (status != 'indexing') {
      await deleteBookIndex(bookId);
      await db.update(
        'books',
        {
          'import_status': 'indexing',
          'import_error': null,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
    }

    var indexed = 0;
    var batches = 0;

    while (true) {
      if (maxBatches != null && batches >= maxBatches) break;

      final rows = await db.rawQuery('''
        SELECT p.*
        FROM paragraphs p
        LEFT JOIN index_progress ip ON ip.paragraph_id = p.id
        WHERE p.book_id = ? AND ip.paragraph_id IS NULL
        ORDER BY p.order_index ASC
        LIMIT ?
      ''', [bookId, batchSize]);

      if (rows.isEmpty) break;

      final paragraphs = rows.map((row) => Paragraph.fromMap(row)).toList();
      await _normalizeAndIndexParagraphBatch(db, paragraphs);
      batches++;
      indexed += paragraphs.length;

      // 每批刷新计数，但在版本号写入前保持 indexing 状态
      await _refreshBookIndexState(bookId, forceStatus: 'indexing');

      if (onProgress != null) {
        final total = await _paragraphCount(bookId);
        final ipCount = await _indexProgressCount(bookId);
        onProgress(ipCount, total);
      }
      // 每批让出事件循环，避免长时间阻塞 UI
      await Future.delayed(Duration.zero);
    }

    // 最终状态：若已完成则更新版本号并置为 ready
    final total = await _paragraphCount(bookId);
    final ipCount = await _indexProgressCount(bookId);
    final isComplete = ipCount >= total;
    if (isComplete) {
      await db.update(
        'books',
        {
          'paragraph_count': total,
          'indexed_paragraph_count': ipCount,
          'normalizer_version': currentVersion,
          'import_status': 'ready',
          'import_error': null,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );
    } else {
      await _refreshBookIndexState(bookId, forceStatus: 'indexing');
    }
    return indexed;
  }

  /// 恢复一本书的索引（断点续建）。
  /// 只处理尚未在 index_progress 中的段落。
  /// [onProgress] 每完成一批时回调 (已索引数, 总段落数)。
  /// [shouldCancel] 在每一批开始前检查，返回 true 时立即抛出 [ImportCanceledException]。
  Future<int> resumeBookIndex(
    String bookId, {
    int batchSize = defaultBatchSize,
    int? maxBatches,
    void Function(int indexed, int total)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final db = await _db.database;
    var indexed = 0;
    var batches = 0;

    while (true) {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
      if (maxBatches != null && batches >= maxBatches) break;
      final rows = await db.rawQuery('''
        SELECT p.*
        FROM paragraphs p
        LEFT JOIN index_progress ip ON ip.paragraph_id = p.id
        WHERE p.book_id = ? AND ip.paragraph_id IS NULL
        ORDER BY p.order_index ASC
        LIMIT ?
      ''', [bookId, batchSize]);

      if (rows.isEmpty) break;

      final paragraphs = rows.map((row) => Paragraph.fromMap(row)).toList();
      await _indexParagraphBatch(db, paragraphs, shouldCancel: shouldCancel);
      batches++;
      indexed += paragraphs.length;

      // 每批更新一次书籍状态
      await _refreshBookIndexState(bookId);

      if (onProgress != null) {
        final total = await _paragraphCount(bookId);
        final ipCount = await _indexProgressCount(bookId);
        onProgress(ipCount, total);
      }
      // 每批让出事件循环，避免长时间阻塞 UI
      await Future.delayed(Duration.zero);
    }

    // 最终刷新状态
    await _refreshBookIndexState(bookId);
    return indexed;
  }

  /// 扫描所有 indexing 且 normalizer_version 为当前版本的书籍，轻量续建。
  /// [maxBooks] 最多处理几本书；[maxBatchesPerBook] 每本书最多处理几批。
  /// 不会自动处理 failed 状态的书籍，也不会处理版本过期的书籍，
  /// 这两类都必须走重建流程或用户手动重试。
  /// 返回总共索引的段落数。
  Future<int> resumePendingIndexes({
    int batchSize = defaultBatchSize,
    int? maxBooks,
    int? maxBatchesPerBook,
    void Function(String bookId, int indexed, int total)? onProgress,
  }) async {
    final db = await _db.database;
    const currentVersion = TextNormalizer.version;
    final rows = await db.query(
      'books',
      columns: ['id'],
      where: 'import_status = ? AND normalizer_version = ?',
      whereArgs: ['indexing', currentVersion],
      orderBy: 'imported_at ASC',
    );

    var indexed = 0;
    final limitedRows = maxBooks == null ? rows : rows.take(maxBooks).toList();
    for (final row in limitedRows) {
      final bookId = row['id'] as String;
      final batchIndexed = await resumeBookIndex(
        bookId,
        batchSize: batchSize,
        maxBatches: maxBatchesPerBook,
        onProgress: onProgress != null
            ? (idx, total) => onProgress(bookId, idx, total)
            : null,
      );
      indexed += batchIndexed;
    }
    return indexed;
  }

  Future<void> _normalizeAndIndexParagraphBatch(Database db, List<Paragraph> paragraphs) async {
    if (paragraphs.isEmpty) return;
    const int slice = 20;
    for (var start = 0; start < paragraphs.length; start += slice) {
      final end = (start + slice).clamp(0, paragraphs.length);
      final sub = paragraphs.sublist(start, end);
      await db.transaction((txn) async {
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final p in sub) {
          final sw = Stopwatch()..start();
          final normalized = TextNormalizer.normalize(p.text);
          final ngram = NgramTokenizer.tokenize(normalized);
          final ms = sw.elapsedMilliseconds;
          if (ms > 100) {
            debugPrint('WARNING: IndexBuilder normalize+ngram took ${ms}ms '
                'for ${p.text.length} chars (paragraphId=${p.id})');
          }

          // 同时更新 paragraphs.normalized_text，保证版本一致
          await txn.update(
            'paragraphs',
            {'normalized_text': normalized},
            where: 'id = ?',
            whereArgs: [p.id],
          );

          // 先删后插，避免断点续建时重复数据
          await txn.delete(
            'paragraph_fts',
            where: 'paragraph_id = ?',
            whereArgs: [p.id],
          );
          await txn.insert('paragraph_fts', {
            'paragraph_id': p.id,
            'book_id': p.bookId,
            'chapter_id': p.chapterId,
            'normalized_text': normalized,
            'ngram_text': ngram,
          });
          await txn.insert(
            'index_progress',
            {
              'paragraph_id': p.id,
              'book_id': p.bookId,
              'indexed_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      });
      // 每子批让出事件循环，避免长时间阻塞 UI
      await Future.delayed(Duration.zero);
    }
  }

  Future<void> _indexParagraphBatch(
    Database db,
    List<Paragraph> paragraphs, {
    bool Function()? shouldCancel,
  }) async {
    if (paragraphs.isEmpty) return;
    const int slice = 20;
    for (var start = 0; start < paragraphs.length; start += slice) {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
      final end = (start + slice).clamp(0, paragraphs.length);
      final sub = paragraphs.sublist(start, end);
      await db.transaction((txn) async {
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final p in sub) {
          // 导入时 paragraphs.normalized_text 已写入，直接复用，避免主 isolate 再次归一化。
          final normalized = p.normalizedText.isNotEmpty
              ? p.normalizedText
              : TextNormalizer.normalize(p.text);
          final sw = Stopwatch()..start();
          final ngram = NgramTokenizer.tokenize(normalized);
          final ms = sw.elapsedMilliseconds;
          if (ms > 100) {
            debugPrint('WARNING: IndexBuilder ngram took ${ms}ms '
                'for ${normalized.length} chars (paragraphId=${p.id})');
          }

          // 先删后插，避免断点续建时重复数据
          await txn.delete(
            'paragraph_fts',
            where: 'paragraph_id = ?',
            whereArgs: [p.id],
          );
          await txn.insert('paragraph_fts', {
            'paragraph_id': p.id,
            'book_id': p.bookId,
            'chapter_id': p.chapterId,
            'normalized_text': normalized,
            'ngram_text': ngram,
          });
          await txn.insert(
            'index_progress',
            {
              'paragraph_id': p.id,
              'book_id': p.bookId,
              'indexed_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      });
      // 每子批让出事件循环，避免长时间阻塞 UI
      await Future.delayed(Duration.zero);
    }
  }

  Future<void> _refreshBookIndexState(
    String bookId, {
    String? forceStatus,
    bool updateNormalizerVersion = false,
  }) async {
    final db = await _db.database;
    final rows = await db.rawQuery('''
      SELECT
        (SELECT COUNT(*) FROM paragraphs WHERE book_id = ?) AS paragraph_count,
        (SELECT COUNT(*) FROM index_progress WHERE book_id = ?) AS indexed_count,
        (SELECT normalizer_version FROM books WHERE id = ?) AS normalizer_version
    ''', [bookId, bookId, bookId]);
    final row = rows.first;
    final paragraphCount = row['paragraph_count'] as int? ?? 0;
    final indexedCount = row['indexed_count'] as int? ?? 0;
    final isReady = indexedCount >= paragraphCount;
    final updates = <String, Object?>{
      'paragraph_count': paragraphCount,
      'indexed_paragraph_count': indexedCount,
      'import_status': forceStatus ?? (isReady ? 'ready' : 'indexing'),
      'import_error': null,
    };
    // 完成时才写入版本号，避免中途崩溃导致版本号与索引不一致
    if (isReady && (updateNormalizerVersion || row['normalizer_version'] == null)) {
      updates['normalizer_version'] = TextNormalizer.version;
    }
    await db.update(
      'books',
      updates,
      where: 'id = ?',
      whereArgs: [bookId],
    );
  }

  Future<int> _paragraphCount(String bookId) async {
    final db = await _db.database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) as cnt FROM paragraphs WHERE book_id = ?',
      [bookId],
    );
    return rows.first['cnt'] as int? ?? 0;
  }

  Future<int> _indexProgressCount(String bookId) async {
    final db = await _db.database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) as cnt FROM index_progress WHERE book_id = ?',
      [bookId],
    );
    return rows.first['cnt'] as int? ?? 0;
  }

  /// 执行 SQLite 空间回收（VACUUM）
  Future<void> vacuum() async {
    final db = await _db.database;
    await db.execute('VACUUM');
  }

  /// 启用 auto_vacuum（应该在数据库初始化时调用一次）
  Future<void> enableAutoVacuum() async {
    final db = await _db.database;
    await db.execute('PRAGMA auto_vacuum = INCREMENTAL');
  }
}
