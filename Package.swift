// swift-tools-version: 6.4
import PackageDescription

// every check the compiler has that no target needs to be without
let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error), .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

/// The same for the library and the program, whose own code asks which parts SQLite was built without. The program has one more.
let sqlite: [CSetting] = [
  // no mutex per call: each connection is used by one thread at a time
  .define("SQLITE_THREADSAFE", to: "2"),
  // a double-quoted string is an identifier, never a string literal: a misspelt column is an error
  .define("SQLITE_DQS", to: "0"),
  // no SQLITE_DEFAULT_SYNCHRONOUS: SQLite's own default, FULL, syncs each commit
  .define("SQLITE_DEFAULT_FOREIGN_KEYS", to: "1"),
  // SQLITE_USE_URI stays undefined, which leaves URI filenames off: defined 0, compile_options says "USE_URI"
  .define("SQLITE_OMIT_DEPRECATED"),
  .define("SQLITE_OMIT_LOAD_EXTENSION"),
  .define("SQLITE_OMIT_SHARED_CACHE"),
  // full-text search (CREATE VIRTUAL TABLE … USING fts5), which the amalgamation leaves out unless asked
  .define("SQLITE_ENABLE_FTS5"),
  // no allocation statistics: SQLite's own recommendation, a lock fewer per malloc
  .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
  // without it a deleted row's bytes stay in the file's pages, where a program reading the file finds them
  .define("SQLITE_SECURE_DELETE"),
  // POSIX advisory locks on every platform (Apple's default would pick a style by file system)
  .define("SQLITE_ENABLE_LOCKING_STYLE", to: "0"),
  .define("NDEBUG", .when(configuration: .release)),
  // SwiftPM compiles C at -O0 in a debug build, paid on every statement of an app's tests; no define or pragma
  // makes clang optimize one file, and SwiftPM and Xcode build a dependency pinned by tag that carries the flag
  .unsafeFlags(["-O2"], .when(configuration: .debug)),
]

let package = Package(
  name: "OneSQLite",
  platforms: [.macOS("15.0"), .iOS("26.0")],
  products: [
    .library(name: "OneSQLite", targets: ["OneSQLite"]),
    // for the tests of a program that uses the package: what its database's files hold, a call that waits for a
    // lock, an open whose log is lost meanwhile, the statements that ran, their plans and their steps
    .library(name: "OneSQLiteTesting", targets: ["OneSQLiteTesting"]),
  ],
  targets: [
    // the patches are in sqlite3.c already, put there by scripts/update-sqlite.sh
    .target(name: "CSQLite", exclude: ["patches"], cSettings: sqlite),
    // SQLite's own command-line program over the same SQLite: another build of it may choose another plan. It is built with its
    // own copy of the library, for the one option that the library is not to have
    .executableTarget(
      name: "sqlite3",
      cSettings: sqlite + [
        .headerSearchPath("../CSQLite/include"),
        // the table sqlite_dbpage, by which `.recover` reads a damaged file, and by which any statement can write over a page
        .define("SQLITE_ENABLE_DBPAGE_VTAB"),
        // iOS has no system(), and the package's own scheme builds every target there
        .define("SQLITE_NOHAVE_SYSTEM", .when(platforms: [.iOS])),
      ],
      // C's math library: a Swift program is linked with it, a C one only where asked
      linkerSettings: [.linkedLibrary("m", .when(platforms: [.linux]))]),
    .target(
      name: "OneSQLite", dependencies: ["CSQLite"],
      swiftSettings: strict + [.treatWarning("ExplicitSendable", as: .error)]),
    .target(
      name: "OneSQLiteTesting", dependencies: ["OneSQLite", "CSQLite"],
      swiftSettings: strict + [.treatWarning("ExplicitSendable", as: .error)]),
    .executableTarget(
      name: "OneSQLiteCrashChild", dependencies: ["OneSQLite"], swiftSettings: strict),
    .executableTarget(name: "OneSQLiteLockAsker", swiftSettings: strict),
    // SQLite's own test of a close beside another connection's lock, a program over the library's SQLite, for CloseRaceTests
    .executableTarget(
      name: "unix-closerace1", dependencies: ["CSQLite"],
      linkerSettings: [.linkedLibrary("m", .when(platforms: [.linux]))]),
    .executableTarget(
      name: "OneSQLiteMemoryChild", dependencies: ["OneSQLite", "OneSQLiteTesting"],
      swiftSettings: strict),
    .target(
      name: "TestSupport", dependencies: ["OneSQLite"], path: "Tests/TestSupport",
      resources: [.copy("Goldens")],
      swiftSettings: strict),
    .testTarget(
      name: "OneSQLiteAcceptanceTests",
      dependencies: ["OneSQLite", "OneSQLiteTesting", "TestSupport"],
      swiftSettings: strict),
    .testTarget(
      name: "OneSQLiteTests",
      dependencies: ["OneSQLite", "OneSQLiteTesting", "CSQLite", "TestSupport"],
      swiftSettings: strict),
    // the rules on this repository's own files, and the tests of scripts/
    .testTarget(name: "RepositoryTests", dependencies: ["TestSupport"], swiftSettings: strict),
  ]
)
