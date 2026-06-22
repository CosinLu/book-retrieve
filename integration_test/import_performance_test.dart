import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:book_retrieve/app/app.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/features/import/import_page.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/import/import_task_service.dart';
import 'package:book_retrieve/features/library/library_page.dart';
import 'package:book_retrieve/features/search/search_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 在 iOS / Android 模拟器或真机上执行连续大文件导入，并记录：
///   - 两本书各阶段耗时
///   - UI 通知次数
///   - 进程 RSS 内存峰值
///   - 第二本处于解析/写入/索引阶段时，底部三个页签是否仍可切换
///
/// 该测试直接驱动真实 App，不依赖文件选择器 UI，因此可稳定复现。
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets(
    '连续导入两本 2MB+ TXT 时 App 响应性与性能验证',
    timeout: const Timeout(Duration(minutes: 8)),
    (WidgetTester tester) async {
      // 1. 清理历史数据库，确保环境干净。
      final docsDir = await getApplicationDocumentsDirectory();
      final dbFile = File(p.join(docsDir.path, 'book_retrieve.db'));
      try {
        await AppDatabase().close();
      } catch (_) {}
      try {
        await dbFile.delete();
      } catch (_) {}
      ImportTaskService().resetForTests();

      // 2. 启动 App 并等待首帧。
      await tester.pumpWidget(const BookRetrieveApp());
      await tester.pump(const Duration(seconds: 1));

      final service = ImportTaskService();
      final tmpDir = await getTemporaryDirectory();

      // 3. 生成两本 2MB+ 测试 TXT。
      debugPrint('正在生成第一本 2MB+ TXT...');
      final path1 = await _writeLargeBook(
        tmpDir,
        'perf_book_a.txt',
        '性能测试关键词甲',
        2 * 1024 * 1024,
      );
      debugPrint('正在生成第二本 2MB+ TXT...');
      final path2 = await _writeLargeBook(
        tmpDir,
        'perf_book_b.txt',
        '性能测试关键词乙',
        2 * 1024 * 1024,
      );

      final metrics = _MetricsCollector(service);
      final totalStart = DateTime.now();

      // 4. 入队两本大书。
      final result1 = await service.enqueueImport(
        filePath: path1,
        displayName: '性能大书甲',
      );
      expect(result1.type, DuplicateType.none);
      final result2 = await service.enqueueImport(
        filePath: path2,
        displayName: '性能大书乙',
      );
      expect(result2.type, DuplicateType.none);

      // 5. 等待第一本完成，第二本进入解析/写入/索引等重阶段。
      await tester.runAsync(() async {
        await _waitFor(
          () {
            final t = _findTask(service, result1.taskId!);
            return t != null && t.isTerminal;
          },
          timeout: const Duration(minutes: 4),
          label: '第一本完成',
        );

        await _waitFor(
          () {
            final t = _findTask(service, result2.taskId!);
            return t != null &&
                (t.phase == ImportPhase.parsing ||
                    t.phase == ImportPhase.writing ||
                    t.phase == ImportPhase.indexing);
          },
          timeout: const Duration(minutes: 2),
          label: '第二本进入重阶段',
        );
      });

      // 6. 在第二本处于重阶段时，切换底部三个页签。
      final switchResults = <String, Map<String, dynamic>>{};
      final pageChecks = [
        (0, '书库', LibraryPage),
        (1, '搜索', SearchPage),
        (2, '导入', ImportPage),
      ];

      for (final (index, label, pageType) in pageChecks) {
        final result = await _switchTo(index, label, pageType, tester);
        switchResults[label] = {
          'ok': result.ok,
          'elapsedMs': result.elapsedMs,
        };
        expect(result.ok, isTrue, reason: '应能切换到 $label 页');
      }

      // 7. 等待所有任务结束。
      await tester.runAsync(() async {
        await _waitFor(
          () => service.tasksNotifier.value.every((t) => t.isTerminal),
          timeout: const Duration(minutes: 5),
          label: '全部任务结束',
        );
      });

      metrics.dispose();

      // 8. 汇总报告。
      final report = <String, dynamic>{
        'platform': Platform.operatingSystem,
        'flutterVersion': Platform.version,
        'bookSizeBytes': [
          File(path1).lengthSync(),
          File(path2).lengthSync(),
        ],
        'totalDurationMs':
            DateTime.now().difference(totalStart).inMilliseconds,
        'task1': metrics.taskReport(result1.taskId!),
        'task2': metrics.taskReport(result2.taskId!),
        'uiNotifyCount': metrics.notifyCount,
        'memoryPeakRssBytes': metrics.maxRssBytes,
        'memoryPeakRssMiB': (metrics.maxRssBytes / 1024 / 1024).toStringAsFixed(2),
        'pageSwitchResults': switchResults,
      };

      binding.reportData = {'import_performance_report': report};

      debugPrint('');
      debugPrint('=== IMPORT PERFORMANCE REPORT ===');
      debugPrint(const JsonEncoder.withIndent('  ').convert(report));
      debugPrint('=== END REPORT ===');
    },
  );
}

Future<String> _writeLargeBook(
  Directory dir,
  String name,
  String keyword,
  int targetBytes,
) async {
  final file = File('${dir.path}/$name');
  final sink = file.openWrite();
  sink.writeln('第一章');
  sink.writeln();

  final segment = '这是测试内容，包含关键词 $keyword ，用于连续导入大文件压力测试。';
  final paragraph = segment * 10;
  final paragraphBytes = paragraph.length * 3 + 2;

  var written = 0;
  while (written < targetBytes) {
    sink.writeln(paragraph);
    sink.writeln();
    written += paragraphBytes;
  }

  await sink.close();
  return file.path;
}

ImportTask? _findTask(ImportTaskService service, String taskId) {
  try {
    return service.tasksNotifier.value.firstWhere((t) => t.taskId == taskId);
  } catch (_) {
    return null;
  }
}

Future<void> _waitFor(
  bool Function() predicate, {
  required Duration timeout,
  required String label,
}) async {
  final start = DateTime.now();
  while (!predicate()) {
    if (DateTime.now().difference(start) > timeout) {
      throw TimeoutException('等待 $label 超时');
    }
    await Future.delayed(const Duration(milliseconds: 100));
  }
}

Future<({bool ok, int elapsedMs})> _switchTo(
  int index,
  String label,
  Type pageType,
  WidgetTester tester,
) async {
  final start = DateTime.now();
  final destinationFinder = find.byType(NavigationDestination);
  expect(destinationFinder, findsNWidgets(3));
  await tester.tap(destinationFinder.at(index));

  var found = false;
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (find.byType(pageType).evaluate().isNotEmpty) {
      found = true;
      break;
    }
  }

  final elapsed = DateTime.now().difference(start);
  debugPrint(
      '切换 "$label" ${found ? '成功' : '失败'}，耗时 ${elapsed.inMilliseconds} ms');
  return (ok: found, elapsedMs: elapsed.inMilliseconds);
}

class _MetricsCollector {
  final ImportTaskService service;
  int notifyCount = 0;
  int maxRssBytes = 0;

  final Map<String, Map<String, DateTime>> _phaseStarts = {};
  Timer? _memoryTimer;

  _MetricsCollector(this.service) {
    service.tasksNotifier.addListener(_onNotify);
    _memoryTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      _sampleMemory();
    });
  }

  void _onNotify() {
    notifyCount++;
    final now = DateTime.now();
    for (final task in service.tasksNotifier.value) {
      (_phaseStarts[task.taskId] ??= {})[task.phase] ??= now;
    }
    _sampleMemory();
  }

  void _sampleMemory() {
    final rss = ProcessInfo.currentRss;
    if (rss > maxRssBytes) maxRssBytes = rss;
  }

  Map<String, dynamic> taskReport(String taskId) {
    final phases = _phaseStarts[taskId] ?? {};
    final report = <String, dynamic>{};

    void addTs(String phase) {
      final ts = phases[phase];
      if (ts != null) report['${phase}At'] = ts.toIso8601String();
    }

    addTs(ImportPhase.pending);
    addTs(ImportPhase.parsing);
    addTs(ImportPhase.writing);
    addTs(ImportPhase.indexing);
    addTs(ImportPhase.completed);

    final pendingAt = phases[ImportPhase.pending];
    final parsingAt = phases[ImportPhase.parsing];
    final writingAt = phases[ImportPhase.writing];
    final indexingAt = phases[ImportPhase.indexing];
    final completedAt = phases[ImportPhase.completed];

    // 阶段耗时按相邻阶段的首个通知时间差计算（通知是节流的，这里是 UI 可见粒度）。
    if (parsingAt != null && writingAt != null) {
      report['parsingDurationMs'] = writingAt.difference(parsingAt).inMilliseconds;
    }
    if (writingAt != null && indexingAt != null) {
      report['writingDurationMs'] = indexingAt.difference(writingAt).inMilliseconds;
    }
    if (indexingAt != null && completedAt != null) {
      report['indexingDurationMs'] = completedAt.difference(indexingAt).inMilliseconds;
    }
    if (pendingAt != null && completedAt != null) {
      report['totalDurationMs'] = completedAt.difference(pendingAt).inMilliseconds;
    }

    return report;
  }

  void dispose() {
    service.tasksNotifier.removeListener(_onNotify);
    _memoryTimer?.cancel();
  }
}
