class Book {
  final String id;
  final String title;
  final String? author;
  final String fileType;
  final String? sourcePath;
  final int importedAt;
  final int chapterCount;
  final int paragraphCount;
  final int indexedParagraphCount;
  final int storageBytes;
  final String importStatus;
  final String? importError;
  final String? normalizerVersion;

  Book({
    required this.id,
    required this.title,
    this.author,
    required this.fileType,
    this.sourcePath,
    required this.importedAt,
    this.chapterCount = 0,
    this.paragraphCount = 0,
    this.indexedParagraphCount = 0,
    this.storageBytes = 0,
    this.importStatus = 'ready',
    this.importError,
    this.normalizerVersion,
  });

  factory Book.fromMap(Map<String, dynamic> map) {
    return Book(
      id: map['id'] as String,
      title: map['title'] as String,
      author: map['author'] as String?,
      fileType: map['file_type'] as String,
      sourcePath: map['source_path'] as String?,
      importedAt: map['imported_at'] as int,
      chapterCount: map['chapter_count'] as int? ?? 0,
      paragraphCount: map['paragraph_count'] as int? ?? 0,
      indexedParagraphCount: map['indexed_paragraph_count'] as int? ?? 0,
      storageBytes: map['storage_bytes'] as int? ?? 0,
      importStatus: map['import_status'] as String? ?? 'ready',
      importError: map['import_error'] as String?,
      normalizerVersion: map['normalizer_version'] as String?,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'title': title,
      'author': author,
      'file_type': fileType,
      'source_path': sourcePath,
      'imported_at': importedAt,
      'chapter_count': chapterCount,
      'paragraph_count': paragraphCount,
      'indexed_paragraph_count': indexedParagraphCount,
      'storage_bytes': storageBytes,
      'import_status': importStatus,
      'import_error': importError,
      'normalizer_version': normalizerVersion,
    };
  }
}
