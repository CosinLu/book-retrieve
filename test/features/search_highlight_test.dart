import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/search/search_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_search_test_');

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

  group('Search highlight and ranking', () {
    late ImportService importService;
    late SearchService searchService;
    late Directory testDir;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      testDir = await Directory.systemTemp.createTemp('book_retrieve_search');
      importService = ImportService();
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

    Future<String> writeFile(String name, String content) async {
      final file = File('${testDir.path}/$name');
      await file.writeAsString(content);
      return file.path;
    }

    test('搜索"秋霜杀草"返回完整命中结果并高亮完整词', () async {
      final path = await writeFile('exact_match.txt', '''
第一章 秋霜杀草

今日秋霜杀草，万物凋零。

第二章 其他

这是其他内容。
''');
      final result = await importService.importBook(filePath: path, displayName: 'exact_match');
      expect(result.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      expect(hits.length, greaterThan(0));

      final firstHit = hits.first;
      expect(firstHit.snippet, contains('秋霜杀草'));
      expect(firstHit.highlightRanges, isNotEmpty);

      // 高亮范围必须覆盖完整"秋霜杀草"
      final hasFullHighlight = firstHit.highlightRanges.any((r) {
        final highlighted = firstHit.snippet.substring(r.start, r.end);
        return highlighted.contains('秋霜杀草');
      });
      expect(hasFullHighlight, true,
        reason: '第一条结果应高亮完整"秋霜杀草"');
    });

    test('搜索"秋霜杀草"在只含"秋霜"的文本中不返回', () async {
      final path = await writeFile('partial_match.txt', '''
第一章 秋霜

今日秋霜降临，天气变冷。

第二章 其他

这是其他内容。
''');
      final result = await importService.importBook(filePath: path, displayName: 'partial_match');
      expect(result.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      // 只含"秋霜"的文本不应被返回
      final hasPartialMatch = hits.any((h) => h.bookTitle == 'partial_match');
      expect(hasPartialMatch, false,
        reason: '只含"秋霜"的文本不应被召回');
    });

    test('搜索"秋霜杀草"在零散单字文本中不应返回', () async {
      final path = await writeFile('scattered.txt', '''
第一章 零散

秋天到了。霜降了。杀人了。草地黄了。

第二章 其他

这是其他内容。
''');
      final result = await importService.importBook(filePath: path, displayName: 'scattered');
      expect(result.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      // 零散单字不应被召回
      final hasScatteredMatch = hits.any((h) => h.bookTitle == 'scattered');
      expect(hasScatteredMatch, false,
        reason: '零散单字"秋""霜""杀""草"不应被召回');
    });

    test('搜索结果中不允许出现没有任何高亮的结果', () async {
      final path = await writeFile('multi_chapter.txt', '''
第一章 秋霜杀草

今日秋霜杀草，万物凋零。

第二章 秋霜

今日秋霜降临。

第三章 其他

这是其他内容。
''');
      final result = await importService.importBook(filePath: path, displayName: 'multi_chapter');
      expect(result.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      expect(hits, isNotEmpty);

      for (final hit in hits) {
        expect(hit.highlightRanges, isNotEmpty,
          reason: '搜索结果必须至少有一个高亮范围');
      }
    });

    test('只返回完整短语命中的结果，部分匹配不返回', () async {
      // 书1：只含"秋霜"
      final path1 = await writeFile('book_partial.txt', '''
第一章 秋霜

今日秋霜降临，天气变冷。
''');
      // 书2：含完整"秋霜杀草"
      final path2 = await writeFile('book_exact.txt', '''
第一章 秋霜杀草

今日秋霜杀草，万物凋零。
''');

      final r1 = await importService.importBook(filePath: path1, displayName: 'book_partial');
      final r2 = await importService.importBook(filePath: path2, displayName: 'book_exact');
      expect(r1.status, ImportStatus.success);
      expect(r2.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      // 只返回完整命中的书
      expect(hits.any((h) => h.bookTitle == 'book_exact'), true,
        reason: '应找到完整命中的书');
      expect(hits.any((h) => h.bookTitle == 'book_partial'), false,
        reason: '不应返回只含部分匹配的书');
    });

    test('含3-gram但不完整匹配的书不返回', () async {
      // 书1：含"秋霜"(2-gram)
      final path1 = await writeFile('book_2gram.txt', '''
第一章 秋霜

今日秋霜降临。
''');
      // 书2：含"秋霜杀"(3-gram)但不完整匹配"秋霜杀草"
      final path2 = await writeFile('book_3gram.txt', '''
第一章 秋霜杀

今日秋霜杀万物。
''');

      final r1 = await importService.importBook(filePath: path1, displayName: 'book_2gram');
      final r2 = await importService.importBook(filePath: path2, displayName: 'book_3gram');
      expect(r1.status, ImportStatus.success);
      expect(r2.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      // 两本书都不含完整"秋霜杀草"，不应返回
      expect(hits.any((h) => h.bookTitle == 'book_2gram'), false,
        reason: '含2-gram但不完整匹配的书不应返回');
      expect(hits.any((h) => h.bookTitle == 'book_3gram'), false,
        reason: '含3-gram但不完整匹配的书不应返回');
    });

    test('搜索结果 snippet 必须包含可解释的命中内容', () async {
      final path = await writeFile('explainable.txt', '''
第一章 秋霜杀草

今日秋霜杀草，万物凋零。这是很长的正文段落，包含了很多其他的文字内容，只是为了测试 snippet 的提取是否正确。

第二章 秋霜

今日秋霜降临，天气变冷。这也是一个很长的段落，有很多其他文字。
''');
      final result = await importService.importBook(filePath: path, displayName: 'explainable');
      expect(result.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      expect(hits, isNotEmpty);

      for (final hit in hits) {
        // snippet 中必须包含至少一个高亮词
        final hasHighlightedText = hit.highlightRanges.any((r) {
          final text = hit.snippet.substring(r.start, r.end);
          return text.isNotEmpty;
        });
        expect(hasHighlightedText, true,
          reason: 'snippet 中必须包含高亮文本');
      }
    });

    test('繁体文本中搜索简体词应返回并高亮原文', () async {
      final path = await writeFile('traditional.txt', '''
第一章 秋霜殺草

今日秋霜殺草，萬物凋零。
''');
      final result = await importService.importBook(filePath: path, displayName: 'traditional');
      expect(result.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      expect(hits.length, greaterThan(0),
        reason: '繁体文本应通过简繁归一化被命中');

      final firstHit = hits.first;
      // 高亮应显示原文中的繁体对应词
      final hasTraditionalHighlight = firstHit.highlightRanges.any((r) {
        final highlighted = firstHit.snippet.substring(r.start, r.end);
        return highlighted.contains('秋霜殺草');
      });
      expect(hasTraditionalHighlight, true,
        reason: '高亮应显示原文中的繁体"秋霜殺草"');
    });

    test('异体文本中用规范字搜索应返回并高亮原文', () async {
      final path = await writeFile('variant.txt', '''
第一章 秋霜杀艸

今日秋霜杀艸，万物凋零。
''');
      final result = await importService.importBook(filePath: path, displayName: 'variant');
      expect(result.status, ImportStatus.success);

      final hits = await searchService.search(query: '秋霜杀草');
      expect(hits.any((h) => h.bookTitle == 'variant'), true,
        reason: '异体"艸"应被归一化为"草"，规范 query 应命中');

      final hit = hits.firstWhere((h) => h.bookTitle == 'variant');
      final hasVariantHighlight = hit.highlightRanges.any((r) {
        final highlighted = hit.snippet.substring(r.start, r.end);
        return highlighted.contains('艸');
      });
      expect(hasVariantHighlight, true,
        reason: '高亮应显示原文中的异体字"艸"');
    });
  });
}
