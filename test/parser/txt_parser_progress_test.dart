import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart' show gbk_bytes;
import 'package:book_retrieve/core/parser/parse_progress.dart';
import 'package:book_retrieve/core/parser/txt_parser.dart';

void main() {
  group('TxtParser progress', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('book_retrieve_txt_progress_');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    Future<String> writeFile(String name, String content) async {
      final file = File('${tempDir.path}/$name');
      await file.writeAsString(content);
      return file.path;
    }

    test('emits all parsing sub phase progress events', () async {
      final path = await writeFile(
        'phases.txt',
        '第一章 起程\n\n这是第一段。\n\n第二章 归途\n\n这是第二段。',
      );

      final events = <ParseProgress>[];
      final parser = TxtParser();
      final book = await parser.parseWithProgress(
        path,
        onProgress: events.add,
      );

      expect(book.chapters.length, 2);

      final phases = events.map((e) => e.subPhase).toSet();
      expect(phases, contains(ParseSubPhase.readingFile));
      expect(phases, contains(ParseSubPhase.detectingEncoding));
      expect(phases, contains(ParseSubPhase.decoding));
      expect(phases, contains(ParseSubPhase.scanningLines));
      expect(phases, contains(ParseSubPhase.detectingChapters));
      expect(phases, contains(ParseSubPhase.splittingParagraphs));
      expect(phases, contains(ParseSubPhase.completed));

      final decoding = events.lastWhere(
        (e) => e.subPhase == ParseSubPhase.decoding,
        orElse: () => throw StateError('missing decoding event'),
      );
      expect(decoding.message, contains('已读取'));

      final detecting = events.where((e) => e.subPhase == ParseSubPhase.detectingChapters);
      expect(detecting.any((e) => e.totalUnits > 0 && e.unitLabel == '行'), true);
    });

    test('reports GBK encoding detection', () async {
      const content = '第一章\n\n这是一段 GBK 编码文本。';
      final file = File('${tempDir.path}/gbk.txt');
      await file.writeAsBytes(gbk_bytes.encode(content));

      final events = <ParseProgress>[];
      final parser = TxtParser();
      final book = await parser.parseWithProgress(
        file.path,
        onProgress: events.add,
      );

      expect(book.chapters.length, 1);

      final encodingEvent = events.lastWhere(
        (e) => e.subPhase == ParseSubPhase.detectingEncoding,
        orElse: () => throw StateError('missing detectingEncoding event'),
      );
      expect(encodingEvent.message.toLowerCase(), contains('gbk'));
    });

    test('3MB file parses within 15 seconds and emits progress', timeout: const Timeout(Duration(seconds: 20)), () async {
      final file = File('${tempDir.path}/big.txt');
      final sb = StringBuffer();
      const line = '林冲赶到跟前，那汉枯松林中翻身便走。话说当日智取生辰纲，晁盖等七人扮作贩枣客商，在黄泥冈上歇息。';
      // 目标约 3MB。
      while (sb.length * 3 < 3 * 1024 * 1024) {
        sb.writeln(line);
      }
      await file.writeAsString(sb.toString());

      final events = <ParseProgress>[];
      final parser = TxtParser();
      final sw = Stopwatch()..start();
      final book = await parser.parseWithProgress(
        file.path,
        onProgress: events.add,
      );
      sw.stop();

      expect(book.chapters.length, greaterThanOrEqualTo(1));
      expect(events.length, greaterThanOrEqualTo(3));
      expect(events.map((e) => e.subPhase).toSet(), contains(ParseSubPhase.completed));

      // 性能目标：3MB 解析 < 15 秒（测试环境通常比生产慢，留出余量）。
      expect(sw.elapsedMilliseconds, lessThan(15000),
          reason: '3MB TXT parsing took too long: ${sw.elapsedMilliseconds}ms');
    });

    test('very long normal lines do not hang chapter detection', timeout: const Timeout(Duration(seconds: 5)), () async {
      final file = File('${tempDir.path}/long_lines.txt');
      final longLine = '正文' * 5000;
      await file.writeAsString('楔子\n\n$longLine\n\n第一章\n\n正文内容。');

      final parser = TxtParser();
      final book = await parser.parseWithProgress(file.path);

      expect(book.chapters.length, 2);
    });

    test('falls back to single default chapter quickly when no chapter titles', timeout: const Timeout(Duration(seconds: 5)), () async {
      final file = File('${tempDir.path}/no_chapters.txt');
      final sb = StringBuffer();
      for (var i = 0; i < 5000; i++) {
        sb.writeln('这是一段没有章节标题的正文内容，行号 $i。');
      }
      await file.writeAsString(sb.toString());

      final parser = TxtParser();
      final book = await parser.parseWithProgress(file.path);

      expect(book.chapters.length, 1);
      expect(book.chapters.first.title, '正文');
      expect(book.chapters.first.paragraphs.length, 5000);
    });

    test('cancellation stops parsing early', () async {
      final file = File('${tempDir.path}/cancel.txt');
      final sb = StringBuffer();
      const line = '这是测试文本，用于验证取消时解析能够提前终止。';
      while (sb.length * 3 < 1024 * 1024) {
        sb.writeln(line);
      }
      await file.writeAsString(sb.toString());

      final events = <ParseProgress>[];
      var cancelAfterFirst = false;
      final parser = TxtParser();

      await expectLater(
        () => parser.parseWithProgress(
          file.path,
          onProgress: (p) {
            events.add(p);
            if (p.subPhase == ParseSubPhase.detectingChapters && p.processedUnits > 0) {
              cancelAfterFirst = true;
            }
          },
          shouldCancel: () => cancelAfterFirst,
        ),
        throwsA(isA<Exception>()),
      );

      expect(events.any((e) => e.subPhase == ParseSubPhase.completed), false);
    });
  });
}
