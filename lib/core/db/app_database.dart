import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

/// 应用数据库管理。
///
/// 负责数据库打开、schema 创建与增量迁移。
/// 所有迁移必须幂等：多次执行不会报错。
class AppDatabase {
  static Database? _db;
  static Completer<Database>? _initCompleter;
  static final AppDatabase _instance = AppDatabase._internal();
  factory AppDatabase() => _instance;
  AppDatabase._internal();

  bool _ftsHealthy = false;
  String? _ftsError;
  String? _schemaError;

  /// 是否 FTS 表可用（App 启动后自检结果）
  bool get isFtsHealthy => _ftsHealthy;
  String? get ftsError => _ftsError;

  /// schema 迁移/应用过程中的错误（仅用于诊断）
  String? get schemaError => _schemaError;

  /// 数据库打开是异步的，多个服务/页面在启动时可能同时访问。
  /// 使用 Completer 保证同一时刻只有一个打开流程，避免并发打开同一文件导致死锁或重复初始化。
  Future<Database> get database async {
    if (_db != null) return _db!;
    final completer = _initCompleter;
    if (completer != null) return completer.future;

    final newCompleter = Completer<Database>();
    _initCompleter = newCompleter;
    try {
      _db = await _initDB();
      newCompleter.complete(_db);
      return _db!;
    } catch (e, stack) {
      newCompleter.completeError(e, stack);
      rethrow;
    } finally {
      _initCompleter = null;
    }
  }

  Future<Database> _initDB() async {
    final Directory docsDir = await getApplicationDocumentsDirectory();
    final String dbPath = join(docsDir.path, 'book_retrieve.db');
    return openDatabase(
      dbPath,
      // 每次新增字段/表时必须递增版本，触发 onUpgrade 执行迁移。
      // 即使版本号没有变化，onOpen 中也会再次幂等执行 _applySchema，
      // 用于修复老库缺少字段但 version 已是 3 的情况。
      version: 4,
      onCreate: (db, version) => _applySchema(db),
      onUpgrade: (db, oldVersion, newVersion) => _applySchema(db),
      onOpen: (db) async {
        await _applySchema(db);
        await _checkFtsHealth(db);
      },
    );
  }

  /// 应用 schema。
  /// 所有语句使用 IF NOT EXISTS，保证幂等：多次执行不会报错。
  Future<void> _applySchema(Database db) async {
    _schemaError = null;
    try {
      // 1. 基础表（新用户直接创建完整字段；老用户由 _ensureColumn 补齐）
      await db.execute('''
CREATE TABLE IF NOT EXISTS books (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  author TEXT,
  file_type TEXT NOT NULL,
  source_path TEXT,
  source_file_name TEXT,
  source_file_size INTEGER NOT NULL DEFAULT 0,
  source_file_mtime INTEGER NOT NULL DEFAULT 0,
  source_file_hash TEXT,
  parser_version TEXT,
  updated_at INTEGER,
  imported_at INTEGER NOT NULL,
  chapter_count INTEGER NOT NULL DEFAULT 0,
  paragraph_count INTEGER NOT NULL DEFAULT 0,
  indexed_paragraph_count INTEGER NOT NULL DEFAULT 0,
  storage_bytes INTEGER NOT NULL DEFAULT 0,
  import_status TEXT NOT NULL DEFAULT 'ready',
  import_error TEXT,
  normalizer_version TEXT
);
''');

      await db.execute('''
CREATE TABLE IF NOT EXISTS chapters (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  title TEXT NOT NULL,
  order_index INTEGER NOT NULL,
  source_location TEXT
);
''');

      await db.execute('''
CREATE TABLE IF NOT EXISTS paragraphs (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  chapter_id TEXT NOT NULL,
  order_index INTEGER NOT NULL,
  text TEXT NOT NULL,
  normalized_text TEXT NOT NULL
);
''');

      // 2. 索引进度表
      await db.execute('''
CREATE TABLE IF NOT EXISTS index_progress (
  paragraph_id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  indexed_at INTEGER NOT NULL
);
''');

      // 3. 搜索历史表
      await db.execute('''
CREATE TABLE IF NOT EXISTS search_history (
  id TEXT PRIMARY KEY,
  query TEXT NOT NULL UNIQUE,
  searched_at INTEGER NOT NULL
);
''');

      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_search_history_time ON search_history(searched_at);');

      // 4. 元数据表
      await db.execute('''
CREATE TABLE IF NOT EXISTS app_metadata (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
''');

      // 5. 普通索引
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_chapters_book_order ON chapters(book_id, order_index);');
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_paragraphs_chapter_order ON paragraphs(chapter_id, order_index);');
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_paragraphs_book ON paragraphs(book_id);');
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_books_imported ON books(imported_at);');
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_books_status ON books(import_status);');
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_index_progress_book ON index_progress(book_id);');

      // 6. 运行时字段迁移（老库缺少字段时自动补齐）
      // 注意：必须放在 CREATE TABLE 之后，且每个字段独立尝试，避免单个失败影响其他字段。
      await _ensureColumn(db, 'books', 'import_status', "TEXT NOT NULL DEFAULT 'ready'");
      await _ensureColumn(db, 'books', 'indexed_paragraph_count', 'INTEGER NOT NULL DEFAULT 0');
      await _ensureColumn(db, 'books', 'import_error', 'TEXT');
      await _ensureColumn(db, 'books', 'normalizer_version', 'TEXT');
      await _ensureColumn(db, 'books', 'source_file_name', 'TEXT');
      await _ensureColumn(db, 'books', 'source_file_size', 'INTEGER NOT NULL DEFAULT 0');
      await _ensureColumn(db, 'books', 'source_file_mtime', 'INTEGER NOT NULL DEFAULT 0');
      await _ensureColumn(db, 'books', 'source_file_hash', 'TEXT');
      await _ensureColumn(db, 'books', 'parser_version', 'TEXT');
      await _ensureColumn(db, 'books', 'updated_at', 'INTEGER');

      // 7. 依赖新字段的索引必须在字段补齐后创建
      await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_books_hash ON books(source_file_hash);');
    } catch (e) {
      _schemaError = 'AppDatabase _applySchema error: $e';
      debugPrint(_schemaError);
      // 关键字段缺失会导致后续导入/搜索失败，因此需要继续抛出，
      // 让调用方知道数据库未就绪，而不是静默进入不可用状态。
      rethrow;
    }
  }

  /// 在数据库打开后检查 FTS 表是否可用。
  /// 如果 FTS 表不存在，尝试创建；如果创建失败，记录错误但不阻塞。
  Future<void> _checkFtsHealth(Database db) async {
    try {
      // 检查 paragraph_fts 表是否存在
      final tables = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='paragraph_fts';");
      if (tables.isEmpty) {
        // 尝试创建 FTS4 表
        try {
          await db.execute('''
CREATE VIRTUAL TABLE IF NOT EXISTS paragraph_fts USING fts4(
  paragraph_id,
  book_id,
  chapter_id,
  normalized_text,
  ngram_text,
  notindexed=paragraph_id,
  notindexed=book_id,
  notindexed=chapter_id
);
''');
          _ftsHealthy = true;
          _ftsError = null;
        } catch (ftsErr) {
          _ftsHealthy = false;
          _ftsError = 'FTS 索引表创建失败: $ftsErr';
          debugPrint(_ftsError);
        }
      } else {
        // 表存在，进一步验证可写性：做一次空查询
        await db.rawQuery('SELECT COUNT(*) FROM paragraph_fts');
        _ftsHealthy = true;
        _ftsError = null;
      }
    } catch (e) {
      _ftsHealthy = false;
      _ftsError = 'FTS 健康检查失败: $e';
      debugPrint(_ftsError);
    }
  }

  Future<void> _ensureColumn(
    Database db,
    String table,
    String column,
    String definition,
  ) async {
    try {
      final columns = await db.rawQuery('PRAGMA table_info($table)');
      final exists = columns.any((row) => row['name'] == column);
      if (!exists) {
        debugPrint('AppDatabase: adding column $table.$column');
        await db.execute('ALTER TABLE $table ADD COLUMN $column $definition');
      }
    } catch (e) {
      debugPrint('_ensureColumn($table.$column) error: $e');
      rethrow;
    }
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
  }

  /// 重置数据库单例（仅用于测试）
  void reset() {
    _db = null;
    _initCompleter = null;
    _ftsHealthy = false;
    _ftsError = null;
    _schemaError = null;
  }
}
