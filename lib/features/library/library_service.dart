import '../../core/db/app_database.dart';
import '../../core/models/book.dart';
import '../../core/index/index_builder.dart';
import '../../core/index/text_normalizer.dart';
import '../../core/storage/storage_service.dart';

class LibraryService {
  final AppDatabase _db = AppDatabase();
  final IndexBuilder _index = IndexBuilder();
  final StorageService _storage = StorageService();

  LibraryService() {
    // StorageService 单例，内部 _ensureInit() 自动处理初始化
  }

  /// 获取书库中的所有书籍（不触发索引续建，避免阻塞首屏）。
  Future<List<Book>> getAllBooks() async {
    final db = await _db.database;
    final rows = await db.query('books', orderBy: 'imported_at DESC');
    return rows.map((r) => Book.fromMap(r)).toList();
  }

  /// 轻量续建：只处理少量未完成的索引，不阻塞 UI。
  /// 返回本次索引的段落数。
  Future<int> lightResumeIndexes() async {
    return _index.resumePendingIndexes(
      maxBooks: 1,
      maxBatchesPerBook: 1,
    );
  }

  /// 检测并重建 normalized_text 版本过期的书籍（轻量分批）。
  ///
  /// 当 [TextNormalizer.version] 升级后，每次调用只处理一本版本过期的书，
  /// 且每批最多处理 [IndexBuilder.defaultBatchSize] 个段落，避免阻塞首屏。
  /// failed 状态的书籍不会被自动重试，必须用户手动点击重试。
  /// [onProgress] 每处理完一批回调一次 (bookId, 已处理段落数, 总段落数)。
  /// 返回本次是否处理了一本书（0 或 1）。
  Future<int> checkAndRebuildOutdatedIndexes({
    void Function(String bookId, int indexed, int total)? onProgress,
  }) async {
    final db = await _db.database;
    const currentVersion = TextNormalizer.version;
    final rows = await db.query(
      'books',
      columns: ['id'],
      where:
          '(normalizer_version IS NULL OR normalizer_version != ?) AND import_status != ?',
      whereArgs: [currentVersion, 'failed'],
      orderBy: 'imported_at ASC',
      limit: 1,
    );

    if (rows.isEmpty) return 0;

    final bookId = rows.first['id'] as String;
    await _index.rebuildBookNormalizedIndex(
      bookId,
      maxBatches: 1,
      onProgress: onProgress != null
          ? (indexed, total) => onProgress(bookId, indexed, total)
          : null,
    );
    return 1;
  }

  /// 重试某本书的索引（用户点击"重试索引"时调用）。
  /// 先将其状态改为 indexing，然后根据版本号决定是重新归一化重建还是断点续建。
  Future<int> retryBookIndex(String bookId) async {
    final db = await _db.database;
    final bookRows = await db.query(
      'books',
      columns: ['normalizer_version'],
      where: 'id = ?',
      whereArgs: [bookId],
    );
    if (bookRows.isEmpty) return 0;

    final version = bookRows.first['normalizer_version'] as String?;
    await db.update(
      'books',
      {
        'import_status': 'indexing',
        'import_error': null,
      },
      where: 'id = ?',
      whereArgs: [bookId],
    );

    if (version != TextNormalizer.version) {
      return _index.rebuildBookNormalizedIndex(bookId);
    }
    return _index.resumeBookIndex(bookId);
  }

  /// 获取单本书籍
  Future<Book?> getBook(String bookId) async {
    final db = await _db.database;
    final rows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: [bookId],
    );
    if (rows.isEmpty) return null;
    return Book.fromMap(rows.first);
  }

  /// 删除一本书及其所有关联数据
  Future<DeleteBookResult> deleteBook(String bookId) async {
    final db = await _db.database;
    int deletedChapters = 0;
    int deletedParagraphs = 0;
    int deletedIndexRows = 0;
    int deletedStorageBytes = 0;

    await db.transaction((txn) async {
      // 1. 删除 FTS 索引和进度
      deletedIndexRows = await txn.delete(
        'paragraph_fts',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );

      await txn.delete(
        'index_progress',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );

      // 2. 删除 paragraphs
      deletedParagraphs = await txn.delete(
        'paragraphs',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );

      // 3. 删除 chapters
      deletedChapters = await txn.delete(
        'chapters',
        where: 'book_id = ?',
        whereArgs: [bookId],
      );

      // 4. 删除 books
      await txn.delete(
        'books',
        where: 'id = ?',
        whereArgs: [bookId],
      );
    });

    // 5. 删除本地文件
    deletedStorageBytes = await _storage.deleteBookFiles(bookId);

    // 6. 后台执行 VACUUM
    await _index.vacuum();

    return DeleteBookResult(
      bookId: bookId,
      deletedBook: true,
      deletedChapters: deletedChapters,
      deletedParagraphs: deletedParagraphs,
      deletedIndexRows: deletedIndexRows,
      deletedStorageBytes: deletedStorageBytes,
      vacuumScheduled: true,
    );
  }

  /// 获取存储统计（每本书的占用）。
  ///
  /// 统计口径：
  /// - sourceFileBytes：应用私有目录中源文件的实际大小。
  /// - parsedTextBytes： paragraphs.text 字段的 UTF-8 字节长度之和。
  /// - indexBytes：FTS 索引占用估算，按解析文本的 2.5 倍估算（n-gram 索引约为原文 2-3 倍）。
  /// - cacheBytes：该书缓存目录实际大小（当前 TXT 流程暂无缓存，通常为 0）。
  /// - totalBytes：以上四项之和。
  Future<List<BookStorageStat>> getStorageStats() async {
    final db = await _db.database;
    final rows = await db.rawQuery('''
      SELECT b.id as book_id, b.title,
        (SELECT SUM(LENGTH(text)) FROM paragraphs WHERE book_id = b.id) as parsed_text_bytes
      FROM books b
      ORDER BY b.imported_at DESC
    ''');

    final sourceBytesMap = await _storage.getSourceFileBytesByBook();

    final stats = <BookStorageStat>[];
    for (final r in rows) {
      final bookId = r['book_id'] as String;
      final parsedTextBytes = r['parsed_text_bytes'] as int? ?? 0;
      // 索引大小估算：n-gram 文本约为原文的 2-3 倍，取 2.5 倍作为统一口径
      final indexBytes = (parsedTextBytes * 2.5).toInt();
      final sourceFileBytes = sourceBytesMap[bookId] ?? 0;
      final cacheBytes = await _storage.getBookCacheBytes(bookId);
      final totalBytes = sourceFileBytes + parsedTextBytes + indexBytes + cacheBytes;

      stats.add(BookStorageStat(
        bookId: bookId,
        title: r['title'] as String?,
        sourceFileBytes: sourceFileBytes,
        parsedTextBytes: parsedTextBytes,
        indexBytes: indexBytes,
        cacheBytes: cacheBytes,
        totalBytes: totalBytes,
      ));
    }
    return stats;
  }
}

class DeleteBookResult {
  final String bookId;
  final bool deletedBook;
  final int deletedChapters;
  final int deletedParagraphs;
  final int deletedIndexRows;
  final int deletedStorageBytes;
  final bool vacuumScheduled;

  DeleteBookResult({
    required this.bookId,
    required this.deletedBook,
    required this.deletedChapters,
    required this.deletedParagraphs,
    required this.deletedIndexRows,
    required this.deletedStorageBytes,
    required this.vacuumScheduled,
  });
}

class BookStorageStat {
  final String bookId;
  final String? title;
  final int sourceFileBytes;
  final int parsedTextBytes;
  final int indexBytes;
  final int cacheBytes;
  final int totalBytes;

  BookStorageStat({
    required this.bookId,
    this.title,
    this.sourceFileBytes = 0,
    this.parsedTextBytes = 0,
    this.indexBytes = 0,
    this.cacheBytes = 0,
    this.totalBytes = 0,
  });
}
