import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/core/index/text_normalizer.dart';
import 'package:book_retrieve/features/import/import_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_migration_test_');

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

  group('Database migration', () {
    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
    });

    Future<void> createOldDatabase({required int version}) async {
      final dbPath = join(tempDir.path, 'book_retrieve.db');
      // 如果存在先删除，保证每次测试从旧库开始
      try { await File(dbPath).delete(); } catch (_) {}

      final db = await openDatabase(
        dbPath,
        version: version,
        onCreate: (db, version) async {
          // 模拟旧版 schema：books 不含 normalizer_version
          await db.execute('''
CREATE TABLE books (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  author TEXT,
  file_type TEXT NOT NULL,
  source_path TEXT,
  imported_at INTEGER NOT NULL,
  chapter_count INTEGER NOT NULL DEFAULT 0,
  paragraph_count INTEGER NOT NULL DEFAULT 0,
  indexed_paragraph_count INTEGER NOT NULL DEFAULT 0,
  storage_bytes INTEGER NOT NULL DEFAULT 0,
  import_status TEXT NOT NULL DEFAULT 'ready',
  import_error TEXT
);
''');
          await db.execute('''
CREATE TABLE chapters (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  title TEXT NOT NULL,
  order_index INTEGER NOT NULL,
  source_location TEXT
);
''');
          await db.execute('''
CREATE TABLE paragraphs (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  chapter_id TEXT NOT NULL,
  order_index INTEGER NOT NULL,
  text TEXT NOT NULL,
  normalized_text TEXT NOT NULL
);
''');
          // 旧版也可能没有 index_progress / search_history / app_metadata
          if (version >= 2) {
            await db.execute('''
CREATE TABLE index_progress (
  paragraph_id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  indexed_at INTEGER NOT NULL
);
''');
          }
        },
      );
      await db.close();
    }

    Future<bool> columnExists(Database db, String table, String column) async {
      final columns = await db.rawQuery('PRAGMA table_info($table)');
      return columns.any((row) => row['name'] == column);
    }

    Future<bool> tableExists(Database db, String table) async {
      final rows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
        [table],
      );
      return rows.isNotEmpty;
    }

    test('旧库缺少 normalizer_version 时打开自动补齐', () async {
      await createOldDatabase(version: 1);

      final db = await AppDatabase().database;
      expect(await columnExists(db, 'books', 'normalizer_version'), true);
      expect(await columnExists(db, 'books', 'import_status'), true);
      expect(await columnExists(db, 'books', 'indexed_paragraph_count'), true);
      expect(await columnExists(db, 'books', 'import_error'), true);
    });

    test('旧库自动补齐 index_progress / search_history / app_metadata 表', () async {
      await createOldDatabase(version: 1);

      final db = await AppDatabase().database;
      expect(await tableExists(db, 'index_progress'), true);
      expect(await tableExists(db, 'search_history'), true);
      expect(await tableExists(db, 'app_metadata'), true);
      expect(await tableExists(db, 'paragraph_fts'), true);
    });

    test('版本 2 旧库升级后补齐 normalizer_version 字段', () async {
      // 模拟上一版 App：DB version=2，有 index_progress 但无 normalizer_version
      await createOldDatabase(version: 2);

      final db = await AppDatabase().database;
      expect(await columnExists(db, 'books', 'normalizer_version'), true);
    });

    test('迁移幂等：重复打开不会报错', () async {
      await createOldDatabase(version: 1);

      // 第一次打开触发迁移
      final db1 = await AppDatabase().database;
      await db1.close();
      AppDatabase().reset();

      // 第二次打开不应报错
      final db2 = await AppDatabase().database;
      expect(await columnExists(db2, 'books', 'normalizer_version'), true);
    });

    test('version 3 旧库缺少 normalizer_version 时导入 TXT 不崩', () async {
      // 模拟一个 version 已经是 3，但 books 表缺少 normalizer_version 的旧库
      await createOldDatabase(version: 3);

      final db = await AppDatabase().database;
      expect(await columnExists(db, 'books', 'normalizer_version'), true);

      final importService = ImportService();
      final testDir = await Directory.systemTemp.createTemp('migration_import_test');
      addTearDown(() async {
        try { await testDir.delete(recursive: true); } catch (_) {}
      });

      final file = File(join(testDir.path, 'migrate.txt'));
      await file.writeAsString('第一章 秋霜杀草\n\n今日秋霜杀草，万物凋零。');

      final result = await importService.importBook(
        filePath: file.path,
        displayName: 'migrate',
      );
      expect(result.status, ImportStatus.success);
      expect(result.bookId, isNotNull);

      final bookRows = await db.query(
        'books',
        columns: ['normalizer_version'],
        where: 'id = ?',
        whereArgs: [result.bookId],
      );
      expect(bookRows.first['normalizer_version'], TextNormalizer.version);
    });
  });
}
