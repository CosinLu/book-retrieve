class ParsedChapter {
  final String title;
  final int order;
  final List<String> paragraphs;
  final String? sourceLocation;

  ParsedChapter({
    required this.title,
    required this.order,
    required this.paragraphs,
    this.sourceLocation,
  });
}

class ParsedBook {
  final String title;
  final String? author;
  final List<ParsedChapter> chapters;

  ParsedBook({
    required this.title,
    this.author,
    required this.chapters,
  });
}

abstract class BookParser {
  Future<ParsedBook> parse(String filePath, {String? displayName});
}
