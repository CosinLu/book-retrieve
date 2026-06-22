import 'package:flutter/material.dart';
import '../../core/models/book.dart';
import '../../core/db/app_database.dart';
import '../chapter/chapter_page.dart';
import '../library/library_service.dart';
import '../import/import_service.dart';

class BookDetailPage extends StatefulWidget {
  final Book book;
  const BookDetailPage({super.key, required this.book});

  @override
  State<BookDetailPage> createState() => _BookDetailPageState();
}

class _BookDetailPageState extends State<BookDetailPage> {
  final AppDatabase _db = AppDatabase();
  final LibraryService _library = LibraryService();
  List<ChapterInfo> _chapters = [];
  bool _isReparsing = false;

  @override
  void initState() {
    super.initState();
    _loadChapters();
  }

  Future<void> _loadChapters() async {
    List<ChapterInfo> chapters;
    try {
      final db = await _db.database;
      final rows = await db.query(
        'chapters',
        where: 'book_id = ?',
        whereArgs: [widget.book.id],
        orderBy: 'order_index ASC',
      );
      chapters = rows.map((r) => ChapterInfo(
        id: r['id'] as String,
        title: r['title'] as String,
        order: r['order_index'] as int,
      )).toList();
    } catch (e) {
      debugPrint('Load chapters error: $e');
      if (!mounted) return;
      setState(() => _chapters = []);
      return;
    }
    if (!mounted) return;
    setState(() => _chapters = chapters);
  }

  Future<void> _reparse() async {
    if (_isReparsing) return;
    if (widget.book.importStatus != 'ready') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('《${widget.book.title}》当前不可重新解析')),
      );
      return;
    }
    setState(() => _isReparsing = true);
    try {
      final result = await _library.reparseBook(widget.book.id);
      if (result.status == ImportStatus.failed && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重新解析失败: ${result.errorMessage}')),
        );
      } else if (result.status == ImportStatus.success && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('《${widget.book.title}》已加入重新解析队列')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('重新解析失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isReparsing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.book.title),
        actions: [
          if (widget.book.importStatus == 'ready')
            TextButton.icon(
              onPressed: _isReparsing ? null : _reparse,
              icon: _isReparsing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.refresh),
              label: Text(_isReparsing ? '重新解析中' : '重新解析'),
              style: TextButton.styleFrom(foregroundColor: Colors.white),
            ),
        ],
      ),
      body: ListView.builder(
        itemCount: _chapters.length,
        itemBuilder: (context, index) {
          final ch = _chapters[index];
          return ListTile(
            title: Text(ch.title),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => ChapterPage(chapterId: ch.id)),
            ),
          );
        },
      ),
    );
  }
}

class ChapterInfo {
  final String id;
  final String title;
  final int order;
  ChapterInfo({required this.id, required this.title, required this.order});
}
