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

  Map<String, dynamic> toMap() => {
        'title': title,
        'order': order,
        'paragraphs': paragraphs,
        'sourceLocation': sourceLocation,
      };

  factory ParsedChapter.fromMap(Map<String, dynamic> map) {
    return ParsedChapter(
      title: map['title'] as String? ?? '',
      order: map['order'] as int? ?? 0,
      paragraphs: (map['paragraphs'] as List<dynamic>?)
              ?.map((e) => e as String)
              .toList() ??
          [],
      sourceLocation: map['sourceLocation'] as String?,
    );
  }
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

  Map<String, dynamic> toMap() => {
        'title': title,
        'author': author,
        'chapters': chapters.map((c) => c.toMap()).toList(),
      };

  factory ParsedBook.fromMap(Map<String, dynamic> map) {
    return ParsedBook(
      title: map['title'] as String? ?? '',
      author: map['author'] as String?,
      chapters: (map['chapters'] as List<dynamic>?)
              ?.map((c) => ParsedChapter.fromMap(c as Map<String, dynamic>))
              .toList() ??
          [],
    );
  }
}

abstract class BookParser {
  Future<ParsedBook> parse(String filePath, {String? displayName});
}
