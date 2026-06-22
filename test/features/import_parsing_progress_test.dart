import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/core/parser/parse_progress.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_import_progress_');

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

  setUp(() async {
    final db = await AppDatabase().database;
    await db.delete('paragraph_fts');
    await db.delete('index_progress');
    await db.delete('paragraphs');
    await db.delete('chapters');
    await db.delete('books');
  });

  tearDown(() async {
    final db = await AppDatabase().database;
    final dbPath = db.path;
    await db.close();
    AppDatabase().reset();
    try {
      await File(dbPath).delete();
    } catch (_) {}
  });

  test('ImportService reports parsing sub phase progress', timeout: const Timeout(Duration(seconds: 30)), () async {
    final file = File('${tempDir.path}/progress_book.txt');
    await file.writeAsString('第一章\n\n这是一本测试书。\n\n第二章\n\n更多内容。');

    final events = <ImportProgress>[];
    final service = ImportService();
    final result = await service.importBook(
      filePath: file.path,
      displayName: 'progress_book',
      onProgress: events.add,
    );

    expect(result.status, ImportStatus.success);

    final parsingEvents = events.where((e) => e.phase == ImportPhase.parsing).toList();
    expect(parsingEvents, isNotEmpty);

    final subPhases = parsingEvents.map((e) => e.subPhase).whereType<String>().toSet();
    expect(subPhases, contains(ParseSubPhase.readingFile));
    expect(subPhases, contains(ParseSubPhase.detectingEncoding));
    expect(subPhases, contains(ParseSubPhase.decoding));
    expect(subPhases, contains(ParseSubPhase.scanningLines));
    expect(subPhases, contains(ParseSubPhase.detectingChapters));
    expect(subPhases, contains(ParseSubPhase.completed));

    // parsing 阶段不应再出现“0 / 0 段”这类文案。
    for (final e in parsingEvents) {
      if (e.message != null) {
        expect(e.message, isNot(contains('0 / 0')));
      }
    }

    expect(events.any((e) => e.phase == ImportPhase.writing), true);
    expect(events.any((e) => e.phase == ImportPhase.indexing), true);
    expect(events.last.phase, ImportPhase.completed);
  });
}
