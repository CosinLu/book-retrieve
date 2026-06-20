import '../../core/db/app_database.dart';
import '../../core/models/chapter.dart';

class ChapterService {
  final AppDatabase _db = AppDatabase();

  Future<ChapterDetail?> getChapter(String chapterId, {String? focusParagraphId}) async {
    final db = await _db.database;

    final chapterRows = await db.query(
      'chapters',
      where: 'id = ?',
      whereArgs: [chapterId],
    );
    if (chapterRows.isEmpty) return null;
    final chapter = Chapter.fromMap(chapterRows.first);

    final bookRows = await db.query(
      'books',
      where: 'id = ?',
      whereArgs: [chapter.bookId],
    );
    final bookTitle = bookRows.isNotEmpty ? bookRows.first['title'] as String? : null;

    final paragraphRows = await db.query(
      'paragraphs',
      where: 'chapter_id = ?',
      whereArgs: [chapterId],
      orderBy: 'order_index ASC',
    );

    final paragraphs = paragraphRows.map((row) {
      final pid = row['id'] as String;
      return ParagraphDetail(
        paragraphId: pid,
        order: row['order_index'] as int,
        text: row['text'] as String,
        isFocus: focusParagraphId != null && pid == focusParagraphId,
      );
    }).toList();

    return ChapterDetail(
      bookId: chapter.bookId,
      chapterId: chapter.id,
      title: chapter.title,
      bookTitle: bookTitle,
      order: chapter.orderIndex,
      paragraphs: paragraphs,
    );
  }
}

class ChapterDetail {
  final String bookId;
  final String chapterId;
  final String title;
  final String? bookTitle;
  final int order;
  final List<ParagraphDetail> paragraphs;

  ChapterDetail({
    required this.bookId,
    required this.chapterId,
    required this.title,
    this.bookTitle,
    required this.order,
    required this.paragraphs,
  });
}

class ParagraphDetail {
  final String paragraphId;
  final int order;
  final String text;
  final bool isFocus;

  ParagraphDetail({
    required this.paragraphId,
    required this.order,
    required this.text,
    this.isFocus = false,
  });
}
