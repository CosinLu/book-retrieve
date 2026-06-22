import 'dart:async';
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
  await Future.delayed(Duration.zero);
}

Future<String> _writeLargeBook(
  Directory dir,
  String name,
  String keyword,
  int targetBytes,
) async {
  final file = File('${dir.path}/$name');
  final sink = file.openWrite();
  // 章节标题，让 parser 识别为一章
  sink.writeln('第一章');
  sink.writeln();

  // 每段约 500 字符，段落之间空行分隔，避免 parser 把多行合并成一段。
  final segment = '这是测试内容，包含关键词 $keyword ，用于连续导入大文件压力测试。';
  final paragraph = segment * 10;
  final paragraphBytes = paragraph.length * 3 + 2; // 中文字符按 UTF-8 约 3 字节估算

  var written = 0;
  while (written < targetBytes) {
    sink.writeln(paragraph);
    sink.writeln();
    written += paragraphBytes;
  }

  await sink.close();
  return file.path;
}

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp
        .createTemp('book_retrieve_consecutive_large_test_');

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

  group('Consecutive large TXT imports', () {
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
      await _waitForTasks(service);
      await service.resetForTests();

      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try {
        await File(dbPath).delete();
      } catch (_) {}
    });

    test('连续导入两本 2MB+ TXT，通知次数受控且全部完成', timeout: const Timeout(Duration(minutes: 4)), () async {
      final pathA = await _writeLargeBook(
        tempDir,
        'book_a.txt',
        '连续导入关键词甲',
        2 * 1024 * 1024,
      );
      final pathB = await _writeLargeBook(
        tempDir,
        'book_b.txt',
        '连续导入关键词乙',
        2 * 1024 * 1024,
      );

      var notifyCount = 0;
      void listener() => notifyCount++;
      service.tasksNotifier.addListener(listener);

      // 记录执行过程中的阶段快照，用于验证第一本完成后第二本进入执行。
      final phaseSnapshots = <List<String>>[];
      final snapshotTimer = Timer.periodic(
        const Duration(milliseconds: 300),
        (_) => phaseSnapshots.add(
          service.tasksNotifier.value.map((t) => t.phase).toList(),
        ),
      );

      final resultA = await service.enqueueImport(
        filePath: pathA,
        displayName: '大书甲',
      );
      expect(resultA.type, DuplicateType.none);
      final resultB = await service.enqueueImport(
        filePath: pathB,
        displayName: '大书乙',
      );
      expect(resultB.type, DuplicateType.none);

      await _waitForTasks(service);

      snapshotTimer.cancel();
      service.tasksNotifier.removeListener(listener);

      final tasks = service.tasksNotifier.value;
      final taskA = tasks.firstWhere((t) => t.taskId == resultA.taskId);
      final taskB = tasks.firstWhere((t) => t.taskId == resultB.taskId);

      expect(taskA.phase, ImportPhase.completed);
      expect(taskB.phase, ImportPhase.completed);

      // 验证存在某个时刻：第一本已完成，第二本正在执行（非 pending）。
      final sawOverlap = phaseSnapshots.any((snapshot) {
        final phases = snapshot;
        if (phases.length < 2) return false;
        final first = phases[0];
        final second = phases[1];
        return (first == ImportPhase.completed || first == ImportPhase.failed) &&
            second != ImportPhase.pending &&
            second != ImportPhase.completed &&
            second != ImportPhase.failed;
      });
      expect(sawOverlap, isTrue,
          reason: '应出现第一本完成、第二本正在执行的阶段重叠');

      final books = await libraryService.getAllBooks();
      expect(books.where((b) => b.title == '大书甲').length, 1);
      expect(books.where((b) => b.title == '大书乙').length, 1);
      expect(books.every((b) => b.importStatus == 'ready'), isTrue);

      final hitsA = await searchService.search(query: '连续导入关键词甲');
      expect(
        hitsA.where((h) => h.bookTitle == '大书甲').length,
        greaterThan(0),
      );

      final hitsB = await searchService.search(query: '连续导入关键词乙');
      expect(
        hitsB.where((h) => h.bookTitle == '大书乙').length,
        greaterThan(0),
      );

      // 每本书约 4000 段，2% 阈值约 80 次进度通知，加上 phase 切换约 5 次。
      // 允许较大余量，但绝不能随段落数线性增长。
      expect(notifyCount, lessThan(250),
          reason: 'tasksNotifier 通知次数应受控，不能随段落数线性暴涨');
    });

  });
}
