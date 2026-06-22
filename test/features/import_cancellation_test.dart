import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/core/exceptions/import_canceled_exception.dart';
import 'package:book_retrieve/core/index/text_normalizer.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/import/import_task_service.dart';
import 'package:uuid/uuid.dart';
import '../test_helper.dart';

Future<void> _waitForTasks(ImportTaskService svc) async {
  while (svc.hasActiveTasks) {
    await Future.delayed(const Duration(milliseconds: 50));
  }
  await Future.delayed(Duration.zero);
}

Future<void> _waitForPhase(ImportTaskService svc, String taskId, String phase) async {
  final completer = Completer<void>();
  void listener() {
    final task = svc.tasksNotifier.value.cast<ImportTask?>().firstWhere(
          (t) => t?.taskId == taskId,
          orElse: () => null,
        );
    if (task == null || task.phase == phase || task.isTerminal) {
      completer.complete();
    }
  }
  svc.tasksNotifier.addListener(listener);
  listener();
  await completer.future;
  svc.tasksNotifier.removeListener(listener);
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

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_cancel_test_');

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

  group('ImportTaskService cancellation', () {
    late ImportTaskService service;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('paragraph_fts');
      await db.delete('index_progress');
      await db.delete('paragraphs');
      await db.delete('chapters');
      await db.delete('books');

      service = ImportTaskService();
      await service.resetForTests();
    });

    tearDown(() async {
      await _waitForTasks(service);
      await service.resetForTests();

      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
    });

    test('取消等待中的任务会移除任务并继续后续任务', timeout: const Timeout(Duration(seconds: 10)), () async {
      service.setImportServiceForTests(_ImmediateSuccessImportService());

      final pathA = _writeBook(tempDir, 'pending_a.txt', '第一章\n\n等待中。');
      final pathB = _writeBook(tempDir, 'pending_b.txt', '第一章\n\n后续任务。');

      final result1 = await service.enqueueImport(filePath: pathA, displayName: '执行中');
      expect(result1.type, DuplicateType.none);
      final result2 = await service.enqueueImport(filePath: pathB, displayName: '等待中');
      expect(result2.type, DuplicateType.none);

      await service.cancelTask(result2.taskId!);

      await _waitForTasks(service);

      final task2 = service.tasksNotifier.value.cast<ImportTask?>().firstWhere(
            (t) => t?.taskId == result2.taskId!,
            orElse: () => null,
          );
      expect(task2, isNull);

      final task1 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result1.taskId!);
      expect(task1.phase, ImportPhase.completed);
    });

    test('取消 writing 中任务会清理 DB 和源文件', timeout: const Timeout(Duration(seconds: 10)), () async {
      service.setImportServiceForTests(_CancelInWritingService());

      final path = _writeBook(tempDir, 'cancel_writing.txt', '第一章\n\n取消测试。');
      final result = await service.enqueueImport(filePath: path, displayName: '取消writing');
      expect(result.type, DuplicateType.none);

      await _waitForPhase(service, result.taskId!, ImportPhase.writing);
      await service.cancelTask(result.taskId!);
      await _waitForTasks(service);

      final task = service.tasksNotifier.value.firstWhere((t) => t.taskId == result.taskId!);
      expect(task.phase, ImportPhase.canceled);
      expect(task.bookId, isNotNull);

      final db = await AppDatabase().database;
      final bookId = task.bookId!;
      expect((await db.query('books', where: 'id = ?', whereArgs: [bookId])).isEmpty, true);
      expect((await db.query('chapters', where: 'book_id = ?', whereArgs: [bookId])).isEmpty, true);
      expect((await db.query('paragraphs', where: 'book_id = ?', whereArgs: [bookId])).isEmpty, true);
      expect((await db.query('paragraph_fts', where: 'book_id = ?', whereArgs: [bookId])).isEmpty, true);
      expect((await db.query('index_progress', where: 'book_id = ?', whereArgs: [bookId])).isEmpty, true);

      final docs = await getApplicationDocumentsDirectory();
      final sourceFile = File(p.join(docs.path, 'books', '$bookId.txt'));
      expect(await sourceFile.exists(), false);
    });

    test('取消 writing 中任务后队列继续处理下一本', timeout: const Timeout(Duration(seconds: 10)), () async {
      service.setImportServiceForTests(_HangAtPhaseService(ImportPhase.writing));

      final pathA = _writeBook(tempDir, 'cancel_writing_a.txt', '第一章\n\n取消测试。');
      final pathB = _writeBook(tempDir, 'cancel_writing_b.txt', '第一章\n\n后续任务。');

      final result1 = await service.enqueueImport(filePath: pathA, displayName: '取消writing');
      expect(result1.type, DuplicateType.none);

      await _waitForPhase(service, result1.taskId!, ImportPhase.writing);
      await service.cancelTask(result1.taskId!);

      // 第二本使用快速成功的服务，验证队列继续。
      service.setImportServiceForTests(_ImmediateSuccessImportService());
      final result2 = await service.enqueueImport(filePath: pathB, displayName: '后续任务');
      expect(result2.type, DuplicateType.none);

      await _waitForTasks(service);

      final task1 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result1.taskId!);
      expect(task1.phase, ImportPhase.canceled);

      final task2 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result2.taskId!);
      expect(task2.phase, ImportPhase.completed);
    });

    test('取消 parsing 中任务会标记为 canceled', timeout: const Timeout(Duration(seconds: 10)), () async {
      service.setImportServiceForTests(_HangAtPhaseService(ImportPhase.parsing));

      final path = _writeBook(tempDir, 'cancel_parsing.txt', '第一章\n\n取消测试。');
      final result = await service.enqueueImport(filePath: path, displayName: '取消parsing');
      expect(result.type, DuplicateType.none);

      await _waitForPhase(service, result.taskId!, ImportPhase.parsing);
      await service.cancelTask(result.taskId!);
      await _waitForTasks(service);

      final task = service.tasksNotifier.value.firstWhere((t) => t.taskId == result.taskId!);
      expect(task.phase, ImportPhase.canceled);
    });

    test('取消 indexing 中任务会标记为 canceled', timeout: const Timeout(Duration(seconds: 10)), () async {
      service.setImportServiceForTests(_HangAtPhaseService(ImportPhase.indexing));

      final path = _writeBook(tempDir, 'cancel_indexing.txt', '第一章\n\n取消测试。');
      final result = await service.enqueueImport(filePath: path, displayName: '取消indexing');
      expect(result.type, DuplicateType.none);

      await _waitForPhase(service, result.taskId!, ImportPhase.indexing);
      await service.cancelTask(result.taskId!);
      await _waitForTasks(service);

      final task = service.tasksNotifier.value.firstWhere((t) => t.taskId == result.taskId!);
      expect(task.phase, ImportPhase.canceled);
    });

    test('对已取消任务重复调用 cancelTask 不会报错', timeout: const Timeout(Duration(seconds: 10)), () async {
      service.setImportServiceForTests(_HangAtPhaseService(ImportPhase.writing));

      final path = _writeBook(tempDir, 'cancel_idempotent.txt', '第一章\n\n幂等测试。');
      final result = await service.enqueueImport(filePath: path, displayName: '幂等测试');
      expect(result.type, DuplicateType.none);

      await _waitForPhase(service, result.taskId!, ImportPhase.writing);
      await service.cancelTask(result.taskId!);
      await service.cancelTask(result.taskId!);
      await _waitForTasks(service);
      await service.cancelTask(result.taskId!);

      final task = service.tasksNotifier.value.firstWhere((t) => t.taskId == result.taskId!);
      expect(task.phase, ImportPhase.canceled);
    });

    test('parsing 中取消会清理半成品并继续后续任务', timeout: const Timeout(Duration(minutes: 2)), () async {
      // 恢复真实 ImportService；前面的测试可能注入了 mock service。
      service.setImportServiceForTests(ImportService());

      // 使用真实 ImportService，构造一本足够大的书，确保解析需要一段时间。
      final largeFile = File('${tempDir.path}/cancel_parsing_large.txt');
      final sb = StringBuffer();
      const line = '这是测试文本，用于验证 parsing 阶段取消后不会写库。';
      while (sb.length * 3 < 2 * 1024 * 1024) {
        sb.writeln(line);
      }
      largeFile.writeAsStringSync(sb.toString());

      final result1 = await service.enqueueImport(
        filePath: largeFile.path,
        displayName: 'parsing取消大书',
      );
      expect(result1.type, DuplicateType.none);

      // 等待任务确实进入 parsing 阶段且已有进度。
      var attempts = 0;
      while (true) {
        final task = service.tasksNotifier.value.cast<ImportTask?>().firstWhere(
              (t) => t?.taskId == result1.taskId!,
              orElse: () => null,
            );
        if (task != null &&
            task.phase == ImportPhase.parsing &&
            task.processedUnits > 0) {
          break;
        }
        await Future.delayed(const Duration(milliseconds: 20));
        if (++attempts > 500) break;
      }

      await service.cancelTask(result1.taskId!);

      // 排队第二本，验证队列继续。
      final pathB = _writeBook(tempDir, 'after_cancel.txt', '第一章\n\n后续任务。');
      final result2 = await service.enqueueImport(filePath: pathB, displayName: '后续任务');
      expect(result2.type, DuplicateType.none);

      await _waitForTasks(service);

      final task1 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result1.taskId!);
      expect(task1.phase, ImportPhase.canceled);

      final task2 = service.tasksNotifier.value.firstWhere((t) => t.taskId == result2.taskId!);
      expect(task2.phase, ImportPhase.completed);

      // 验证第一本没有写入数据库。
      final db = await AppDatabase().database;
      final bookRows = await db.query('books', where: 'title = ?', whereArgs: ['parsing取消大书']);
      expect(bookRows.isEmpty, true);
    });
  });
}

/// 模拟快速成功导入的 ImportService，每个任务在 copying 阶段短暂停留，
/// 便于测试在 pending 状态取消任务。
class _ImmediateSuccessImportService extends ImportService {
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
    onProgress?.call(const ImportProgress(phase: ImportPhase.copying));
    await Future.delayed(const Duration(milliseconds: 50));
    onProgress?.call(const ImportProgress(
      phase: ImportPhase.completed,
      totalParagraphs: 1,
      indexedParagraphs: 1,
    ));
    return ImportBookResult(
      bookId: bookId,
      status: ImportStatus.success,
      paragraphCount: 1,
      indexedParagraphCount: 1,
    );
  }
}

/// 模拟到达指定阶段后挂起等待取消的 ImportService。
class _HangAtPhaseService extends ImportService {
  final String hangPhase;

  _HangAtPhaseService(this.hangPhase);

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
    onProgress?.call(ImportProgress(
      phase: hangPhase,
      totalParagraphs: hangPhase == ImportPhase.parsing ? 0 : 1,
      indexedParagraphs: 0,
    ));

    while (true) {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
      await Future.delayed(const Duration(milliseconds: 30));
    }
  }
}

/// 模拟 writing 阶段写入部分数据后等待取消的 ImportService。
class _CancelInWritingService extends ImportService {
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
    final db = await AppDatabase().database;
    final effectiveBookId = bookId ?? const Uuid().v4();

    final docs = await getApplicationDocumentsDirectory();
    final booksDir = Directory(p.join(docs.path, 'books'));
    await booksDir.create(recursive: true);
    final destPath = p.join(booksDir.path, '$effectiveBookId.txt');
    await File(filePath).copy(destPath);
    final size = await File(destPath).length();

    await db.insert('books', {
      'id': effectiveBookId,
      'title': displayName ?? 'test',
      'author': null,
      'file_type': 'txt',
      'source_path': destPath,
      'imported_at': DateTime.now().millisecondsSinceEpoch,
      'chapter_count': 1,
      'paragraph_count': 1,
      'indexed_paragraph_count': 0,
      'storage_bytes': size,
      'import_status': ImportPhase.writing,
      'import_error': null,
      'normalizer_version': TextNormalizer.version,
    });

    final chapterId = '${effectiveBookId}_c0';
    await db.insert('chapters', {
      'id': chapterId,
      'book_id': effectiveBookId,
      'title': '第一章',
      'order_index': 0,
      'source_location': 0,
    });

    final paragraphId = '${effectiveBookId}_c0_p0';
    await db.insert('paragraphs', {
      'id': paragraphId,
      'book_id': effectiveBookId,
      'chapter_id': chapterId,
      'order_index': 0,
      'text': '测试内容',
      'normalized_text': '测试内容',
    });
    await db.insert('paragraph_fts', {
      'paragraph_id': paragraphId,
      'book_id': effectiveBookId,
      'chapter_id': chapterId,
      'normalized_text': '测试内容',
      'ngram_text': '测试 试内 内容',
    });
    await db.insert('index_progress', {
      'paragraph_id': paragraphId,
      'book_id': effectiveBookId,
      'indexed_at': DateTime.now().millisecondsSinceEpoch,
    });

    onProgress?.call(const ImportProgress(
      phase: ImportPhase.writing,
      totalParagraphs: 1,
      indexedParagraphs: 0,
    ));

    while (true) {
      if (shouldCancel?.call() ?? false) {
        throw const ImportCanceledException();
      }
      await Future.delayed(const Duration(milliseconds: 30));
    }
  }
}
