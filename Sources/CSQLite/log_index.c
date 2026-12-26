#include "log_index.h"

#include <string.h>

// SQLite's own WALINDEX_PGSZ, by which every program maps the file
#define PIECE 32768
#define HEADER 48

int csqlite_read_log_index(sqlite3 *db, csqlite_log_index *index) {
  memset(index, 0, sizeof *index);
  sqlite3_file *file = 0;
  int code = sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file);
  if (code != SQLITE_OK) return code;
  if (file == 0 || file->pMethods == 0 || file->pMethods->iVersion < 2) return SQLITE_NOTFOUND;
  void volatile *mapped = 0;
  // the piece that SQLite has mapped already: nothing is made or made longer
  code = file->pMethods->xShmMap(file, 0, PIECE, 0, &mapped);
  if (code != SQLITE_OK) return code;
  if (mapped == 0) return SQLITE_NOTFOUND;
  // as SQLite reads it (walIndexTryHdr): a writer writes the second copy first, so two that are equal were read whole
  unsigned char first[HEADER], second[HEADER];
  memcpy(first, (const unsigned char *)mapped, HEADER);
  file->pMethods->xShmBarrier(file);
  memcpy(second, (const unsigned char *)mapped + HEADER, HEADER);
  file->pMethods->xShmBarrier(file);
  // the byte at 12 is not 0 once the header was made
  if (memcmp(first, second, HEADER) != 0 || first[12] == 0) return SQLITE_OK;
  unsigned short size;
  // in the byte order of the machine, as every program on it has them
  memcpy(&size, first + 14, sizeof size);
  memcpy(&index->frames, first + 16, sizeof index->frames);
  memcpy(index->salts, first + 32, sizeof index->salts);
  // 65536 does not fit, and is written as 1
  index->page_size = (size & 0xfe00) + ((unsigned int)(size & 1) << 16);
  index->is_whole = 1;
  return SQLITE_OK;
}
