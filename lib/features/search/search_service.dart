import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import '../../core/db/app_database.dart';
import '../../core/models/search_hit.dart';
import '../../core/index/text_normalizer.dart';
// FTS / n-gram 暂保留为后续性能优化候选，当前以 LIKE 强匹配保证正确性。
// import '../../core/index/ngram_tokenizer.dart';

class SearchService {
  final AppDatabase _db = AppDatabase();

  static const int defaultLimit = 50;
  static const int maxLimit = 200;
  static const int snippetRadiusChars = 80;
  static const int minQueryLength = 1;

  /// 搜索：只返回完整短语命中的段落。
  ///
  /// 当前实现以 `paragraphs.normalized_text LIKE '%normalizedQuery%'` 为主路径，
  /// 保证只要规范化文本完整包含查询词即可命中，不依赖 FTS/n-gram 索引状态。
  /// FTS / n-gram 仅作为后续性能优化候选，不能成为搜索必需前置条件。
  Future<List<SearchHit>> search({
    required String query,
    List<String>? bookIds,
    int limit = defaultLimit,
    int offset = 0,
  }) async {
    if (query.trim().length < minQueryLength) return [];
    if (limit > maxLimit) limit = maxLimit;

    final normalizedQuery = TextNormalizer.normalize(query);
    if (normalizedQuery.isEmpty) return [];

    final db = await _db.database;
    final likePattern = '%${_escapeLike(normalizedQuery)}%';

    // 统一使用 LIKE 强匹配，避免 FTS 为空/不一致导致漏结果
    final rows = await _searchByLike(
      db: db,
      likePattern: likePattern,
      bookIds: bookIds,
      limit: limit,
      offset: offset,
    );

    final hits = <SearchHit>[];
    var filteredByHighlight = 0;
    for (final row in rows) {
      final text = row['paragraph_text'] as String? ?? '';

      // 计算原段落中所有完整短语命中的高亮范围
      var paragraphHighlightRanges = _computeAllHighlightsForExactPhrase(
        text: text,
        query: query,
        normalizedQuery: normalizedQuery,
      );
      if (paragraphHighlightRanges.isEmpty) {
        filteredByHighlight++;
        _logHighlightFailure(
          text: text,
          normalizedText: row['normalized_text'] as String? ?? '',
          query: query,
          normalizedQuery: normalizedQuery,
        );
        final fallback = _fallbackHighlight(text, query, normalizedQuery);
        if (fallback != null) {
          paragraphHighlightRanges = [fallback];
        } else {
          continue;
        }
      }

      final snippetResult = _extractSnippet(
        text: text,
        highlightRanges: paragraphHighlightRanges,
      );
      final snippet = snippetResult.snippet;
      final snippetRanges = _remapRangesToSnippet(
        snippet: snippet,
        originalStart: snippetResult.originalStart,
        ranges: paragraphHighlightRanges,
      );

      hits.add(SearchHit(
        bookId: row['book_id'] as String,
        bookTitle: row['book_title'] as String? ?? '',
        chapterId: row['chapter_id'] as String,
        chapterTitle: row['chapter_title'] as String? ?? '',
        chapterOrder: row['chapter_order'] as int? ?? 0,
        paragraphId: row['paragraph_id'] as String,
        paragraphOrder: row['paragraph_order'] as int? ?? 0,
        snippet: snippet,
        highlightRanges: snippetRanges,
        paragraphHighlightRanges: paragraphHighlightRanges,
        score: 1.0,
      ));
    }

    if (hits.isEmpty) {
      await _diagnoseEmptySearch(db: db, normalizedQuery: normalizedQuery);
    } else {
      debugPrint('SearchService: query="$query" normalizedQuery="$normalizedQuery" '
          'likeRows=${rows.length} filteredByHighlight=$filteredByHighlight hits=${hits.length}');
    }

    // 按书籍、章节、段落顺序稳定排序
    hits.sort((a, b) {
      if (a.bookId != b.bookId) return a.bookId.compareTo(b.bookId);
      if (a.chapterOrder != b.chapterOrder) {
        return a.chapterOrder.compareTo(b.chapterOrder);
      }
      return a.paragraphOrder.compareTo(b.paragraphOrder);
    });

    return hits;
  }

  /// 判断指定范围内是否存在正在维护的书籍。
  ///
  /// 维护中包括：未 ready、normalizer_version 过期/缺失、
  /// 或 ready 但 indexed_paragraph_count < paragraph_count。
  /// 当搜索结果为空但目标书籍正在维护时，UI 应提示“索引更新中，可稍后自动刷新”，
  /// 而不是显示“无结果”。
  Future<bool> hasUnderMaintenanceBooks({List<String>? bookIds}) async {
    final db = await _db.database;
    const currentVersion = TextNormalizer.version;

    const maintenanceCondition = """
      import_status != 'ready'
      OR normalizer_version IS NULL
      OR normalizer_version != ?
      OR indexed_paragraph_count < paragraph_count
    """;

    if (bookIds != null && bookIds.isNotEmpty) {
      final placeholders = List.filled(bookIds.length, '?').join(',');
      final rows = await db.rawQuery('''
        SELECT COUNT(*) as cnt
        FROM books
        WHERE id IN ($placeholders)
          AND ($maintenanceCondition)
      ''', [...bookIds, currentVersion]);
      return (rows.first['cnt'] as int? ?? 0) > 0;
    }

    final rows = await db.rawQuery('''
      SELECT COUNT(*) as cnt
      FROM books
      WHERE $maintenanceCondition
    ''', [currentVersion]);
    return (rows.first['cnt'] as int? ?? 0) > 0;
  }

  // ─── 纯 LIKE 查询（所有查询统一走此路径） ─────────────────

  Future<List<Map<String, dynamic>>> _searchByLike({
    required Database db,
    required String likePattern,
    List<String>? bookIds,
    required int limit,
    required int offset,
  }) async {
    if (bookIds != null && bookIds.isNotEmpty) {
      final placeholders = List.filled(bookIds.length, '?').join(',');
      return db.rawQuery('''
        SELECT
          p.id as paragraph_id,
          p.book_id,
          p.chapter_id,
          p.text as paragraph_text,
          p.normalized_text as normalized_text,
          p.order_index as paragraph_order,
          c.title as chapter_title,
          c.order_index as chapter_order,
          b.title as book_title
        FROM paragraphs p
        JOIN chapters c ON p.chapter_id = c.id
        JOIN books b ON p.book_id = b.id
        WHERE p.normalized_text LIKE ? ESCAPE '\\'
          AND b.id IN ($placeholders)
          AND b.import_status = 'ready'
        ORDER BY c.order_index ASC, p.order_index ASC
        LIMIT ? OFFSET ?
      ''', [likePattern, ...bookIds, limit, offset]);
    }

    return db.rawQuery('''
      SELECT
        p.id as paragraph_id,
        p.book_id,
        p.chapter_id,
        p.text as paragraph_text,
        p.normalized_text as normalized_text,
        p.order_index as paragraph_order,
        c.title as chapter_title,
        c.order_index as chapter_order,
        b.title as book_title
      FROM paragraphs p
      JOIN chapters c ON p.chapter_id = c.id
      JOIN books b ON p.book_id = b.id
      WHERE p.normalized_text LIKE ? ESCAPE '\\'
        AND b.import_status = 'ready'
      ORDER BY c.order_index ASC, p.order_index ASC
      LIMIT ? OFFSET ?
    ''', [likePattern, limit, offset]);
  }

  // ─── 高亮：只高亮完整查询词 ───────────────────────────────

  /// 计算完整短语的所有高亮范围。
  /// 返回原文中所有匹配位置，不重叠。
  /// 优先在原始文本中查找原始 query，再查找规范化 query，再字符级映射。
  /// 如果都找不到，返回空列表（该结果会被过滤）。
  List<HighlightRange> _computeAllHighlightsForExactPhrase({
    required String text,
    required String query,
    required String normalizedQuery,
  }) {
    final ranges = <HighlightRange>[];
    final lowerText = text.toLowerCase();

    // 1. 在原始文本中查找原始 query（保留用户输入的简繁体）
    final lowerOriginalQuery = query.toLowerCase();
    int start = 0;
    while (true) {
      final idx = lowerText.indexOf(lowerOriginalQuery, start);
      if (idx == -1) break;
      ranges.add(HighlightRange(start: idx, end: idx + query.length));
      start = idx + query.length;
    }
    if (ranges.isNotEmpty) return ranges;

    // 2. 在原始文本中查找规范化后的 query
    final lowerQuery = normalizedQuery.toLowerCase();
    start = 0;
    while (true) {
      final idx = lowerText.indexOf(lowerQuery, start);
      if (idx == -1) break;
      ranges.add(HighlightRange(start: idx, end: idx + normalizedQuery.length));
      start = idx + normalizedQuery.length;
    }
    if (ranges.isNotEmpty) return ranges;

    // 3. 字符级匹配：处理简繁体、异体字、标点间隔等情况
    final charMatchRanges = _matchAllQueryCharsInOriginal(text, normalizedQuery);
    if (charMatchRanges.isNotEmpty) return charMatchRanges;

    // 找不到可解释的高亮 → 不返回该结果
    return [];
  }

  /// 在原文中按顺序匹配规范化 query 的每个字符，允许原文有标点/空白。
  /// 返回所有完整匹配的原文范围；未找到返回空列表。
  List<HighlightRange> _matchAllQueryCharsInOriginal(String text, String normalizedQuery) {
    final ranges = <HighlightRange>[];
    final queryRunes = normalizedQuery.runes.toList();
    final textRunes = text.runes.toList();

    for (int start = 0; start < textRunes.length; start++) {
      int qIdx = 0;
      int tIdx = start;
      int highlightStart = -1;
      int highlightEnd = -1;

      while (qIdx < queryRunes.length && tIdx < textRunes.length) {
        final queryChar = String.fromCharCode(queryRunes[qIdx]);
        final textChar = String.fromCharCode(textRunes[tIdx]);
        final normalizedTextChar = TextNormalizer.normalize(textChar);

        // 跳过原文中的标点、空白等被规范化移除的字符
        if (normalizedTextChar.isEmpty || normalizedTextChar == ' ') {
          tIdx++;
          continue;
        }

        if (normalizedTextChar == queryChar) {
          if (highlightStart == -1) highlightStart = tIdx;
          highlightEnd = tIdx + 1;
          qIdx++;
          tIdx++;
        } else {
          break;
        }
      }

      if (qIdx == queryRunes.length && highlightStart >= 0) {
        ranges.add(HighlightRange(start: highlightStart, end: highlightEnd));
      }
    }

    return ranges;
  }

  // ─── Snippet 提取 ────────────────────────────────────────

  /// 提取 snippet，同时返回该 snippet 在原文中的起始位置，
  /// 用于后续高亮范围精确映射，避免在原文中搜索 body 时命中重复子串。
  ({String snippet, int originalStart}) _extractSnippet({
    required String text,
    required List<HighlightRange> highlightRanges,
  }) {
    if (highlightRanges.isEmpty) return (snippet: text, originalStart: 0);
    if (text.length <= snippetRadiusChars * 2) {
      return (snippet: text, originalStart: 0);
    }

    final firstRange = highlightRanges.first;
    final center = (firstRange.start + firstRange.end) ~/ 2;

    final start = (center - snippetRadiusChars).clamp(0, text.length);
    final end = (center + snippetRadiusChars).clamp(0, text.length);

    final prefix = start > 0 ? '……' : '';
    final suffix = end < text.length ? '……' : '';
    final snippet = prefix + text.substring(start, end) + suffix;
    // 若加了前缀，snippet 在原文中的起始位置需要减去前缀长度
    final originalStart = start - (prefix.isNotEmpty ? 2 : 0);
    return (snippet: snippet, originalStart: originalStart);
  }

  List<HighlightRange> _remapRangesToSnippet({
    required String snippet,
    required int originalStart,
    required List<HighlightRange> ranges,
  }) {
    final remapped = <HighlightRange>[];
    for (final range in ranges) {
      final newStart = (range.start - originalStart).clamp(0, snippet.length);
      final newEnd = (range.end - originalStart).clamp(0, snippet.length);
      if (newStart < newEnd) {
        remapped.add(HighlightRange(start: newStart, end: newEnd));
      }
    }
    return remapped;
  }

  // ─── 高亮兜底与诊断日志 ──────────────────────────────────

  /// 当精确高亮失败时，尝试给出一个兜底高亮范围，避免真实命中被过滤。
  /// 优先在原文中查找原始 query 或规范化 query；找不到时高亮前几个字符。
  HighlightRange? _fallbackHighlight(String text, String query, String normalizedQuery) {
    final lowerText = text.toLowerCase();
    final idx = lowerText.indexOf(query.toLowerCase());
    if (idx != -1) {
      return HighlightRange(start: idx, end: idx + query.length);
    }
    final normIdx = lowerText.indexOf(normalizedQuery.toLowerCase());
    if (normIdx != -1) {
      return HighlightRange(start: normIdx, end: normIdx + normalizedQuery.length);
    }
    final length = query.length.clamp(1, text.length);
    return HighlightRange(start: 0, end: length);
  }

  void _logHighlightFailure({
    required String text,
    required String normalizedText,
    required String query,
    required String normalizedQuery,
  }) {
    debugPrint('SearchService highlight failure:\n'
        '  query="$query"\n'
        '  normalizedQuery="$normalizedQuery"\n'
        '  text="$text"\n'
        '  normalizedText="$normalizedText"');
  }

  Future<void> _diagnoseEmptySearch({
    required Database db,
    required String normalizedQuery,
  }) async {
    try {
      final books = await db.rawQuery('''
        SELECT title, import_status, normalizer_version, paragraph_count, indexed_paragraph_count
        FROM books
      ''');
      debugPrint('SearchService diagnose: books=$books');

      final likePattern = '%${_escapeLike(normalizedQuery)}%';
      final paragraphSamples = await db.rawQuery('''
        SELECT id, book_id, text, normalized_text
        FROM paragraphs
        WHERE text LIKE ? ESCAPE '\\' OR normalized_text LIKE ? ESCAPE '\\'
        LIMIT 5
      ''', [likePattern, likePattern]);
      debugPrint('SearchService diagnose: paragraph samples=$paragraphSamples');

      final likeCount = await db.rawQuery('''
        SELECT COUNT(*) as cnt FROM paragraphs
        WHERE normalized_text LIKE ? ESCAPE '\\'
      ''', [likePattern]);
      debugPrint('SearchService diagnose: normalized_text LIKE count=$likeCount');
    } catch (e) {
      debugPrint('SearchService diagnose error: $e');
    }
  }

  // ─── 工具函数 ────────────────────────────────────────────

  String _escapeLike(String text) {
    return text
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
  }
}
