import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/import/import_task_service.dart';
import 'package:book_retrieve/features/library/library_service.dart';
import 'package:book_retrieve/features/search/search_service.dart';
import '../test_helper.dart';

Future<void> _waitForTasks(ImportTaskService svc) async {
  while (svc.hasActiveTasks) {
    await Future.delayed(const Duration(milliseconds: 50));
  }
  // 再给一个事件循环，确保 _processLoop 已把最终状态写回
  await Future.delayed(Duration.zero);
}

String _writeBook(Directory dir, String name, String content) {
  final file = File('${dir.path}/$name');
  file.writeAsStringSync(content);
  return file.path;
}

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_task_test_');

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

  group('ImportTaskService', () {
    late ImportTaskService service;
    late LibraryService libraryService;
    late SearchService searchService;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      service = ImportTaskService();
      await service.resetForTests();
      libraryService = LibraryService();
      searchService = SearchService();
    });

    tearDown(() async {
      // 等待当前队列执行完毕后再清理，避免重置时还有异步任务在跑
      await _waitForTasks(service);
      await service.resetForTests();

      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
    });

    test('多个导入任务按顺序执行并全部完成', () async {
      final pathA = _writeBook(tempDir, 'book_a.txt', '第一章\n\n关键词阿尔法出现在这里。');
      final pathB = _writeBook(tempDir, 'book_b.txt', '第一章\n\n关键词贝塔出现在这里。');

      await service.enqueueImport(filePath: pathA, displayName: '书A');
      await service.enqueueImport(filePath: pathB, displayName: '书B');

      await _waitForTasks(service);

      final tasks = service.tasksNotifier.value;
      expect(tasks.length, 2);
      expect(tasks.every((t) => t.phase == ImportPhase.completed), true);

      final books = await libraryService.getAllBooks();
      expect(books.length, 2);
      expect(books.every((b) => b.importStatus == 'ready'), true);

      final hitsA = await searchService.search(query: '阿尔法');
      expect(hitsA.where((h) => h.bookTitle == '书A').length, greaterThan(0));

      final hitsB = await searchService.search(query: '贝塔');
      expect(hitsB.where((h) => h.bookTitle == '书B').length, greaterThan(0));
    });

    test('失败任务可以删除并清理半成品', () async {
      final badPath = _writeBook(tempDir, 'bad.pdf', 'this is not txt');
      await service.enqueueImport(filePath: badPath, displayName: 'bad.pdf');
      await _waitForTasks(service);

      final tasks = service.tasksNotifier.value;
      expect(tasks.length, 1);
      expect(tasks.first.phase, ImportPhase.failed);

      final beforeBooks = await libraryService.getAllBooks();
      final badBook = beforeBooks.where((b) => b.title == 'bad.pdf').firstOrNull;
      // 校验前可能还没有写入 books（因为扩展名校验在写入记录之前失败）
      if (badBook != null) {
        await service.removeTask(tasks.first.taskId);
        final afterBooks = await libraryService.getAllBooks();
        expect(afterBooks.where((b) => b.title == 'bad.pdf').length, 0);
      } else {
        // 即使无半成品，removeTask 也不能抛异常
        await service.removeTask(tasks.first.taskId);
        expect(service.tasksNotifier.value.length, 0);
      }
    });

    test('失败任务可以重试并成功', () async {
      final path = _writeBook(tempDir, 'retry_task.txt', '第一章\n\n重试测试关键词。');
      await service.enqueueImport(filePath: path, displayName: 'retry_task');
      await _waitForTasks(service);

      final firstTask = service.tasksNotifier.value.first;
      expect(firstTask.phase, ImportPhase.completed);

      // 手动把数据库状态改成 failed，模拟崩溃后的失败任务
      final db = await AppDatabase().database;
      await db.update(
        'books',
        {
          'import_status': ImportPhase.failed,
          'import_error': '模拟失败',
        },
        where: 'id = ?',
        whereArgs: [firstTask.bookId],
      );

      // 重置服务，让它从数据库恢复失败任务
      await service.resetForTests();
      await service.initialize();
      await _waitForTasks(service);

      final restored = service.tasksNotifier.value
          .firstWhere((t) => t.bookId == firstTask.bookId);
      expect(restored.phase, ImportPhase.failed);
      expect(restored.errorMessage, isNotNull);

      // 重试
      await service.retryTask(restored.taskId);
      await _waitForTasks(service);

      final retried = service.tasksNotifier.value
          .firstWhere((t) => t.bookId == firstTask.bookId);
      expect(retried.phase, ImportPhase.completed);

      final book = await libraryService.getBook(firstTask.bookId!);
      expect(book!.importStatus, 'ready');
      expect(book.indexedParagraphCount, book.paragraphCount);
    });

    test('导入中的书籍不参与搜索结果', () async {
      // 写入一本较大的书，确保任务不会瞬间完成
      final buffer = StringBuffer('第一章\n\n');
      for (int i = 0; i < 200; i++) {
        buffer.writeln('导入中测试段落 $i，包含唯一关键词 XYZ123。');
      }
      final path = _writeBook(tempDir, 'in_progress.txt', buffer.toString());

      await service.enqueueImport(filePath: path, displayName: 'in_progress');

      // 在任务完成前检查：等待书籍记录写入数据库（phase 至少 parsing）
      var attempts = 0;
      while (true) {
        final tasks = service.tasksNotifier.value;
        if (tasks.isNotEmpty &&
            tasks.first.phase != ImportPhase.pending &&
            tasks.first.phase != ImportPhase.copying) {
          break;
        }
        await Future.delayed(const Duration(milliseconds: 10));
        if (++attempts > 200) break;
      }

      final task = service.tasksNotifier.value.first;
      expect(task.isActive || task.isTerminal, true);

      if (task.phase != ImportPhase.completed) {
        final books = await libraryService.getAllBooks();
        expect(books.where((b) => b.title == 'in_progress').length, 1);
        final hits = await searchService.search(query: 'XYZ123');
        expect(hits.where((h) => h.bookTitle == 'in_progress').length, 0);
        expect(await searchService.hasUnderMaintenanceBooks(), true);
      }

      await _waitForTasks(service);

      // 完成后应能搜索到
      final finalHits = await searchService.search(query: 'XYZ123');
      expect(finalHits.where((h) => h.bookTitle == 'in_progress').length, greaterThan(0));
    });

    test('取消页面监听后任务仍会继续执行', () async {
      var listenerCalls = 0;
      void listener() => listenerCalls++;

      service.tasksNotifier.addListener(listener);

      final path = _writeBook(tempDir, 'no_listener.txt', '第一章\n\n监听测试。');
      await service.enqueueImport(filePath: path, displayName: 'no_listener');

      // 模拟页面 dispose：立即移除监听
      service.tasksNotifier.removeListener(listener);

      await _waitForTasks(service);

      final task = service.tasksNotifier.value.first;
      expect(task.phase, ImportPhase.completed);

      final book = await libraryService.getBook(task.bookId!);
      expect(book!.importStatus, 'ready');
    });

    test('某一本导入抛异常不会阻塞后续任务', timeout: const Timeout(Duration(minutes: 1)), () async {
      service.setImportServiceForTests(_ThrowingOnSecondImportService());

      final pathA = _writeBook(tempDir, 'book_a.txt', '第一章\n\n书A关键词。');
      final pathB = _writeBook(tempDir, 'book_b.txt', '第一章\n\n书B关键词。');
      final pathC = _writeBook(tempDir, 'book_c.txt', '第一章\n\n书C关键词。');

      final result1 = await service.enqueueImport(filePath: pathA, displayName: '书A');
      expect(result1.type, DuplicateType.none);
      final result2 = await service.enqueueImport(filePath: pathB, displayName: '书B');
      expect(result2.type, DuplicateType.none);
      final result3 = await service.enqueueImport(filePath: pathC, displayName: '书C');
      expect(result3.type, DuplicateType.none);

      await _waitForTasks(service);

      final task1 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result1.taskId);
      final task2 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result2.taskId);
      final task3 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result3.taskId);

      expect(task1.phase, ImportPhase.completed);
      expect(task2.phase, ImportPhase.failed);
      expect(task3.phase, ImportPhase.completed);
    });

    test('单本解析超时后标记失败，后续任务继续执行', timeout: const Timeout(Duration(minutes: 2)), () async {
      // 使用真实 ImportService，但把解析超时设得很短，让大文件解析触发 Timeout。
      final realImport = ImportService();
      realImport.parseTimeoutForTests = const Duration(milliseconds: 10);
      service.setImportServiceForTests(realImport);

      final bigPath = await _writeLargeBook(tempDir, 'timeout.txt', '超时测试', 1024 * 1024);
      final smallPath = _writeBook(tempDir, 'after_timeout.txt', '第一章\n\n后续任务关键词。');

      final result1 = await service.enqueueImport(filePath: bigPath, displayName: '会超时');
      expect(result1.type, DuplicateType.none);
      final result2 = await service.enqueueImport(filePath: smallPath, displayName: '后续任务');
      expect(result2.type, DuplicateType.none);

      await _waitForTasks(service);

      final task1 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result1.taskId);
      final task2 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result2.taskId);

      expect(task1.phase, ImportPhase.failed);
      expect(task1.errorMessage, contains('解析超时'));
      expect(task2.phase, ImportPhase.completed);
    });

  });
}

Future<String> _writeLargeBook(
  Directory dir,
  String name,
  String keyword,
  int targetBytes,
) async {
  final file = File('${dir.path}/$name');
  final buffer = StringBuffer();
  buffer.writeln('第一章');
  buffer.writeln();

  final segment = '这是测试内容，包含关键词 $keyword ，用于连续导入大文件压力测试。';
  final paragraph = segment * 10;
  final paragraphBytes = paragraph.length * 3 + 2;

  var written = 0;
  while (written < targetBytes) {
    buffer.writeln(paragraph);
    buffer.writeln();
    written += paragraphBytes;
  }

  await file.writeAsString(buffer.toString(), flush: true);
  return file.path;
}

/// 模拟第二本导入抛出异常的 ImportService。
class _ThrowingOnSecondImportService extends ImportService {
  int _count = 0;

  @override
  Future<ImportBookResult> importBook({
    required String filePath,
    String? displayName,
    String? fileType,
    String? bookId,
    String? fileHash,
    void Function(ImportProgress progress)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    _count++;
    if (_count == 2) {
      throw Exception('模拟导入异常');
    }
    return ImportBookResult(
      bookId: bookId,
      status: ImportStatus.success,
      paragraphCount: 1,
      indexedParagraphCount: 1,
    );
  }
}


