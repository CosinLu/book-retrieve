import 'package:flutter/material.dart';
import '../../core/models/book.dart';
import '../../core/db/app_database.dart';
import '../chapter/chapter_page.dart';

class BookDetailPage extends StatefulWidget {
  final Book book;
  const BookDetailPage({super.key, required this.book});

  @override
  State<BookDetailPage> createState() => _BookDetailPageState();
}

class _BookDetailPageState extends State<BookDetailPage> {
  final AppDatabase _db = AppDatabase();
  List<ChapterInfo> _chapters = [];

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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.book.title)),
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
