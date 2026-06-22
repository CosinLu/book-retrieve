import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/library/library_service.dart';
import 'package:book_retrieve/features/search/search_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_large_import_test_');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'getApplicationDocumentsDirectory') {
          return tempDir.path;
        }
        return null;
      },
    );
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    await tempDir.delete(recursive: true);
  });

  group('Large TXT import', () {
    late ImportService importService;
    late LibraryService libraryService;
    late SearchService searchService;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_large_import');
      importService = ImportService();
      libraryService = LibraryService();
      searchService = SearchService();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
      try { await testDir.delete(recursive: true); } catch (_) {}
    });

    /// 生成大约 [targetBytes] 字节的 TXT 文件，包含可搜索关键词。
    Future<String> writeLargeBook(String name, int targetBytes) async {
      final file = File('${testDir.path}/$name');
      final sink = file.openWrite();
      const sentence = '话说梁山好汉一百单八将，大碗喝酒大块吃肉，替天行道。';
      final buffer = StringBuffer();
      var written = 0;
      var paragraphIndex = 0;

      while (written < targetBytes) {
        // 每段加入章节标题和若干句子，模拟真实小说段落
        if (paragraphIndex % 20 == 0) {
          buffer.writeln('第${paragraphIndex ~/ 20 + 1}回 好汉聚义');
          buffer.writeln();
        }
        final repeat = 5 + (paragraphIndex % 5);
        final paragraph = sentence * repeat;
        buffer.writeln(paragraph);
        buffer.writeln();
        written += paragraph.length * 3; // 中文字符按 UTF-8 约 3 字节估算
        paragraphIndex++;

        // 避免 StringBuffer 过大，定期写入文件
        if (paragraphIndex % 100 == 0) {
          sink.write(buffer.toString());
          buffer.clear();
        }
      }

      if (buffer.isNotEmpty) {
        sink.write(buffer.toString());
      }
      await sink.close();
      return file.path;
    }

    test('导入 2MB+ TXT 成功并可搜索', () async {
      const targetBytes = 2 * 1024 * 1024; // 2MB
      final path = await writeLargeBook('water_margin.txt', targetBytes);
      final fileSize = await File(path).length();
      expect(fileSize, greaterThanOrEqualTo(targetBytes ~/ 2),
        reason: '测试文件应至少有几 MB 大小');

      final progressPhases = <String>[];
      final result = await importService.importBook(
        filePath: path,
        displayName: '水浒传',
        onProgress: (progress) => progressPhases.add(progress.phase),
      );

      expect(result.status, ImportStatus.success);
      expect(result.bookId, isNotNull);
      expect(result.paragraphCount, greaterThan(0));

      // 应经历过 writing / indexing / completed 阶段
      expect(progressPhases, contains(ImportPhase.writing));
      expect(progressPhases, contains(ImportPhase.indexing));
      expect(progressPhases, contains(ImportPhase.completed));

      final book = await libraryService.getBook(result.bookId!);
      expect(book, isNotNull);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, book.paragraphCount);

      final hits = await searchService.search(query: '梁山好汉');
      expect(hits.where((h) => h.bookId == result.bookId).length, greaterThan(0));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('writing 中断后恢复不重复段落', () async {
      final path = await writeLargeBook('resume.txt', 200 * 1024); // 200KB
      final result = await importService.importBook(filePath: path, displayName: 'resume');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      final total = result.paragraphCount;
      expect(total, greaterThan(200));

      // 模拟中断：删除后半段正文和索引，重置为 writing 状态。
      // 必须按全局顺序（章节 -> 段内）删除，才能保证剩余段落是 entries 的前缀。
      final paragraphs = await db.rawQuery(
        '''
        SELECT p.id FROM paragraphs p
        JOIN chapters c ON p.chapter_id = c.id
        WHERE p.book_id = ?
        ORDER BY c.order_index ASC, p.order_index ASC
        ''',
        [bookId],
      );
      final half = paragraphs.length ~/ 2;
      for (int i = half; i < paragraphs.length; i++) {
        final pid = paragraphs[i]['id'] as String;
        await db.delete('paragraphs', where: 'id = ?', whereArgs: [pid]);
        await db.delete('paragraph_fts', where: 'paragraph_id = ?', whereArgs: [pid]);
        await db.delete('index_progress', where: 'paragraph_id = ?', whereArgs: [pid]);
      }
      await db.update(
        'books',
        {
          'import_status': ImportPhase.writing,
          'indexed_paragraph_count': 0,
          'import_error': null,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );

      final beforeCount = await db.rawQuery(
        'SELECT COUNT(*) as cnt FROM paragraphs WHERE book_id = ?',
        [bookId],
      );
      final before = beforeCount.first['cnt'] as int;
      expect(before, half);

      // 恢复导入
      final resumed = await importService.resumeImport(bookId);
      expect(resumed.status, ImportStatus.success);

      final afterCount = await db.rawQuery(
        'SELECT COUNT(*) as cnt FROM paragraphs WHERE book_id = ?',
        [bookId],
      );
      final after = afterCount.first['cnt'] as int;
      expect(after, total);

      final book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, book.paragraphCount);
    });

    test('failed 书籍可以手动重试并完成', () async {
      final path = await writeLargeBook('retry.txt', 100 * 1024);
      final result = await importService.importBook(filePath: path, displayName: 'retry');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      await db.update(
        'books',
        {
          'import_status': ImportPhase.failed,
          'import_error': '模拟失败',
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );

      final retried = await libraryService.retryBookIndex(bookId);
      expect(retried, greaterThanOrEqualTo(0));

      final book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, book.paragraphCount);
    });

    test('非 ready 书籍不会进入搜索结果', () async {
      final path = await writeLargeBook('not_ready.txt', 100 * 1024);
      final result = await importService.importBook(filePath: path, displayName: 'not_ready');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      await db.update(
        'books',
        {'import_status': ImportPhase.writing, 'indexed_paragraph_count': 0},
        where: 'id = ?',
        whereArgs: [bookId],
      );
      // 删除索引，确保没有遗留命中
      await db.delete('paragraph_fts', where: 'book_id = ?', whereArgs: [bookId]);
      await db.delete('index_progress', where: 'book_id = ?', whereArgs: [bookId]);

      final hits = await searchService.search(query: '梁山好汉');
      expect(hits.where((h) => h.bookId == bookId).toList(), isEmpty);

      expect(await searchService.hasUnderMaintenanceBooks(), true);
    });

    test('启动时自动恢复未完成的导入', () async {
      final path = await writeLargeBook('auto_resume.txt', 100 * 1024);
      final result = await importService.importBook(filePath: path, displayName: 'auto_resume');
      expect(result.status, ImportStatus.success);
      final bookId = result.bookId!;

      final db = await AppDatabase().database;
      // 模拟崩溃：正文完整但索引只完成一半，状态为 indexing
      final allProgress = await db.query('index_progress', where: 'book_id = ?', whereArgs: [bookId]);
      final half = allProgress.length ~/ 2;
      for (int i = 0; i < half; i++) {
        final pid = allProgress[i]['paragraph_id'] as String;
        await db.delete('paragraph_fts', where: 'paragraph_id = ?', whereArgs: [pid]);
        await db.delete('index_progress', where: 'paragraph_id = ?', whereArgs: [pid]);
      }
      await db.update(
        'books',
        {
          'import_status': ImportPhase.indexing,
          'indexed_paragraph_count': allProgress.length - half,
        },
        where: 'id = ?',
        whereArgs: [bookId],
      );

      final resumedCount = await libraryService.resumeIncompleteImports();
      expect(resumedCount, 1);

      final book = await libraryService.getBook(bookId);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, book.paragraphCount);
    });
  });
}
