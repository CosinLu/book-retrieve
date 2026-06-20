class SearchHit {
  final String bookId;
  final String bookTitle;
  final String chapterId;
  final String chapterTitle;
  final int chapterOrder;
  final String paragraphId;
  final int paragraphOrder;
  final String snippet;
  /// 命中词在 snippet 中的高亮范围（起始索引，结束索引）
  final List<HighlightRange> highlightRanges;
  final double score;

  SearchHit({
    required this.bookId,
    required this.bookTitle,
    required this.chapterId,
    required this.chapterTitle,
    required this.chapterOrder,
    required this.paragraphId,
    required this.paragraphOrder,
    required this.snippet,
    required this.highlightRanges,
    required this.score,
  });
}

class HighlightRange {
  final int start;
  final int end;

  HighlightRange({required this.start, required this.end});
}
