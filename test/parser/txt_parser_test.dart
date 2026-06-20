import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/parser/txt_parser.dart';

void main() {
  group('TxtParser chapter detection', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('book_retrieve_test');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    Future<String> writeFile(String content) async {
      final file = File('${tempDir.path}/test.txt');
      await file.writeAsString(content);
      return file.path;
    }

    test('detects 第一回', () async {
      final path = await writeFile('第一回 猴王出世\n\n石猴出世。\n\n第二回 拜师学艺\n\n拜师学艺。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '第一回 猴王出世');
      expect(book.chapters[1].title, '第二回 拜师学艺');
    });

    test('detects 第七十四回', () async {
      final path = await writeFile('第七十四回 长眉罗汉\n\n正文。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 1);
      expect(book.chapters[0].title, '第七十四回 长眉罗汉');
    });

    test('detects 第一章', () async {
      final path = await writeFile('第一章 引言\n\n正文。\n\n第二章 发展\n\n正文。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '第一章 引言');
    });

    test('detects 第001章', () async {
      final path = await writeFile('第001章 引言\n\n正文。\n\n第002章 发展\n\n正文。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '第001章 引言');
    });

    test('detects 卷一', () async {
      final path = await writeFile('第一卷 天下大势\n\n正文。\n\n第二卷 群雄并起\n\n正文。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '第一卷 天下大势');
    });

    test('detects 楔子', () async {
      final path = await writeFile('楔子\n\n正文。\n\n第一回 正章\n\n正文。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '楔子');
    });

    test('detects 序章', () async {
      final path = await writeFile('序章\n\n正文。\n\n第一章 正文\n\n正文。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 2);
      expect(book.chapters[0].title, '序章');
    });

    test('detects 番外', () async {
      final path = await writeFile('番外 后记\n\n正文。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 1);
      expect(book.chapters[0].title, '番外 后记');
    });

    test('chapter order and paragraph count', () async {
      final path = await writeFile('第一回\n\n段落一。\n\n段落二。\n\n第二回\n\n段落三。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters[0].order, 0);
      expect(book.chapters[1].order, 1);
      expect(book.chapters[0].paragraphs.length, 2);
      expect(book.chapters[1].paragraphs.length, 1);
    });

    test('no chapters falls back to single default chapter', () async {
      final path = await writeFile('这是正文第一段。\n\n这是正文第二段。');
      final parser = TxtParser();
      final book = await parser.parse(path);
      expect(book.chapters.length, 1);
      expect(book.chapters[0].title, '正文');
      expect(book.chapters[0].paragraphs.length, 2);
    });
  });
}
