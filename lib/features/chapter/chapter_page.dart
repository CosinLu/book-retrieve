import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import '../../core/models/search_hit.dart';
import 'chapter_service.dart';

/// 命中段落高亮常量
const _paragraphFocusBackground = Color(0xFFFFF8E1);
const _paragraphFocusBorder = Color(0xFF0F766E);
const _paragraphFocusBorderWidth = 3.0;

/// 命中关键词高亮常量
const _keywordHighlightBackground = Color(0xFFFFE082);
const _keywordHighlightTextColor = Color(0xFF1A1A1A);
const _keywordFontWeight = FontWeight.w600;

class ChapterPage extends StatefulWidget {
  final String chapterId;
  final String? focusParagraphId;
  final List<HighlightRange>? keywordRanges;
  final String? query;

  const ChapterPage({
    super.key,
    required this.chapterId,
    this.focusParagraphId,
    this.keywordRanges,
    this.query,
  });

  @override
  State<ChapterPage> createState() => _ChapterPageState();
}

class _ChapterPageState extends State<ChapterPage> {
  final ChapterService _service = ChapterService();
  ChapterDetail? _chapter;
  bool _loading = true;
  final ItemScrollController _itemScrollController = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener =
      ItemPositionsListener.create();

  @override
  void initState() {
    super.initState();
    _loadChapter();
  }

  Future<void> _loadChapter() async {
    ChapterDetail? chapter;
    try {
      chapter = await _service.getChapter(
        widget.chapterId,
        focusParagraphId: widget.focusParagraphId,
        keywordRanges: widget.keywordRanges,
        query: widget.query,
      );
    } catch (e) {
      debugPrint('Load chapter error: $e');
    }
    if (!mounted) return;
    setState(() {
      _chapter = chapter;
      _loading = false;
    });

    if (chapter != null && chapter.focusIndex != null && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToFocus(chapter!.focusIndex!);
      });
    }
  }

  void _scrollToFocus(int focusIndex) {
    try {
      _itemScrollController.scrollTo(
        index: focusIndex,
        alignment: 0.25,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    } catch (e) {
      debugPrint('ScrollTo focus error: $e');
    }
  }

  Future<void> _copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已复制到剪贴板')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_chapter?.title ?? '章节'),
        actions: [
          if (_chapter != null)
            IconButton(
              icon: const Icon(Icons.copy),
              onPressed: () {
                final fullText =
                    _chapter!.paragraphs.map((p) => p.text).join('\n\n');
                _copyText(fullText);
              },
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _chapter == null
              ? const Center(child: Text('章节未找到'))
              : ScrollablePositionedList.builder(
                  itemCount: _chapter!.paragraphs.length,
                  itemScrollController: _itemScrollController,
                  itemPositionsListener: _itemPositionsListener,
                  padding: const EdgeInsets.all(16.0),
                  itemBuilder: (context, index) {
                    final p = _chapter!.paragraphs[index];
                    return _buildParagraphItem(p);
                  },
                ),
    );
  }

  Widget _buildParagraphItem(ParagraphDetail p) {
    final bool isFocus = p.isFocus;
    final List<HighlightRange> ranges = _computeRanges(p);

    Widget textWidget;
    if (ranges.isNotEmpty) {
      textWidget = _buildHighlightedText(p.text, ranges);
    } else {
      textWidget = Text(
        p.text,
        style: const TextStyle(
          fontSize: 16,
          height: 1.6,
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8.0, horizontal: 4.0),
      margin: const EdgeInsets.symmetric(vertical: 2.0),
      decoration: isFocus
          ? const BoxDecoration(
              color: _paragraphFocusBackground,
              border: Border(
                left: BorderSide(
                  color: _paragraphFocusBorder,
                  width: _paragraphFocusBorderWidth,
                ),
              ),
            )
          : null,
      child: GestureDetector(
        onLongPress: () => _copyText(p.text),
        child: textWidget,
      ),
    );
  }

  /// 防御性计算高亮范围：优先使用传入的 ranges，为空时根据 query 重新计算。
  List<HighlightRange> _computeRanges(ParagraphDetail p) {
    if (p.keywordRanges != null && p.keywordRanges!.isNotEmpty) {
      return _clampRanges(p.text, p.keywordRanges!);
    }

    final query = widget.query?.trim();
    if (query == null || query.isEmpty || !p.isFocus) return const [];

    debugPrint(
        'ChapterPage: keywordRanges 为空，使用 query="$query" 重新计算高亮范围 (paragraphId=${p.paragraphId})');

    // 使用 query 在段落文本中重新查找高亮范围
    final ranges = <HighlightRange>[];
    final lowerText = p.text.toLowerCase();
    final lowerQuery = query.toLowerCase();
    int start = 0;
    while (true) {
      final idx = lowerText.indexOf(lowerQuery, start);
      if (idx < 0) break;
      ranges.add(HighlightRange(start: idx, end: idx + query.length));
      start = idx + query.length;
    }
    return ranges;
  }

  List<HighlightRange> _clampRanges(
      String text, List<HighlightRange> ranges) {
    final clamped = <HighlightRange>[];
    for (final r in ranges) {
      final start = r.start.clamp(0, text.length);
      final end = r.end.clamp(start, text.length);
      if (end > start) {
        clamped.add(HighlightRange(start: start, end: end));
      } else {
        debugPrint(
            'ChapterPage clamped invalid range: [${r.start}, ${r.end}] in text length ${text.length}');
      }
    }
    return clamped;
  }

  Widget _buildHighlightedText(String text, List<HighlightRange> ranges) {
    final sorted = List<HighlightRange>.from(ranges)
      ..sort((a, b) => a.start.compareTo(b.start));

    final merged = <HighlightRange>[];
    for (final range in sorted) {
      if (merged.isEmpty) {
        merged.add(range);
      } else {
        final last = merged.last;
        if (range.start <= last.end) {
          merged[merged.length - 1] = HighlightRange(
            start: last.start,
            end: last.end > range.end ? last.end : range.end,
          );
        } else {
          merged.add(range);
        }
      }
    }

    final spans = <TextSpan>[];
    int lastEnd = 0;
    for (final range in merged) {
      final start = range.start.clamp(0, text.length);
      final end = range.end.clamp(start, text.length);
      if (start <= lastEnd) continue;

      if (start > lastEnd) {
        spans.add(TextSpan(
          text: text.substring(lastEnd, start),
          style: const TextStyle(fontSize: 16, height: 1.6),
        ));
      }
      spans.add(TextSpan(
        text: text.substring(start, end),
        style: const TextStyle(
          fontSize: 16,
          height: 1.6,
          fontWeight: _keywordFontWeight,
          color: _keywordHighlightTextColor,
          backgroundColor: _keywordHighlightBackground,
        ),
      ));
      lastEnd = end;
    }
    if (lastEnd < text.length) {
      spans.add(TextSpan(
        text: text.substring(lastEnd),
        style: const TextStyle(fontSize: 16, height: 1.6),
      ));
    }

    return RichText(
      text: TextSpan(
        style: DefaultTextStyle.of(context).style.copyWith(
              fontSize: 16,
              height: 1.6,
            ),
        children: spans,
      ),
    );
  }
}
