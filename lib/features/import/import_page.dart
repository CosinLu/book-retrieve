import 'dart:async';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../../core/constants/supported_formats.dart';
import 'import_service.dart';
import 'import_task_service.dart';

class ImportPage extends StatefulWidget {
  const ImportPage({super.key});

  @override
  State<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends State<ImportPage> {
  bool _completedExpanded = false;

  Future<void> _pickAndEnqueue() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: SupportedBookFormats.allowedExtensions,
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty) return;

    final path = result.files.first.path;
    if (path == null) return;

    if (!SupportedBookFormats.isSupportedPath(path)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('不支持的文件类型。当前仅支持 ${SupportedBookFormats.displayLabel}'),
          ),
        );
      }
      return;
    }

    if (mounted) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => const AlertDialog(
          content: Row(
            children: [
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 16),
              Text('正在检查文件...'),
            ],
          ),
        ),
      );
    }

    DuplicateCheckResult dupResult;
    try {
      dupResult = await ImportTaskService().enqueueImport(
        filePath: path,
        displayName: result.files.first.name,
      );
    } finally {
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }

    if (!mounted) return;

    switch (dupResult.type) {
      case DuplicateType.none:
        final service = ImportTaskService();
        final isBusy = service.hasActiveTasks;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              isBusy
                  ? '《${result.files.first.name}》已加入导入队列'
                  : '开始导入《${result.files.first.name}》',
            ),
          ),
        );
      case DuplicateType.alreadyImported:
        _showAlreadyImportedDialog(dupResult);
      case DuplicateType.alreadyQueued:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(dupResult.message)),
        );
      case DuplicateType.alreadyFailed:
        _showRetryFailedDialog(dupResult);
      case DuplicateType.sameNameDifferentContent:
        _showSameNameDialog(dupResult, path, result.files.first.name);
    }
  }

  void _showAlreadyImportedDialog(DuplicateCheckResult result) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('书籍已存在'),
        content: Text(result.message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
          if (result.bookId != null)
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                _reparseBook(result.bookId!);
              },
              child: const Text('重新解析'),
            ),
        ],
      ),
    );
  }

  void _showRetryFailedDialog(DuplicateCheckResult result) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入失败'),
        content: Text('${result.message}\n\n是否重试导入？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          if (result.taskId != null)
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                ImportTaskService().retryTask(result.taskId!);
              },
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  void _showSameNameDialog(DuplicateCheckResult result, String filePath, String fileName) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('同名书籍已存在'),
        content: Text(result.message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final dupResult = await ImportTaskService().replaceAndReimport(
                filePath: filePath,
                displayName: fileName,
                oldBookId: result.bookId!,
              );
              if (dupResult.type == DuplicateType.none && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('已替换并重新导入《$fileName》')),
                );
              }
            },
            child: const Text('替换并重新解析'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final dupResult = await ImportTaskService().enqueueImport(
                filePath: filePath,
                displayName: fileName,
              );
              if (dupResult.type == DuplicateType.none && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('《$fileName》已作为新书导入')),
                );
              }
            },
            child: const Text('作为新书导入'),
          ),
        ],
      ),
    );
  }

  Future<void> _reparseBook(String bookId) async {
    try {
      await ImportTaskService().reparseBook(bookId);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已加入重新解析队列')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重新解析失败: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<ImportTaskSummary>>(
      valueListenable: ImportTaskService().taskSummaryNotifier,
      builder: (context, summary, _) {
        return Scaffold(
          appBar: AppBar(title: const Text('导入书籍')),
          body: Padding(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(),
                const SizedBox(height: 16),
                Expanded(
                  child: _buildBody(),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildBody() {
    final tasks = ImportTaskService().tasksNotifier.value;
    if (tasks.isEmpty) {
      return _buildEmptyState();
    }
    final activeTasks = tasks.where((t) => !t.isTerminal).toList();
    final completedTasks = tasks.where((t) => t.isTerminal).toList();
    return _buildTaskList(activeTasks, completedTasks);
  }

  Widget _buildHeader() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ElevatedButton.icon(
              onPressed: _pickAndEnqueue,
              icon: const Icon(Icons.file_open),
              label: Text('选择 ${SupportedBookFormats.displayLabel} 文件'),
            ),
            const SizedBox(height: 12),
            Text(
              '支持格式：${SupportedBookFormats.displayLabel}\n'
              '导入后将在本地建立索引，无需联网即可搜索。',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.grey, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    return const Center(
      child: Text(
        '暂无导入任务\n\n点击上方按钮选择 TXT 文件',
        textAlign: TextAlign.center,
        style: TextStyle(color: Colors.grey),
      ),
    );
  }

  Widget _buildTaskList(List<ImportTask> active, List<ImportTask> completed) {
    const maxVisibleHistory = 20;
    final visibleCompleted = completed.length > maxVisibleHistory
        ? completed.take(maxVisibleHistory).toList()
        : completed;
    final hasMoreHistory = completed.length > maxVisibleHistory;

    final completedCount = completed.where((t) => t.phase == ImportPhase.completed).length;
    final failedCount = completed.where((t) => t.phase == ImportPhase.failed).length;
    final canceledCount = completed.where((t) => t.phase == ImportPhase.canceled).length;

    final parts = <String>[];
    if (completedCount > 0) parts.add('已完成 $completedCount 个');
    if (failedCount > 0) parts.add('失败 $failedCount 个');
    if (canceledCount > 0) parts.add('已取消 $canceledCount 个');
    final historyTitle = parts.isEmpty ? '历史任务' : parts.join(' · ');

    final itemCount = active.length + (visibleCompleted.isNotEmpty ? 1 : 0);

    return ListView.builder(
      itemCount: itemCount,
      itemBuilder: (context, index) {
        if (index < active.length) {
          return _TaskCard(key: ValueKey(active[index].taskId), taskId: active[index].taskId);
        }
        // 历史任务区
        return ExpansionTile(
          title: Text(historyTitle),
          subtitle: const Text('点击展开历史任务记录'),
          initiallyExpanded: _completedExpanded,
          onExpansionChanged: (expanded) {
            setState(() => _completedExpanded = expanded);
          },
          children: [
            ...visibleCompleted.map((t) => _TaskCard(key: ValueKey(t.taskId), taskId: t.taskId)),
            if (hasMoreHistory)
              Padding(
                padding: const EdgeInsets.all(8.0),
                child: Text(
                  '还有 ${completed.length - maxVisibleHistory} 条历史任务未显示',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 单个任务卡片，独立监听 tasksNotifier，只刷新自己。
class _TaskCard extends StatefulWidget {
  final String taskId;

  const _TaskCard({required this.taskId, super.key});

  @override
  State<_TaskCard> createState() => _TaskCardState();
}

class _TaskCardState extends State<_TaskCard> {
  final ImportTaskService _service = ImportTaskService();
  ImportTask? _task;
  Timer? _stalledTimer;

  @override
  void initState() {
    super.initState();
    _updateTask();
    _service.tasksNotifier.addListener(_onTasksChanged);
    _startStalledTimer();
  }

  @override
  void dispose() {
    _stalledTimer?.cancel();
    _service.tasksNotifier.removeListener(_onTasksChanged);
    super.dispose();
  }

  void _updateTask() {
    final tasks = _service.tasksNotifier.value;
    final index = tasks.indexWhere((t) => t.taskId == widget.taskId);
    _task = index >= 0 ? tasks[index] : null;
  }

  void _onTasksChanged() {
    final previous = _task;
    _updateTask();
    if (_task != previous && mounted) {
      setState(() {});
    }
    _startStalledTimer();
  }

  void _startStalledTimer() {
    final task = _task;
    if (task != null && task.phase == ImportPhase.parsing) {
      _stalledTimer ??= Timer.periodic(const Duration(seconds: 5), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _stalledTimer?.cancel();
      _stalledTimer = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final task = _task;
    if (task == null) return const SizedBox.shrink();

    final isFailed = task.phase == ImportPhase.failed;
    final isCompleted = task.phase == ImportPhase.completed;
    final isCanceled = task.phase == ImportPhase.canceled;
    final isPending = task.phase == ImportPhase.pending;
    final isParsing = task.phase == ImportPhase.parsing;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _buildStatusIcon(task),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        task.fileName,
                        style: const TextStyle(
                          fontWeight: FontWeight.w500,
                          fontSize: 16,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _statusLabel(task),
                        style: TextStyle(
                          color: isFailed
                              ? Colors.red
                              : isCompleted
                                  ? Colors.green
                                  : isCanceled
                                      ? Colors.grey
                                      : Colors.orange,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
                if (task.isTerminal)
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    tooltip: '移除记录',
                    onPressed: () => _service.removeTask(task.taskId),
                  )
                else
                  TextButton(
                    onPressed: task.cancellationRequested
                        ? null
                        : () => _showCancelDialog(task),
                    style: TextButton.styleFrom(foregroundColor: Colors.grey),
                    child: Text(task.cancellationRequested ? '取消中' : '取消'),
                  ),
              ],
            ),
            // 终态任务不显示进度条
            if (!isFailed && !isCompleted && !isCanceled) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(
                value: _progressValue(task),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      _progressLabel(task),
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (!isPending &&
                      !isParsing &&
                      task.totalParagraphs > 0 &&
                      task.estimatedRemainingLabel != null)
                    Text(
                      task.estimatedRemainingLabel!,
                      style: const TextStyle(fontSize: 12, color: Colors.orange),
                    ),
                ],
              ),
              if (_isParsingStalled(task)) ...[
                const SizedBox(height: 6),
                const Text(
                  '解析耗时较长，可继续等待或取消',
                  style: TextStyle(fontSize: 12, color: Colors.orange),
                ),
              ],
            ],
            if (isFailed && task.errorMessage != null) ...[
              const SizedBox(height: 12),
              Text(
                task.errorMessage!,
                style: const TextStyle(color: Colors.red, fontSize: 13),
              ),
            ],
            if (isFailed) ...[
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => _service.removeTask(task.taskId),
                    child: const Text('删除'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => _service.retryTask(task.taskId),
                    child: const Text('重试'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildStatusIcon(ImportTask task) {
    if (task.phase == ImportPhase.completed) {
      return const Icon(Icons.check_circle, color: Colors.green, size: 28);
    }
    if (task.phase == ImportPhase.failed) {
      return const Icon(Icons.error_outline, color: Colors.red, size: 28);
    }
    if (task.phase == ImportPhase.canceled) {
      return const Icon(Icons.cancel_outlined, color: Colors.grey, size: 28);
    }
    if (task.phase == ImportPhase.pending) {
      return const Icon(Icons.hourglass_empty, color: Colors.grey, size: 28);
    }
    return SizedBox(
      width: 24,
      height: 24,
      child: CircularProgressIndicator(
        strokeWidth: 2,
        value: task.totalParagraphs > 0 ? task.progress : null,
      ),
    );
  }

  String _statusLabel(ImportTask task) {
    if (task.phase == ImportPhase.parsing && task.message != null && task.message!.isNotEmpty) {
      return '解析文本中';
    }
    return task.statusLabel;
  }

  double? _progressValue(ImportTask task) {
    if (task.phase == ImportPhase.parsing) {
      return task.subProgress;
    }
    if (task.totalParagraphs > 0) {
      return task.progress;
    }
    return null;
  }

  String _progressLabel(ImportTask task) {
    if (task.cancellationRequested) return '正在取消…';
    if (task.phase == ImportPhase.pending) return '排队等待中…';
    if (task.phase == ImportPhase.copying) return '复制文件中…';
    if (task.phase == ImportPhase.parsing) {
      final message = task.message;
      if (message != null && message.isNotEmpty) {
        return message;
      }
      return '正在解析文本…';
    }
    if (task.totalParagraphs > 0) {
      return '${task.processedParagraphs} / ${task.totalParagraphs} 段';
    }
    return task.statusLabel;
  }

  bool _isParsingStalled(ImportTask task) {
    if (task.phase != ImportPhase.parsing) return false;
    if (task.cancellationRequested) return false;
    return DateTime.now().difference(task.updatedAt) > const Duration(seconds: 10);
  }

  Future<void> _showCancelDialog(ImportTask task) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('取消导入'),
        content: Text('确定要取消《${task.fileName}》的导入吗？已写入的数据将被清理。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('继续导入'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认取消'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _service.cancelTask(task.taskId);
    }
  }
}
