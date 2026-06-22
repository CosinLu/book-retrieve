import '../../core/db/app_database.dart';
import '../../core/models/chapter.dart';
import '../../core/models/search_hit.dart';

class ChapterService {
  final AppDatabase _db = AppDatabase();

  Future<ChapterDetail?> getChapter(
    String chapterId, {
    String? focusParagraphId,
    List<HighlightRange>? keywordRanges,
    String? query,
  }) async {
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
        keywordRanges: (focusParagraphId != null && pid == focusParagraphId)
            ? keywordRanges
            : null,
      );
    }).toList();

    final focusIndex = focusParagraphId != null
        ? paragraphs.indexWhere((p) => p.paragraphId == focusParagraphId)
        : null;

    return ChapterDetail(
      bookId: chapter.bookId,
      chapterId: chapter.id,
      title: chapter.title,
      bookTitle: bookTitle,
      order: chapter.orderIndex,
      paragraphs: paragraphs,
      focusIndex: focusIndex != null && focusIndex >= 0 ? focusIndex : null,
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
  /// 命中段落在 paragraphs 中的索引（0-based），null 表示没有 focus 段落。
  final int? focusIndex;

  ChapterDetail({
    required this.bookId,
    required this.chapterId,
    required this.title,
    this.bookTitle,
    required this.order,
    required this.paragraphs,
    this.focusIndex,
  });
}

class ParagraphDetail {
  final String paragraphId;
  final int order;
  final String text;
  final bool isFocus;
  /// 关键词在原段落 text 中的命中范围（仅 focus 段落携带）
  final List<HighlightRange>? keywordRanges;

  ParagraphDetail({
    required this.paragraphId,
    required this.order,
    required this.text,
    this.isFocus = false,
    this.keywordRanges,
  });
}
