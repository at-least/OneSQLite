#include "sqlite3.h"

// Where a database's file was cut, SQLite takes a page that the file has not for one of zeros and says nothing. While this
// counts, each read of the file of db's "main" that the file is too short for is counted. The connection has to be used by
// nobody else from the start to the stop, and `counted` to stay where it is.
typedef struct csqlite_short_reads {
  sqlite3_file *file;
  sqlite3_io_methods methods;
  const sqlite3_io_methods *own;
  int count;
} csqlite_short_reads;

// Returns SQLite's code. Where it is not SQLITE_OK nothing is counted, and there is nothing to stop.
int csqlite_start_counting_short_reads(sqlite3 *db, csqlite_short_reads *counted);
void csqlite_stop_counting_short_reads(csqlite_short_reads *counted);
