# OneSQLite

- The gate is `one-gate test`, OneGate's command, which one-gate.json describes: run before each stage's commit, it runs
  every check and the test steps whose `reads` hold a change. `one-gate test --all` runs every step of the system it runs on.
  Linux's runs at a push to main, on GitHub's machine (.github/workflows/gate.yml, OneGate's workflow). macOS's runs by night
  on the tip of main, by `fleet gates`, or is sent for a commit of main before a tag, by `fleet gate macos one-sqlite <commit>`.
  Each notes the commit's pass, and a tag waits for `one-gate passed <commit>` to say so for both; a run by hand before a tag
  notes it only as `one-gate test --all --note`. It needs the network. Linux's half is built and gated on x86_64. What a
  checkout holds, a change not committed yet too, is run on a Linux worker by `on-worker one-gate test` (dotfiles
  bin/on-machine), as macOS's half is by `on-mini` ("On macOS" below). The whole gate of a commit of main is sent by
  `fleet gate linux one-sqlite <commit>` or `fleet gate macos one-sqlite <commit>`.
- A rule on the repository's own files that no regex over lines says whole is a test in Tests/RepositoryTests, whose
  error says what to write; the tests of scripts/ stand there too. one-gate.json runs each of its suites as a check.
- NOTICE's first section and Tests/OneSQLiteTests/Pinned.swift are written by `scripts/update-sqlite.sh` alone; never
  edit them by hand: of NOTICE the gate reads only the SHA-256 lines, and a wrong Pinned.swift fails VersionTests with no
  word of the script.
- A fix of SQLite's own that no release has is carried as a patch in Sources/CSQLite/patches, one for each check-in, which
  scripts/update-sqlite.sh puts into the release and names in NOTICE. It is taken from sqlite.org alone, and is gone with the
  release that has it, in the run of the script that takes that release, and with it what the lines `Test:` and `Goes-With:`
  of its head name. No line of it is written by hand: for each source
  that the check-in changes, the diff of `https://sqlite.org/src/raw/<file>?ci=<parent>` and `…?ci=<check-in>` is applied by
  `git apply` to sqlite3.c with the patches before it in, and the patch is the `git diff` of sqlite3.c by that, under a head
  as the others have. Where a hunk does not apply, the head says so, and how the change was seen to be the same. Carried
  is a check-in that mends a known vulnerability of the release carried, as the gate's step `news` names them, or of whose
  fault SQLite says that it can damage a database, and with it each check-in that these need: one that they are wrong
  without, or that mends what they brought in. Every other one comes with the release that has it, though a program with this
  package can meet its fault: 371f544987, of a table of fts5vocab that is read while its index is written, is one.
- A new way for a caller to get the API wrong gets its refusal before it ships: a planted file in CompileTests when
  the compiler can refuse it (compiled with `-emit-sil`: a typecheck alone passes a transaction escaping into a Task),
  an error case whose words name the fix otherwise. Read swiftc's own words for the mistake first: where it says only
  "failed to produce diagnostic for expression", an `@available(*, unavailable, message:)` overload says the fix
  (SQL.swift has one).
- A test that goes in and out through the public API alone is an acceptance test, in Tests/OneSQLiteAcceptanceTests,
  never in Tests/OneSQLiteTests. Tests/TestSupport holds the helpers both share.

## Decided

- `SQLiteFailure.foreignKeys` promises the short list that the schema tells, and its documentation says that a key can be
  missing. A key found missing is an ordinary bug, mended with a case of ForeignKeyTests. It holds up no landing, and a
  review looks at the change before it, not for a further schema that lacks a key.
- The steps after `SQLiteError.logWithoutDatabase`, after `SQLiteError.emptyFile` and `SQLiteError.noFile`, and after the
  `SQLiteError.cannotOpen` of a file that is no database and of one that was replaced during the open stand in README alone,
  under "A log without its database", "An empty file without a log", "A file that is no database" and "A file that was
  replaced during the open", of which the later ones send their reader to an earlier one for each step that they share, and
  in the sections below them that the four send to. The steps of the last infer nothing about whose a log is, and end no
  program whose file, log or journal is not the one at the path before the owner of the data has said that no row is missing
  or the program has given its rows: each way to infer it, and each earlier end, lost rows in some order in which the
  programs, the files and the logs can come. The errors' words say what is safe at once and link there, and no text beside
  them says a step again. The steps do not fit the one line of an error: they were put there in 130 words and in 600, and
  each time a reader who followed them to the letter lost rows. A change of a step is tried so before it lands, by somebody
  who has the README's words alone and takes them bullet by bullet. So are the steps under "Watch the files of an open
  database", for a program whose files are lost while it runs, and those under "Before you open a database that was moved", to
  which each text sends that has somebody give a program the path of a moved database.
- Those steps say how to save what is gone once a program ends or a file is written over. To write saved rows into a backup
  can be done again as often as it fails, so README gives for it the facts that decide, a place to do it that is not the
  database's own, and the comparison that shows a mistake, and no recipe for each kind of table.

- What SQLite reads (a statement's text, a piece of one, a name) is compared, searched and used as a key by its bytes or its
  Unicode scalars, never as a `String` or by `Character`: Swift takes two spellings of one accent as equal, and a quote or a
  line feed as one Character with what joins it. `ExactText` is the key, and `FoldedName` a name without the case of ASCII.
  SpellingTests and ParameterTests hold it where it went wrong once; a new place needs its own case there.

## Weighed, and not done

Each with what would change it. None is raised again without that.

- To refuse a log with bytes beside the journal of a first start that was cut short. By that journal SQLite cuts the right
  file, put back there, to no bytes. README's steps move the journal away. A user who loses rows by it would change this.
- To write the bytes of a lost log into a new file beside the database, where the open has found the file damaged or no database
  by that log and so copies nothing into it (`SQLiteLostLog.Writes.notCopied`). Where the log did belong to the file, its writes
  are gone with that open. It takes a file damaged by itself and a log deleted within one open, and leaves a file more there that
  README's steps have to name. A user who loses rows by it would change this.
- `.mustBeNew` makes its file by a plain open and close, which can cost another connection of the same process its locks in
  the microseconds between the two. By SQLite's own layer it was 100 lines, and lost the system's reason ("No space left on
  device"). A third way is an empty file made and closed under a name of its own in the same folder, and then given the
  wanted name by a call that refuses one that is taken (`link` and `unlink`, `renameat2` with RENAME_NOREPLACE,
  `renamex_np` with RENAME_EXCL). It needs a call for each system that not every file system has, and a program killed
  between the two leaves a file of another name there, for a fault nobody has met. A user who loses a lock by it would change this.
- To close the moment between the open's last look at a file and SQLite's first statement, in which a file that is emptied
  costs the log. No call of SQLite's closes it, and the documentation of `logWithoutDatabase` says so. Such a call would
  change this.
- A stop, a warning or a count where a database is let go without `close()`. It closes itself then, and no committed write
  is lost: the log may stay beside the file, and the next open reads both. A stop would end a program on its way out of an
  error, for nothing lost. A user who loses something by a forgotten `close()` would change this.

## On macOS

Run from the checkout on boss with `on-mini` (dotfiles bin/on-mini), on what that checkout holds, a change not committed yet
too: the same gate (arm64), `on-mini one-gate test`, and a build for iOS of each product that is a library,
`on-mini xcodebuild -scheme OneSQLite -destination 'generic/platform=iOS' build` and the same with `-scheme OneSQLiteTesting`.
