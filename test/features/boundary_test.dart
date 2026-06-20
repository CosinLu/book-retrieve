import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart' show gbk_bytes;
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/core/index/index_builder.dart';
import 'package:book_retrieve/core/parser/txt_parser.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/search/search_service.dart';
import 'package:book_retrieve/features/library/library_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_boundary_test_');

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

  group('Import boundary cases', () {
    late ImportService importService;
    late SearchService searchService;
    late LibraryService libraryService;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_boundary');
      importService = ImportService();
      searchService = SearchService();
      libraryService = LibraryService();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
      try { await testDir.delete(recursive: true); } catch (_) {}
    });

    Future<String> writeFile(String name, String content, {Encoding? encoding}) async {
      final file = File('${testDir.path}/$name');
      if (encoding != null) {
        await file.writeAsBytes(encoding.encode(content));
      } else {
        await file.writeAsString(content);
      }
      return file.path;
    }

    test('empty TXT file imports with zero paragraphs', () async {
      final path = await writeFile('empty.txt', '');
      final result = await importService.importBook(filePath: path, displayName: 'empty');

      expect(result.status, ImportStatus.success);
      expect(result.paragraphCount, 0);
      expect(result.indexedParagraphCount, 0);

      final hits = await searchService.search(query: ' anything ');
      expect(hits, isEmpty);
    });

    test('GBK encoded TXT imports and is searchable', () async {
      const content = '第一章 测试\n\n孙悟空大闹天宫。';
      final path = await writeFile('gbk.txt', content, encoding: gbk_bytes);

      final result = await importService.importBook(filePath: path, displayName: 'gbk');
      expect(result.status, ImportStatus.success);
      expect(result.paragraphCount, greaterThan(0));

      // 验证解码后文本正确，避免编码识别失败导致搜索不到
      final db = await AppDatabase().database;
      final rows = await db.query(
        'paragraphs',
        where: 'book_id = ?',
        whereArgs: [result.bookId],
      );
      final texts = rows.map((r) => r['text'] as String).join('\n');
      expect(texts, contains('孙悟空'),
          reason: 'GBK 解码后正文应包含「孙悟空」');

      final hits = await searchService.search(query: '孙悟空');
      expect(hits.length, greaterThan(0));
      expect(hits.first.bookTitle, 'gbk');
    });

    test('large file batches indexing and reports progress', () async {
      // 生成 250 段正文，触发 IndexBuilder 分批索引（defaultBatchSize = 200）
      final buffer = StringBuffer('第一章 批量\n\n');
      for (int i = 0; i < 250; i++) {
        buffer.writeln('这是第 ${i + 1} 段正文，包含关键字批量测试。');
        buffer.writeln();
      }
      final path = await writeFile('large.txt', buffer.toString());

      final phases = <String>[];
      final indexedCounts = <int>[];
      final result = await importService.importBook(
        filePath: path,
        displayName: 'large',
        onProgress: (progress) {
          phases.add(progress.phase);
          indexedCounts.add(progress.indexedParagraphs);
        },
      );

      expect(result.status, ImportStatus.success);
      expect(result.paragraphCount, 250);
      expect(result.indexedParagraphCount, 250);

      // 阶段必须包含复制、解析、写入、索引、完成
      expect(phases, contains(ImportPhase.copying));
      expect(phases, contains(ImportPhase.parsing));
      expect(phases, contains(ImportPhase.writing));
      expect(phases, contains(ImportPhase.indexing));
      expect(phases.last, ImportPhase.completed);

      // 索引阶段必须至少有一次进度推进到 200 以上
      expect(indexedCounts.any((c) => c >= 200), true,
          reason: '大批次索引应报告中间进度');

      final hits = await searchService.search(query: '批量测试');
      expect(hits.length, greaterThan(0));
    });

    test('unsupported format import is rejected', () async {
      final path = await writeFile('book.pdf', 'not a pdf');
      final result = await importService.importBook(filePath: path, displayName: 'book.pdf');

      expect(result.status, ImportStatus.failed);
      expect(result.errorMessage, isNotNull);
      expect(result.errorMessage, contains('不支持的文件类型'));
    });

    test('storage stats reflect imported book sizes', () async {
      final path = await writeFile('stats.txt', '第一章 统计\n\n这是一个用于统计大小的测试段落。');
      final importResult = await importService.importBook(filePath: path, displayName: 'stats');
      expect(importResult.status, ImportStatus.success);

      final stats = await libraryService.getStorageStats();
      expect(stats, isNotEmpty);

      final stat = stats.firstWhere((s) => s.title == 'stats');
      expect(stat.sourceFileBytes, greaterThan(0));
      expect(stat.parsedTextBytes, greaterThan(0));
      expect(stat.indexBytes, greaterThan(0));
      expect(stat.totalBytes, stat.sourceFileBytes + stat.parsedTextBytes + stat.indexBytes + stat.cacheBytes);

      // 删除后统计应清空
      await libraryService.deleteBook(stat.bookId);
      final afterDelete = await libraryService.getStorageStats();
      expect(afterDelete.any((s) => s.title == 'stats'), false);
    });

    test('resume indexing after interrupted import', () async {
      final buffer = StringBuffer('第一章 续建\n\n');
      for (int i = 0; i < 100; i++) {
        buffer.writeln('续建测试段落 ${i + 1}。');
        buffer.writeln();
      }
      final path = await writeFile('resume.txt', buffer.toString());

      // 模拟中断：只写入正文，不建索引
      final parser = TxtParser();
      final parsed = await parser.parse(path, displayName: 'resume');
      final db = await AppDatabase().database;
      const bookId = 'manual-resume-book-id';
      await db.transaction((txn) async {
        await txn.insert('books', {
          'id': bookId,
          'title': parsed.title,
          'file_type': 'txt',
          'source_path': path,
          'imported_at': DateTime.now().millisecondsSinceEpoch,
          'chapter_count': parsed.chapters.length,
          'paragraph_count': 0,
          'indexed_paragraph_count': 0,
          'storage_bytes': 0,
          'import_status': 'indexing',
          'import_error': null,
        });

        for (final chapter in parsed.chapters) {
          final chapterId = 'chapter-${chapter.order}';
          await txn.insert('chapters', {
            'id': chapterId,
            'book_id': bookId,
            'title': chapter.title,
            'order_index': chapter.order,
          });
          for (int i = 0; i < chapter.paragraphs.length; i++) {
            await txn.insert('paragraphs', {
              'id': 'p-${chapter.order}-$i',
              'book_id': bookId,
              'chapter_id': chapterId,
              'order_index': i,
              'text': chapter.paragraphs[i],
              'normalized_text': chapter.paragraphs[i],
            });
          }
        }
      });

      // 此时搜索不应返回结果（状态为 indexing）
      final beforeHits = await searchService.search(query: '续建测试');
      expect(beforeHits.any((h) => h.bookId == bookId), false);

      // 续建索引
      final indexBuilder = IndexBuilder();
      final indexed = await indexBuilder.resumeBookIndex(bookId);
      expect(indexed, 100);

      // 续建完成后应可搜索
      final afterHits = await searchService.search(query: '续建测试');
      expect(afterHits.any((h) => h.bookId == bookId), true);

      final book = await libraryService.getBook(bookId);
      expect(book, isNotNull);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, 100);
    });
  });
}
