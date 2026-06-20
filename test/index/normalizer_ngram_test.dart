import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/index/text_normalizer.dart';
import 'package:book_retrieve/core/index/ngram_tokenizer.dart';

void main() {
  group('TextNormalizer', () {
    test('traditional to simplified: 獅駝嶺 -> 狮驼岭', () {
      expect(TextNormalizer.normalize('獅駝嶺'), contains('狮驼岭'));
    });

    test('full-width to half-width', () {
      expect(TextNormalizer.normalize('ａｂｃ１２３'), contains('abc'));
      expect(TextNormalizer.normalize('ＡＢＣ'), contains('abc'));
    });

    test('lowercase normalization', () {
      expect(TextNormalizer.normalize('Hello World'), contains('hello'));
      expect(TextNormalizer.normalize('Hello World'), contains('world'));
    });

    test('punctuation removal', () {
      expect(TextNormalizer.normalize('你好，世界！'), isNot(contains('，')));
      expect(TextNormalizer.normalize('你好，世界！'), contains('你好'));
    });

    test('whitespace collapse', () {
      expect(TextNormalizer.normalize('a   b\t\tc'), 'a b c');
    });
  });

  group('NgramTokenizer', () {
    test('2-gram and 3-gram for 狮驼岭三个魔王', () {
      final result = NgramTokenizer.tokenize('狮驼岭三个魔王');
      expect(result, contains('狮驼'));
      expect(result, contains('驼岭'));
      expect(result, contains('狮驼岭'));
      expect(result, contains('驼岭三'));
      expect(result, contains('岭三个'));
      expect(result, contains('个魔王'));
    });

    test('short text returns original', () {
      expect(NgramTokenizer.tokenize('狮'), '狮');
    });
  });

  group('Search short words', () {
    test('悟空 and 八戒 are searchable after normalization', () {
      final normalized = TextNormalizer.normalize('孙悟空和猪八戒');
      expect(normalized, contains('悟空'));
      expect(normalized, contains('八戒'));
    });

    test('variant character 艸 normalizes to 草', () {
      expect(TextNormalizer.normalize('艸木'), contains('草'));
      expect(TextNormalizer.normalize('艸木'), isNot(contains('艸')));
    });

    test('traditional 萬 normalizes to 万', () {
      expect(TextNormalizer.normalize('萬物'), contains('万物'));
    });

    test('mixed traditional and variant normalizes consistently', () {
      final normalized = TextNormalizer.normalize('秋霜殺艸');
      expect(normalized, contains('秋霜杀草'));
      expect(normalized, isNot(contains('殺')));
      expect(normalized, isNot(contains('艸')));
    });

    test('exact normalization for 秋霜殺草 / 秋霜殺艸 / 秋霜杀草', () {
      expect(TextNormalizer.normalize('秋霜殺草'), '秋霜杀草');
      expect(TextNormalizer.normalize('秋霜殺艸'), '秋霜杀草');
      expect(TextNormalizer.normalize('秋霜杀草'), '秋霜杀草');
    });

    test('normalizer version is non-empty', () {
      expect(TextNormalizer.version, isNotEmpty);
    });
  });
}
