import 'package:flutter/material.dart';
import '../../core/models/book.dart';
import '../library/library_service.dart';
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
  String? _deletingBookId;
  String? _retryingBookId;

  @override
  void initState() {
    super.initState();
    _loadBooks();
    // 书库加载完成后，后台触发一次轻量续建（不阻塞 UI）
    _lightResumeInBackground();
  }

  Future<void> _loadBooks() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final books = await _service.getAllBooks();
      if (!mounted) return;
      setState(() {
        _books = books;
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

  /// 后台轻量续建：只处理少量批次，不阻塞书库加载
  Future<void> _lightResumeInBackground() async {
    try {
      // 先检测 normalizer_version 是否过期，需要时重建；再续建未完成的索引
      await _service.checkAndRebuildOutdatedIndexes();
      await _service.lightResumeIndexes();
    } catch (e) {
      debugPrint('Background resume indexes error: $e');
    }
    // 续建后刷新书库列表（如果页面还在）
    if (mounted) {
      await _loadBooks();
    }
  }

  Future<void> _retryBookIndex(Book book) async {
    setState(() => _retryingBookId = book.id);
    try {
      await _service.retryBookIndex(book.id);
    } catch (e) {
      debugPrint('Retry book index error: $e');
    } finally {
      if (mounted) {
        setState(() => _retryingBookId = null);
      }
    }
    if (mounted) {
      await _loadBooks();
    }
  }

  Future<void> _deleteBook(Book book) async {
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

    setState(() => _deletingBookId = book.id);
    try {
      await _service.deleteBook(book.id);
    } finally {
      if (mounted) {
        setState(() => _deletingBookId = null);
      }
    }
    if (mounted) {
      await _loadBooks();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('书库'),
        actions: [
          IconButton(
            icon: const Icon(Icons.storage),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const StorageStatsPage()),
            ),
          ),
        ],
      ),
      body: _buildBody(),
      floatingActionButton: FloatingActionButton(
        onPressed: _loadBooks,
        tooltip: '刷新书库',
        child: const Icon(Icons.refresh),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return _LibraryErrorView(error: _error!, onRetry: _loadBooks);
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
          isDeleting: _deletingBookId == book.id,
          isRetrying: _retryingBookId == book.id,
          onTap: () => _openBookDetail(book),
          onRetry: () => _retryBookIndex(book),
          onDelete: () => _deleteBook(book),
        );
      },
    );
  }

  void _openBookDetail(Book book) {
    if (book.importStatus != 'ready') {
      // 非 ready 状态的书籍也可以打开，但显示提示
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            book.importStatus == 'indexing'
                ? '《${book.title}》正在索引中，搜索可能不完整'
                : '《${book.title}》索引异常，请尝试重试索引',
          ),
        ),
      );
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
  final VoidCallback onTap;
  final VoidCallback onRetry;
  final VoidCallback onDelete;

  const _BookListTile({
    required this.book,
    required this.isDeleting,
    required this.isRetrying,
    required this.onTap,
    required this.onRetry,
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
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (book.importStatus == 'failed') ...[
                  isRetrying
                      ? const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : IconButton(
                          icon: const Icon(Icons.refresh),
                          tooltip: '重试索引',
                          onPressed: onRetry,
                        ),
                ],
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: '删除',
                  onPressed: onDelete,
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
    if (book.importStatus == 'indexing') {
      return '$base · 索引中 ${book.indexedParagraphCount}/${book.paragraphCount}';
    }
    return '$base · 索引失败 · ${book.importError ?? "请重试"}';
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
