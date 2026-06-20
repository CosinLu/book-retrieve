class Paragraph {
  final String id;
  final String bookId;
  final String chapterId;
  final int orderIndex;
  final String text;
  final String normalizedText;

  Paragraph({
    required this.id,
    required this.bookId,
    required this.chapterId,
    required this.orderIndex,
    required this.text,
    required this.normalizedText,
  });

  factory Paragraph.fromMap(Map<String, dynamic> map) {
    return Paragraph(
      id: map['id'] as String,
      bookId: map['book_id'] as String,
      chapterId: map['chapter_id'] as String,
      orderIndex: map['order_index'] as int,
      text: map['text'] as String,
      normalizedText: map['normalized_text'] as String,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'book_id': bookId,
      'chapter_id': chapterId,
      'order_index': orderIndex,
      'text': text,
      'normalized_text': normalizedText,
    };
  }
}
