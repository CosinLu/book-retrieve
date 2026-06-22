class Book {
  final String id;
  final String title;
  final String? author;
  final String fileType;
  final String? sourcePath;
  final String? sourceFileName;
  final int sourceFileSize;
  final int sourceFileMtime;
  final String? sourceFileHash;
  final String? parserVersion;
  final int importedAt;
  final int? updatedAt;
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
    this.sourceFileName,
    this.sourceFileSize = 0,
    this.sourceFileMtime = 0,
    this.sourceFileHash,
    this.parserVersion,
    required this.importedAt,
    this.updatedAt,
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
      sourceFileName: map['source_file_name'] as String?,
      sourceFileSize: map['source_file_size'] as int? ?? 0,
      sourceFileMtime: map['source_file_mtime'] as int? ?? 0,
      sourceFileHash: map['source_file_hash'] as String?,
      parserVersion: map['parser_version'] as String?,
      importedAt: map['imported_at'] as int,
      updatedAt: map['updated_at'] as int?,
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
      'source_file_name': sourceFileName,
      'source_file_size': sourceFileSize,
      'source_file_mtime': sourceFileMtime,
      'source_file_hash': sourceFileHash,
      'parser_version': parserVersion,
      'imported_at': importedAt,
      'updated_at': updatedAt,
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
