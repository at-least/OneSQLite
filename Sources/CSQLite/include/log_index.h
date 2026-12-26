#include "sqlite3.h"

// What the -shm file of db's "main" says of the log: the header of the "wal-index"
// (https://sqlite.org/walformat.html, 2.1), which the programs that have the database open share.
typedef struct csqlite_log_index {
  // 0 where a program was writing the header meanwhile, or none has made it yet: the rest says nothing then
  int is_whole;
  // the pages in the log that readers go by. 0 of a log that was copied into the file and is begun anew by the next write
  unsigned int frames;
  unsigned int page_size;
  // as the first two of the log's own header have them, byte for byte
  unsigned char salts[8];
} csqlite_log_index;

// To be called once db has read a database in WAL. Takes no lock and waits for none. Returns SQLite's code.
int csqlite_read_log_index(sqlite3 *db, csqlite_log_index *index);
