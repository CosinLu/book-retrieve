import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/app_maintenance_service.dart';
import '../../core/models/book.dart';
import '../../core/models/search_hit.dart';
import '../chapter/chapter_page.dart';
import '../import/import_task_service.dart';
import '../library/library_service.dart';
import 'search_service.dart';
import 'search_history_service.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final SearchService _searchService = SearchService();
  final SearchHistoryService _historyService = SearchHistoryService();
  final LibraryService _libraryService = LibraryService();
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focusNode = FocusNode();

  List<SearchHit> _results = [];
  List<SearchHistoryRecord> _history = [];
  List<Book> _books = [];
  String? _selectedBookId;
  bool _loading = false;
  bool _hasSearched = false;
  bool _showHistoryPanel = true;
  bool _maintenanceRunning = false;
  bool _hasUnderMaintenanceBooks = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTextChanged);
    _focusNode.addListener(_onFocusChanged);
    _loadHistory();
    _loadBooks();
    _runMaintenance();
    // 全局导入任务状态变化时刷新书籍列表与维护提示
    ImportTaskService().tasksNotifier.addListener(_onTasksChanged);
  }

  Future<void> _runMaintenance() async {
    if (AppMaintenanceService.isRunning) return;
    if (!mounted) return;
    setState(() => _maintenanceRunning = true);
    try {
      // 循环小批推进，直到当前没有维护任务或达到最大轮次，
      // 每完成一批就自动重新执行当前关键词搜索。
      const maxIterations = 100;
      for (var i = 0; i < maxIterations && mounted; i++) {
        final work = await AppMaintenanceService().run();
        final query = _controller.text.trim();
        if (query.isNotEmpty && _hasSearched && mounted) {
          await _search();
        }
        if (work <= 0) break;
      }
    } catch (e) {
      debugPrint('SearchPage maintenance error: $e');
    }
    if (!mounted) return;
    setState(() => _maintenanceRunning = false);
  }

  Future<bool> _checkUnderMaintenanceBooks() async {
    try {
      return await _searchService.hasUnderMaintenanceBooks(
        bookIds: _selectedBookId != null ? [_selectedBookId!] : null,
      );
    } catch (e) {
      debugPrint('Check under maintenance books error: $e');
      return false;
    }
  }

  @override
  void dispose() {
    ImportTaskService().tasksNotifier.removeListener(_onTasksChanged);
    _controller.removeListener(_onTextChanged);
    _focusNode.removeListener(_onFocusChanged);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 导入任务状态变化时：刷新书籍下拉列表；若当前搜索无结果，尝试重新搜索。
  Future<void> _onTasksChanged() async {
    if (!mounted) return;
    await _loadBooks();

    if (!mounted) return;
    final query = _controller.text.trim();
    if (_hasSearched && query.isNotEmpty && _results.isEmpty) {
      await _search();
      return;
    }

    // 即使不重新搜索，也更新维护提示状态
    if (_hasSearched && _results.isEmpty) {
      final underMaintenance = await _checkUnderMaintenanceBooks();
      if (mounted) {
        setState(() => _hasUnderMaintenanceBooks = underMaintenance);
      }
    }
  }

  void _onTextChanged() {
    // 用户修改搜索框内容时，显示历史/建议面板
    setState(() => _showHistoryPanel = true);
  }

  void _onFocusChanged() {
    if (_focusNode.hasFocus) {
      setState(() => _showHistoryPanel = true);
    }
  }

  Future<void> _loadHistory() async {
    final history = await _historyService.getRecentHistory();
    if (!mounted) return;
    setState(() => _history = history);
  }

  Future<void> _loadBooks() async {
    final books = await _libraryService.getAllBooks();
    if (!mounted) return;
    setState(() => _books = books);
  }

  Future<void> _search() async {
    final query = _controller.text.trim();
    if (query.isEmpty) return;

    if (!mounted) return;
    setState(() {
      _loading = true;
      _hasSearched = true;
    });

    List<SearchHit> results;
    try {
      results = await _searchService.search(
        query: query,
        bookIds: _selectedBookId != null ? [_selectedBookId!] : null,
      );
      await _historyService.saveQuery(query);
      await _loadHistory();
    } catch (e) {
      debugPrint('Search error: $e');
      results = [];
    }

    var underMaintenance = false;
    if (results.isEmpty) {
      underMaintenance = await _checkUnderMaintenanceBooks();
    }

    if (!mounted) return;
    setState(() {
      _results = results;
      _loading = false;
      _hasUnderMaintenanceBooks = underMaintenance;
      // 无结果时仍显示历史作为辅助；有结果时隐藏历史避免干扰
      _showHistoryPanel = results.isEmpty;
    });
  }

  void _onFilterChanged(String? bookId) {
    setState(() => _selectedBookId = bookId);
    // 如果当前已有查询且已执行过搜索，自动按新范围重新搜索
    final query = _controller.text.trim();
    if (query.isNotEmpty && _hasSearched) {
      _search();
    }
  }

  Future<void> _deleteHistoryRecord(String id) async {
    await _historyService.deleteRecord(id);
    _loadHistory();
  }

  Future<void> _clearAllHistory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空搜索历史'),
        content: const Text('确定要清空全部搜索历史吗？此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _historyService.clearAll();
      _loadHistory();
    }
  }

  void _onHistoryTap(String query) {
    _controller.text = query;
    // 将光标移到末尾，保持输入框焦点
    _controller.selection = TextSelection.collapsed(offset: query.length);
    _search();
  }

  Future<void> _copyQuote(SearchHit hit) async {
    final quote = '《${hit.bookTitle}》${hit.chapterTitle}：${hit.snippet}';
    await Clipboard.setData(ClipboardData(text: quote));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('引用已复制到剪贴板')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('搜索')),
      body: Column(
        children: [
          if (_maintenanceRunning)
            const MaterialBanner(
              content: Text('正在处理书籍，请稍后…'),
              leading: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              actions: [SizedBox.shrink()],
            ),
          Padding(
            padding: const EdgeInsets.all(12.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildSearchField(),
                if (_books.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _buildBookFilter(),
                ],
              ],
            ),
          ),
          if (_loading) const LinearProgressIndicator(),
          Expanded(
            child: _buildBody(),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchField() {
    return TextField(
      controller: _controller,
      focusNode: _focusNode,
      decoration: InputDecoration(
        hintText: '输入关键词，例如「狮驼岭」「孙悟空」',
        suffixIcon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_controller.text.isNotEmpty)
              IconButton(
                icon: const Icon(Icons.clear),
                tooltip: '清空',
                onPressed: () {
                  _controller.clear();
                  setState(() {
                    _hasSearched = false;
                    _results = [];
                    _showHistoryPanel = true;
                  });
                  _focusNode.requestFocus();
                },
              ),
            IconButton(
              icon: const Icon(Icons.search),
              tooltip: '搜索',
              onPressed: _search,
            ),
          ],
        ),
        border: const OutlineInputBorder(),
      ),
      onSubmitted: (_) => _search(),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    final query = _controller.text.trim();
    final isNoResult = _hasSearched && _results.isEmpty;
    // 无结果时显示完整最近历史作为辅助；其他情况按 query 过滤做建议
    final records = isNoResult ? _history : _filteredHistory(query);

    // 有搜索结果时优先展示结果
    if (_hasSearched && _results.isNotEmpty) {
      return _buildResultsList();
    }

    // 以下情况展示历史/建议面板：
    // 1. 搜索框为空
    // 2. 搜索框有内容但未提交
    // 3. 已搜索但无结果
    final showHistory = _showHistoryPanel && records.isNotEmpty;

    final underMaintenance = _maintenanceRunning || _hasUnderMaintenanceBooks;

    if (showHistory) {
      return _buildHistoryPanel(
        records: records,
        query: query,
        showNoResultHint: isNoResult,
        underMaintenance: underMaintenance,
      );
    }

    // 空状态
    if (query.isEmpty) {
      return const Center(
        child: Text(
          '暂无搜索历史',
          style: TextStyle(color: Colors.grey),
        ),
      );
    }

    return Center(
      child: Text(
        underMaintenance ? '部分书籍仍在处理中' : '无结果',
        style: const TextStyle(color: Colors.grey),
      ),
    );
  }

  Widget _buildBookFilter() {
    return Row(
      children: [
        Text(
          '搜索范围',
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
            color: Colors.grey[700],
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(width: 8),
        const Icon(Icons.filter_list, size: 18, color: Colors.grey),
        const SizedBox(width: 4),
        Expanded(
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String?>(
              isExpanded: true,
              value: _selectedBookId,
              hint: const Text('全部书籍'),
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('全部书籍'),
                ),
                ..._books.map((book) => DropdownMenuItem<String?>(
                  value: book.id,
                  child: Text(
                    book.title,
                    overflow: TextOverflow.ellipsis,
                  ),
                )),
              ],
              onChanged: _loading ? null : _onFilterChanged,
            ),
          ),
        ),
      ],
    );
  }

  List<SearchHistoryRecord> _filteredHistory(String query) {
    if (query.isEmpty) return _history;
    final lowerQuery = query.toLowerCase();
    return _history
        .where((r) => r.query.toLowerCase().contains(lowerQuery))
        .toList();
  }

  Widget _buildHistoryPanel({
    required List<SearchHistoryRecord> records,
    required String query,
    bool showNoResultHint = false,
    bool underMaintenance = false,
  }) {
    final title = query.isEmpty
        ? '搜索历史'
        : (showNoResultHint ? '最近搜索' : '历史建议');

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (showNoResultHint)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                underMaintenance ? '部分书籍仍在处理中' : '无结果',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: underMaintenance ? Colors.orange : Colors.grey,
                ),
              ),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                title,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              TextButton(
                onPressed: _clearAllHistory,
                child: const Text('清空'),
              ),
            ],
          ),
          if (_selectedBookId != null)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 8),
              child: Text(
                '点击历史将使用当前搜索范围重新搜索',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Colors.grey,
                ),
              ),
            ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: records.map((record) {
              return InputChip(
                label: Text(record.query),
                onPressed: () => _onHistoryTap(record.query),
                onDeleted: () => _deleteHistoryRecord(record.id),
                deleteIcon: const Icon(Icons.close, size: 18),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _buildResultsList() {
    return ListView.builder(
      itemCount: _results.length,
      itemBuilder: (context, index) {
        final hit = _results[index];
        return Card(
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: InkWell(
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => ChapterPage(
                  chapterId: hit.chapterId,
                  focusParagraphId: hit.paragraphId,
                  keywordRanges: hit.paragraphHighlightRanges,
                  query: _controller.text.trim(),
                ),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '《${hit.bookTitle}》${hit.chapterTitle}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  _buildSnippetText(hit),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => _copyQuote(hit),
                        child: const Text('复制引用'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSnippetText(SearchHit hit) {
    if (hit.highlightRanges.isEmpty) {
      return Text(hit.snippet);
    }

    final spans = <TextSpan>[];
    int lastEnd = 0;
    for (final range in hit.highlightRanges) {
      if (range.start > lastEnd) {
        spans.add(TextSpan(text: hit.snippet.substring(lastEnd, range.start)));
      }
      spans.add(TextSpan(
        text: hit.snippet.substring(range.start, range.end),
        style: const TextStyle(
          fontWeight: FontWeight.bold,
          backgroundColor: Color(0xFFFFEB3B),
        ),
      ));
      lastEnd = range.end;
    }
    if (lastEnd < hit.snippet.length) {
      spans.add(TextSpan(text: hit.snippet.substring(lastEnd)));
    }

    return RichText(
      text: TextSpan(
        style: DefaultTextStyle.of(context).style,
        children: spans,
      ),
    );
  }
}
