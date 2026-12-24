#include "short_reads.h"

#include <stddef.h>

static int counting_read(sqlite3_file *file, void *bytes, int count, sqlite3_int64 offset) {
  // SQLite gives the file alone, and its methods stand in the struct that counts
  csqlite_short_reads *counted =
      (csqlite_short_reads *)((char *)file->pMethods - offsetof(csqlite_short_reads, methods));
  int code = counted->own->xRead(file, bytes, count, offset);
  if (code == SQLITE_IOERR_SHORT_READ) counted->count += 1;
  return code;
}

int csqlite_start_counting_short_reads(sqlite3 *db, csqlite_short_reads *counted) {
  sqlite3_file *file = 0;
  int code = sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file);
  if (code != SQLITE_OK) return code;
  if (file == 0 || file->pMethods == 0) return SQLITE_NOTFOUND;
  counted->file = file;
  counted->own = file->pMethods;
  counted->methods = *file->pMethods;
  counted->methods.xRead = counting_read;
  counted->count = 0;
  file->pMethods = &counted->methods;
  return SQLITE_OK;
}

void csqlite_stop_counting_short_reads(csqlite_short_reads *counted) {
  counted->file->pMethods = counted->own;
}
