import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'chapter_service.dart';

class ChapterPage extends StatefulWidget {
  final String chapterId;
  final String? focusParagraphId;

  const ChapterPage({
    super.key,
    required this.chapterId,
    this.focusParagraphId,
  });

  @override
  State<ChapterPage> createState() => _ChapterPageState();
}

class _ChapterPageState extends State<ChapterPage> {
  final ChapterService _service = ChapterService();
  ChapterDetail? _chapter;
  bool _loading = true;
  final ScrollController _scrollController = ScrollController();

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
      );
    } catch (e) {
      // 章节加载失败也要退出 loading 态，避免页面一直转圈
      debugPrint('Load chapter error: $e');
    }
    if (!mounted) return;
    setState(() {
      _chapter = chapter;
      _loading = false;
    });

    // 如果有 focusParagraphId，滚动到对应段落
    if (widget.focusParagraphId != null && chapter != null && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToFocus();
      });
    }
  }

  void _scrollToFocus() {
    if (_chapter == null) return;
    final focusIndex = _chapter!.paragraphs.indexWhere((p) => p.isFocus);
    if (focusIndex >= 0) {
      // 估算滚动位置：每个段落大约 60 像素高度
      final offset = focusIndex * 60.0;
      _scrollController.animateTo(
        offset,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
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
                final fullText = _chapter!.paragraphs.map((p) => p.text).join('\n\n');
                _copyText(fullText);
              },
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _chapter == null
              ? const Center(child: Text('章节未找到'))
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.all(16.0),
                  itemCount: _chapter!.paragraphs.length,
                  itemBuilder: (context, index) {
                    final p = _chapter!.paragraphs[index];
                    return Container(
                      padding: const EdgeInsets.symmetric(vertical: 8.0),
                      color: p.isFocus ? Colors.yellow.withValues(alpha: 0.2) : null,
                      child: GestureDetector(
                        onLongPress: () => _copyText(p.text),
                        child: Text(
                          p.text,
                          style: TextStyle(
                            fontSize: 16,
                            height: 1.6,
                            backgroundColor: p.isFocus ? Colors.yellow.withValues(alpha: 0.3) : null,
                          ),
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}
