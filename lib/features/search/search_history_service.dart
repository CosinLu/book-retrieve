import 'package:sqflite/sqflite.dart';
import '../../core/db/app_database.dart';

/// 搜索历史记录模型
class SearchHistoryRecord {
  final String id;
  final String query;
  final DateTime searchedAt;

  SearchHistoryRecord({
    required this.id,
    required this.query,
    required this.searchedAt,
  });
}

/// 搜索历史 Service
///
/// 管理本地搜索历史：保存、读取、删除、清空。
/// 最多保留最近 100 条记录。
class SearchHistoryService {
  final AppDatabase _db = AppDatabase();
  static const int _maxRecords = 100;

  /// 保存一条搜索记录。
  /// 相同 query 不重复保存，只更新 searched_at 时间。
  Future<void> saveQuery(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;

    final db = await _db.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = _generateId(trimmed);

    await db.execute('''
      INSERT INTO search_history (id, query, searched_at)
      VALUES (?, ?, ?)
      ON CONFLICT(query) DO UPDATE SET searched_at = ?
    ''', [id, trimmed, now, now]);

    await _trimToMax(db);
  }

  /// 获取最近搜索历史，按时间倒序
  Future<List<SearchHistoryRecord>> getRecentHistory({int limit = 20}) async {
    final db = await _db.database;
    final rows = await db.query(
      'search_history',
      orderBy: 'searched_at DESC',
      limit: limit,
    );

    return rows.map((r) => SearchHistoryRecord(
      id: r['id'] as String,
      query: r['query'] as String,
      searchedAt: DateTime.fromMillisecondsSinceEpoch(r['searched_at'] as int),
    )).toList();
  }

  /// 删除单条记录
  Future<void> deleteRecord(String id) async {
    final db = await _db.database;
    await db.delete('search_history', where: 'id = ?', whereArgs: [id]);
  }

  /// 清空全部历史
  Future<void> clearAll() async {
    final db = await _db.database;
    await db.delete('search_history');
  }

  /// 裁剪到最大数量
  Future<void> _trimToMax(Database db) async {
    final countRows = await db.rawQuery(
      'SELECT COUNT(*) as cnt FROM search_history',
    );
    final count = (countRows.first['cnt'] as int? ?? 0);
    if (count <= _maxRecords) return;

    final toDelete = count - _maxRecords;
    await db.execute('''
      DELETE FROM search_history
      WHERE id IN (
        SELECT id FROM search_history
        ORDER BY searched_at ASC
        LIMIT ?
      )
    ''', [toDelete]);
  }

  String _generateId(String query) {
    // 使用规范化 query 的 hash 作为 id，确保相同 query 的 id 一致
    return query.hashCode.toRadixString(16).padLeft(16, '0');
  }
}
