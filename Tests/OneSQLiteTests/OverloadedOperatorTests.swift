import CSQLite
import Testing

/// SQLite's check-in 72c47a9d75, by the statements of its fts5aux2.test 2.0 and 2.1: a program that gives FTS5 a function by the
/// name of an operator has it called with the cursor of the operator's right side, which may have come to its end. It
/// is also what holds the check of a cursor at its end that c4b3ee0d69 brought: e9fd3210bc took it out, and 72c47a9d75 put it
/// back. The package adds no function, so the connection is SQLite's own.
@Suite struct OverloadedOperatorTests {
  @Test func aCursorAtItsEndIsRefusedByAFunctionNamedAsAnOperator() throws {
    let db = try unsafe otherConnection(
      ":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
      running: """
        CREATE VIRTUAL TABLE t1 USING fts5(x);
        CREATE VIRTUAL TABLE t2 USING fts5(y);
        INSERT INTO t1 VALUES ('hello world'), ('hello there');
        INSERT INTO t2 VALUES ('a b c');
        """)
    defer { unsafe sqlite3_close_v2(db) }

    var api: UnsafeMutablePointer<fts5_api>?
    var asked: OpaquePointer?
    try #require(unsafe sqlite3_prepare_v2(db, "SELECT fts5(?1)", -1, &asked, nil) == SQLITE_OK)
    withUnsafeMutablePointer(to: &api) { place in
      // SQLite keeps the pointer to the type's name until the statement is gone
      "fts5_api_ptr".withCString { name in
        unsafe sqlite3_bind_pointer(asked, 1, place, name, nil)
        unsafe sqlite3_step(asked)
        unsafe sqlite3_finalize(asked)
      }
    }
    let fts5 = try unsafe #require(api)
    let added = unsafe fts5.pointee.xCreateFunction(
      fts5, "glob", nil,
      { functions, context, result, _, _ in
        guard let functions = unsafe functions else {
          return unsafe sqlite3_result_error_code(result, SQLITE_MISUSE)
        }
        var count: Int32 = 0
        let code = unsafe functions.pointee.xInstCount(context, &count)
        if code == SQLITE_OK {
          unsafe sqlite3_result_int(result, count)
        } else {
          unsafe sqlite3_result_error_code(result, code)
        }
      }, nil)
    try #require(added == SQLITE_OK)

    let ran = unsafe sqlite3_exec(
      db, "SELECT count(*), (SELECT t2.y GLOB t1 FROM t2) FROM t1 WHERE t1 MATCH 'hello'", nil, nil,
      nil)
    #expect(ran == SQLITE_ERROR)
    #expect(unsafe String(cString: sqlite3_errmsg(db)) == "no such cursor")
  }
}
