class Chapter {
  final String id;
  final String bookId;
  final String title;
  final int orderIndex;
  final String? sourceLocation;

  Chapter({
    required this.id,
    required this.bookId,
    required this.title,
    required this.orderIndex,
    this.sourceLocation,
  });

  factory Chapter.fromMap(Map<String, dynamic> map) {
    return Chapter(
      id: map['id'] as String,
      bookId: map['book_id'] as String,
      title: map['title'] as String,
      orderIndex: map['order_index'] as int,
      sourceLocation: map['source_location'] as String?,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'book_id': bookId,
      'title': title,
      'order_index': orderIndex,
      'source_location': sourceLocation,
    };
  }
}
