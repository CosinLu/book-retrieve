import 'dart:convert';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:xml/xml.dart';
import 'book_parser.dart';

class EpubParser implements BookParser {
  @override
  Future<ParsedBook> parse(String filePath, {String? displayName}) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('File not found: $filePath');
    }

    final bytes = await file.readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes);

    // 读取 container.xml 找到 OPF 文件路径
    final containerEntry = archive.findFile('META-INF/container.xml');
    if (containerEntry == null) {
      throw Exception('Invalid EPUB: container.xml not found');
    }
    final containerXml = XmlDocument.parse(utf8.decode(containerEntry.content as List<int>));
    final rootfilePath = containerXml
        .findAllElements('rootfile')
        .first
        .getAttribute('full-path')!;
    final rootDir = rootfilePath.contains('/')
        ? rootfilePath.substring(0, rootfilePath.lastIndexOf('/'))
        : '';

    // 读取 OPF 文件
    final opfEntry = archive.findFile(rootfilePath);
    if (opfEntry == null) {
      throw Exception('Invalid EPUB: OPF file not found');
    }
    final opfXml = XmlDocument.parse(utf8.decode(opfEntry.content as List<int>));

    // 提取标题和作者
    final metadata = opfXml.findAllElements('metadata').first;
    final title = metadata.findAllElements('title').firstOrNull?.innerText ??
        displayName ??
        'Unknown';
    final author = metadata.findAllElements('creator').firstOrNull?.innerText;

    // 读取 spine 中的 itemrefs，确定章节顺序
    final spine = opfXml.findAllElements('spine').first;
    final itemrefs = spine.findAllElements('itemref').toList();

    // 建立 id -> href 映射
    final manifest = opfXml.findAllElements('manifest').first;
    final idToHref = <String, String>{};
    for (final item in manifest.findAllElements('item')) {
      final id = item.getAttribute('id');
      final href = item.getAttribute('href');
      if (id != null && href != null) {
        idToHref[id] = href;
      }
    }

    // 按 spine 顺序提取章节
    final List<ParsedChapter> chapters = [];
    int order = 0;

    for (final itemref in itemrefs) {
      final id = itemref.getAttribute('idref');
      if (id == null) continue;
      final href = idToHref[id];
      if (href == null) continue;

      final chapterPath = rootDir.isNotEmpty ? '$rootDir/$href' : href;
      final chapterEntry = archive.findFile(chapterPath);
      if (chapterEntry == null) continue;

      final chapterXml = XmlDocument.parse(utf8.decode(chapterEntry.content as List<int>));
      final chapterTitle = _extractTitle(chapterXml) ?? '第${order + 1}章';
      final paragraphs = _extractParagraphs(chapterXml);

      if (paragraphs.isNotEmpty) {
        chapters.add(ParsedChapter(
          title: chapterTitle,
          order: order,
          paragraphs: paragraphs,
          sourceLocation: chapterPath,
        ));
        order++;
      }
    }

    // 如果 spine 没有内容，尝试从 NCX 或目录读取
    if (chapters.isEmpty) {
      // 简化处理：直接读取所有 HTML 文件中的文本
      for (final file in archive.files) {
        if (file.name.endsWith('.html') || file.name.endsWith('.xhtml')) {
          try {
            final html = XmlDocument.parse(utf8.decode(file.content as List<int>));
            final paragraphs = _extractParagraphs(html);
            if (paragraphs.isNotEmpty) {
              chapters.add(ParsedChapter(
                title: '第${order + 1}章',
                order: order,
                paragraphs: paragraphs,
                sourceLocation: file.name,
              ));
              order++;
            }
          } catch (_) {
            // 忽略解析失败的 HTML
          }
        }
      }
    }

    return ParsedBook(
      title: title,
      author: author,
      chapters: chapters,
    );
  }

  String? _extractTitle(XmlDocument xml) {
    final titleElement = xml.findAllElements('title').firstOrNull;
    if (titleElement != null) {
      return titleElement.innerText.trim();
    }
    // 尝试从 h1 提取
    final h1 = xml.findAllElements('h1').firstOrNull;
    return h1?.innerText.trim();
  }

  List<String> _extractParagraphs(XmlDocument xml) {
    final paragraphs = <String>[];
    for (final p in xml.findAllElements('p')) {
      final text = p.innerText.trim();
      if (text.isNotEmpty) {
        paragraphs.add(text);
      }
    }
    // 如果没有 p 标签，尝试 div
    if (paragraphs.isEmpty) {
      for (final div in xml.findAllElements('div')) {
        final text = div.innerText.trim();
        if (text.isNotEmpty && text.length > 10) {
          paragraphs.add(text);
        }
      }
    }
    return paragraphs;
  }
}
