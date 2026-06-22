import 'package:flutter/foundation.dart';
import '../features/import/import_task_service.dart';
import '../features/library/library_service.dart';

/// 应用启动/页面初始化时的轻量维护服务。
///
/// 负责：
/// 1. 确保数据库 schema 已迁移（通过首次访问 LibraryService/数据库）。
/// 2. 检查 `ready` 但 `normalizer_version` 过期的书籍并分批重建索引。
/// 3. 修复 `ready` 但索引不完整的书籍。
///
/// 注意：非 `ready` 书籍（parsing / writing / indexing / failed）的导入流程
/// 由 [ImportTaskService] 全权负责，本服务不再处理，避免双方并发操作同一本书。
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
  /// 返回本次处理的总工作量（>0 表示还有后续工作可继续推进，0 表示当前无维护任务）。
  Future<int> run({void Function(String bookId, int indexed, int total)? onProgress}) async {
    if (_running) return 0;

    // 当全局导入服务正在处理任务时，跳过维护，避免并发操作同一本书。
    if (ImportTaskService().hasActiveTasks) return 0;

    _running = true;

    try {
      // 访问数据库会触发 schema 迁移与 FTS 健康检查
      await _library.getAllBooks();

      var totalWork = 0;

      // 1. 分批重建 normalizer_version 过期的 ready / indexing 书籍
      totalWork += await _library.checkAndRebuildOutdatedIndexes(onProgress: onProgress);

      // 2. 修复 ready 但索引不完整的书籍
      totalWork += await _library.repairIncompleteReadyIndexes(onProgress: onProgress);

      return totalWork;
    } catch (e) {
      debugPrint('AppMaintenanceService error: $e');
      rethrow;
    } finally {
      _running = false;
    }
  }
}
