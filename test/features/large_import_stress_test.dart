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

Future<String> _writeStressBook(
  Directory dir,
  String name,
  String keyword,
  int targetBytes,
) async {
  final file = File('${dir.path}/$name');
  final sink = file.openWrite();

  // 第一章标题
  sink.writeln('第一章 压力测试');
  sink.writeln();

  // 普通段落：每段约 500 字符，段落之间空行分隔
  final segment = '这是测试内容，包含关键词 $keyword ，用于大文件压力测试。';
  final paragraph = segment * 10; // 约 500 字
  final paragraphBytes = paragraph.length * 3 + 2;

  var written = 0;
  while (written < targetBytes) {
    sink.writeln(paragraph);
    sink.writeln();
    written += paragraphBytes;
  }

  // 第二章：包含一个超长段落（无换行，>2000 字）
  sink.writeln('第二章 超长段落');
  sink.writeln();
  // 超长段落：4000 字，无换行，测试 TxtParser 的 fallback 切分
  final longParagraph = segment * 80; // 约 4000 字
  sink.write(longParagraph); // 注意：writeln 会在末尾加换行，但这里用 write 确保没有内部换行
  sink.writeln(); // 末尾一个换行，让 parser 识别为段落结束
  sink.writeln();

  // 第三章：普通段落
  sink.writeln('第三章 普通章节');
  sink.writeln();
  for (var i = 0; i < 5; i++) {
    sink.writeln(paragraph);
    sink.writeln();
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
        .createTemp('book_retrieve_stress_test_');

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

  group(
    'Large import stress test (logical verification, NOT real-device performance test)',
    () {
      late ImportTaskService service;
      late LibraryService libraryService;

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

      // 超时 5 分钟：5MB 文件在桌面测试环境约 1-2 分钟。
      test(
        '连续导入两本 5MB+ TXT（含超长段落），任务全部完成，无残留超长段落',
        timeout: const Timeout(Duration(minutes: 5)),
        () async {
          final pathA = await _writeStressBook(
            tempDir,
            'stress_a.txt',
            '压力测试关键词甲',
            5 * 1024 * 1024,
          );
          final pathB = await _writeStressBook(
            tempDir,
            'stress_b.txt',
            '压力测试关键词乙',
            5 * 1024 * 1024,
          );

          final resultA = await service.enqueueImport(
            filePath: pathA,
            displayName: '压力书甲',
          );
          expect(resultA.type, DuplicateType.none);
          final resultB = await service.enqueueImport(
            filePath: pathB,
            displayName: '压力书乙',
          );
          expect(resultB.type, DuplicateType.none);

          // 模拟导入期间「切换页面」：定期查询任务状态
          // 非真机性能验收：桌面测试无法验证帧率，只能验证逻辑不阻塞。
          final pageSwitchLog = <String>[];
          final pageSwitchTimer = Timer.periodic(
            const Duration(milliseconds: 500),
            (_) {
              final tasks = service.tasksNotifier.value;
              for (final t in tasks) {
                pageSwitchLog.add(
                  '${DateTime.now().millisecondsSinceEpoch}: ${t.fileName} ${t.phase} ${t.processedParagraphs}/${t.totalParagraphs}',
                );
              }
            },
          );

          await _waitForTasks(service);

          pageSwitchTimer.cancel();

          // 验证：任务最终完成
          final tasks = service.tasksNotifier.value;
          final taskA = tasks.firstWhere((t) => t.taskId == resultA.taskId);
          final taskB = tasks.firstWhere((t) => t.taskId == resultB.taskId);

          expect(taskA.phase, ImportPhase.completed,
              reason: '压力书甲应完成导入');
          expect(taskB.phase, ImportPhase.completed,
              reason: '压力书乙应完成导入');

          // 验证：数据库状态正确
          final books = await libraryService.getAllBooks();
          expect(books.length, 2);
          expect(books.every((b) => b.importStatus == 'ready'), isTrue);

          // 验证：所有段落长度不超过 2000 字（TxtParser 超长段落切分生效）
          final db = await AppDatabase().database;
          final paragraphRows = await db.rawQuery(
            'SELECT MAX(LENGTH(text)) as max_len FROM paragraphs',
          );
          final maxLen = paragraphRows.first['max_len'] as int? ?? 0;
          expect(maxLen, lessThanOrEqualTo(2000),
              reason: '所有段落长度应不超过 2000 字（超长段落被切分）');

          // 验证：搜索可命中
          // 由于搜索在桌面测试中使用 fts4，可能需要完整索引完成
          final hitsA = await SearchService().search(query: '压力测试关键词甲');
          final hitsB = await SearchService().search(query: '压力测试关键词乙');
          expect(hitsA.isNotEmpty, isTrue, reason: '应能搜索到压力书甲');
          expect(hitsB.isNotEmpty, isTrue, reason: '应能搜索到压力书乙');

          // 验证：页面切换日志非空，说明任务持续有进度更新
          expect(pageSwitchLog.length, greaterThan(10),
              reason: '导入期间应持续有进度更新');
        },
      );
    },
  );
}
