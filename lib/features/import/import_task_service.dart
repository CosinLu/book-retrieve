import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import '../../core/db/app_database.dart';
import '../../core/exceptions/import_canceled_exception.dart';
import '../../features/library/library_service.dart';
import 'import_service.dart';

import '../../core/utils/file_hash.dart';
import '../../core/models/book.dart';

/// 轻量级任务摘要，用于 ImportPage 顶层判断是否需要重建分组和标题。
class ImportTaskSummary {
  final String taskId;
  final String phase;
  final bool cancellationRequested;

  ImportTaskSummary({
    required this.taskId,
    required this.phase,
    required this.cancellationRequested,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ImportTaskSummary &&
          taskId == other.taskId &&
          phase == other.phase &&
          cancellationRequested == other.cancellationRequested;

  @override
  int get hashCode => Object.hash(taskId, phase, cancellationRequested);
}

/// 重复导入检测结果。
class DuplicateCheckResult {
  final DuplicateType type;
  final String? bookId;
  final String? taskId;
  final String message;
  final Book? existingBook;

  DuplicateCheckResult({
    required this.type,
    this.bookId,
    this.taskId,
    required this.message,
    this.existingBook,
  });
}

enum DuplicateType {
  none,          // 无重复，可以导入
  alreadyImported, // 已导入成功
  alreadyQueued,   // 已在队列中
  alreadyFailed,   // 之前导入失败
  sameNameDifferentContent, // 同名不同内容，需要用户选择
}

/// 全局导入任务模型。
///
/// 任务状态与 `books.import_status` 对应，但增加了 `pending` / `completed`
/// 等只在任务队列中出现的阶段。
class ImportTask {
  final String taskId;
  final String? bookId;
  final String? filePath;
  final String fileName;
  final int fileSize;
  final String? fileHash;
  final String phase;
  final int totalParagraphs;
  final int processedParagraphs;
  final String? errorMessage;
  final DateTime createdAt;
  final DateTime? startedAt;
  final DateTime updatedAt;
  final bool cancellationRequested;

  /// parsing 阶段子阶段与进度信息，透传自 [ImportProgress]。
  final String? subPhase;
  final String? message;
  final int totalBytes;
  final int processedBytes;
  final int totalUnits;
  final int processedUnits;
  final String unitLabel;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ImportTask &&
          runtimeType == other.runtimeType &&
          taskId == other.taskId &&
          bookId == other.bookId &&
          filePath == other.filePath &&
          fileName == other.fileName &&
          fileSize == other.fileSize &&
          fileHash == other.fileHash &&
          phase == other.phase &&
          totalParagraphs == other.totalParagraphs &&
          processedParagraphs == other.processedParagraphs &&
          errorMessage == other.errorMessage &&
          createdAt == other.createdAt &&
          startedAt == other.startedAt &&
          updatedAt == other.updatedAt &&
          cancellationRequested == other.cancellationRequested &&
          subPhase == other.subPhase &&
          message == other.message &&
          totalBytes == other.totalBytes &&
          processedBytes == other.processedBytes &&
          totalUnits == other.totalUnits &&
          processedUnits == other.processedUnits &&
          unitLabel == other.unitLabel;

  @override
  int get hashCode => Object.hashAll([
        taskId,
        bookId,
        filePath,
        fileName,
        fileSize,
        fileHash,
        phase,
        totalParagraphs,
        processedParagraphs,
        errorMessage,
        createdAt,
        startedAt,
        updatedAt,
        cancellationRequested,
        subPhase,
        message,
        totalBytes,
        processedBytes,
        totalUnits,
        processedUnits,
        unitLabel,
      ]);

  const ImportTask({
    required this.taskId,
    this.bookId,
    this.filePath,
    required this.fileName,
    this.fileSize = 0,
    this.fileHash,
    required this.phase,
    this.totalParagraphs = 0,
    this.processedParagraphs = 0,
    this.errorMessage,
    required this.createdAt,
    this.startedAt,
    required this.updatedAt,
    this.cancellationRequested = false,
    this.subPhase,
    this.message,
    this.totalBytes = 0,
    this.processedBytes = 0,
    this.totalUnits = 0,
    this.processedUnits = 0,
    this.unitLabel = '',
  });

  bool get isActive =>
      phase == ImportPhase.pending ||
      phase == ImportPhase.copying ||
      phase == ImportPhase.parsing ||
      phase == ImportPhase.writing ||
      phase == ImportPhase.indexing;

  bool get isTerminal =>
      phase == ImportPhase.completed ||
      phase == ImportPhase.failed ||
      phase == ImportPhase.canceled;

  double get progress {
    if (totalParagraphs <= 0) return 0.0;
    return (processedParagraphs / totalParagraphs).clamp(0.0, 1.0);
  }

  /// parsing 阶段子阶段进度，例如行扫描百分比。
  double? get subProgress {
    if (totalUnits <= 0) return null;
    return (processedUnits / totalUnits).clamp(0.0, 1.0);
  }

  /// 任务已运行时长。
  Duration get elapsed {
    final start = startedAt ?? createdAt;
    return updatedAt.difference(start);
  }

  /// 预计剩余时间。只有在有实际进度时才给出，否则返回 null。
  Duration? get estimatedRemaining {
    if (isTerminal || phase == ImportPhase.pending) return null;
    if (progress <= 0 || progress >= 1) return null;
    final totalEstimated = elapsed.inMilliseconds / progress;
    final remaining = totalEstimated - elapsed.inMilliseconds;
    if (remaining <= 0) return null;
    return Duration(milliseconds: remaining.toInt());
  }

  /// 格式化的剩余时间提示，例如「预计还需 1 分 23 秒」。
  String? get estimatedRemainingLabel {
    final remaining = estimatedRemaining;
    if (remaining == null) return null;
    if (remaining.inSeconds < 60) {
      return '预计还需 ${remaining.inSeconds} 秒';
    }
    final minutes = remaining.inMinutes;
    final seconds = remaining.inSeconds.remainder(60);
    return '预计还需 $minutes 分 ${seconds.toString().padLeft(2, '0')} 秒';
  }

  String get statusLabel {
    switch (phase) {
      case ImportPhase.pending:
        return '等待中';
      case ImportPhase.copying:
        return '复制文件中';
      case ImportPhase.parsing:
        return '解析文本中';
      case ImportPhase.writing:
        return '写入正文中';
      case ImportPhase.indexing:
        return '建立索引中';
      case ImportPhase.completed:
        return '导入完成';
      case ImportPhase.failed:
        return '导入失败';
      case ImportPhase.canceled:
        return '已取消';
      default:
        return '导入中';
    }
  }

  ImportTask copyWith({
    String? taskId,
    String? bookId,
    String? filePath,
    String? fileName,
    int? fileSize,
    String? fileHash,
    String? phase,
    int? totalParagraphs,
    int? processedParagraphs,
    String? errorMessage,
    DateTime? createdAt,
    DateTime? startedAt,
    DateTime? updatedAt,
    bool? cancellationRequested,
    String? subPhase,
    String? message,
    int? totalBytes,
    int? processedBytes,
    int? totalUnits,
    int? processedUnits,
    String? unitLabel,
  }) {
    return ImportTask(
      taskId: taskId ?? this.taskId,
      bookId: bookId ?? this.bookId,
      filePath: filePath ?? this.filePath,
      fileName: fileName ?? this.fileName,
      fileSize: fileSize ?? this.fileSize,
      fileHash: fileHash ?? this.fileHash,
      phase: phase ?? this.phase,
      totalParagraphs: totalParagraphs ?? this.totalParagraphs,
      processedParagraphs: processedParagraphs ?? this.processedParagraphs,
      errorMessage: errorMessage ?? this.errorMessage,
      createdAt: createdAt ?? this.createdAt,
      startedAt: startedAt ?? this.startedAt,
      updatedAt: updatedAt ?? this.updatedAt,
      cancellationRequested: cancellationRequested ?? this.cancellationRequested,
      subPhase: subPhase ?? this.subPhase,
      message: message ?? this.message,
      totalBytes: totalBytes ?? this.totalBytes,
      processedBytes: processedBytes ?? this.processedBytes,
      totalUnits: totalUnits ?? this.totalUnits,
      processedUnits: processedUnits ?? this.processedUnits,
      unitLabel: unitLabel ?? this.unitLabel,
    );
  }
}

/// 控制 UI 通知频率的状态。
class _NotifyState {
  final String phase;
  final int processed;
  final DateTime time;

  _NotifyState(this.phase, this.processed, this.time);
}

/// 全局导入任务调度服务。
///
/// - 单任务队列：一次只执行一本书的导入，新文件排队等待。
/// - 生命周期独立于页面：`ImportPage` 只是消费者之一，dispose 后任务继续。
/// - 启动时从数据库恢复未 `ready` 的书籍为任务。
class ImportTaskService {
  static final ImportTaskService _instance = ImportTaskService._internal();

  factory ImportTaskService() => _instance;

  ImportTaskService._internal();

  final AppDatabase _db = AppDatabase();
  final LibraryService _library = LibraryService();
  ImportService _import = ImportService();

  /// 当前所有导入任务，包括等待中、进行中、已完成、已失败。
  final ValueNotifier<List<ImportTask>> tasksNotifier = ValueNotifier([]);

  /// 轻量级任务摘要通知器，只包含影响分组/标题的信息。
  /// ImportPage 顶层监听此通知器，避免 processedParagraphs 变化导致整页 rebuild。
  final ValueNotifier<List<ImportTaskSummary>> taskSummaryNotifier = ValueNotifier([]);

  /// 控制 UI 刷新频率：避免每个小进度都通知所有页面。
  final Map<String, _NotifyState> _notifyStates = {};

  static const int _notifyMinIntervalMs = 500;
  static const int _notifyProcessedThreshold = 50;
  static const int _notifyProcessedPercent = 2; // 大文件按 2% 段落通知

  /// parsing 阶段最大允许时间，超过则视为卡死。
  static const int _parsingTimeoutSeconds = 120;

  /// writing / indexing 阶段最大允许时间。
  static const int _otherTimeoutSeconds = 300;

  bool _processing = false;
  bool _initialized = false;
  Timer? _watchdogTimer;

  /// 测试专用：请求当前运行中的 _processLoop 退出，避免旧循环在新测试启动后继续运行。
  bool _stopRequestedForTests = false;

  /// 测试专用：用于等待 _processLoop 完全退出。
  Completer<void>? _loopExitCompleter;

  /// 任务取消请求标记。执行中的任务会周期性检查此标记。
  final Map<String, bool> _cancellationFlags = {};

  /// 是否有正在执行的任务（不含等待中的任务）。
  bool get isProcessing => _processing;

  /// 是否存在活跃任务（含等待中）。
  bool get hasActiveTasks => tasksNotifier.value.any((t) => t.isActive);

  /// 测试专用：重置服务状态。不要在生产代码中调用。
  /// 会请求当前运行中的 _processLoop 退出并等待其结束。
  @visibleForTesting
  Future<void> resetForTests() async {
    _stopRequestedForTests = true;
    // 等待当前循环退出，避免旧循环在新测试启动后继续运行任务。
    if (_processing && _loopExitCompleter != null && !_loopExitCompleter!.isCompleted) {
      await _loopExitCompleter!.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
    }
    tasksNotifier.value = [];
    _notifyStates.clear();
    _cancellationFlags.clear();
    _initialized = false;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    // 重置后允许新的 _processLoop 正常启动。
    _stopRequestedForTests = false;
  }

  /// 测试专用：注入自定义 ImportService。不要在生产代码中调用。
  @visibleForTesting
  void setImportServiceForTests(ImportService service) {
    _import = service;
  }

  /// 启动时从数据库恢复未完成的导入任务。
  ///
  /// 应在应用首帧渲染后调用，避免阻塞启动。
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    try {
      final db = await _db.database;
      final rows = await db.query(
        'books',
        where: "import_status != ?",
        whereArgs: ['ready'],
        orderBy: 'imported_at ASC',
      );

      if (rows.isEmpty) return;

      final now = DateTime.now();
      final restored = rows.map((row) {
        final bookId = row['id'] as String;
        final status = row['import_status'] as String? ?? ImportPhase.writing;
        final total = row['paragraph_count'] as int? ?? 0;
        final processed = row['indexed_paragraph_count'] as int? ?? 0;
        return ImportTask(
          taskId: 'restored-$bookId',
          bookId: bookId,
          fileName: (row['title'] as String?) ?? '未知书籍',
          phase: status,
          totalParagraphs: total,
          processedParagraphs: processed,
          errorMessage: row['import_error'] as String?,
          createdAt: DateTime.fromMillisecondsSinceEpoch(row['imported_at'] as int? ?? now.millisecondsSinceEpoch),
          startedAt: now,
          updatedAt: now,
        );
      }).toList();

      tasksNotifier.value = [...tasksNotifier.value, ...restored];
      _startLoop();
    } catch (e, stack) {
      debugPrint('ImportTaskService initialize error: $e\n$stack');
    }
  }

  /// 将一个新文件加入导入队列。
  ///
  /// 先做重复检测：
  /// 1. 计算文件 hash（在 isolate 中，不阻塞 UI）。
  /// 2. 检查数据库中是否有相同 hash 的书（ready / failed）。
  /// 3. 检查当前队列中是否有相同 hash 的任务。
  /// 4. 文件名相同但 hash 不同，返回 [DuplicateType.sameNameDifferentContent]。
  ///
  /// 返回 [DuplicateCheckResult]：
  /// - type == none 时 bookId/taskId 为新生成的 ID，调用方可直接加入队列。
  /// - type != none 时提供已有 bookId / taskId 和提示信息。
  Future<DuplicateCheckResult> enqueueImport({
    required String filePath,
    String? displayName,
  }) async {
    final fileName = displayName ?? p.basename(filePath);
    final file = File(filePath);
    final fileSize = await file.length();
    final fileMtime = await file.lastModified();
    final fileMtimeMs = fileMtime.millisecondsSinceEpoch;

    // 1. 在 isolate 中计算 hash
    String? fileHash;
    try {
      fileHash = await computeFileHash(filePath);
    } catch (e) {
      debugPrint('computeFileHash error: $e');
      // hash 计算失败时降级为 size+mtime 做粗略检测
      fileHash = '${fileSize}_$fileMtimeMs';
    }

    // 2. 检查当前队列中是否有相同 hash 的任务
    for (final task in tasksNotifier.value) {
      if (task.fileHash == fileHash) {
        // hash 相同
        if (task.isTerminal) {
          if (task.phase == ImportPhase.failed) {
            return DuplicateCheckResult(
              type: DuplicateType.alreadyFailed,
              taskId: task.taskId,
              bookId: task.bookId,
              message: '《$fileName》之前导入失败',
            );
          }
          // completed 或其他终态，检查数据库中的书
        } else {
          // 非终态 = 活跃任务
          return DuplicateCheckResult(
            type: DuplicateType.alreadyQueued,
            taskId: task.taskId,
            bookId: task.bookId,
            message: '《$fileName》已在导入队列中',
          );
        }
      }
    }

    // 3. 检查数据库中是否有相同 hash 的书
    final db = await _db.database;
    final existingRows = await db.query(
      'books',
      where: 'source_file_hash = ?',
      whereArgs: [fileHash],
      limit: 1,
    );
    if (existingRows.isNotEmpty) {
      final book = Book.fromMap(existingRows.first);
      if (book.importStatus == 'ready') {
        return DuplicateCheckResult(
          type: DuplicateType.alreadyImported,
          bookId: book.id,
          message: '《${book.title}》已在书库中，无需重复导入',
          existingBook: book,
        );
      } else if (book.importStatus == 'failed') {
        return DuplicateCheckResult(
          type: DuplicateType.alreadyFailed,
          bookId: book.id,
          message: '《${book.title}》之前导入失败',
          existingBook: book,
        );
      }
      // 其他状态（parsing/writing/indexing）说明有任务在运行
      return DuplicateCheckResult(
        type: DuplicateType.alreadyQueued,
        bookId: book.id,
        message: '《${book.title}》正在导入中',
        existingBook: book,
      );
    }

    // 4. 检查是否有相同文件名但不同 hash 的书
    final sameNameRows = await db.query(
      'books',
      where: 'source_file_name = ?',
      whereArgs: [fileName],
      limit: 1,
    );
    if (sameNameRows.isNotEmpty) {
      final book = Book.fromMap(sameNameRows.first);
      return DuplicateCheckResult(
        type: DuplicateType.sameNameDifferentContent,
        bookId: book.id,
        message: '已存在同名书籍《${book.title}》，但内容不同',
        existingBook: book,
      );
    }

    // 5. 无重复，创建新任务
    final bookId = const Uuid().v4();
    final now = DateTime.now();
    final task = ImportTask(
      taskId: const Uuid().v4(),
      bookId: bookId,
      filePath: filePath,
      fileName: fileName,
      fileSize: fileSize,
      fileHash: fileHash,
      phase: ImportPhase.pending,
      createdAt: now,
      updatedAt: now,
    );

    _addTask(task);
    _startLoop();
    return DuplicateCheckResult(
      type: DuplicateType.none,
      bookId: bookId,
      taskId: task.taskId,
      message: '已加入导入队列',
    );
  }

  /// 替换已有书并重新解析（同名不同内容时选择"替换"）。
  ///
  /// 先删除旧书，再创建新导入任务。
  Future<DuplicateCheckResult> replaceAndReimport({
    required String filePath,
    String? displayName,
    required String oldBookId,
  }) async {
    // 删除旧书
    try {
      await _library.deleteBook(oldBookId);
    } catch (e) {
      debugPrint('replaceAndReimport delete old book error: $e');
    }
    // 从任务列表中移除旧书的任何任务
    final tasks = tasksNotifier.value;
    final oldTask = tasks.where((t) => t.bookId == oldBookId).firstOrNull;
    if (oldTask != null) {
      _notifyStates.remove(oldTask.taskId);
    }
    final updated = tasks.where((t) => t.bookId != oldBookId).toList();
    tasksNotifier.value = updated;
    _refreshSummary();

    // 重新导入
    return enqueueImport(filePath: filePath, displayName: displayName);
  }

  /// 重新解析一本已导入成功的书籍。
  ///
  /// 采用 staging 方案：
  /// 1. 先创建临时 bookId 解析源文件。
  /// 2. 全部写入和索引成功后，在事务中替换旧 bookId 的章节、段落、索引。
  /// 3. 成功后删除 staging 数据，保留原 bookId 和新内容。
  /// 4. 失败则删除 staging，原书仍可用。
  ///
  /// 返回新 taskId，调用方需监听任务状态。
  Future<String> reparseBook(String bookId) async {
    // 检查原书状态
    final db = await _db.database;
    final rows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: [bookId],
    );
    if (rows.isEmpty) {
      throw Exception('书籍不存在');
    }
    final book = Book.fromMap(rows.first);
    if (book.importStatus != 'ready') {
      throw Exception('书籍当前状态不可重新解析: ${book.importStatus}');
    }
    if (book.sourcePath == null || !File(book.sourcePath!).existsSync()) {
      throw Exception('源文件丢失');
    }

    final now = DateTime.now();
    final task = ImportTask(
      taskId: const Uuid().v4(),
      bookId: bookId,
      filePath: book.sourcePath,
      fileName: book.sourceFileName ?? book.title,
      fileSize: book.sourceFileSize,
      fileHash: book.sourceFileHash,
      phase: ImportPhase.pending,
      createdAt: now,
      updatedAt: now,
    );

    _addTask(task);
    _startLoop();
    return task.taskId;
  }

  /// 重试一个失败或已完成的任务。
  Future<void> retryTask(String taskId) async {
    final task = _findTask(taskId);
    if (task == null) return;

    _updateTask(
      taskId,
      task.copyWith(
        phase: ImportPhase.pending,
        processedParagraphs: 0,
        errorMessage: null,
        updatedAt: DateTime.now(),
      ),
    );
    _startLoop();
  }

  /// 从任务列表移除一个任务。
  ///
  /// - 已完成 / 已取消：只移除任务记录，不清理书籍。
  /// - 失败：尝试删除数据库中的半成品书籍，但清理失败也允许移除 UI 记录。
  /// - 活跃任务：不建议直接移除，应走 cancelTask。
  Future<void> removeTask(String taskId) async {
    final task = _findTask(taskId);
    if (task == null) return;

    // 已取消的任务已经在 cancelTask 中清理过书籍，不要再次清理。
    // 已完成的任务保留书籍。
    if (task.phase != ImportPhase.canceled && task.phase != ImportPhase.completed) {
      try {
        if (task.bookId != null) {
          await _library.deleteBook(task.bookId!);
        }
      } catch (e, stack) {
        debugPrint('ImportTaskService removeTask cleanup error: $e\n$stack');
        // 清理失败也允许移除 UI 记录
      }
    }

    _notifyStates.remove(taskId);
    final updated = tasksNotifier.value.where((t) => t.taskId != taskId).toList();
    tasksNotifier.value = updated;
    _refreshSummary();
  }

  /// 取消一个导入任务。
  ///
  /// - 等待中的任务：直接从队列移除，并清理可能已创建的半成品数据。
  /// - 执行中的任务：标记取消请求，任务在各阶段检查点自行中断并清理。
  /// - 已结束的任务：忽略。
  Future<void> cancelTask(String taskId) async {
    final task = _findTask(taskId);
    if (task == null || task.isTerminal) return;

    _cancellationFlags[taskId] = true;

    if (task.phase == ImportPhase.pending) {
      // 等待中的任务可以直接移除，清理可能已提前创建的书籍记录。
      await _cleanupBook(task.bookId);
      _notifyStates.remove(taskId);
      final updated = tasksNotifier.value.where((t) => t.taskId != taskId).toList();
      tasksNotifier.value = updated;
      _cancellationFlags.remove(taskId);
      return;
    }

    // 执行中的任务更新为「正在取消」状态，由 _runTask 内部检查点处理后续清理。
    _updateTask(
      taskId,
      task.copyWith(
        cancellationRequested: true,
        updatedAt: DateTime.now(),
      ),
    );
  }

  bool _isCanceled(String taskId) =>
      _cancellationFlags[taskId] == true;

  Future<void> _cleanupBook(String? bookId) async {
    if (bookId == null || bookId.isEmpty) return;
    try {
      await _library.deleteBook(bookId);
    } catch (e, stack) {
      debugPrint('ImportTaskService cleanupBook error: $e\n$stack');
    }
  }

  Future<void> _cleanupAndMarkCanceled(ImportTask task) async {
    final current = _findTask(task.taskId) ?? task;
    if (current.isTerminal) return;
    await _cleanupBook(current.bookId);
    _updateTask(
      current.taskId,
      current.copyWith(
        phase: ImportPhase.canceled,
        errorMessage: '已取消',
        cancellationRequested: false,
        updatedAt: DateTime.now(),
      ),
    );
    _cancellationFlags.remove(current.taskId);
    _notifyStates.remove(current.taskId);
  }

  void _addTask(ImportTask task) {
    tasksNotifier.value = [...tasksNotifier.value, task];
  }

  ImportTask? _findTask(String taskId) {
    // 复制一份遍历，避免 UI 并发增删任务时触发 ConcurrentModificationError
    final tasks = List<ImportTask>.of(tasksNotifier.value);
    try {
      return tasks.firstWhere((t) => t.taskId == taskId);
    } catch (_) {
      return null;
    }
  }

  void _updateTask(String taskId, ImportTask updated, {bool notify = true}) {
    final tasks = tasksNotifier.value;
    final index = tasks.indexWhere((t) => t.taskId == taskId);
    if (index >= 0) {
      tasks[index] = updated;
      if (notify) {
        // 通过 setter 触发通知，同时避免高频分配完整任务对象。
        tasksNotifier.value = List<ImportTask>.of(tasks);
      }
    }
    // 每次任务状态变化时同步更新轻量级摘要
    _refreshSummary();
  }

  void _refreshSummary() {
    final tasks = tasksNotifier.value;
    final summary = tasks
        .map((t) => ImportTaskSummary(
              taskId: t.taskId,
              phase: t.phase,
              cancellationRequested: t.cancellationRequested,
            ))
        .toList();
    if (!_listEqualsSummary(taskSummaryNotifier.value, summary)) {
      taskSummaryNotifier.value = summary;
    }
  }

  static bool _listEqualsSummary(
      List<ImportTaskSummary>? a, List<ImportTaskSummary>? b) {
    if (a == null) return b == null;
    if (b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _startLoop() {
    if (_processing) return;
    // 测试重置后可能遗留 _stopRequestedForTests，启动新循环前清除。
    _stopRequestedForTests = false;
    // 有任务开始执行时才启动看门狗，无任务时避免遗留 periodic timer。
    _startWatchdog();
    _processLoop();
  }

  void _startWatchdog() {
    _watchdogTimer ??= Timer.periodic(
      const Duration(seconds: 5),
      (_) => _watchdogCheck(),
    );
  }

  Future<void> _processLoop() async {
    if (_processing) return;
    _processing = true;
    _loopExitCompleter = Completer<void>();

    try {
      while (!_stopRequestedForTests) {
        ImportTask? next;
        // 复制列表遍历，避免任务增删时并发修改异常
        for (final task in List<ImportTask>.of(tasksNotifier.value)) {
          if (!task.isTerminal) {
            next = task;
            break;
          }
        }
        if (next == null) break;

        // 单个任务异常不能终止整个队列，必须继续处理下一个 pending。
        try {
          await _runTask(next);
        } catch (e, stack) {
          debugPrint('ImportTaskService run task error: $e\n$stack');
          _safeMarkFailed(
            next.taskId,
            '导入异常: $e',
          );
        }

        // 任务之间让出事件循环，给 UI 刷新上一任务完成状态的机会
        await Future.delayed(const Duration(milliseconds: 50));
      }
    } catch (e, stack) {
      debugPrint('ImportTaskService process loop error: $e\n$stack');
    } finally {
      _processing = false;
      _loopExitCompleter?.complete();
      // 队列空闲时停止看门狗，避免测试/后台留下 pending timer。
      if (!hasActiveTasks) {
        _watchdogTimer?.cancel();
        _watchdogTimer = null;
      }
    }
  }

  Future<void> _runTask(ImportTask task) async {
    // 任务可能已被用户从列表中移除（如 pending 取消），直接跳过并清理。
    if (_findTask(task.taskId) == null) {
      await _cleanupBook(task.bookId);
      return;
    }

    if (_isCanceled(task.taskId)) {
      await _cleanupAndMarkCanceled(task);
      return;
    }

    final now = DateTime.now();
    _updateTask(
      task.taskId,
      task.copyWith(startedAt: task.startedAt ?? now, updatedAt: now),
    );

    ImportBookResult result;
    try {
      if (task.filePath != null && task.phase == ImportPhase.pending) {
        // 检查是否是重新解析任务（bookId 已存在且状态为 ready）
        final db = await _db.database;
        final bookRows = await db.query(
          'books',
          columns: ['import_status'],
          where: 'id = ?',
          whereArgs: [task.bookId],
        );
        final isReparse = bookRows.isNotEmpty &&
            (bookRows.first['import_status'] as String?) == 'ready';

        if (isReparse) {
          // 重新解析：先清理旧数据，再重新导入
          result = await _import.reparseBook(
            bookId: task.bookId!,
            filePath: task.filePath!,
            onProgress: (progress) => _applyProgress(task.taskId, progress),
            shouldCancel: () => _isCanceled(task.taskId),
          );
        } else {
          // 新导入任务
          result = await _import.importBook(
            filePath: task.filePath!,
            displayName: task.fileName,
            bookId: task.bookId,
            onProgress: (progress) => _applyProgress(task.taskId, progress),
            shouldCancel: () => _isCanceled(task.taskId),
          );
        }
      } else if (task.bookId != null) {
        // 恢复/重试已有记录的任务。
        result = await _import.resumeImport(
          task.bookId!,
          onProgress: (progress) => _applyProgress(task.taskId, progress),
          shouldCancel: () => _isCanceled(task.taskId),
        );
      } else {
        _updateTask(
          task.taskId,
          task.copyWith(
            phase: ImportPhase.failed,
            errorMessage: '任务缺少文件路径或书籍 ID',
            updatedAt: DateTime.now(),
          ),
        );
        return;
      }
    } on ImportCanceledException {
      await _cleanupAndMarkCanceled(_findTask(task.taskId) ?? task);
      return;
    } catch (e, stack) {
      debugPrint('ImportTaskService run task error: $e\n$stack');
      if (_isCanceled(task.taskId)) {
        await _cleanupAndMarkCanceled(_findTask(task.taskId) ?? task);
        return;
      }
      _updateTask(
        task.taskId,
        task.copyWith(
          phase: ImportPhase.failed,
          errorMessage: '导入异常: $e',
          updatedAt: DateTime.now(),
        ),
      );
      return;
    }

    final current = _findTask(task.taskId) ?? task;

    // 如果任务已被请求取消，统一清理并标记为 canceled，覆盖任何中间状态。
    if (_isCanceled(task.taskId) && !current.isTerminal) {
      await _cleanupAndMarkCanceled(current);
      return;
    }

    // 如果看门狗已强制标记失败，忽略陈旧结果，避免覆盖失败状态。
    if (current.isTerminal) {
      debugPrint('ImportTaskService: task ${task.taskId} already terminal (${current.phase}), ignoring stale result');
      return;
    }

    if (result.status == ImportStatus.success) {
      _updateTask(
        task.taskId,
        current.copyWith(
          bookId: result.bookId ?? current.bookId,
          phase: ImportPhase.completed,
          totalParagraphs: result.paragraphCount,
          processedParagraphs: result.indexedParagraphCount,
          errorMessage: null,
          updatedAt: DateTime.now(),
        ),
      );
    } else {
      _updateTask(
        task.taskId,
        current.copyWith(
          bookId: result.bookId ?? current.bookId,
          phase: ImportPhase.failed,
          errorMessage: result.errorMessage ?? '导入失败',
          updatedAt: DateTime.now(),
        ),
      );
    }
  }

  void _applyProgress(String taskId, ImportProgress progress) {
    final task = _findTask(taskId);
    if (task == null || task.phase == ImportPhase.canceled) return;

    final now = DateTime.now();
    final updated = task.copyWith(
      phase: progress.phase,
      totalParagraphs: progress.totalParagraphs,
      processedParagraphs: progress.indexedParagraphs,
      // 失败原因透传，避免 UI 看到 phase=failed 但 errorMessage 为空。
      errorMessage: progress.errorMessage ?? task.errorMessage,
      updatedAt: now,
      subPhase: progress.subPhase,
      message: progress.message,
      totalBytes: progress.totalBytes,
      processedBytes: progress.processedBytes,
      totalUnits: progress.totalUnits,
      processedUnits: progress.processedUnits,
      unitLabel: progress.unitLabel,
    );

    // 无论是否通知 UI，都先把最新进度写回任务内部状态，保证下一次通知时数据准确。
    _updateTask(taskId, updated, notify: false);

    final last = _notifyStates[taskId];
    final isTerminal = progress.phase == ImportPhase.completed ||
        progress.phase == ImportPhase.failed ||
        progress.phase == ImportPhase.canceled;
    final shouldNotify = last == null ||
        progress.phase != last.phase ||
        isTerminal ||
        now.difference(last.time).inMilliseconds >= _notifyMinIntervalMs ||
        (progress.totalParagraphs > 0 &&
            progress.indexedParagraphs - last.processed >=
                _processedThreshold(progress.totalParagraphs));

    if (shouldNotify) {
      _notifyStates[taskId] = _NotifyState(
        progress.phase,
        progress.indexedParagraphs,
        now,
      );
      // 通过 setter 触发 UI 刷新，避免直接调用 protected 的 notifyListeners。
      tasksNotifier.value = List<ImportTask>.of(tasksNotifier.value);
    }
  }

  int _processedThreshold(int totalParagraphs) {
    // 大文件按 2% 段落通知，小文件至少每 50 段通知一次，避免小文件完全不更新。
    final percent = totalParagraphs * _notifyProcessedPercent ~/ 100;
    return percent > _notifyProcessedThreshold ? percent : _notifyProcessedThreshold;
  }

  /// 看门狗：定期检查任务是否卡住，尤其是解析阶段。
  ///
  /// 若某活跃任务超过指定时间没有更新进度，则强制标记为 failed，
  /// 同时设置取消标记让正在运行的任务在各阶段检查点自行中断，
  /// 并触发队列继续执行后续任务。
  void _watchdogCheck() {
    final now = DateTime.now();
    for (final task in List<ImportTask>.of(tasksNotifier.value)) {
      if (task.isTerminal) continue;

      // pending 任务只是排队，不应超时
      if (task.phase == ImportPhase.pending) continue;

      // 取消中的任务不应再被标记为失败
      if (task.cancellationRequested) continue;

      // 只有真正在执行的阶段才检查超时
      if (!_isRunningPhase(task.phase)) continue;

      final timeout = task.phase == ImportPhase.parsing
          ? const Duration(seconds: _parsingTimeoutSeconds)
          : const Duration(seconds: _otherTimeoutSeconds);

      if (now.difference(task.updatedAt) > timeout) {
        debugPrint('ImportTaskService watchdog: task ${task.taskId} (${task.phase}) '
            'stuck for ${now.difference(task.updatedAt).inSeconds}s, marking failed');
        // 设置取消标记，让正在运行的任务在 shouldCancel 检查点退出
        _cancellationFlags[task.taskId] = true;
        _safeMarkFailed(
          task.taskId,
          task.phase == ImportPhase.parsing
              ? '解析超时，请检查文件编码或文件内容'
              : '处理超时，请检查文件是否正常',
        );
      }
    }
  }

  static bool _isRunningPhase(String phase) {
    return phase == ImportPhase.copying ||
        phase == ImportPhase.parsing ||
        phase == ImportPhase.writing ||
        phase == ImportPhase.indexing;
  }

  /// 安全地把任务标记为失败：只处理仍存在的非终端任务。
  void _safeMarkFailed(String taskId, String errorMessage) {
    final task = _findTask(taskId);
    if (task == null || task.isTerminal) return;

    _updateTask(
      taskId,
      task.copyWith(
        phase: ImportPhase.failed,
        errorMessage: errorMessage,
        updatedAt: DateTime.now(),
      ),
    );
  }
}
