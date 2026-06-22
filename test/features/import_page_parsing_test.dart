import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/features/import/import_page.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import 'package:book_retrieve/features/import/import_task_service.dart';

void main() {
  testWidgets(
    'ImportPage shows parsing sub phase message instead of 0 / 0',
    (tester) async {
      final service = ImportTaskService();
      final now = DateTime.now();
      service.tasksNotifier.value = [
        ImportTask(
          taskId: 'fake-parsing-1',
          fileName: '水浒传.txt',
          phase: ImportPhase.parsing,
          message: '正在识别章节… 3200 / 12000 行',
          totalUnits: 12000,
          processedUnits: 3200,
          unitLabel: '行',
          createdAt: now,
          updatedAt: now,
        ),
      ];

      addTearDown(() async {
        await service.resetForTests();
      });

      await tester.pumpWidget(const MaterialApp(home: ImportPage()));
      await tester.pump();

      expect(find.text('水浒传.txt'), findsOneWidget);
      expect(find.text('解析文本中'), findsOneWidget);
      expect(find.text('正在识别章节… 3200 / 12000 行'), findsOneWidget);
      expect(find.textContaining('0 / 0'), findsNothing);
      expect(find.text('取消'), findsOneWidget);
    },
  );
}
