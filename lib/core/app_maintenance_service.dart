import 'package:flutter/foundation.dart';
import '../features/library/library_service.dart';

/// 应用启动/页面初始化时的轻量维护服务。
///
/// 负责：
/// 1. 确保数据库 schema 已迁移（通过首次访问 LibraryService/数据库）。
/// 2. 检查 normalizer_version 过期的书籍并分批重建索引。
/// 3. 续建尚未完成的索引。
///
/// 所有操作在后台执行，不阻塞 UI；每次调用只处理一小批，可重复调用以继续推进。
class AppMaintenanceService {
  final LibraryService _library = LibraryService();

  static bool _running = false;

  /// 当前是否正在执行维护
  static bool get isRunning => _running;

  /// 执行一次轻量维护。
  ///
  /// [onProgress] 每处理完一批回调 (bookId, 已处理段落数, 总段落数)。
  /// 返回本次检测到并处理的过期书籍数量（0 或 1）。
  Future<int> run({void Function(String bookId, int indexed, int total)? onProgress}) async {
    if (_running) return 0;
    _running = true;

    try {
      // 访问数据库会触发 schema 迁移与 FTS 健康检查
      await _library.getAllBooks();

      // 1. 分批重建 normalizer_version 过期的书籍（每次最多一本书的一批）
      final rebuilt = await _library.checkAndRebuildOutdatedIndexes(onProgress: onProgress);

      // 2. 轻量续建未完成索引（避免阻塞首屏）
      await _library.lightResumeIndexes();

      return rebuilt;
    } catch (e) {
      debugPrint('AppMaintenanceService error: $e');
      rethrow;
    } finally {
      _running = false;
    }
  }
}
