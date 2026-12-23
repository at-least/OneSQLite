import Foundation
import OneSQLite
import OneSQLiteTesting
import TestSupport
import Testing

/// SQLite says of a refused foreign key only that one failed: which it can have been is read from the schema.
@Suite struct ForeignKeyTests {
  private static let clubOfMember = "members (club) to Clubs (id)"
  private static let memberOfLoan = "loans (member) to members (id)"
  private static let clubOfBadge = "badges (club) to clubs (id)"
  private static let seatOfTicket = "tickets (row, number) to seats (row, number)"
  private static let clubOfVisit = "visits (club) to clubs (id)"

  private func written(_ keys: [SQLiteForeignKey]) -> [String] {
    keys.map {
      "\($0.table) (\($0.columns.joined(separator: ", "))) to \($0.parent) (\($0.parentColumns.joined(separator: ", ")))"
    }
  }

  /// `members` go with their club, which their loans may hinder; `badges` lose theirs and `visits` fall back on club 7,
  /// which is not there; the key of `members` names its parent in another case, and no column of it. The key of `orphans`
  /// refers to a table that is not there, which SQLite takes: with it in the schema every other is named all the same.
  private func club(_ folder: URL) async throws -> SQLiteDatabase {
    let db = try await freshDatabase(folder)
    try await db.write { tx in
      let statements: [SQL] = [
        "CREATE TABLE \"clubs\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT UNIQUE) STRICT",
        "CREATE TABLE \"members\" (\"id\" INTEGER PRIMARY KEY, \"name\" TEXT, \"club\" INTEGER REFERENCES \"Clubs\" ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"loans\" (\"member\" INTEGER REFERENCES \"members\" (\"id\")) STRICT",
        "CREATE TABLE \"badges\" (\"club\" INTEGER REFERENCES \"clubs\" (\"id\") ON DELETE SET NULL ON UPDATE RESTRICT) STRICT",
        "CREATE TABLE \"visits\" (\"club\" INTEGER DEFAULT 7 REFERENCES \"clubs\" (\"id\") ON DELETE SET DEFAULT ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"seats\" (\"row\" INTEGER, \"number\" INTEGER, \"code\" TEXT UNIQUE ON CONFLICT REPLACE, PRIMARY KEY (\"row\", \"number\")) STRICT",
        "CREATE TABLE \"tickets\" (\"row\" INTEGER, \"number\" INTEGER, FOREIGN KEY (\"row\", \"number\") REFERENCES \"seats\") STRICT",
        "CREATE TABLE \"log\" (\"line\" TEXT) STRICT",
        "CREATE TRIGGER \"logged\" AFTER INSERT ON \"log\" BEGIN INSERT INTO \"loans\" (\"member\") VALUES (99); END",
        "CREATE TABLE \"halls\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"doors\" (\"hall\" INTEGER REFERENCES \"halls\" (\"id\") ON DELETE SET NULL) STRICT",
        "CREATE TRIGGER \"moved\" AFTER DELETE ON \"halls\" BEGIN UPDATE \"doors\" SET \"hall\" = 99; END",
        "INSERT INTO \"halls\" (\"id\") VALUES (1)",
        "INSERT INTO \"doors\" (\"hall\") VALUES (1)",
        "INSERT INTO \"clubs\" (\"id\", \"name\") VALUES (1, 'chess'), (2, 'go')",
        "INSERT INTO \"members\" (\"id\", \"club\") VALUES (10, 1)",
        "INSERT INTO \"loans\" (\"member\") VALUES (10)",
        "INSERT INTO \"badges\" (\"club\") VALUES (2)",
        "INSERT INTO \"visits\" (\"club\") VALUES (2)",
        "INSERT INTO \"seats\" (\"row\", \"number\", \"code\") VALUES (3, 4, 'a')",
        "CREATE TABLE \"guests\" (\"code\" INTEGER, \"town\" INTEGER AS (\"code\") STORED REFERENCES \"towns\" (\"id\")) STRICT",
        "CREATE TABLE \"towns\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "INSERT INTO \"guests\" (\"code\") VALUES (NULL)",
        "INSERT INTO \"tickets\" (\"row\", \"number\") VALUES (3, 4)",
        "CREATE TABLE \"orphans\" (\"p\" INTEGER REFERENCES \"nowhere\" (\"id\")) STRICT",
        "CREATE TABLE \"tags\" (\"id\" INTEGER PRIMARY KEY, \"label\" TEXT UNIQUE) STRICT",
        "CREATE TABLE \"tagged\" (\"tag\" INTEGER REFERENCES \"tags\" (\"id\")) STRICT",
        "CREATE TABLE \"wishes\" (\"label\" TEXT) STRICT",
        "CREATE TRIGGER \"wished\" AFTER INSERT ON \"wishes\" BEGIN INSERT OR REPLACE INTO \"tags\" (\"id\", \"label\") VALUES (2, NEW.\"label\"); END",
        "INSERT INTO \"tags\" (\"id\", \"label\") VALUES (1, 'a')",
        "INSERT INTO \"tagged\" (\"tag\") VALUES (1)",
        "CREATE TABLE \"locks\" (\"code\" INTEGER, \"key\" INTEGER AS (\"code\") STORED UNIQUE) STRICT",
        "CREATE TABLE \"rings\" (\"key\" INTEGER REFERENCES \"locks\" (\"key\")) STRICT",
        "INSERT INTO \"locks\" (\"code\") VALUES (1)",
        "INSERT INTO \"rings\" (\"key\") VALUES (1)",
        "CREATE TABLE \"pairs\" (\"a\" INTEGER UNIQUE, \"b\" INTEGER UNIQUE) STRICT",
        "CREATE TABLE \"ends\" (\"x\" INTEGER REFERENCES \"pairs\" (\"a\") ON UPDATE CASCADE REFERENCES \"pairs\" (\"b\") ON UPDATE CASCADE) STRICT",
        "INSERT INTO \"pairs\" (\"a\", \"b\") VALUES (1, 1)",
        "INSERT INTO \"ends\" (\"x\") VALUES (1)",
        "CREATE TABLE \"desks\" (\"a\" INTEGER UNIQUE, \"b\" INTEGER UNIQUE) STRICT",
        "CREATE TABLE \"chairs\" (\"x\" INTEGER DEFAULT 7 REFERENCES \"desks\" (\"a\") ON DELETE SET NULL REFERENCES \"desks\" (\"b\") ON DELETE SET DEFAULT) STRICT",
        "INSERT INTO \"desks\" (\"a\", \"b\") VALUES (1, 1)",
        "INSERT INTO \"chairs\" (\"x\") VALUES (1)",
        "CREATE TABLE \"inns\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"streets\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"nights\" (\"inn\" INTEGER REFERENCES \"inns\" (\"id\")) STRICT",
        "CREATE TABLE \"plans\" (\"inn\" INTEGER REFERENCES \"inns\" (\"id\") DEFERRABLE INITIALLY DEFERRED) STRICT",
        "CREATE TABLE \"signs\" (\"place\" INTEGER REFERENCES \"inns\" (\"id\") ON DELETE SET NULL REFERENCES \"streets\" (\"id\")) STRICT",
        "INSERT INTO \"inns\" (\"id\") VALUES (1)",
        "INSERT INTO \"nights\" (\"inn\") VALUES (1)",
        "CREATE TABLE \"posts\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"goals\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"slots\" (\"x\" INTEGER REFERENCES \"posts\" (\"id\") ON DELETE SET NULL, \"y\" INTEGER AS (coalesce(\"x\", 9)) STORED REFERENCES \"goals\" (\"id\")) STRICT",
        "INSERT INTO \"posts\" (\"id\") VALUES (1)",
        "INSERT INTO \"goals\" (\"id\") VALUES (1)",
        "INSERT INTO \"slots\" (\"x\") VALUES (1)",
        "CREATE TABLE \"gates\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"guards\" (\"gate\" INTEGER REFERENCES \"gates\" (\"id\") ON UPDATE CASCADE) STRICT",
        "CREATE TRIGGER \"kept\" BEFORE UPDATE ON \"guards\" BEGIN SELECT RAISE(IGNORE); END",
        "CREATE TABLE \"posters\" (\"gate\" INTEGER REFERENCES \"gates\" (\"id\")) STRICT",
        "INSERT INTO \"gates\" (\"id\") VALUES (1)",
        "INSERT INTO \"guards\" (\"gate\") VALUES (1)",
        "CREATE TABLE \"yards\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"fences\" (\"yard\" INTEGER REFERENCES \"yards\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TRIGGER \"standing\" BEFORE DELETE ON \"fences\" BEGIN SELECT RAISE(IGNORE); END",
        "INSERT INTO \"yards\" (\"id\") VALUES (1)",
        "INSERT INTO \"fences\" (\"yard\") VALUES (1)",
        "CREATE TABLE \"heads\" (\"v\" INTEGER UNIQUE) STRICT",
        "CREATE TABLE \"tails\" (\"v\" INTEGER REFERENCES \"heads\" (\"v\") ON UPDATE CASCADE) STRICT",
        "CREATE TRIGGER \"pulled\" BEFORE UPDATE ON \"tails\" BEGIN UPDATE \"heads\" SET \"v\" = \"v\" + 4; END",
        "INSERT INTO \"heads\" (\"v\") VALUES (1)",
        "INSERT INTO \"tails\" (\"v\") VALUES (1)",
        "CREATE TABLE \"codes\" (\"a\" TEXT UNIQUE) STRICT",
        "CREATE TABLE \"uses\" (\"x\" INTEGER REFERENCES \"codes\" (\"a\") ON UPDATE CASCADE) STRICT",
        "INSERT INTO \"codes\" (\"a\") VALUES ('1')",
        "INSERT INTO \"uses\" (\"x\") VALUES (1)",
        "CREATE TABLE \"lines\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"stops\" (\"line\" INTEGER REFERENCES \"lines\" (\"id\") ON DELETE SET DEFAULT) STRICT",
        "CREATE TABLE \"trains\" (\"line\" INTEGER REFERENCES \"lines\" (\"id\")) STRICT",
        "INSERT INTO \"lines\" (\"id\") VALUES (1)",
        "INSERT INTO \"trains\" (\"line\") VALUES (1)",
        "CREATE TABLE \"É\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"é\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"upper\" (\"x\" INTEGER REFERENCES \"É\" (\"id\")) STRICT",
        "CREATE TABLE \"lower\" (\"x\" INTEGER REFERENCES \"é\" (\"id\")) STRICT",
        "INSERT INTO \"é\" (\"id\") VALUES (1)",
        "INSERT INTO \"lower\" (\"x\") VALUES (1)",
        "CREATE TABLE \"spots\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"trips\" (\"start\" INTEGER REFERENCES \"spots\" (\"id\"), \"stop\" INTEGER REFERENCES \"spots\" (\"id\")) STRICT",
        "CREATE TABLE \"rows\" (\"id\" INTEGER PRIMARY KEY REFERENCES \"spots\" (\"id\"), \"rowid\" INTEGER REFERENCES \"spots\" (\"id\")) STRICT",
        "INSERT INTO \"spots\" (\"id\") VALUES (1)",
        "INSERT INTO \"rows\" (\"id\", \"rowid\") VALUES (1, 1)",
        "CREATE TABLE \"banks\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"safes\" (\"bank\" INTEGER REFERENCES \"banks\" (\"id\") ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED) STRICT",
        "INSERT INTO \"banks\" (\"id\") VALUES (1)",
        "INSERT INTO \"safes\" (\"bank\") VALUES (1)",
        "CREATE TABLE \"moves\" (\"line\" TEXT) STRICT",
        "CREATE TRIGGER \"made\" AFTER INSERT ON \"moves\" BEGIN INSERT INTO \"seats\" (\"row\", \"number\") VALUES (8, 8); INSERT INTO \"members\" (\"club\") VALUES (9); END",
        "CREATE TABLE \"staff\" (\"id\" INTEGER PRIMARY KEY, \"head\" INTEGER REFERENCES \"staff\" (\"id\") ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"wages\" (\"staff\" INTEGER REFERENCES \"staff\" (\"id\")) STRICT",
        "INSERT INTO \"staff\" (\"id\") VALUES (1)",
        "INSERT INTO \"wages\" (\"staff\") VALUES (1)",
        "CREATE TABLE \"roots\" (\"v\" INTEGER UNIQUE) STRICT",
        "CREATE TABLE \"stems\" (\"v\" INTEGER UNIQUE REFERENCES \"roots\" (\"v\") ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"leaves\" (\"v\" INTEGER REFERENCES \"stems\" (\"v\") ON UPDATE CASCADE) STRICT",
        "CREATE TRIGGER \"shaken\" BEFORE UPDATE ON \"leaves\" BEGIN UPDATE \"roots\" SET \"v\" = \"v\" + 100; END",
        "INSERT INTO \"roots\" (\"v\") VALUES (1), (2)",
        "INSERT INTO \"stems\" (\"v\") VALUES (1)",
        "INSERT INTO \"leaves\" (\"v\") VALUES (1)",
        "CREATE TABLE \"grounds\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"poles\" (\"k\" INTEGER UNIQUE, \"g\" INTEGER REFERENCES \"grounds\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"wires\" (\"x\" INTEGER REFERENCES \"poles\" (\"k\") ON UPDATE CASCADE ON DELETE CASCADE) STRICT",
        "CREATE TRIGGER \"cut\" BEFORE UPDATE ON \"wires\" BEGIN DELETE FROM \"grounds\"; END",
        "INSERT INTO \"grounds\" (\"id\") VALUES (1)",
        "INSERT INTO \"poles\" (\"k\", \"g\") VALUES (1, 1)",
        "INSERT INTO \"wires\" (\"x\") VALUES (1)",
        "CREATE TABLE \"exact\" (\"a\" ANY UNIQUE) STRICT",
        "CREATE TABLE \"loose\" (\"x\" ANY REFERENCES \"exact\" (\"a\") ON UPDATE CASCADE)",
        "INSERT INTO \"exact\" (\"a\") VALUES ('x')",
        "INSERT INTO \"loose\" (\"x\") VALUES ('x')",
        "CREATE TABLE \"wells\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"pumps\" (\"well\" INTEGER REFERENCES \"wells\" (\"id\") ON UPDATE CASCADE, \"ignored\" INTEGER) STRICT",
        "CREATE TRIGGER \"pumped\" AFTER UPDATE ON \"pumps\" BEGIN UPDATE \"pumps\" SET \"ignored\" = 1; END",
        "CREATE TABLE \"buckets\" (\"well\" INTEGER REFERENCES \"wells\" (\"id\")) STRICT",
        "INSERT INTO \"wells\" (\"id\") VALUES (1)",
        "INSERT INTO \"pumps\" (\"well\") VALUES (1)",
        "INSERT INTO \"buckets\" (\"well\") VALUES (1)",
        "CREATE TABLE \"marks\" (\"id\" INTEGER PRIMARY KEY REFERENCES \"spots\" (\"id\")) STRICT",
        "INSERT INTO \"marks\" (\"id\") VALUES (1)",
        "CREATE TABLE \"cells\" (\"id\" INTEGER PRIMARY KEY REFERENCES \"spots\" (\"id\"), \"ROWID\" INTEGER REFERENCES \"spots\" (\"id\"), \"x\" INTEGER REFERENCES \"spots\" (\"id\")) STRICT",
        "INSERT INTO \"cells\" (\"id\", \"ROWID\") VALUES (1, 1)",
        "CREATE TABLE \"huts\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"ports\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"boats\" (\"x\" INTEGER REFERENCES \"huts\" (\"id\") ON DELETE SET DEFAULT, \"y\" INTEGER AS (coalesce(\"x\", 9)) STORED REFERENCES \"ports\" (\"id\")) STRICT",
        "INSERT INTO \"huts\" (\"id\") VALUES (1)",
        "INSERT INTO \"ports\" (\"id\") VALUES (1)",
        "INSERT INTO \"boats\" (\"x\") VALUES (1)",
        "CREATE TABLE \"rafts\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"crew\" (\"id\" INTEGER PRIMARY KEY, \"raft\" INTEGER REFERENCES \"rafts\" (\"id\") ON UPDATE CASCADE) STRICT",
        "CREATE TRIGGER \"renumbered\" BEFORE UPDATE ON \"crew\" BEGIN UPDATE \"crew\" SET rowid = \"id\" + 5; END",
        "INSERT INTO \"rafts\" (\"id\") VALUES (1)",
        "INSERT INTO \"crew\" (\"id\", \"raft\") VALUES (1, 1)",
        "CREATE TABLE \"wards\" (\"id\" INTEGER PRIMARY KEY, \"u\" INTEGER UNIQUE, \"keeper\" INTEGER REFERENCES \"keepers\" (\"id\") ON DELETE SET NULL, \"next\" INTEGER REFERENCES \"wards\" (\"id\") ON DELETE SET NULL) STRICT",
        "CREATE TABLE \"keepers\" (\"id\" INTEGER PRIMARY KEY, \"ward\" INTEGER REFERENCES \"wards\" (\"id\") ON DELETE CASCADE) STRICT",
        "INSERT INTO \"wards\" (\"id\", \"u\") VALUES (1, 1), (2, 2)",
        "INSERT INTO \"keepers\" (\"id\", \"ward\") VALUES (7, 2)",
        "UPDATE \"wards\" SET \"keeper\" = 7, \"next\" = 2 WHERE \"id\" = 1",
        "CREATE TABLE \"cots\" (\"ward\" INTEGER REFERENCES \"wards\" (\"id\")) STRICT",
        "INSERT INTO \"cots\" (\"ward\") VALUES (2)",
        "CREATE TABLE \"shifts\" (\"line\" TEXT) STRICT",
        "CREATE TRIGGER \"shifted\" AFTER INSERT ON \"shifts\" BEGIN UPDATE OR REPLACE \"wards\" SET \"u\" = 2 WHERE \"id\" = 1; END",
        "CREATE TABLE \"towers\" (\"u\" INTEGER UNIQUE) STRICT",
        "CREATE TABLE \"bells\" (\"tower\" INTEGER REFERENCES \"towers\" (\"u\") ON UPDATE CASCADE ON DELETE SET NULL) STRICT",
        "CREATE TRIGGER \"raised\" BEFORE DELETE ON \"towers\" BEGIN UPDATE \"towers\" SET \"u\" = \"u\" + 100; END",
        "INSERT INTO \"towers\" (\"u\") VALUES (1)",
        "INSERT INTO \"bells\" (\"tower\") VALUES (1)",
        "CREATE TABLE \"ropes\" (\"tower\" INTEGER REFERENCES \"towers\" (\"u\")) STRICT",
        "INSERT INTO \"ropes\" (\"tower\") VALUES (1)",
        "CREATE TABLE \"boxes\" (\"room\" INTEGER, \"row\" INTEGER, FOREIGN KEY (\"room\", \"row\") REFERENCES \"shelves\" (\"room\", \"row\") ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"shelves\" (\"row\" INTEGER UNIQUE, \"room\" INTEGER REFERENCES \"shelves\" (\"row\") ON UPDATE CASCADE, UNIQUE (\"room\", \"row\")) STRICT",
        "INSERT INTO \"shelves\" (\"row\", \"room\") VALUES (1, 1)",
        "INSERT INTO \"boxes\" (\"room\", \"row\") VALUES (1, 1)",
        "CREATE TABLE \"plots\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"owners\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"houses\" (\"id\" INTEGER PRIMARY KEY REFERENCES \"plots\" (\"id\") ON UPDATE CASCADE, \"owner\" INTEGER REFERENCES \"owners\" (\"id\") ON UPDATE CASCADE) STRICT",
        "CREATE TRIGGER \"replotted\" BEFORE UPDATE ON \"houses\" WHEN OLD.\"id\" < 5 BEGIN UPDATE \"plots\" SET \"id\" = \"id\" + 5; END",
        "INSERT INTO \"plots\" (\"id\") VALUES (1)",
        "INSERT INTO \"owners\" (\"id\") VALUES (1)",
        "INSERT INTO \"houses\" (\"id\", \"owner\") VALUES (1, 1)",
        "CREATE TABLE \"labels\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"stuck\" (\"label\" INTEGER REFERENCES \"labels\" (\"id\") ON UPDATE CASCADE) STRICT",
        "CREATE TRIGGER \"restuck\" BEFORE UPDATE ON \"stuck\" WHEN OLD.rowid < 5 BEGIN UPDATE \"stuck\" SET rowid = rowid + 10; END",
        "INSERT INTO \"labels\" (\"id\") VALUES (1)",
        "INSERT INTO \"stuck\" (\"label\") VALUES (1)",
        "CREATE TABLE \"digs\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"finds\" (\"dig\" INTEGER REFERENCES \"digs\" (\"id\")) STRICT",
        "INSERT INTO \"digs\" (\"id\") VALUES (1)",
        "INSERT INTO \"finds\" (\"dig\") VALUES (1)",
        "CREATE TABLE \"cups\" (\"id\" INTEGER PRIMARY KEY, \"ROWID\" INTEGER UNIQUE) STRICT",
        "CREATE TABLE \"lids\" (\"cup\" INTEGER REFERENCES \"cups\" (\"ROWID\")) STRICT",
        "CREATE TABLE \"tins\" (\"cup\" INTEGER REFERENCES \"cups\" (\"id\")) STRICT",
        "INSERT INTO \"cups\" (\"id\", \"ROWID\") VALUES (1, 1)",
        "INSERT INTO \"tins\" (\"cup\") VALUES (1)",
        "CREATE TABLE \"tours\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"buses\" (\"id\" INTEGER PRIMARY KEY, \"tour\" INTEGER REFERENCES \"tours\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"seated\" (\"bus\" INTEGER REFERENCES \"buses\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"repairs\" (\"bus\" INTEGER REFERENCES \"buses\" (\"id\")) STRICT",
        "CREATE TABLE \"ends_of_tours\" (\"line\" TEXT) STRICT",
        "CREATE TRIGGER \"ended\" AFTER INSERT ON \"ends_of_tours\" BEGIN DELETE FROM \"tours\"; END",
        "INSERT INTO \"tours\" (\"id\") VALUES (1)",
        "INSERT INTO \"buses\" (\"id\", \"tour\") VALUES (1, 1)",
        "INSERT INTO \"seated\" (\"bus\") VALUES (1)",
        "INSERT INTO \"repairs\" (\"bus\") VALUES (1)",
        "CREATE TABLE \"people\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"passports\" (\"id\" INTEGER PRIMARY KEY REFERENCES \"people\" (\"id\") ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"debts\" (\"person\" INTEGER REFERENCES \"people\" (\"id\")) STRICT",
        "CREATE TABLE \"renumberings\" (\"line\" TEXT) STRICT",
        "CREATE TRIGGER \"renumbering\" AFTER INSERT ON \"renumberings\" BEGIN UPDATE \"people\" SET \"id\" = 2; END",
        "INSERT INTO \"people\" (\"id\") VALUES (1)",
        "INSERT INTO \"passports\" (\"id\") VALUES (1)",
        "INSERT INTO \"debts\" (\"person\") VALUES (1)",
        "CREATE TABLE \"tents\" (\"v\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"pegs\" (\"id\" INTEGER PRIMARY KEY, \"tent\" INTEGER REFERENCES \"tents\" (\"v\") ON UPDATE CASCADE, \"y\" INTEGER, \"z\" INTEGER, UNIQUE (\"tent\", \"y\"), FOREIGN KEY (\"id\", \"z\") REFERENCES \"pegs\" (\"tent\", \"y\") ON UPDATE CASCADE) STRICT",
        "INSERT INTO \"tents\" (\"v\") VALUES (5)",
        "INSERT INTO \"pegs\" (\"id\", \"tent\", \"y\", \"z\") VALUES (3, 5, 1, NULL), (5, 5, 2, 1)",
        "CREATE TABLE \"kings\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"lands\" (\"king\" INTEGER REFERENCES \"kings\" (\"id\") ON DELETE SET NULL, \"ruler\" INTEGER AS (coalesce(\"king\", 9)) STORED UNIQUE) STRICT",
        "CREATE TABLE \"maps\" (\"ruler\" INTEGER REFERENCES \"lands\" (\"ruler\") ON UPDATE CASCADE ON DELETE CASCADE) STRICT",
        "CREATE TRIGGER \"redrawn\" BEFORE UPDATE ON \"maps\" BEGIN DELETE FROM \"lands\"; END",
        "INSERT INTO \"kings\" (\"id\") VALUES (1)",
        "INSERT INTO \"lands\" (\"king\") VALUES (1)",
        "INSERT INTO \"maps\" (\"ruler\") VALUES (1)",
        "CREATE TABLE \"gears\" (\"w\" INTEGER UNIQUE, \"v\" INTEGER UNIQUE REFERENCES \"axles\" (\"a\") ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"axles\" (\"a\" INTEGER UNIQUE REFERENCES \"gears\" (\"w\") ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"chains\" (\"gear\" INTEGER REFERENCES \"gears\" (\"v\") ON UPDATE CASCADE) STRICT",
        "CREATE TABLE \"brakes\" (\"gear\" INTEGER REFERENCES \"gears\" (\"w\")) STRICT",
        "INSERT INTO \"gears\" (\"w\") VALUES (1)",
        "INSERT INTO \"axles\" (\"a\") VALUES (1)",
        "UPDATE \"gears\" SET \"v\" = 1",
        "INSERT INTO \"chains\" (\"gear\") VALUES (1)",
        "INSERT INTO \"brakes\" (\"gear\") VALUES (1)",
        "CREATE TABLE \"shops\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"shelved\" (\"shop\" INTEGER REFERENCES \"shops\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"sold\" (\"shop\" INTEGER REFERENCES \"shops\" (\"id\") ON DELETE CASCADE, \"other\" INTEGER REFERENCES \"shops\" (\"id\") ON DELETE SET NULL) STRICT",
        "CREATE TABLE \"clerks\" (\"shop\" INTEGER REFERENCES \"shops\" (\"id\") ON DELETE SET NULL) STRICT",
        "CREATE TABLE \"leases\" (\"shop\" INTEGER REFERENCES \"shops\" (\"id\")) STRICT",
        "INSERT INTO \"shops\" (\"id\") VALUES (1)",
        "INSERT INTO \"sold\" (\"shop\", \"other\") VALUES (1, 1)",
        "INSERT INTO \"leases\" (\"shop\") VALUES (1)",
        "CREATE TABLE \"writers\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"essays\" (\"id\" INTEGER PRIMARY KEY, \"writer\" INTEGER REFERENCES \"writers\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"replies\" (\"id\" INTEGER PRIMARY KEY, \"essay\" INTEGER REFERENCES \"essays\" (\"id\") ON DELETE CASCADE, \"writer\" INTEGER REFERENCES \"writers\" (\"id\") ON DELETE CASCADE, \"to\" INTEGER REFERENCES \"replies\" (\"id\") ON DELETE SET NULL) STRICT",
        "CREATE TABLE \"hearts\" (\"reply\" INTEGER REFERENCES \"replies\" (\"id\") ON DELETE CASCADE, \"writer\" INTEGER REFERENCES \"writers\" (\"id\") ON DELETE SET NULL) STRICT",
        "CREATE TABLE \"bills\" (\"writer\" INTEGER REFERENCES \"writers\" (\"id\")) STRICT",
        "INSERT INTO \"writers\" (\"id\") VALUES (1)",
        "INSERT INTO \"essays\" (\"id\", \"writer\") VALUES (1, 1)",
        "INSERT INTO \"replies\" (\"id\", \"essay\", \"writer\", \"to\") VALUES (1, 1, 1, 1)",
        "INSERT INTO \"hearts\" (\"reply\", \"writer\") VALUES (1, 1)",
        "INSERT INTO \"bills\" (\"writer\") VALUES (1)",
        "CREATE TABLE \"folders\" (\"id\" INTEGER PRIMARY KEY, \"count\" INTEGER) STRICT",
        "CREATE TABLE \"notes\" (\"id\" INTEGER PRIMARY KEY, \"folder\" INTEGER REFERENCES \"folders\" (\"id\") ON DELETE CASCADE, \"text\" TEXT) STRICT",
        "CREATE TABLE \"pinned\" (\"note\" INTEGER REFERENCES \"notes\" (\"id\") ON DELETE CASCADE) STRICT",
        "CREATE TABLE \"shared\" (\"folder\" INTEGER REFERENCES \"folders\" (\"id\")) STRICT",
        "CREATE TABLE \"removals\" (\"line\" TEXT) STRICT",
        "CREATE VIRTUAL TABLE \"notes_fts\" USING fts5(\"text\", content='notes', content_rowid='id')",
        "CREATE TRIGGER \"logged_folder\" BEFORE DELETE ON \"folders\" BEGIN INSERT INTO \"removals\" (\"line\") VALUES ('folder'); END",
        "CREATE TRIGGER \"logged_note\" AFTER DELETE ON \"notes\" BEGIN INSERT INTO \"removals\" (\"line\") VALUES ('note'); INSERT INTO \"notes_fts\" (\"notes_fts\", \"rowid\", \"text\") VALUES ('delete', OLD.\"id\", OLD.\"text\"); UPDATE \"folders\" SET \"count\" = \"count\" - 1 WHERE \"id\" = OLD.\"folder\"; END",
        "INSERT INTO \"folders\" (\"id\", \"count\") VALUES (1, 1)",
        "INSERT INTO \"notes\" (\"id\", \"folder\", \"text\") VALUES (1, 1, 'a')",
        "INSERT INTO \"notes_fts\" (\"rowid\", \"text\") VALUES (1, 'a')",
        "INSERT INTO \"pinned\" (\"note\") VALUES (1)",
        "INSERT INTO \"shared\" (\"folder\") VALUES (1)",
        "CREATE TABLE \"quays\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"piers\" (\"v\" INTEGER UNIQUE DEFAULT 7 REFERENCES \"quays\" (\"id\") ON UPDATE CASCADE ON DELETE SET DEFAULT) STRICT",
        "CREATE TABLE \"ferries\" (\"pier\" INTEGER REFERENCES \"piers\" (\"v\") ON UPDATE CASCADE) STRICT",
        "CREATE TRIGGER \"moored\" AFTER UPDATE ON \"ferries\" BEGIN UPDATE \"quays\" SET \"id\" = 70 WHERE \"id\" = 7; END",
        "INSERT INTO \"quays\" (\"id\") VALUES (1), (7)",
        "INSERT INTO \"piers\" (\"v\") VALUES (1)",
        "INSERT INTO \"ferries\" (\"pier\") VALUES (1), (1)",
        "CREATE TABLE \"painters\" (\"id\" INTEGER PRIMARY KEY) STRICT",
        "CREATE TABLE \"albums\" (\"id\" INTEGER PRIMARY KEY, \"slug\" TEXT UNIQUE, \"parent\" INTEGER REFERENCES \"albums\" (\"id\") ON DELETE SET NULL, \"painter\" INTEGER REFERENCES \"painters\" (\"id\") ON DELETE SET NULL) STRICT",
        "INSERT INTO \"painters\" (\"id\") VALUES (1), (2)",
        "INSERT INTO \"albums\" (\"id\", \"slug\", \"parent\", \"painter\") VALUES (1, 'a', NULL, 1), (2, 'b', 1, 1)",
        // SQLite takes it, and album 2 then has the parent 1, which it replaced
        "UPDATE OR REPLACE \"albums\" SET \"slug\" = 'a' WHERE \"id\" = 2",
        "CREATE TABLE \"frames\" (\"spot\" INTEGER REFERENCES \"spots\" (\"id\")) STRICT",
        "CREATE TRIGGER \"framed\" AFTER INSERT ON \"frames\" BEGIN UPDATE \"albums\" SET \"slug\" = 'c'; END",
        "CREATE TABLE \"cafe\u{301}\" (\"x\" INTEGER REFERENCES \"streets\" (\"id\")) STRICT",
        "CREATE TABLE \"caf\u{e9}\" (\"x\" INTEGER REFERENCES \"spots\" (\"id\")) STRICT",
        "INSERT INTO \"caf\u{e9}\" (\"x\") VALUES (1)",
      ]
      for statement in statements { try tx.execute(statement) }
    }
    return db
  }

  /// A statement that a foreign key refuses, and the keys its error is to name.
  struct Refused: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let statement: SQL
    let keys: [String]
  }

  @Test(arguments: [
    Refused(
      testDescription: "an INSERT: the keys of its own table",
      statement: "INSERT INTO \"members\" (\"club\") VALUES (\(9))", keys: [clubOfMember]),
    Refused(
      testDescription: "an UPDATE: the key whose column it sets",
      statement: "UPDATE \"members\" SET \"club\" = 9", keys: [clubOfMember]),
    Refused(
      testDescription: "an UPDATE of a key referred to: the keys whose action does not mend them",
      statement: "UPDATE \"clubs\" SET \"id\" = 3 WHERE \"id\" = 2",
      keys: [clubOfBadge, clubOfMember]),
    Refused(
      testDescription: "a DELETE: the key of a cascade's rows, and the one a SET DEFAULT writes",
      statement: "DELETE FROM \"clubs\" WHERE \"id\" = 1", keys: [clubOfVisit, memberOfLoan]),
    Refused(
      testDescription: "a key of two columns, whose parent's are not named",
      statement: "DELETE FROM \"seats\"", keys: [seatOfTicket]),
    Refused(
      testDescription: "a trigger's INSERT",
      statement: "INSERT INTO \"log\" (\"line\") VALUES ('a')",
      keys: [memberOfLoan]),
    Refused(
      testDescription: "a trigger's UPDATE of a column that its key's SET NULL sets too",
      statement: "DELETE FROM \"halls\"", keys: ["doors (hall) to halls (id)"]),
    Refused(
      testDescription: "a REPLACE, which deletes the row in its way",
      statement: "REPLACE INTO \"members\" (\"id\", \"club\") VALUES (10, 9)",
      keys: [memberOfLoan, clubOfMember]),
    Refused(
      testDescription: "an INSERT into a table whose UNIQUE replaces the row in its way",
      statement: "INSERT INTO \"seats\" (\"row\", \"number\", \"code\") VALUES (5, 5, 'a')",
      keys: [seatOfTicket]),
    Refused(
      testDescription: "an UPDATE that calls replace(), which deletes no row",
      statement: "UPDATE \"members\" SET \"club\" = 9, \"name\" = replace('a', 'a', 'b')",
      keys: [clubOfMember]),
    Refused(
      testDescription: "an UPDATE of a key by the name rowid",
      statement: "UPDATE \"members\" SET rowid = 11", keys: [memberOfLoan]),
    Refused(
      testDescription: "an UPDATE of the column a generated one is computed from",
      statement: "UPDATE \"guests\" SET \"code\" = 9", keys: ["guests (town) to towns (id)"]),
    Refused(
      testDescription: "an UPDATE of the column a generated one, referred to, is computed from",
      statement: "UPDATE \"locks\" SET \"code\" = 2", keys: ["rings (key) to locks (key)"]),
    Refused(
      testDescription: "an INSERT whose trigger alone says REPLACE",
      statement: "INSERT INTO \"wishes\" (\"label\") VALUES ('a')",
      keys: ["tagged (tag) to tags (id)"]
    ),
    Refused(
      testDescription:
        "an UPDATE that calls replace() with a name that begins with a combining mark",
      statement:
        "UPDATE \"members\" SET \"club\" = 9, \"name\" = (SELECT replace(\u{301}m, 'a', 'b') FROM (SELECT 'a' AS \u{301}m))",
      keys: [clubOfMember]),
    Refused(
      testDescription: "an UPDATE with a word that only begins as REPLACE",
      statement: "UPDATE \"members\" SET \"club\" = 9, \"name\" = 'replacement'",
      keys: [clubOfMember]),
    Refused(
      testDescription:
        "a trigger's INSERTs into a table whose UNIQUE replaces rows and into one whose does not",
      statement: "INSERT INTO \"moves\" (\"line\") VALUES ('a')",
      keys: [clubOfMember, seatOfTicket]),
    Refused(
      testDescription: "two keys of one column, where the CASCADE of each breaks the other",
      statement: "UPDATE \"pairs\" SET \"a\" = 2, \"b\" = 3",
      keys: ["ends (x) to pairs (b)", "ends (x) to pairs (a)"]),
    Refused(
      testDescription: "two keys of one column, where the SET DEFAULT of one breaks the other",
      statement: "DELETE FROM \"desks\"",
      keys: ["chairs (x) to desks (b)", "chairs (x) to desks (a)"]),
    Refused(
      testDescription:
        "a DEFERRED key beside the one that refused, and no key whose column another's SET NULL empties",
      statement: "DELETE FROM \"inns\"",
      keys: ["nights (inn) to inns (id)", "plans (inn) to inns (id)"]),
    Refused(
      testDescription:
        "a generated column's key, where another key's SET NULL empties what it is computed from",
      statement: "DELETE FROM \"posts\"", keys: ["slots (y) to goals (id)"]),
    Refused(
      testDescription:
        "a key whose CASCADE a trigger with RAISE(IGNORE) stops, beside one that no row has",
      statement: "UPDATE \"gates\" SET \"id\" = 2",
      keys: ["guards (gate) to gates (id)", "posters (gate) to gates (id)"]),
    Refused(
      testDescription: "a key whose ON DELETE CASCADE a trigger with RAISE(IGNORE) stops",
      statement: "DELETE FROM \"yards\"", keys: ["fences (yard) to yards (id)"]),
    Refused(
      testDescription: "a key whose CASCADE fires a trigger that sets what it refers to again",
      statement: "UPDATE \"heads\" SET \"v\" = 2", keys: ["tails (v) to heads (v)"]),
    Refused(
      testDescription: "a key whose CASCADE stores another value, its column being of another type",
      statement: "UPDATE \"codes\" SET \"a\" = '007'", keys: ["uses (x) to codes (a)"]),
    Refused(
      testDescription: "no key whose SET DEFAULT finds no default, which empties its column",
      statement: "DELETE FROM \"lines\"", keys: ["trains (line) to lines (id)"]),
    Refused(
      testDescription: "no key of a table whose name differs by the case of a letter outside ASCII",
      statement: "DELETE FROM \"é\"", keys: ["lower (x) to é (id)"]),
    Refused(
      testDescription: "an INSERT: a key of its table whose column it leaves out too",
      statement: "INSERT INTO \"trips\" (\"start\") VALUES (9)",
      keys: ["trips (stop) to spots (id)", "trips (start) to spots (id)"]),
    Refused(
      testDescription: "an UPDATE of a column that is named rowid and is not the rowid",
      statement: "UPDATE \"rows\" SET \"rowid\" = 9", keys: ["rows (rowid) to spots (id)"]),
    Refused(
      testDescription: "a DEFERRED key that RESTRICTs, which refuses the statement",
      statement: "DELETE FROM \"banks\"", keys: ["safes (bank) to banks (id)"]),
    Refused(
      testDescription: "a table's key to itself with ON UPDATE CASCADE beside the one that refused",
      statement: "UPDATE \"staff\" SET \"id\" = 2",
      keys: ["staff (head) to staff (id)", "wages (staff) to staff (id)"]),
    Refused(
      testDescription:
        "a key whose CASCADE fires a trigger that reaches the table referred to through another key's CASCADE",
      statement: "UPDATE \"stems\" SET \"v\" = 2",
      keys: ["leaves (v) to stems (v)", "stems (v) to roots (v)"]),
    Refused(
      testDescription: "the same through another key's ON DELETE CASCADE",
      statement: "UPDATE \"poles\" SET \"k\" = 2",
      keys: ["wires (x) to poles (k)"]),
    Refused(
      testDescription:
        "a key whose CASCADE stores another value, ANY being so in a STRICT table alone",
      statement: "UPDATE \"exact\" SET \"a\" = '007'",
      keys: ["loose (x) to exact (a)"]),
    Refused(
      testDescription:
        "no key whose rows' trigger sets another column of theirs, though its name begins as IGNORE",
      statement: "UPDATE \"wells\" SET \"id\" = 2",
      keys: ["buckets (well) to wells (id)"]),
    Refused(
      testDescription: "an UPDATE by the name rowid of a key that refers",
      statement: "UPDATE \"marks\" SET rowid = 9",
      keys: ["marks (id) to spots (id)"]),
    Refused(
      testDescription: "an UPDATE by the name oid, and no key of a column that is named rowid",
      statement: "UPDATE \"rows\" SET oid = 9",
      keys: ["rows (id) to spots (id)"]),
    Refused(
      testDescription: "an UPDATE of a column named ROWID, SQLite's word for the rowid too",
      statement: "UPDATE \"cells\" SET \"ROWID\" = 9",
      keys: ["cells (ROWID) to spots (id)", "cells (id) to spots (id)"]),
    Refused(
      testDescription:
        "a generated column's key, where another key's SET DEFAULT empties what it is computed from",
      statement: "DELETE FROM \"huts\"",
      keys: ["boats (y) to ports (id)"]),
    Refused(
      testDescription: "a key whose CASCADE fires a trigger that moves the row to another rowid",
      statement: "UPDATE \"rafts\" SET \"id\" = 2",
      keys: ["crew (raft) to rafts (id)"]),
    Refused(
      testDescription:
        "a key whose SET NULL a trigger's UPDATE undoes, as it replaces a row and then writes its own",
      statement: "INSERT INTO \"shifts\" (\"line\") VALUES ('a')",
      keys: [
        "cots (ward) to wards (id)", "wards (next) to wards (id)", "wards (keeper) to keepers (id)",
      ]),
    Refused(
      testDescription: "a REPLACE that has a key's SET NULL empty its column, which mends it",
      statement: "REPLACE INTO \"clubs\" (\"id\", \"name\") VALUES (5, 'chess')",
      keys: [clubOfVisit, memberOfLoan]),
    Refused(
      testDescription: "a key whose SET NULL looks for what a trigger has set to another value",
      statement: "DELETE FROM \"towers\"",
      keys: ["bells (tower) to towers (u)", "ropes (tower) to towers (u)"]),
    Refused(
      testDescription: "no key of a table whose name differs only in how its accent is written",
      statement: "UPDATE \"caf\u{e9}\" SET \"x\" = 9",
      keys: ["caf\u{e9} (x) to spots (id)"]),
    Refused(
      testDescription: "an upsert's UPDATE of a key by the name rowid",
      statement: "INSERT INTO \"digs\" (\"id\") VALUES (1) ON CONFLICT DO UPDATE SET rowid = 9",
      keys: ["finds (dig) to digs (id)"]),
    Refused(
      testDescription:
        "an UPDATE by the name oid, and a key to a column named ROWID, SQLite's word for the rowid too",
      statement: "UPDATE \"cups\" SET oid = 9",
      keys: ["lids (cup) to cups (ROWID)", "tins (cup) to cups (id)"]),
    Refused(
      testDescription:
        "no key whose ON DELETE CASCADE follows another's alone, which a trigger's write started",
      statement: "INSERT INTO \"ends_of_tours\" (\"line\") VALUES ('a')",
      keys: ["repairs (bus) to buses (id)"]),
    Refused(
      testDescription:
        "no key whose own CASCADE, which a trigger's write started, sets the PRIMARY KEY",
      statement: "INSERT INTO \"renumberings\" (\"line\") VALUES ('a')",
      keys: ["debts (person) to people (id)"]),
    Refused(
      testDescription: "a key whose CASCADE comes after another's changed what it refers to again",
      statement: "UPDATE \"shelves\" SET \"row\" = 2",
      keys: ["boxes (room, row) to shelves (room, row)", "shelves (room) to shelves (row)"]),
    Refused(
      testDescription:
        "a key whose rows move away by another key's CASCADE, which a trigger's write started",
      statement: "UPDATE \"owners\" SET \"id\" = 2",
      keys: ["houses (owner) to owners (id)"]),
    Refused(
      testDescription:
        "a key whose rows a trigger moves by the rowid, in a table with no INTEGER PRIMARY KEY",
      statement: "UPDATE \"labels\" SET \"id\" = 2",
      keys: ["stuck (label) to labels (id)"]),
    Refused(
      testDescription:
        "a key whose CASCADE, started by another's alone, is overtaken as that one's parent changes twice",
      statement: "UPDATE \"roots\" SET \"v\" = 3 WHERE \"v\" = 1",
      keys: ["stems (v) to roots (v)", "leaves (v) to stems (v)"]),
    Refused(
      testDescription:
        "a key whose rows move away by the CASCADE of another key of theirs, with no trigger",
      statement: "UPDATE \"tents\" SET \"v\" = 6",
      keys: ["pegs (tent) to tents (v)", "pegs (id, z) to pegs (tent, y)"]),
    Refused(
      testDescription:
        "a key to a generated column, which holds a value once a SET NULL emptied what it is computed from",
      statement: "DELETE FROM \"kings\"", keys: ["maps (ruler) to lands (ruler)"]),
    Refused(
      testDescription:
        "a key whose CASCADE sets a column of the statement's own table, and one to that column",
      statement: "UPDATE \"gears\" SET \"w\" = 2",
      keys: ["brakes (gear) to gears (w)", "chains (gear) to gears (v)", "gears (v) to axles (a)"]),
    Refused(
      testDescription: "none of the keys that CASCADE and SET NULL beside the one with no action",
      statement: "DELETE FROM \"shops\"", keys: ["leases (shop) to shops (id)"]),
    Refused(
      testDescription: "none of the keys whose cascades meet in one table",
      statement: "DELETE FROM \"writers\"", keys: ["bills (writer) to writers (id)"]),
    Refused(
      testDescription:
        "none of the keys that CASCADE where triggers write a log, a search index and a count",
      statement: "DELETE FROM \"folders\"", keys: ["shared (folder) to folders (id)"]),
    Refused(
      testDescription: "a DROP TABLE", statement: "DROP TABLE \"seats\"", keys: [seatOfTicket]),
    Refused(
      testDescription:
        "a DROP TABLE whose rows' DELETE changes what a key refers to, as a trigger does too",
      statement: "DROP TABLE \"quays\"",
      keys: ["piers (v) to quays (id)", "ferries (pier) to piers (v)"]),
    Refused(
      testDescription:
        "a table's key to itself that was broken before, where an UPDATE sets another key's column",
      statement: "UPDATE \"albums\" SET \"painter\" = 2 WHERE \"id\" = 2",
      keys: ["albums (painter) to painters (id)", "albums (parent) to albums (id)"]),
    Refused(
      testDescription:
        "a table's key to itself that was broken before, where another key's SET NULL updates its row",
      statement: "DELETE FROM \"painters\" WHERE \"id\" = 1",
      keys: ["albums (parent) to albums (id)"]),
    Refused(
      testDescription:
        "no table's key to itself where an UPDATE of its table sets a column of no key",
      statement: "INSERT INTO \"frames\" (\"spot\") VALUES (9)",
      keys: ["frames (spot) to spots (id)"]),
  ])
  func aStatementAForeignKeyRefusesNamesTheKeysItCanBreak(_ refused: Refused) async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let error = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(refused.statement) }
      }
      guard case .constraint(let failure) = error else {
        Issue.record(
          "\(refused.statement.text) threw \(error.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint of a foreign key"
        )
        return
      }
      #expect(failure.message == "FOREIGN KEY constraint failed")
      #expect(written(failure.foreignKeys) == refused.keys)
    }
  }

  /// What a schema may hold of a parent that SQLite cannot tell the columns of, or has none to tell. The key of `other` to
  /// it stands beside the one that refuses, in the table that is written.
  @Test(
    arguments: [
      "CREATE TABLE \"unrelated\" (\"x\" INTEGER) STRICT",
      "CREATE TABLE \"parent\" (\"y\" INTEGER) STRICT",
      "CREATE VIEW \"parent\" AS SELECT \"x\" FROM \"gone\"",
    ] as [SQL])
  func aKeyThatRefersToNothingSilencesNoOther(_ statement: SQL) async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      // SQLite takes no row of `other` while its parent is none that it can refer to
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"parent\" (\"x\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          "CREATE TABLE \"other\" (\"p\" INTEGER REFERENCES \"parent\" (\"x\"), \"q\" INTEGER REFERENCES \"parent\", \"club\" INTEGER REFERENCES \"clubs\" (\"id\")) STRICT"
        )
        try tx.execute("INSERT INTO \"other\" (\"club\") VALUES (1)")
        try tx.execute("DROP TABLE \"parent\"")
        try tx.execute(statement)
      }
      let error = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("UPDATE \"other\" SET \"club\" = 9") }
      }
      guard case .constraint(let failure) = error else {
        Issue.record(
          "the UPDATE of a row to a club, 9, that is not there threw \(error.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(written(failure.foreignKeys) == ["other (club) to clubs (id)"])
    }
  }

  /// A page of the schema is overwritten once SQLite has read the schema, and a write of another connection has the
  /// writer read its pages again: the statement runs, and the read of the schema after it fails.
  @Test func aRefusalWhoseKeysCouldNotBeReadSaysSoAndIsTheConstraintsAllTheSame() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let path = folder.appending(path: "test.db").path
      let mark = "the-page-that-is-overwritten"
      try await db.write { tx in
        for n in 0..<100 {
          try tx.execute(
            "CREATE TABLE \(identifier: "filler\(n)") (\(identifier: n == 50 ? mark : "x") TEXT, \(identifier: String(repeating: "y", count: 200)) TEXT) STRICT"
          )
        }
      }
      let pageSize = try await db.read { tx in
        let size: Int? = try tx.value("PRAGMA page_size")
        return try #require(size)
      }
      try executeWithoutSecureDelete("INSERT INTO \"t\" (\"x\") VALUES (1)", onDatabaseAt: path)
      try await db.emptyWriteAheadLog()
      let file = try FileHandle(forUpdating: URL(filePath: path))
      let bytes = try #require(try file.readToEnd())
      let found = try #require(bytes.range(of: Data(mark.utf8))).lowerBound
      try file.seek(toOffset: UInt64(found - found % pageSize))
      try file.write(contentsOf: Data(count: pageSize))
      try file.close()

      let error = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("UPDATE \"members\" SET \"club\" = 9") }
      }
      #expect(
        error?.description
          == "SQLite refused by a constraint (787): FOREIGN KEY constraint failed, for `UPDATE \"members\" SET \"club\" = 9`; a row would refer to a row that is not there, by a foreign key that is not known, as SQLite could not read the schema again: database disk image is malformed (11): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
      )
      if case .constraint(let failure) = error { #expect(written(failure.foreignKeys) == []) }
    }
  }

  @Test func aRowReadBackFromAnInsertAForeignKeyRefusesNamesTheKeyToo() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let error = await #expect(throws: SQLiteError.self) {
        _ = try await db.write { tx in
          try tx.insert("INSERT INTO \"members\" (\"club\") VALUES (\(9))")
        }
      }
      guard case .constraint(let failure) = error else {
        Issue.record(
          "tx.insert of a member whose club, 9, is not there threw \(error.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(written(failure.foreignKeys) == [Self.clubOfMember])
      #expect(failure.sql == "INSERT INTO \"members\" (\"club\") VALUES (:value1)")
    }
  }

  @Test func theErrorSaysOfOneKeyAndOfSeveralThatItCanBeAnother() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let several = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("UPDATE \"clubs\" SET \"id\" = 3 WHERE \"id\" = 2")
        }
      }
      #expect(
        several?.description
          == "SQLite refused by a constraint (1811): FOREIGN KEY constraint failed, for `UPDATE \"clubs\" SET \"id\" = 3 WHERE \"id\" = 2`; a row would refer to a row that is not there, by one of these foreign keys, or another, as they are told from the schema: `badges` (`club`) to `clubs` (`id`); `members` (`club`) to `Clubs` (`id`): insert the row referred to first, or delete the rows that refer before the row they refer to; to drop or rebuild a table that others refer to, call db.writeWithoutForeignKeys, which deletes none of their rows"
      )
      let one = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("DELETE FROM \"seats\"") }
      }
      #expect(
        one?.description.contains(
          "a row that is not there, by the foreign key of `tickets` (`row`, `number`) to `seats` (`row`, `number`) (told from the schema, so it can be another): insert"
        ) == true, "one key says: \(one.map { "\($0)" } ?? "no SQLiteError")")
    }
  }

  /// A statement is kept as it was first parsed: with foreign keys off, when SQLite asks no leave for a cascade's writes,
  /// or before a trigger was made.
  @Test func aKeptStatementNamesTheKeysOfTheSchemaAndTheSettingItIsRefusedUnder() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let removal: SQL = "DELETE FROM \"clubs\" WHERE \"id\" = 1"
      struct Undone: Error {}
      await #expect(throws: Undone.self) {
        try await db.writeWithoutForeignKeys { tx in
          try tx.execute(removal)
          throw Undone()
        }
      }
      let cascaded = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(removal) }
      }
      if case .constraint(let failure) = cascaded {
        #expect(written(failure.foreignKeys) == [Self.clubOfVisit, Self.memberOfLoan])
      } else {
        Issue.record(
          "\(removal.text) threw \(cascaded.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
      }

      let insertion: SQL = "INSERT INTO \"t\" (\"x\") VALUES (1)"
      try await db.write { tx in
        try tx.execute(insertion)
        try tx.execute(
          "CREATE TRIGGER \"lent\" AFTER INSERT ON \"t\" BEGIN INSERT INTO \"loans\" (\"member\") VALUES (99); END"
        )
      }
      let triggered = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(insertion) }
      }
      if case .constraint(let failure) = triggered {
        #expect(written(failure.foreignKeys) == [Self.memberOfLoan])
      } else {
        Issue.record(
          "\(insertion.text) threw \(triggered.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
      }
    }
  }

  /// The table has a foreign key, which the statement would break too, had SQLite come to it.
  @Test func aConstraintOfAnotherKindNamesNoForeignKey() async throws {
    try await withScratch { folder in
      let db = try await club(folder)
      let error = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"members\" (\"id\", \"club\") VALUES (10, 9)")
        }
      }
      guard case .constraint(let failure) = error else {
        Issue.record(
          "the INSERT of a member whose id, 10, is taken threw \(error.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(written(failure.foreignKeys) == [])
    }
  }

  /// What README says of the ways to the row that a foreign key refused.
  @Test func aRowBrokenBeforeIsShownAtAnyTimeAndAWriteWithoutForeignKeysNamesWhatAnActionMends()
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        let statements: [SQL] = [
          "CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT",
          "CREATE TABLE \"gone\" (\"p\" INTEGER REFERENCES \"p\" (\"id\") ON DELETE CASCADE) STRICT",
          "CREATE TABLE \"emptied\" (\"p\" INTEGER REFERENCES \"p\" (\"id\") ON DELETE SET NULL) STRICT",
          "CREATE TABLE \"moved\" (\"p\" INTEGER DEFAULT 2 REFERENCES \"p\" (\"id\") ON DELETE SET DEFAULT) STRICT",
          "INSERT INTO \"p\" (\"id\") VALUES (1), (2)",
          "INSERT INTO \"gone\" (\"p\") VALUES (1)",
          "INSERT INTO \"emptied\" (\"p\") VALUES (1)",
          "INSERT INTO \"moved\" (\"p\") VALUES (1)",
        ]
        for statement in statements { try tx.execute(statement) }
      }
      let removal: SQL = "DELETE FROM \"p\" WHERE \"id\" = 1"
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.writeWithoutForeignKeys { tx in try tx.execute(removal) }
      }
      guard case .foreignKeyViolations(let violations) = refused else {
        Issue.record(
          "\(removal.text) without foreign keys threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.foreignKeyViolations"
        )
        return
      }
      #expect(Set(violations.map(\.table)) == ["gone", "emptied", "moved"])
      try await db.write { tx in try tx.execute(removal) }

      try await db.write { tx in
        try tx.execute(
          "CREATE TABLE \"folders\" (\"id\" INTEGER PRIMARY KEY, \"slug\" TEXT UNIQUE, \"parent\" INTEGER REFERENCES \"folders\" (\"id\") ON DELETE SET NULL) STRICT"
        )
        try tx.execute(
          "INSERT INTO \"folders\" (\"id\", \"slug\", \"parent\") VALUES (1, 'a', NULL), (2, 'b', 1)"
        )
        // SQLite takes it, and folder 2 then has the parent 1, which it replaced
        try tx.execute("UPDATE OR REPLACE \"folders\" SET \"slug\" = 'a' WHERE \"id\" = 2")
      }
      let broken = try await db.read { tx in
        try tx.rows("PRAGMA foreign_key_check").map {
          "\(try $0["table"] as String) \(try $0["rowid"] as Int) \(try $0["parent"] as String)"
        }
      }
      #expect(broken == ["folders 2 folders"])
    }
  }

  /// The words of a refused commit name the call that gives the rows, and that call gives them.
  @Test func theCallARefusedCommitNamesGivesTheRowsItWasRefusedFor() async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          "CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\" (\"id\") DEFERRABLE INITIALLY DEFERRED) STRICT"
        )
      }
      let left = Events()
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in
          try tx.execute("INSERT INTO \"c\" (\"p\") VALUES (9)")
          for row in try tx.rows("PRAGMA foreign_key_check") {
            left.add(
              "\(try row["table"] as String) \(try row["rowid"] as Int) \(try row["parent"] as String)"
            )
          }
        }
      }
      #expect(left.list == ["c 1 p"])
      guard case .constraint(let failure) = refused else {
        Issue.record(
          "a commit with a row of c that refers to no row of p threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(written(failure.foreignKeys) == [])
      let words = refused?.description ?? ""
      #expect(
        words.hasPrefix("SQLite refused the commit of this write by a constraint (787)"),
        "the refused commit says: \(words)")
      #expect(
        words.contains("read tx.rows(\"PRAGMA foreign_key_check\") at the end of the body"),
        "the refused commit says: \(words)")
    }
  }

  private static let restrict = "ON DELETE RESTRICT ON UPDATE RESTRICT"

  /// The codes stand here as what a caller would else go by: that of a RESTRICT is a trigger's, and only for the row
  /// referred to.
  @Test(arguments: [
    (key: "", refused: "DELETE FROM \"p\"", code: Int32(787), step: SQLiteStep.statement),
    (key: restrict, refused: "DELETE FROM \"p\"", code: 1811, step: .statement),
    (key: restrict, refused: "UPDATE \"p\" SET \"id\" = 2", code: 1811, step: .statement),
    (key: restrict, refused: "INSERT INTO \"c\" (\"p\") VALUES (9)", code: 787, step: .statement),
    (key: restrict, refused: "UPDATE \"c\" SET \"p\" = 9", code: 787, step: .statement),
    (key: "DEFERRABLE INITIALLY DEFERRED", refused: "DELETE FROM \"p\"", code: 787, step: .commit),
  ])
  func aRefusalByAForeignKeyIsToldByNameWhateverItsCode(
    key: String, refused statement: SQL, code: Int32, step: SQLiteStep
  ) async throws {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("CREATE TABLE \"p\" (\"id\" INTEGER PRIMARY KEY) STRICT")
        try tx.execute(
          SQL(trusted: "CREATE TABLE \"c\" (\"p\" INTEGER REFERENCES \"p\" (\"id\") \(key)) STRICT")
        )
        try tx.execute("INSERT INTO \"p\" (\"id\") VALUES (1)")
        try tx.execute("INSERT INTO \"c\" (\"p\") VALUES (1)")
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute(statement) }
      }
      guard case .constraint(let failure) = refused else {
        Issue.record(
          "\(statement.text) under a key \(key) threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(failure.isForeignKeyRefusal, "\(failure.message)")
      #expect(failure.extendedCode == code)
      #expect(failure.step == step)
    }
  }

  /// As the documentation of `isForeignKeyRefusal` says, it goes by SQLite's words.
  @Test(arguments: [("the rows are kept", false), ("FOREIGN KEY constraint failed", true)])
  func aTriggersRefusalIsAForeignKeysOnlyByTheSameWords(_ words: String, _ isTaken: Bool)
    async throws
  {
    try await withScratch { folder in
      let db = try await freshDatabase(folder)
      try await db.write { tx in
        try tx.execute("INSERT INTO \"t\" (\"x\") VALUES (1)")
        try tx.execute(
          SQL(
            trusted:
              "CREATE TRIGGER \"kept\" BEFORE DELETE ON \"t\" BEGIN SELECT RAISE(ABORT, '\(words)'); END"
          ))
      }
      let refused = await #expect(throws: SQLiteError.self) {
        try await db.write { tx in try tx.execute("DELETE FROM \"t\"") }
      }
      guard case .constraint(let failure) = refused else {
        Issue.record(
          "a DELETE that a trigger refuses threw \(refused.map { "\($0)" } ?? "no SQLiteError"), want SQLiteError.constraint"
        )
        return
      }
      #expect(failure.isForeignKeyRefusal == isTaken)
    }
  }
}
