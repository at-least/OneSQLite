# OneSQLite

Agents write this project entirely, and it is fully optimized for agent vibe coding and debugging. This README is
the one file written for a human; every other file is written by an agent for agents.

[SQLite](https://sqlite.org) for Swift under a small synchronous API: one file, one writer connection and four readers
in WAL mode, owned by the package and never handed out. It carries its own SQLite and needs nothing from the system.
It runs on macOS 15, iOS 26 and later, and on Linux.

## Use

```swift
.package(url: "https://github.com/at-least/one-sqlite.git", exact: "0.19.0")   // .product(name: "OneSQLite", package: "one-sqlite")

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
  is making a database now, and nothing tells the three apart. So a program that catches `.emptyFile` stops and tells
  its user: it does not delete the file, and opens it as `.madeIfMissing` by itself only where it is sure that no
  database it needs was at that path. A new file has the permissions SQLite gives it, 0644 less the process's umask. A
  journal (`-journal`) left beside a missing or an empty file is deleted where a database is made there, and otherwise
  left as it is, but for that of a first start that was cut short, as the documentation of `SQLiteError.emptyFile`
  says.
- A log (`-wal`) that is not empty beside a missing or an empty file is refused by every kind of open, as
  `SQLiteError.logWithoutDatabase`, and the log is left as it was. A database was there, and the log may hold its last
  writes, which SQLite would delete with the log as it makes a new database at that path. The error carries the log's
  path, and its words and its documentation say the ways on: where a program still has the database open, with the very
  file, with any other, and where no database is needed there. So a program that deletes a database closes it first, and
  deletes the file before the log, where the close left one: stopped between the two, it leaves what every open refuses
  until the log is deleted too. In the other order it leaves a file without its last writes, or a damaged one, which can
  open as if it were whole.
- The package deletes no database file. One that `.mustBeNew` made is left where the open then fails, empty or as a
  database with no table. Where the caller's first write into it fails, the caller calls `close()` and removes the
  file, and then the log (`-wal`), where one is left: a close that could not copy the log into the file, as on a full
  disk, leaves it.
- `write` is one `BEGIN IMMEDIATE … COMMIT`, rolled back when the body throws. Writes run one at a time, in the order
  called. Inside it: `execute` (returns the count of rows its statement changed), `insert` (returns the id of the
  one row its INSERT made, read with a RETURNING of the rowid it adds; an INSERT that may insert none, by OR IGNORE, ON
  CONFLICT DO NOTHING or INSERT … SELECT, is run with `value` and a RETURNING of the id, `let id: Int64? = try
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
  its INSERTs, UPDATEs and DELETEs touched in between, a row set to the value it had included; a change of the schema
  or of `user_version` counts none.
- `close()` returns once the file is no longer open here: the calls already made run first, a call after it throws
  `SQLiteError.closed`. A database never closed closes some time after its last reference goes. It is awaited, so a
  `deinit` cannot call it, and there is none that blocks: inside a body it would wait for its own thread for ever. A
  test opens, runs, closes and deletes the file in one async function that takes the test as a closure.
- Until `close()` a committed write may be in the log file (`-wal`) alone, so the database is the file and its log
  together: a copy of the file without its log lacks those writes, a new table included. After `close()` the
  file alone is the whole database and the log is gone. A program that ends without `close()` (a migration that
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
  `PRAGMA user_version`.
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
  \(term) || '%'` instead, or in a name's place), or as the whole first term of an `ORDER BY`, `GROUP BY` or
  `PARTITION BY`, where it would be a constant that orders nothing;
- `value` or `values` is given a statement of more than one column;
- the statement has a parameter written by hand (`?`, `?1`, `:name`): its parameters are the values interpolated and
  no others;
- `insert` is given an INSERT whose rowid SQLite does not give back, and the error's words name the way for each:
  into a WITHOUT ROWID table (a RETURNING of its key, read with `row`), a view (insert into the table it shows), a
  virtual table such as an FTS5 index (`execute`, then `SELECT last_insert_rowid()`), or a table with columns named
  `rowid`, `_rowid_` and `oid` (rename one);
- its text holds a NUL, an interpolated `Double` is NaN, or an interpolated `Date` lies outside the years 1601 to
  9999.

After the statement ran, a call is refused when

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
