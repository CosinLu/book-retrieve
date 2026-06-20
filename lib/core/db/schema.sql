CREATE TABLE IF NOT EXISTS books (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  author TEXT,
  file_type TEXT NOT NULL,
  source_path TEXT,
  imported_at INTEGER NOT NULL,
  chapter_count INTEGER NOT NULL DEFAULT 0,
  paragraph_count INTEGER NOT NULL DEFAULT 0,
  indexed_paragraph_count INTEGER NOT NULL DEFAULT 0,
  storage_bytes INTEGER NOT NULL DEFAULT 0,
  import_status TEXT NOT NULL DEFAULT 'ready',
  import_error TEXT
);

CREATE TABLE IF NOT EXISTS chapters (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  title TEXT NOT NULL,
  order_index INTEGER NOT NULL,
  source_location TEXT
);

CREATE TABLE IF NOT EXISTS paragraphs (
  id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  chapter_id TEXT NOT NULL,
  order_index INTEGER NOT NULL,
  text TEXT NOT NULL,
  normalized_text TEXT NOT NULL
);

CREATE VIRTUAL TABLE IF NOT EXISTS paragraph_fts USING fts4(
  paragraph_id,
  book_id,
  chapter_id,
  normalized_text,
  ngram_text,
  notindexed=paragraph_id,
  notindexed=book_id,
  notindexed=chapter_id
);

CREATE TABLE IF NOT EXISTS index_progress (
  paragraph_id TEXT PRIMARY KEY,
  book_id TEXT NOT NULL,
  indexed_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_chapters_book_order ON chapters(book_id, order_index);
CREATE INDEX IF NOT EXISTS idx_paragraphs_chapter_order ON paragraphs(chapter_id, order_index);
CREATE INDEX IF NOT EXISTS idx_paragraphs_book ON paragraphs(book_id);
CREATE INDEX IF NOT EXISTS idx_books_imported ON books(imported_at);
CREATE INDEX IF NOT EXISTS idx_books_status ON books(import_status);
CREATE INDEX IF NOT EXISTS idx_index_progress_book ON index_progress(book_id);
