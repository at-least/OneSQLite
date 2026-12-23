# OneSQLite

Agents write this project entirely, and it is fully optimized for agent vibe coding and debugging. This README is
the one file written for a human; every other file is written by an agent for agents.

[SQLite](https://sqlite.org) for Swift under a small synchronous API: one file, one writer connection and four readers
in WAL mode, owned by the package and never handed out. It carries its own SQLite and needs nothing from the system.
It runs on macOS 15, iOS 26 and later, and on Linux.

## Use

```swift
.package(url: "https://github.com/at-least/one-sqlite.git", exact: "0.19.2")   // .product(name: "OneSQLite", package: "one-sqlite")

import OneSQLite

let db = try SQLiteDatabase(path: "/srv/db/app.db", file: .mustExist)

try await db.write { tx in
  try tx.execute("UPDATE \"stories\" SET \"name\" = \(name) WHERE \"id\" = \(id)")
}

let made: Int64 = try await db.write { tx in
  try tx.insert("INSERT INTO \"stories\" (\"name\", \"made_at\") VALUES (\(name), \(Date()))")
}

let names: [String] = try await db.read { tx in
  try tx.values("SELECT \"name\" FROM \"stories\" WHERE \"id\" IN (\(ids)) ORDER BY \"id\"")
}

let story: (name: String, made: Date)? = try await db.read { tx in
  try tx.row("SELECT \"name\", \"made_at\" FROM \"stories\" WHERE \"id\" = \(id)").map {
    (try $0["name"], try $0["made_at"])
  }
}
```

- To SwiftPM `https://github.com/at-least/one-sqlite.git`, which needs no key of GitHub's, and
  `git@github.com:at-least/one-sqlite.git` are one package, so each package of a build may give either address. The
  repository's former address, `at-least/OneSQLite`, is another package to SwiftPM, and a build that holds both is
  refused. With 0.16.0 at the former address beside 0.17.0 at the new one SwiftPM says "multiple packages ('one-sqlite',
  'onesqlite') declare targets with a conflicting name", and with 0.17.0 at both "multiple similar targets 'CSQLite',
  'OneSQLite', 'OneSQLiteTesting' appear in package". To mend it, change the former address to one of these two in every
  package of the build that still gives it.
- SwiftPM checks the package out to `.build/checkouts/one-sqlite`, named by the address. A program that calls `swiftc` by
  itself on a file that imports a module built on OneSQLite gives it
  `-Xcc -fmodule-map-file=.build/checkouts/one-sqlite/Sources/CSQLite/include/module.modulemap`; without it `swiftc` says
  "missing required module 'CSQLite'".
- An open says what is expected at the path, so a path written wrong is never taken for an empty database:
  `.mustExist` throws `SQLiteError.noFile` where no file is and `.emptyFile` where an empty one is; `.mustBeNew` makes
  the file and throws `.fileExists` where anything is, also when another process made it a moment before, but
  `.logWithoutDatabase` where a file of no bytes is beside a log that is not empty; `.madeIfMissing` opens the
  database that is there, and makes one where no file is or an empty one. An empty file is a database whose file was
  emptied, a file that a program made and stopped before it wrote a database into it, or one in which another process
  is making a database now, and nothing tells the three apart. The words of `.emptyFile` say what to do at once, and
  "An empty file without a log" below has the steps. So a program that catches it stops and tells its user: it does not
  delete the file, and opens it as `.madeIfMissing` by itself only where it is sure that no database it needs was at that
  path. A new file has the permissions SQLite gives it, 0644 less the process's umask. A
  journal (`-journal`) left beside a missing or an empty file is deleted where a database is made there, and otherwise
  left as it is, but for that of a first start that was cut short, as the documentation of `SQLiteError.emptyFile`
  says.
- A log (`-wal`) that is not empty beside a missing or an empty file is refused by every kind of open, as
  `SQLiteError.logWithoutDatabase`, and the log is left as it was. A database was there, and the log may hold its last
  writes, which SQLite would delete with the log as it makes a new database at that path. The error carries the log's
  path. Its words say what to do at once, and "A log without its database" below has the steps that bring the rows
  back. So a program that deletes a database closes it first, and deletes the file before the log, where the close
  left one: stopped between the two, it leaves what every open refuses until the log is deleted too. In the other
  order it leaves a file without its last writes, or a damaged one, which can open as if it were whole.
- The package deletes no database file. One that `.mustBeNew` made is left where the open then fails, empty or as a
  database with no table. Where the caller's first write into it fails, the caller calls `close()` and removes the
  file, and then the log (`-wal`), where one is left: a close that could not copy the log into the file, as on a full
  disk, leaves it.
- `write` is one `BEGIN IMMEDIATE … COMMIT`, rolled back when the body throws. Writes run one at a time, in the order
  called. Inside it: `execute` (returns the count of rows its statement changed), `insert` (returns the id of the
  one row its INSERT made, read with a RETURNING of the rowid it adds, or of the row updated where its ON CONFLICT … DO
  UPDATE updated one in place of the insert; an INSERT that may insert none, by OR IGNORE, ON CONFLICT DO NOTHING or
  INSERT … SELECT, is run with `value` and a RETURNING of the id, `let id: Int64? = try
  tx.value("INSERT … ON CONFLICT DO NOTHING RETURNING \"id\"")`, which gives nil where no row was inserted), and
  everything a read has.
- `read` is one snapshot, taken when the body starts: a read whose body asks nothing still waits for a reader and
  opens a transaction on the file. A read and a write never wait for each other: a read called while a write is under
  way has the rows before it, so a screen that shows what was just written awaits the write first, or takes the rows
  the write's own body read and returned. Four reads run side by side, and a fifth waits for one of them. Inside it:
  `rows` and `row` (at most one row, a second refused), `values` and `value` for a statement of one column (`value` is
  nil for no row and for NULL, which `row` tells apart), and `prepare`, which checks a statement against the schema,
  runs nothing and returns the names of the result's columns: what a test that prepares every statement of a program
  calls, and how it holds that `execute` is given one that returns none and `value` and `values` one of a single column.
- The schema's version is kept in `PRAGMA user_version`, read and written inside the write that makes the change:
  there is no migrator.
- `db.vacuum()` rebuilds the file to the size its rows need, after a large deletion: SQLite runs VACUUM in no
  transaction, so no body can. It returns whether the file has that size already: false while a read under way still
  needs the log, and then a later write brings it. An error in that copy has the step `vacuumCheckpoint`: the rebuild
  was committed. The log file beside it (`-wal`) keeps the size of the largest write, the vacuum's
  included, until `db.emptyWriteAheadLog()` cuts it or `db.close()` removes it.
- `db.emptyWriteAheadLog()` copies the log into the file and cuts the log to no bytes, with the database open: what a
  program calls after a write that removed a text nobody is to read any more ("Remove a text from the file and its log" below).
- What a write cost, for a test that bounds it, is the difference of two counts taken before and after it:
  `db.pagesWritten()`, the pages written to the log since the file was opened, each `page_size` + 24 bytes there; and,
  inside a `write`, `SELECT total_changes()`, the rows changed, those of triggers and of a full-text index's own tables
  included (in a `read` it is 0: a reader changes none). Taken twice inside one `write`, the difference is the rows
  its INSERTs, UPDATEs and DELETEs touched in between, a row set to the value it had included. A change of the schema
  or of `user_version` counts none, but for two. The DROP of a table that a foreign key refers to deletes the table's
  rows first, and SQLite counts them; so does the DROP of one that has a deferred key, while a deferred reference of any
  table is broken; neither does inside `writeWithoutForeignKeys`. And a full-text index writes rows into its own tables as
  it is made. Rows put into it wait in memory at first: most changes of the schema, of whichever table, a REINDEX,
  with a name or without, and an ANALYZE of a table or an index may make the index write its waiting rows, which are
  counted then. `execute` returns 0 for each of these.
- `close()` returns once the file is no longer open here: the calls already made run first, a call after it throws
  `SQLiteError.closed`. A database never closed closes some time after its last reference goes. It is awaited, so a
  `deinit` cannot call it, and there is none that blocks: inside a body it would wait for its own thread for ever. A
  test opens, runs, closes and deletes the file in one async function that takes the test as a closure.
- Until `close()` a committed write may be in the log file (`-wal`) alone, so the database is the file and its log
  together: a copy of the file without its log lacks those writes, a new table included. `close()` copies the
  log into the file and removes it, and then the file alone is the whole database. It does so only where nothing else has
  the file open, neither another program nor another `SQLiteDatabase` of this one, and where the copy can be made.
  Otherwise, as on a full disk, the log stays and may hold the last committed writes, and `close()` tells nobody. So before
  a copy of the file alone, call `try await db.emptyWriteAheadLog()`, which throws where it cannot copy the log, and then
  `close()`. Any write after the first of the two may be in the log alone again, one of another program too, so none may
  come until the copy is made. A program that ends without `close()` (a migration that
  runs and exits) leaves the log beside the file; nothing is lost, and the next open reads both.
- `writeWithoutForeignKeys` is a write for a migration that rebuilds a table others reference (create the new one,
  copy, DROP the old, RENAME): foreign keys are not enforced while its body runs, so the DROP deletes no child row.
  Every reference is checked before the commit, and a row left referring to nothing rolls it all back.
- `read(within: .seconds(10)) { tx in … }` is a read with a time limit, counted from the call. Past it a read still
  waiting for one of the four readers never runs its body; one that started has the statement SQLite is running
  stopped and every later one refused; the caller gets `SQLiteError.timedOut`, also where the body catches the error,
  and the reader serves the next read. Not stopped: the body's own Swift code (a body that asks SQLite for nothing
  more returns its value, however late), one long step inside SQLite (the sort of a large result), and the wait for
  another program's lock on the file while the read starts. A write has no limit.
- A caller cancelled before its body starts gets `CancellationError` and the body never runs. A body that has
  started runs to its end (a read's limit apart), and its transaction commits or rolls back as it would have.
  A write that must run even though its caller was cancelled (one that corrects a row after the cancel) is called inside
  `withTaskCancellationShield` (Linux, macOS 27, iOS 27) or, on an older system, in a task of its own:
  `try await Task { try await db.write { … } }.value`.
- Every connection has a thread of its own, so a slow statement never holds one of Swift's cooperative threads. The
  body runs on that thread, outside the caller's task: there a `@TaskLocal` has its default value and
  `Task.isCancelled` is false, with no error. Read either before the call, into a constant the body captures.
- A list interpolated for `IN (\(ids))` is one parameter whatever its length, the `json_each` and the JSON written
  for you. Its values are compared as they are: give a TEXT column a `[String]` and an INTEGER column an `[Int64]` or
  `[Int]`.
- A file SQLite cannot use is told by name on the failure that `cannotOpen` and `failed` carry: `isNotADatabase` (a
  file of another kind, found by the open unless it was overwritten since) and `isCorrupt` (damaged, found by the first
  statement that meets it). An empty file is neither: `.mustExist` refuses it by `SQLiteError.emptyFile`. `isNotADatabase`
  is false also of a folder, a pipe and a device, which `.mustExist` refuses by `cannotOpen` with the code 21. What a
  refused open leaves at the path is said by the documentation of `SQLiteError.cannotOpen`.
- That a foreign key refused a statement or a commit is told by `SQLiteFailure.isForeignKeyRefusal`, and not by a code:
  it is 1811, a trigger's, where a key with RESTRICT refuses the change of the row referred to, and 787 everywhere else, also
  where a row under the same key refers to nothing.
- SQLite does not say which foreign key refused a statement. `SQLiteFailure.foreignKeys`, and the error's words, name
  those that can have, often one, and of several first those from or to the table that the statement itself writes. They
  are told from the schema: the one that refused can be missing, and one that cannot be it for the rows there are may
  stand among them; the documentation of `foreignKeys` says of which kinds. Which row it was is told by
  `writeWithoutForeignKeys`, which runs no key's action and so names the rows that one would have mended too, and by
  `PRAGMA foreign_key_check`. That shows a row that referred to nothing before the statement at any time, and one that
  the statement broke only where its key is `DEFERRABLE INITIALLY DEFERRED`, read at the end of the body: a row refused
  at once is there no more.
- Where SQLite takes no parameter: `\(identifier: name)` writes a table's or column's name, quoted;
  `\(literal: 3)` writes an integer (`PRAGMA user_version = \(literal: 3)`); `\(sql: part)` joins a part kept as a
  `SQL` value, its values with it. Written `\(part)`, a `String` is a value there as everywhere: `SELECT \(part)`
  gives back the part's own text, with no error.
- `EXPLAIN QUERY PLAN \(sql: statement)` through `rows` gives a statement's plan, of one that writes too and in a read
  too: it runs nothing. A list's parameter is a table there (`SCAN json_each`), whatever index serves the rest.
- A column is read by its name, compared by its bytes: `n` is not `N`, and two spellings of one accent (`é` as U+00E9, or as
  `e` and U+0301) are two names.
- A column is read into the type the place asks for, so the place states one: `let n: Int64 = try row["n"]`, or
  `try row["n"] as Int64`. One converted as it is read states it on the closure, with no cast:
  `try tx.values("SELECT …").map { (lang: String) in try Lang(lang) }`, and the same after `value`. So stated, `values`
  refuses a NULL; with no type there, a converter that takes an Optional is given nil for it.
- A statement stays prepared after its call and is found again by its text, up to 128 on each connection, the one
  used longest ago dropped first: a loop of one INSERT parses it once.
- A `Date` is stored as the text `YYYY-MM-DD HH:MM:SS.SSS` in UTC, to the millisecond: it sorts as text and reads
  plainly in the `sqlite3` program. A column read as a `Date` must hold that form: any other text, or a number, is
  refused.
- Full-text search is SQLite's FTS5: `CREATE VIRTUAL TABLE … USING fts5(…)`, kept by triggers, read with
  `WHERE "notes_fts" MATCH \(term)`, the term being FTS5's query syntax. Its index keeps a deleted row's words in the
  file until it is told not to, once, when it is made:
  `INSERT INTO "notes_fts" ("notes_fts", "rank") VALUES ('secure-delete', 1)`.
- Fixed, not options: WAL, foreign keys enforced, every commit synced (`synchronous = FULL`), a deleted or replaced
  value's bytes overwritten with zeros (`secure_delete`, a full-text index apart; "Remove a text from the file
  and its log" below says when no file holds them any more). A body cannot change them; it sets only
  `PRAGMA user_version`. On Apple's systems a sync is weaker. SQLite calls `fsync` there, after which the drive may still
  keep the data in its own cache, as Apple's manual page fsync(2) says. It has the drive write the cache out
  (`F_FULLFSYNC`) only where `PRAGMA fullfsync` is on, which the package does not set. So on a Mac or an iPhone a commit
  that returned outlasts the end of the program, also a crash of it, but can be gone after a power cut or a crash of the
  system.
- A lock another connection holds is waited for, and then the call throws `SQLiteError.busy`, whose words say how long it
  waited; an open that met one throws `cannotOpen`, whose words say the same. The wait is one for every call and is set at
  the open, `SQLiteDatabase(path:file:busyTimeout:)`: a test of what a program does with `busy` opens its file with a short
  one, `.milliseconds(50)`. `db.busyTimeout` reads it, so a test of the wait a program sets need not wait it out;
  `PRAGMA busy_timeout` reads 0, as each connection waits by a handler of its own. One wait is SQLite's own and heeds no
  `busyTimeout`: where another process was stopped in the moment it changed the log's index (the `-shm` file), or a program
  writes the files without SQLite's locks, SQLite tries for some ten seconds, longer where the system stretches a process's
  timers, and then a call throws `SQLiteError.failed` and an open `cannotOpen`, with the code SQLITE_PROTOCOL (15).
- Not here, on purpose: a migrator, a query builder, record mapping, savepoints, custom SQL functions, `ATTACH`,
  temporary tables, in-memory databases, and observation: a caller that shows data another call may change reads it
  again when it wants it fresh. `PRAGMA data_version` is no shortcut for that here: SQLite counts it for each
  connection apart, and two reads may run on two connections.

The file is an ordinary SQLite file: the `sqlite3` program and other libraries read it while it is open here.

## Remove a text from the file and its log

A write that deletes or replaces a text writes zeros where it stood, in its row, in every index and in the further pages
a long one took, but it writes them into the log. The log still holds the pages as earlier writes left them, and the file
holds the text until the log is copied into it. So the write is awaited, and then the log is emptied:

```swift
try await db.write { tx in
  try tx.execute("UPDATE \"notes\" SET \"text\" = NULL, \"sealed\" = \(sealed) WHERE \"id\" = \(id)")
}
try await db.emptyWriteAheadLog()
```

- When it returns, neither the file nor its log holds what the writes before it removed, and the cut of the log is synced
  as a commit is. One call serves every write awaited before it. The `-shm` file beside them holds page numbers and no
  text, and no rollback journal is kept.
- When it throws, the text may still be in both. `SQLiteError.busy` says what held the log: call again once that has
  ended. Nothing else is sure to empty the log later: the copy SQLite makes by itself of a log grown long leaves the log
  its size and its bytes, and `close()` does not say whether it could remove the log, which it cannot while another
  program has the file open.
- It waits for the reads under way, of every program that has the file open, and for another program's write, as long as
  any call waits for a lock (the `busyTimeout` of the open). Writes wait behind it meanwhile, those of other programs
  too; reads go on, and one that starts once the log is copied is not waited for. A read that may last as long as that
  wait is given a shorter limit with `read(within:)`. Another program that is copying the log itself is not waited for:
  `SQLiteError.busy` comes at once.
- Call it after each open too: a program that ended between the write and the call left the text in the log.
- A full-text index keeps a removed word until it is told not to, as said above. Told only later, it still keeps the
  words removed before: `INSERT INTO "notes_fts" ("notes_fts") VALUES ('optimize')` takes them out, and then the log is
  emptied.
- A text removed by a program whose SQLite does not overwrite it (`secure_delete` off, SQLite's own default) stays in the
  file's free space: `db.vacuum()` rebuilds the file without it, and `db.emptyWriteAheadLog()` after it copies the
  rebuilt pages over the old ones.
- No call says whether a file holds such a text, as only a read of all its free space could. `PRAGMA freelist_count`, which
  a body may read, says how many whole pages are free, and nothing of texts: a page that this package has freed since its
  release 0.3.0 holds zeros, and a page still in use has free space where a removed text may stand. A program knows it
  from the file's history: it vacuums and empties the log once for a file that another SQLite, or a release before
  0.3.0, wrote to, and then notes that it did, in its `PRAGMA user_version` for one.
- What the package cannot reach is what no file holds any more. The file system does not overwrite the blocks it is given
  back: those of the cut log, those of a file a vacuum made shorter, and those of SQLite's temporary files, which have no
  name once open and are made for much that is not kept in memory (a large `VACUUM`, sort, DISTINCT or UNION, a statement
  that replaces much in many rows or through a trigger). A file system or a drive that writes a changed block to a new
  place (ZFS, btrfs, every solid-state drive) keeps the old one for a time, and a snapshot or a backup made before keeps
  what the files held then. Where those are to be unreadable too, the disk is encrypted, or the text is sealed before its
  first write.

A test of a program that removes texts uses `.product(name: "OneSQLiteTesting", package: "one-sqlite")`, a dependency of
the test target alone:

```swift
import OneSQLiteTesting

// a file as another SQLite leaves it, the text of the deleted note in its free space
try executeWithoutSecureDelete("DELETE FROM \"notes\" WHERE \"id\" = \(id)", onDatabaseAt: path)
#expect(try filesHolding("words of the note", ofDatabaseAt: path) != [])
// … the program opens the file and does its work …
#expect(try filesHolding("words of the note", ofDatabaseAt: path) == [])
```

`filesHolding` reads the file and its `-wal`, `-shm` and `-journal`, and returns the names of those that hold the text. Where
the path is a link, they are the files SQLite uses: the link's target and the three beside it. It is for tests, as a process
that reads a file and closes it gives up the locks its own SQLite holds on that file: while the test's process has the
database open, no other process may. It does not show that a full-text index is clean: the index keeps each word apart, and
of some only the end, until it is told not to, as said above.

## A log without its database

An open throws `SQLiteError.logWithoutDatabase` where the file of a database is missing or empty, and its log is still there
with bytes in it. Something deleted, renamed, moved or emptied the file. The log may hold the last writes, which may be in no
other file, and the open left it as it was. These steps bring back the rows that can be had without the danger of a damaged
database. A step that is taken wrong, or before its turn, loses rows.

Where the database was deleted on purpose, and nobody needs its rows, the steps are not for you. End the programs that use it,
and then delete the log.

The steps name two paths by a letter:

- `L` is the path of the log, which ends in `-wal`. The words of `logWithoutDatabase` and of `emptyFile` name it, and a
  program reads it as the `log` of the two and of `cannotOpen`, whether or not a log is there. Where the name is not
  UTF-8 the error cannot give it as it is, so take it from the folder.
- `F` is `L` without that `-wal`. The file of the database belongs there. Where a program opens the database by a link, `F` is
  the target of the link, and not the link.

Three rules hold for all of them:

- Delete nothing.
- Make a new folder for each thing that you copy or move away. Files of two moments have the same names, and one would take
  the place of the other. A file and the log of the same moment are one thing, and go into one folder.
- Give each file that you put at `F` or at `L`, and a database that is newly made at `F`, the owner and the permissions that
  the lost file had, with `sudo chown <user>:<group> <file>` and `sudo chmod <mode> <file>`. A copy made with `sudo` belongs
  to root, and an open that may not write it is refused. `ls -l` shows what the lost file had where it is still there under
  another name, or was emptied. An empty file that was made in its place can have others. Where it was deleted, look before
  the last program that has it open ends, as "Take a deleted file out of a program on Linux" below says.

A database is its file, with the log and the journal that stood beside it at the same moment. Pieces of two moments mix. They
give a damaged database, or one that lacks rows and that `PRAGMA integrity_check` still calls `ok`. A file at `F` with `-shm`
after its name holds no rows: leave it where it is, as SQLite makes it anew.

Where a step says to open the database again, start a program that uses it, which opens it as `.mustExist` where a step names
no other way. From then on, and not before, you may also look at it with `sqlite3`.

1. **Find the programs that have the database open, keep every other one out, and copy the log.**
   - Run `sudo lsof 'L'` on the machine itself, with the path in single quotes. It names the programs that have the log open,
     each with its PID. Without the quotes, `lsof` looks for the pieces of a path that has a space in it, and names nobody.
     Without root it leaves out the programs of other users. In a container it leaves out those outside it. It does not say
     that it left any out.
   - Where you cannot run it so, take every running program that uses this database as one that has it open.
   - A program that has opened the file and read nothing yet has no log open, and `lsof 'L'` does not name it. So look at each
     other program that uses this database with `sudo lsof -p <pid>`, which lists what it has open. Where the file of the
     database is in that list, under its old name or a new one, the program has the database open.
   - End no program that has the database open. Where the file was deleted, those programs alone still have it. Where it was
     emptied, the end of one may copy the log into the empty file, and delete the log.
   - Let no other program open the database before step 4 or 5 says so, by this path or by another path or link that leads
     there. Start none, and see that nothing starts one by itself. Once the log is moved away nothing refuses such an open. It
     would make a new database at `F`, and its log would then be written over the file that you put there.
   - A running program that does not have the database open may try again, as the one that printed the error may. End it, by
     its PID. Where a supervisor would start it again, end it through the supervisor, but only where that ends no program that
     has the database open.
   - Do not look at the database with `sqlite3` or another tool before a step has said to open it again. It refuses nothing: it
     takes the path for a new database, and deletes the log.
   - Copy `L` to a new folder. Do so too where you copied it before you came here, as programs may have written since. Each
     later step can change the log or delete it.

2. **Have each program that has the database open give its rows, and then end it.** Where there is none, go on to step 3.
   - First see that nobody writes through these programs any more: stop what gives them work, and wait until the size and the
     time of the log stay the same. On Linux `sudo ls -lL /proc/<pid>/fd/<number>` shows them of a log that was deleted. Where
     the file was deleted or emptied, what a program writes after its rows were copied out is lost with its end.
   - Then have each program that has the log open copy these out itself, while it runs, to files elsewhere. First the
     definitions of its tables, `SELECT "sql" FROM sqlite_schema`, and the answer of `PRAGMA user_version`: where the file was
     emptied or deleted, they go with the program's end as the rows do. Then every row of every table, but where the file was
     emptied by no read of a whole table: read before that what is said for that case below, and take the rows as it says.
   - It reads all of it inside a transaction that writes. With this package that is a `write`. A program that takes SQL is
     given `PRAGMA cache_size = 1000000` first, then `BEGIN IMMEDIATE`, then the reads, and at the end `ROLLBACK`, which
     undoes what anybody else wrote through the same connection meanwhile. A first read outside of one may be refused now, or
     delete the log. A read that fails as damaged leaves the transaction open.
   - A program that prints its answers as text may put a `|` or a line's end between two columns or two rows, which a text of
     yours can hold too. Have it print statements that write the rows again: `SELECT 'INSERT OR REPLACE INTO "t" ("id",
     "name") VALUES (' || quote("id") || ', ' || quote("name") || ');' FROM
     "t"`. A text that holds a NUL is cut there by `quote`. For a column of texts that can hold one, write `CASE WHEN
     instr("name", char(0)) > 0 THEN 'CAST(X''' || hex("name") || ''' AS TEXT)' ELSE quote("name")
     END` in place of `quote("name")`. Where no column of the table is its key, name `"rowid"` among the columns too, or a row
     that your file has already would be there twice.
   - Then end that program, by its own way or by `sudo kill <pid>`, but only one that has copied every row out, or, where the
     file was emptied, every row that it still gives. One that cannot, or that fails as it does, keeps running until you have
     done what is said for it below: where the file was deleted, its end loses every row of the file.
   - Ask no rows of a program that has the file open and not the log. It has read none, and its first statement can fail, or
     delete the log. End it, but where the file was deleted, first take the file from it, as said below.
   - Where a program that has the log open cannot copy its rows out, or fails as it does, what to do depends on what happened
     to the file.
     - On Linux `sudo ls -l /proc/<pid>/fd` shows it. The file has a new name there where it was renamed, `(deleted)` after
       its old name where it was deleted, and its old name alone where it was emptied.
     - On macOS look at the number that `sudo lsof -p <pid>` gives the file under `NODE`. Where `ls -i 'F'` gives the same
       number, the file was emptied. Otherwise run `sudo find <volume> -xdev -inum <number>`, with the folder at which the
       volume is mounted. It names the file where it was renamed, and names nothing where it was deleted.
     - Where the program has no such file open, it does not have the database open. End it.
   - Then do what is said for your case:
     - *The file was renamed, or moved within its volume.* End the program. No row is lost by that: its end leaves the log
       where it is, also one that was renamed with the file, and the file is the very file of step 4.
     - *The file was deleted, or moved to another volume, which deletes it here.* Only the programs that have it open still
       have it. On Linux, take it out as "Take a deleted file out of a program on Linux" below says, and then run
       `sudo kill -KILL <pid>` for every program that you stopped there. They must not run on, as what they write now is not
       in your copy. That copy counts as the very file of step 4. On macOS no way is known to take the file out. Keep the
       program running as long as there is a chance that it gives its rows. Where there is none, end it and go on: the rows
       are then in a backup, or nowhere.
     - *The file was emptied.* The program has only the pages in the log and in its memory. So a read of a whole table fails
       as damaged, and one page that is missing takes with it every row that the same read would have given. Read one key at a
       time instead, with `WHERE "rowid" = 1000` at the end of the statement: that still gives each row whose pages are there,
       the newest among them. Where the keys are too many for that, read a few at a time, and then each key of a read that
       failed alone.
       - Keep the program's memory from being filled with pages that are missing, as each read that fails can take the place
         of a page that is still there. The `PRAGMA cache_size` above lets a program keep as many pages, 4 GB of the usual
         size. One that you cannot give it, as one that uses this package, reads from the highest key down.
       - With this package each key is read in a `write` of its own, and the error is caught outside of it. A `write` in which
         a read failed throws at its end, also where its body caught the error, and what the body was to return is lost.
       - Go on with the next key after a read that fails, as a later one can succeed. The error does not name the key, so have
         the program print it before each read, as `SELECT 1000;` does. A read that fails says nothing of its row, and the one
         of a backup stays. A read that gives no row and no error says that the row was deleted: note its key. The error of a
         read that fails tells of `.recover`, which is not for this file, as it is empty.
       - Go through all keys. `SELECT max("rowid") FROM "t"` gives the highest and `min` the lowest, which can be below 0.
         Where one of the two fails, begin or end far past the highest or the lowest key that anybody knows of. Where you have
         a backup, read each key that a copy of it has too, also above the highest and below the lowest: its rows that were
         deleted since would come back else.
       - Then end the program. The other rows are in a backup, or nowhere.
   - Where a supervisor starts a program again that you ended, stop it through the supervisor before you go on.
   - Go on only when every program that had the database open is ended. While one runs, the open of a file that you put at `F`
     can fail with a disk I/O error, or the program's end writes its log over that file.
   - Where the end of the programs left a file with bytes at `F`, move it to a new folder. It was made of the log alone, and
     may lack pages.

3. **Move a journal away.** It is the file at `F` with `-journal` after its name. Where there is one, move it to a new folder.
   A database of this package has none while it is in use, so this one belongs to another moment. By it SQLite would cut the
   file that you put at `F` to no bytes, and delete the log.

4. **If you have the very file that the log was written beside, put it back.** Where you do not, or do not know it, go on to
   step 5.
   - The very file is the one which the last program to write to the database had open. It is still that file where it was
     renamed, where it was moved within its volume, and where it was moved anywhere while no program had it open. It is not a
     file that was put at `F` later.
   - It is no longer the very file where a program opened it under another name and wrote to it. A program that only read it
     there changed nothing.
   - A file that was emptied is not the very file any more, also where the end of a program wrote the log into it. Only a copy
     that counts can take its place.
   - A copy counts as the very file only where two things hold. It was made byte for byte, as `cp` makes one, and as a move to
     another volume does. And no program wrote to the database after the copy was begun. After such a write, SQLite may have
     copied the log into the file and begun the log anew, and the rows in between are in neither your copy nor the log.
   - A copy made by `VACUUM INTO`, by `.backup` or from a dump never counts, however new it is. `VACUUM INTO` and a dump lay
     the rows out on other pages than the log has them, and the log damages such a copy. Each of the three holds the writes of
     the log that were made before it, and none that was made after it. Take step 5 with it.

   With the very file in hand, do this in this order:
   1. Look whether there is still a file with bytes in it at `L`. A program that empties its log before it ends leaves one of
      no bytes. Where the log is gone or has no bytes, and no program wrote to the database after you copied it in step 1,
      copy that copy to `L`. Without the log the file opens as a sound database that lacks the last writes. Where the log is
      gone or has no bytes, and a program did write after that, or you do not know, go on to step 5 with this file. Do this
      before the file is at `F`: an old log that is put under a database in use damages it.
   2. Copy the file to `F`.
   3. Open the database again. The open reads the file and the log. You are done, and do not take step 5.

   The programs are ended first, in step 2, for this step too. While one still has the file open, the file and your copy at
   `F` share one log. SQLite copies a long log into the file of one of them and begins it anew, and the other lacks those
   rows.

5. **With any other file, or with none, move the log away first.** Such a file is a backup, or any copy that does not count in
   step 4. The log would damage it.
   - Move what is at `F` and what is at `L` to a new folder.
   - Where every row of every table was copied out in step 2, put no file at `F`. The rows go into a new database: a backup
     would bring back the rows that were deleted after it was made.
   - Otherwise, where you have a file, copy it to `F`. Where a log and a journal were kept together with that file, copy them
     before it, to `L` and to `F` with `-journal` after its name, as SQLite finds them by these names alone. An open between
     the two finds a log without its database then and is refused. The other way round it would find a sound database that
     lacks the last writes. Never put the log of step 1 there.
   - Where you have no file, put none at `F`. One that the end of a program left there is none to put back.
   - Open the database again. Where you put no file at `F`, open it as `.madeIfMissing`, which makes a new, empty database
     there. Give it the owner and the permissions of the lost file, make its tables by the definitions that were copied out in
     step 2, and set its `PRAGMA user_version`. Make its indexes, triggers and views only when the rows are in it, as a
     trigger would act on each.
   - Where you copied rows out in step 2, write them into the database in one transaction, before anything else writes to it.
     They are newer than those of your file: where the file has a row of the same key, the one of step 2 takes its place, as
     `INSERT OR REPLACE` has it. Delete from it the rows whose keys you noted as deleted.
   - Do both with foreign keys off, as a row that is replaced or deleted would else take the rows with it that refer to it:
     inside `writeWithoutForeignKeys`, or after `PRAGMA foreign_keys = OFF`, which stands before the `BEGIN`. Then
     `PRAGMA foreign_key_check` names each row that refers to none.
   - Where the tables of your file have other definitions than those that were copied out, it is from before a change of them.
     Have the program that uses it open it and make that change first.
   - What was written after your file was made, and was not copied out in step 2, is missing from the database now, but not
     where you put the file back with its own log and nothing was written after the two were copied. The log of step 1, or one
     that you took out of a program, may hold what is missing, and so may a file that you moved away from `F` at the end of
     step 2, but no step here takes it out of them. Keep them, and tell the owner of the data.

## An empty file without a log

An open as `.mustExist` throws `SQLiteError.emptyFile` where the file is empty and no log with bytes is beside it. Nothing in
the folder tells which of these is so: another program is making its database in the file now; no database was there yet; or
one was there, and its file was emptied, or was renamed or deleted and an empty one made in its place. A step that is taken
wrong, or before its turn, can lose rows.

`L`, `F` and the three rules are those of "A log without its database" above. Where a step here sends you to a step of that
section, take it as it stands there, with what is said here for it.

1. **Find out whether a database was ever at `F`.** Ask the owner of the data, and look for a backup that has one. Where you
   cannot find it out, take it that one was there, and go on to step 2.
   - Where one was there, go on to step 2.
   - Where none was, open the path as `.madeIfMissing`. That makes a new, empty database, and opens the one that another
     program has made there meanwhile. You are done, and do not take step 2.

2. **Look whether there is a log with bytes by now**, with `ls -l 'L'`. A program that still has the database open may have
   written since. Where there is one, leave this section, and take the steps of "A log without its database" from its first
   on. Look again before each step here and before the first read of step 5, until every program that had the database open is
   ended.

3. **Take step 1 of "A log without its database": find the programs that have the database open, and keep every other one
   out.** With no log there to copy, and none for `lsof 'L'` to go by, this is other than there:
   - `sudo lsof +L1` lists the open files of every program that were deleted. Look for the names of `F` and of `L` in it: it
     names each program that still has the lost file or its log.
   - It does not name one whose file was renamed or emptied. So look also at each program that uses this database with
     `sudo lsof -p <pid>`. A program has the log open where a file with the name of `L` is in that list, also a deleted one,
     or the log of a file that was renamed.
   - Where the file was renamed or moved, look beside it for its log, which may have been renamed or moved with it, and
     which `lsof -p` then shows under its new name. The two belong together: note where both are, for step 6. Where no log is
     beside it, step 4 tells whether the log was deleted. End no program before that.

4. **Take a deleted log out of the programs before you ask one for its rows, and before any of them ends.** The last writes
   may be in it alone, and it is gone with the end of the last program that has it open. Where `lsof +L1` names no log of
   this database, go on to step 5.
   - On macOS no way is known to take a deleted log out. Go on to step 5, and keep each program running as long as there is a
     chance that it gives its rows.
   - On Linux, take the log out as "Take a deleted file out of a program on Linux" below says, and the file with it where that
     was deleted too. The programs are stopped then. What you do with them depends on what happened to the file, which
     `sudo ls -l /proc/<pid>/fd` shows:
     - *The file was deleted too: it has `(deleted)` after its name.* You have both now, and every write that was committed is
       in them. Run `sudo kill -KILL <pid>` for every program that you stopped, and go on to step 6.
     - *The file was renamed: it has a new name.* Copy it from there to the folder of the log, under the name of `F`, and
       compare the copy with it by `sudo cmp`. Then run `sudo kill -KILL <pid>` for every program that you stopped, and go on
       to step 6.
     - *The file was emptied: it has its old name alone.* Kill none of the programs, as they alone can still give rows. No file
       goes with the log that you took out: keep it, and put it beside no file. Run `sudo kill -CONT <pid>` for every program
       that you stopped, so that they run again, and go on to step 5.

5. **Take step 2 of "A log without its database" for the programs that still run and have the database open: have each give
   its rows, and then end it.** Where there is none, go on to step 6. Come back here when they are ended, and go on to step 6
   here, also where that step names another.

6. **Take step 3 of "A log without its database", which moves a journal away, and then its step 5.** Its step 4 is not for
   you, also where the file was renamed, as there is no log at `L`. For its step 5:
   - Take the newest file that you have. One that you took from a program in step 4 or 5, or that was renamed, is newer than
     every backup. With an emptied file and no backup you have none.
   - Where you took a log out together with that file in step 4, or found it beside the file in step 3, copy that log back
     too: first the log to `L`, then the file to `F`. Without it the last writes are missing. What that step says of a log
     that would damage the file is said of the log of another moment, and this one is of the same.

## Take a deleted file out of a program on Linux

The two sections above send you here. A file that was deleted is still there as long as a program has it open, and `/proc`
leads to it. Take what you need in one go, the file, its log or both, while the programs are stopped. Then go back to the step
that sent you, which says whether the programs are ended or run on.

1. Run `sudo kill -STOP <pid>` for every program that has the file or the log open. The stop is not there at once: go on only
   when `grep State /proc/<pid>/status` says `T (stopped)` for each of them. From then on none of them writes.
2. Find the number of the file in `sudo ls -l /proc/<pid>/fd` of one of them. A deleted file is shown there with `(deleted)`
   after the path it had, which is a new one in place of `F` or `L` where it was renamed first. A program can have it open
   under several numbers, as one that uses this package has. They are all the same file, so take any one of them.
3. Look at its owner and its permissions with `sudo ls -lL /proc/<pid>/fd/<number>`, and write them down.
4. Make one new folder for all that you take out here. Run `sudo cp /proc/<pid>/fd/<number> <new folder>/<name>`, with the
   name of `F` for the file and the name of `L` for the log.
5. Compare each copy, also a log alone, with `sudo cmp /proc/<pid>/fd/<number> <new folder>/<name>`, which prints nothing
   where the two are the same. The originals may be gone with the programs.

## Ask a statement's plan

Which index a statement uses depends on the SQLite that runs it, its release and the options it was built with: the
system's `sqlite3` may show another plan than the program gets, and a plan seen under another library is to be looked at
again here. The package carries SQLite's own command-line program, built from the same files with the same options:

```
swift run -c release --package-path .build/checkouts/one-sqlite sqlite3 -readonly app.db "EXPLAIN QUERY PLAN SELECT …"
```

The path is the one SwiftPM checks the package out to, so the program is of the release the caller is pinned to. It is
built when first asked for, and is no part of a program that uses the package. Run it as the user the program runs as:
beside a file nobody has open it leaves a `-shm` and an empty `-wal`, which the next open must be allowed to write. A
test holds a plan through `rows`.

## What it refuses, and when

The package is made so that a mistake is refused as early as it can be, by words that name the fix.

The compiler refuses:

- an `await` inside a write or a read (the body is synchronous), and so a write or a read nested in another;
- the transaction value leaving its body: captured by a `Task`, kept in a variable outside, or returned;
- a `String` given where SQL is asked, as a statement or as a part joined with `\(sql:)`: a statement is a `SQL`
  value, made from a string literal (kept in a constant as `let q: SQL = "…"`);
- a value of a type outside the closed set (Int64, Int, Double, Bool, String, Data, Date, SQLiteValue, an Optional of
  one) interpolated into SQL or read from a row, a list `[Int64]`, `[Int]` or `[String]` being interpolated too: the set has
  no way in for a type of your own, which goes through its `rawValue`;
- `execute` or `insert` inside a read.

Each of these is a planted file in the tests that must not compile.

A value interpolated into a `SQL` literal becomes a parameter, never text, so no value can change what a statement
is. This holds for what is written by accident: `SQL(trusted:)` takes a `String` the program built itself, and is the
one place to look when asking where SQL could come from outside a literal.

At run time, before SQLite runs anything, a call is refused when

- it holds no statement, or more than one;
- it would begin or end a transaction, change its connection (a `PRAGMA` that sets, `ATTACH`, a temporary table, view or
  trigger), or copy the log (`PRAGMA wal_checkpoint`);
- a read's statement would write;
- `execute` is given a statement that returns rows, or `rows` one that can return none (no SELECT and no RETURNING: a
  `DELETE … RETURNING` that deletes nothing gives an empty list);
- a value was interpolated where SQLite takes no parameter (inside quotes, where a pattern is written `LIKE '%' ||
  \(term) || '%'` instead, or in a name's place), or as a whole term of an `ORDER BY`, `GROUP BY` or `PARTITION BY`, the
  first or a later one, where it would be a constant that orders nothing;
- a list stands in parentheses right after `=`, `==`, `<>`, `!=`, `<`, `>`, `<=`, `>=`, `IS` or `IS NOT`, as in
  `"id" = (\(ids))`, where SQLite would use its first element alone: `IN (\(ids))` and `NOT IN (\(ids))` take them all;
- `value` or `values` is given a statement of more than one column. Where a table gained a column since a `SELECT *` of it
  was prepared, the refusal comes once SQLite has begun to read; a statement that writes is refused before it writes, always;
- the statement has a parameter written by hand (`?`, `?1`, `:name`): its parameters are the values interpolated and
  no others;
- `insert` is given an INSERT whose rowid SQLite does not give back, and the error's words name the way for each:
  into a WITHOUT ROWID table (a RETURNING of its key, read with `row`), a view (insert into the table it shows), a
  virtual table such as an FTS5 index (`execute`, then `SELECT last_insert_rowid()`), or a table with columns named
  `rowid`, `_rowid_` and `oid` (rename one);
- its text holds a NUL, an interpolated `Double` is NaN, or an interpolated `Date` lies outside the years 1601 to
  9999.

After the statement ran, a call is refused as below. A statement that writes has changed its rows by then. Where the error
leaves the body, all is rolled back, and a body that catches it and goes on commits the rows, so let it leave: the words of
`severalRows` and `notUTF8` say so. A row can also be read after its transaction was committed, where the body returned it.
Then a missing column and a value of another type are told as below too, and nothing is rolled back. It is refused when

- `row`, `value` or `insert` finds a second row, or `insert` none;
- a table, view or trigger written `temp.name` turned out temporary (its write commits nothing);
- a column read is no column of the result or the name of several, or does not hold the type asked for (the error
  names the column and the SQL);
- a TEXT value is not UTF-8 (its bytes are read as `Data` through `CAST(… AS BLOB)`).

## Update SQLite

The package carries SQLite whole: the amalgamation's `sqlite3.c`, `sqlite3.h` and `shell.c`, untouched, built by SwiftPM
with the options `Package.swift` states, so nothing is needed from the system. NOTICE names the release, where the files
came from and their hashes.

`scripts/update-sqlite.sh` takes the release sqlite.org's download page offers, checks the zip's SHA3-256 against the
one the page prints, and rewrites the source files, NOTICE and the version the tests pin. Then run
`one-gate test`: the tests say what the new release changed (its version, its compile options).

`scripts/upstream-check.sh` says whether a newer SQLite is out and which vulnerabilities OSV knows for the release
carried.

## License

SQLite is in the public domain, and so are this package's own files (NOTICE).
