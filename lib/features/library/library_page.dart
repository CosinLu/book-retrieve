import 'dart:async';

import 'package:flutter/material.dart';
import '../../core/models/book.dart';
import '../import/import_service.dart';
import '../import/import_task_service.dart';
import '../library/library_service.dart';
import '../support/support_author_page.dart';
import 'book_detail_page.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  final LibraryService _service = LibraryService();
  List<Book> _books = [];
  bool _loading = true;
  String? _error;
  final Set<String> _deletingBookIds = <String>{};
  final Set<String> _retryingBookIds = <String>{};
  final Set<String> _reparsingBookIds = <String>{};

  bool _isRefreshing = false;
  bool _pendingRefresh = false;
  Timer? _refreshDebounceTimer;

  @override
  void initState() {
    super.initState();
    _loadBooks();
    // 监听全局导入任务状态，关键变化后自动刷新书库列表
    ImportTaskService().tasksNotifier.addListener(_onTasksChanged);
    // 书库加载完成后，后台触发一次版本过期检测（不阻塞 UI）
    _lightResumeInBackground();
  }

  @override
  void dispose() {
    _refreshDebounceTimer?.cancel();
    ImportTaskService().tasksNotifier.removeListener(_onTasksChanged);
    super.dispose();
  }

  /// 导入任务状态变化时，防抖刷新书库。
  ///
  /// 普通 processedParagraphs 变化不会立即触发查库，只有 phase 关键变化
  /// 或稳定 500ms 后才刷新一次。
  void _onTasksChanged() {
    _refreshDebounceTimer?.cancel();
    _refreshDebounceTimer = Timer(const Duration(milliseconds: 500), () {
      _refreshDebounceTimer = null;
      if (mounted) {
        _loadBooks(silent: _books.isNotEmpty);
      }
    });
  }

  /// 加载书库列表。
  ///
  /// - [silent] 为 false 时显示全屏 loading（首次进入 / 用户手动刷新）。
  /// - [silent] 为 true 时保留旧列表，只更新数据，不切换全屏 loading。
  Future<void> _loadBooks({bool silent = false}) async {
    if (!mounted) return;

    // 防止并发刷新：如果正在刷新，只标记待刷新，当前刷新结束后再补一次。
    if (_isRefreshing) {
      _pendingRefresh = true;
      return;
    }

    _isRefreshing = true;
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    try {
      final books = await _service.getAllBooks();
      if (!mounted) return;
      setState(() {
        _books = books;
        if (!silent) _loading = false;
        _error = null;
      });
    } catch (e) {
      debugPrint('LibraryPage _loadBooks error: $e');
      if (!mounted) return;
      if (!silent) {
        setState(() {
          _loading = false;
          _error = e.toString();
        });
      }
    } finally {
      _isRefreshing = false;
      if (mounted && _pendingRefresh) {
        _pendingRefresh = false;
        Future.delayed(const Duration(milliseconds: 100), () {
          _loadBooks(silent: _books.isNotEmpty);
        });
      } else if (mounted && !silent && _loading) {
        setState(() => _loading = false);
      }
    }
  }

  /// 后台轻量续建：只处理 ready / indexing 且版本过期的书籍，不阻塞书库加载。
  ///
  /// parsing / writing / failed 由全局 [ImportTaskService] 负责恢复与执行。
  /// 当导入服务正在活跃时跳过，避免并发操作同一本书。
  Future<void> _lightResumeInBackground() async {
    if (ImportTaskService().hasActiveTasks) return;
    try {
      await _service.checkAndRebuildOutdatedIndexes();
    } catch (e) {
      debugPrint('Background resume indexes error: $e');
    }
    // 续建后刷新书库列表（如果页面还在）
    if (mounted) {
      await _loadBooks(silent: _books.isNotEmpty);
    }
  }

  Future<void> _retryBookIndex(Book book) async {
    if (_retryingBookIds.contains(book.id)) return;
    _retryingBookIds.add(book.id);
    setState(() {});
    try {
      await _service.retryBookIndex(book.id);
    } catch (e) {
      debugPrint('Retry book index error: $e');
    } finally {
      if (mounted) {
        _retryingBookIds.remove(book.id);
        setState(() {});
      }
    }
    if (mounted) {
      await _loadBooks(silent: _books.isNotEmpty);
    }
  }

  Future<void> _reparseBook(Book book) async {
    if (_reparsingBookIds.contains(book.id)) return;
    _reparsingBookIds.add(book.id);
    setState(() {});
    try {
      final result = await _service.reparseBook(book.id);
      if (result.status == ImportStatus.failed) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('重新解析《${book.title}》失败: ${result.errorMessage}')),
          );
        }
      }
    } catch (e) {
      debugPrint('Reparse book error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重新解析《${book.title}》失败: $e')),
        );
      }
    } finally {
      if (mounted) {
        _reparsingBookIds.remove(book.id);
        setState(() {});
        await _loadBooks(silent: _books.isNotEmpty);
      }
    }
  }

  Future<void> _deleteBook(Book book) async {
    if (_deletingBookIds.contains(book.id)) return;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除书籍'),
        content: Text('将删除《${book.title}》及其所有章节、索引和缓存。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirm != true) return;

    _deletingBookIds.add(book.id);
    setState(() {});
    try {
      await _service.deleteBook(book.id);
    } catch (e) {
      debugPrint('Delete book error: $e');
      if (mounted) {
        _deletingBookIds.remove(book.id);
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('删除《${book.title}》失败: $e')),
        );
        return;
      }
    }
    if (mounted) {
      _deletingBookIds.remove(book.id);
      setState(() {});
      await _loadBooks(silent: _books.isNotEmpty);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('书库'),
        actions: [
          IconButton(
            icon: const Icon(Icons.volunteer_activism_outlined),
            tooltip: '支持作者',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const SupportAuthorPage()),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.storage),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const StorageStatsPage()),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          _buildImportStatusBanner(),
          Expanded(child: _buildContent()),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _loadBooks(silent: _books.isNotEmpty),
        tooltip: '刷新书库',
        child: const Icon(Icons.refresh),
      ),
    );
  }

  /// 轻量导入状态条：直接读取任务服务，不触发查库。
  Widget _buildImportStatusBanner() {
    return ValueListenableBuilder<List<ImportTask>>(
      valueListenable: ImportTaskService().tasksNotifier,
      builder: (context, tasks, _) {
        final activeTasks = tasks.where((t) => t.isActive).toList();
        if (activeTasks.isEmpty) return const SizedBox.shrink();

        // 队列一次只执行一本，但防御性地取第一个活跃任务展示
        final task = activeTasks.first;
        return Card(
          margin: const EdgeInsets.all(12),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              children: [
                SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    value: task.totalParagraphs > 0
                        ? task.processedParagraphs / task.totalParagraphs
                        : 0,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '正在导入《${task.fileName}》',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w500),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        task.phase == ImportPhase.pending
                            ? '排队等待中...'
                            : '${task.statusLabel} · ${task.processedParagraphs}/${task.totalParagraphs} 段'
                                '${task.estimatedRemainingLabel != null ? ' · ${task.estimatedRemainingLabel}' : ''}',
                        style: const TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildContent() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return _LibraryErrorView(
        error: _error!,
        onRetry: () => _loadBooks(silent: _books.isNotEmpty),
      );
    }
    if (_books.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24.0),
          child: Text(
            '书库为空\n\n请前往「导入」页面添加书籍',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey),
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: _books.length,
      itemBuilder: (context, index) {
        final book = _books[index];
        return _BookListTile(
          book: book,
          isDeleting: _deletingBookIds.contains(book.id),
          isRetrying: _retryingBookIds.contains(book.id),
          isReparsing: _reparsingBookIds.contains(book.id),
          onTap: () => _openBookDetail(book),
          onRetry: () => _retryBookIndex(book),
          onReparse: () => _reparseBook(book),
          onDelete: () => _deleteBook(book),
        );
      },
    );
  }

  void _openBookDetail(Book book) {
    if (book.importStatus != 'ready') {
      // 非 ready 状态的书籍只提示，不跳转详情页，避免看到半成品
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            book.importStatus == 'indexing'
                ? '《${book.title}》正在索引中，请稍后再试'
                : '《${book.title}》尚未导入完成，请等待或重试',
          ),
        ),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BookDetailPage(book: book),
      ),
    );
  }
}

class _BookListTile extends StatelessWidget {
  final Book book;
  final bool isDeleting;
  final bool isRetrying;
  final bool isReparsing;
  final VoidCallback onTap;
  final VoidCallback onRetry;
  final VoidCallback onReparse;
  final VoidCallback onDelete;

  const _BookListTile({
    required this.book,
    required this.isDeleting,
    required this.isRetrying,
    this.isReparsing = false,
    required this.onTap,
    required this.onRetry,
    required this.onReparse,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final statusColor = _statusColor();
    final statusIcon = _statusIcon();

    return ListTile(
      leading: statusIcon != null
          ? Icon(statusIcon, color: statusColor, size: 20)
          : null,
      title: Text(book.title),
      subtitle: Text(
        _subtitle(),
        style: TextStyle(color: statusColor),
      ),
      trailing: isDeleting
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : PopupMenuButton<String>(
              onSelected: (value) {
                switch (value) {
                  case 'detail':
                    onTap();
                    break;
                  case 'reparse':
                    onReparse();
                    break;
                  case 'retry':
                    onRetry();
                    break;
                  case 'delete':
                    onDelete();
                    break;
                }
              },
              itemBuilder: (context) => [
                const PopupMenuItem(
                  value: 'detail',
                  child: Row(
                    children: [
                      Icon(Icons.info_outline, size: 20),
                      SizedBox(width: 8),
                      Text('查看详情'),
                    ],
                  ),
                ),
                if (book.importStatus == 'ready')
                  PopupMenuItem(
                    value: 'reparse',
                    enabled: !isReparsing,
                    child: Row(
                      children: [
                        const Icon(Icons.refresh, size: 20),
                        const SizedBox(width: 8),
                        Text(isReparsing ? '重新解析中...' : '重新解析'),
                      ],
                    ),
                  ),
                if (book.importStatus == 'failed')
                  const PopupMenuItem(
                    value: 'retry',
                    child: Row(
                      children: [
                        Icon(Icons.replay, size: 20),
                        SizedBox(width: 8),
                        Text('重试索引'),
                      ],
                    ),
                  ),
                const PopupMenuItem(
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(Icons.delete_outline, size: 20, color: Colors.red),
                      SizedBox(width: 8),
                      Text('删除', style: TextStyle(color: Colors.red)),
                    ],
                  ),
                ),
              ],
            ),
      onTap: isDeleting ? null : onTap,
    );
  }

  String _subtitle() {
    final base = '${book.author ?? '未知作者'} · '
        '${book.chapterCount}章 · '
        '${book.paragraphCount}段';
    if (book.importStatus == 'ready') return base;
    if (book.importStatus == 'parsing') {
      return '$base · 解析文本中';
    }
    if (book.importStatus == 'writing') {
      return '$base · 写入正文中 ${book.indexedParagraphCount}/${book.paragraphCount}';
    }
    if (book.importStatus == 'indexing') {
      return '$base · 建立索引中 ${book.indexedParagraphCount}/${book.paragraphCount}';
    }
    return '$base · 导入失败 · ${book.importError ?? "请重试"}';
  }

  Color? _statusColor() {
    if (book.importStatus == 'ready') return null;
    if (book.importStatus == 'indexing') return Colors.orange;
    return Colors.red;
  }

  IconData? _statusIcon() {
    if (book.importStatus == 'ready') return null;
    if (book.importStatus == 'indexing') return Icons.hourglass_top;
    return Icons.error_outline;
  }
}

class _LibraryErrorView extends StatelessWidget {
  final String error;
  final VoidCallback onRetry;

  const _LibraryErrorView({
    required this.error,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, size: 40),
            const SizedBox(height: 12),
            const Text('书库加载失败'),
            const SizedBox(height: 8),
            Text(
              error,
              textAlign: TextAlign.center,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: onRetry,
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }
}

class StorageStatsPage extends StatefulWidget {
  const StorageStatsPage({super.key});

  @override
  State<StorageStatsPage> createState() => _StorageStatsPageState();
}

class _StorageStatsPageState extends State<StorageStatsPage> {
  final LibraryService _service = LibraryService();
  List<BookStorageStat> _stats = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final stats = await _service.getStorageStats();
      if (!mounted) return;
      setState(() {
        _stats = stats;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('存储管理')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? _LibraryErrorView(error: _error!, onRetry: _load)
              : ListView.builder(
                  itemCount: _stats.length,
                  itemBuilder: (context, index) {
                    final s = _stats[index];
                    return ListTile(
                      title: Text(s.title ?? '未知书籍'),
                      subtitle: Text(
                        '源文件: ${_formatBytes(s.sourceFileBytes)} | '
                        '解析文本: ${_formatBytes(s.parsedTextBytes)} | '
                        '索引: ${_formatBytes(s.indexBytes)} | '
                        '合计: ${_formatBytes(s.totalBytes)}',
                      ),
                    );
                  },
                ),
    );
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '${bytes}B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
  }
}

