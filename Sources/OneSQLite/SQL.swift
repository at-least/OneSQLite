public import Foundation

/// A statement, or a part of one that `\(sql:)` joins into another, its values kept apart from its text. Its literal's
/// pieces are `StaticString`s, which no running program can make: a text made at run time becomes SQL only through
/// `init(trusted:)`, or as a quoted name through `\(identifier:)`.
public struct SQL: Sendable, ExpressibleByStringInterpolation {
  /// Each value as `:value1`, `:value2`, …: named, so that a `?` written by hand takes a place of its own and is seen.
  public let text: String
  let binds: [(any SQLiteConvertible)?]
  let pieces: [String]

  init(pieces: [String], binds: [(any SQLiteConvertible)?]) {
    guard pieces.count == binds.count + 1 else {
      fatalError(
        "a fault of OneSQLite: a SQL value was made of \(pieces.count) pieces of text and \(binds.count) values, wanted one piece more than values; look at the code that called SQL.init(pieces:binds:): \(pieces)"
      )
    }
    self.pieces = pieces
    self.binds = binds
    text = Self.text(of: pieces)
  }

  /// Numbered here, once the whole statement is known: a part brought in by \(sql:) has no numbers of its own.
  static func text(of pieces: [String]) -> String {
    var text = pieces[0]
    for (n, piece) in pieces.dropFirst().enumerated() {
      // a digit, a letter (to SQLite every character past ASCII is one), `$`, `::` or `(` next would be read as
      // the rest of the name
      let joins = piece.unicodeScalars.first.map {
        $0 == "_" || $0 == "$" || $0 == ":" || $0 == "(" || !$0.isASCII
          || CharacterSet.alphanumerics.contains($0)
      }
      text += SQL.parameter(n + 1) + (joins == true ? " " : "") + piece
    }
    return text
  }

  static let parameterPrefix = ":value"
  static func parameter(_ number: Int) -> String { "\(parameterPrefix)\(number)" }
  static let listOpening = "SELECT \"value\" FROM json_each("

  // Each function below whose `tokens` have an `Int` as their index reads them from 0 on, as an array has them. A slice
  // counts on from where it was cut, and would be read at the wrong places: give an `Array` of it.

  /// The first value that is a whole term of an ORDER BY, a GROUP BY or a PARTITION BY, in parentheses and with a COLLATE too.
  static func orderingValueNumber<Tokens: RandomAccessCollection<Token>>(in tokens: Tokens) -> Int?
  where Tokens.Index == Int {
    // whether a comma stands between two terms of an ordering: outside of all parentheses, and in each that is open
    var isOrdering = [false]
    for (i, token) in tokens.enumerated() {
      switch token {
      case .mark(UInt8(ascii: "(")): isOrdering.append(false)
      case .mark(UInt8(ascii: ")")): if isOrdering.count > 1 { isOrdering.removeLast() }
      case .word:
        if token.isWord("BY"), beginsAnOrdering(byAt: i, in: tokens) {
          isOrdering[isOrdering.count - 1] = true
        } else if token.isWord(among: ["LIMIT", "SELECT", "VALUES", "RETURNING"]) {
          // of the words that end an ordering, those that a comma and a value can follow
          isOrdering[isOrdering.count - 1] = false
        }
      case .value(let number):
        // before the value it has the parentheses alone, which the depth below is counted by
        let whole = inParenthesesAndCollated(i...i, of: tokens)
        guard whole.lowerBound > 0, isOrdering[isOrdering.count - 1 - (i - whole.lowerBound)]
        else { continue }
        let before = tokens[whole.lowerBound - 1]
        if before.isWord("BY") || before == .mark(UInt8(ascii: ",")),
          aTermEnds(after: whole.upperBound, in: tokens)
        {
          return number
        }
      case .quoted, .mark: break
      }
    }
    return nil
  }

  /// Whether the BY at `i` is that of an ORDER BY, a GROUP BY or a PARTITION BY. ORDER and GROUP are words of SQLite's alone.
  /// PARTITION and BY are names too outside a window, as in `SELECT partition by, …`, a column and its alias. So a PARTITION BY
  /// counts only where a window is defined: after the parenthesis that OVER opens, or the AS of a WINDOW, with at most the name
  /// of a base window between. SQLite takes such a name only in a WINDOW, and only where no window has it. A SELECT there is no name.
  private static func beginsAnOrdering<Tokens: RandomAccessCollection<Token>>(
    byAt i: Int, in tokens: Tokens
  ) -> Bool where Tokens.Index == Int {
    guard i > 0 else { return false }
    if tokens[i - 1].isWord(among: ["ORDER", "GROUP"]) { return true }
    guard i > 2, tokens[i - 1].isWord("PARTITION") else { return false }
    let opening = UInt8(ascii: "(")
    var open = i - 2
    if tokens[open] != .mark(opening), !tokens[open].isWord("SELECT") { open -= 1 }
    return open > 0 && tokens[open] == .mark(opening)
      && tokens[open - 1].isWord(among: ["OVER", "AS"])
  }

  /// Whether a term of an ordering ends with the token at `last`.
  private static func aTermEnds<Tokens: RandomAccessCollection<Token>>(
    after last: Int, in tokens: Tokens
  ) -> Bool where Tokens.Index == Int {
    guard last + 1 < tokens.count else { return true }
    let token = tokens[last + 1]
    return [UInt8(ascii: ","), UInt8(ascii: ")"), UInt8(ascii: ";")].contains { token == .mark($0) }
      || token.isWord(among: [
        "ASC", "DESC", "NULLS", "LIMIT", "HAVING", "WINDOW", "ORDER", "ROWS", "RANGE",
        "GROUPS", "UNION", "EXCEPT", "INTERSECT", "ON", "RETURNING",
      ])
  }

  /// `inner` with all that leaves it the one value it is: each COLLATE and its name after it, and each pair of parentheses that
  /// holds this and nothing else, in any order. The expression can go on after them, as in `… COLLATE NOCASE = "name"`.
  private static func inParenthesesAndCollated<Tokens: RandomAccessCollection<Token>>(
    _ inner: ClosedRange<Int>, of tokens: Tokens
  ) -> ClosedRange<Int> where Tokens.Index == Int {
    var whole = inner
    while true {
      var wider = inParentheses(whole, of: tokens)
      while wider.upperBound + 2 < tokens.count, tokens[wider.upperBound + 1].isWord("COLLATE") {
        wider = wider.lowerBound...wider.upperBound + 2
      }
      if wider == whole { return whole }
      whole = wider
    }
  }

  /// `inner` with each pair of parentheses that holds it and nothing else.
  private static func inParentheses<Tokens: RandomAccessCollection<Token>>(
    _ inner: ClosedRange<Int>, of tokens: Tokens
  ) -> ClosedRange<Int> where Tokens.Index == Int {
    var whole = inner
    while whole.lowerBound > 0, tokens[whole.lowerBound - 1] == .mark(UInt8(ascii: "(")),
      whole.upperBound + 1 < tokens.count,
      tokens[whole.upperBound + 1] == .mark(UInt8(ascii: ")"))
    {
      whole = whole.lowerBound - 1...whole.upperBound + 1
    }
    return whole
  }

  /// The first value that is a list in parentheses beside an operator that takes one value there: right after one that
  /// `takesOneValueNext` knows, as the `=` of a SET, or right before one that `beginsWithAComparison` knows. SQLite takes the
  /// `SELECT` that a list is written as for one value there, that of its first row.
  static func numberOfAListTakenForOneValue<Tokens: RandomAccessCollection<Token>>(
    in tokens: Tokens
  ) -> Int? where Tokens.Index == Int {
    for (i, token) in tokens.enumerated() {
      guard case .value(let number) = token,
        tokens[..<i].suffix(openingOfAList.count).elementsEqual(openingOfAList),
        i + 1 < tokens.count, tokens[i + 1] == .mark(UInt8(ascii: ")"))
      else { continue }
      let list = i - openingOfAList.count...i + 1
      // more beside it in the parentheses is a subquery that the caller wrote, as one with a LIMIT
      let whole = inParenthesesAndCollated(list, of: tokens)
      guard whole != list else { continue }
      let (before, after) = (tokens[..<whole.lowerBound], tokens[(whole.upperBound + 1)...])
      if beginsWithATestForNull(after) {
        // to SQLite an AND's operand is all of `(…) IS NULL`, by which a caller asks whether the list is empty, and that of any
        // other operator the list alone
        if takesOneValueNext(after: before), before.last?.isWord("AND") == false { return number }
      } else if takesOneValueNext(after: before)
        || beginsWithAComparison(after) && leavesAnOperand(before)
      {
        return number
      }
    }
    return nil
  }
  private static let openingOfAList = tokens(of: [listOpening])

  /// Whether an `IS NULL` is next, in any way that SQLite has to write it or its opposite.
  private static func beginsWithATestForNull(_ tokens: some Collection<Token>) -> Bool {
    guard let first = tokens.first else { return false }
    if first.isWord(among: ["ISNULL", "NOTNULL"]) { return true }
    // of IS NOT DISTINCT FROM (NULL), all that can stand before the NULL
    let before = tokens.prefix {
      $0.isWord(among: ["IS", "NOT", "DISTINCT", "FROM"]) || $0 == .mark(UInt8(ascii: "("))
    }
    let rest = tokens.dropFirst(before.count)
    guard rest.first?.isWord("NULL") == true else { return false }
    // with more in the parentheses it can have a value, as (NULL OR 1) has
    let open = before.count { $0 == .mark(UInt8(ascii: "(")) }
    let closing = rest.dropFirst().prefix(open)
    return closing.count == open && closing.allSatisfy { $0 == .mark(UInt8(ascii: ")")) }
  }

  /// Whether an operator is next that compares the one value before it: a comparison, a LIKE, a GLOB, a MATCH, a BETWEEN or an
  /// IN, or the NOT of one.
  private static func beginsWithAComparison(_ tokens: some Collection<Token>) -> Bool {
    let next = tokens.dropFirst().first
    switch tokens.first {
    // and not `<<`
    case .mark(UInt8(ascii: "<")): return next != .mark(UInt8(ascii: "<"))
    // and not `>>`
    case .mark(UInt8(ascii: ">")): return next != .mark(UInt8(ascii: ">"))
    // the `!` of a `!=`
    case .mark(let mark): return mark == UInt8(ascii: "=") || mark == UInt8(ascii: "!")
    case let word?:
      if word.isWord(among: ["IS", "NOT", "BETWEEN", "IN"]) { return true }
      // a name of the list too, where it stands in a FROM: what can follow one there is no operand, or, as LEFT, may be none
      guard word.isWord(among: ["LIKE", "GLOB", "MATCH"]), let next else { return false }
      return ![UInt8(ascii: ","), UInt8(ascii: ")"), UInt8(ascii: ";")].contains {
        next == .mark($0)
      }
        && !next.isWord(among: [
          "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "UNION", "EXCEPT", "INTERSECT", "WINDOW",
          "ON", "USING", "RETURNING", "JOIN", "NATURAL", "CROSS", "INNER", "LEFT", "RIGHT", "FULL",
          "OUTER",
        ])
    case nil: return false
    }
  }

  /// Whether what is next in parentheses is surely an operand of the expression that goes on after it, and not taken whole by
  /// the last token, as by an IN, an EXISTS or the name of a function. A word that is not among these counts as one that may.
  private static func leavesAnOperand(_ tokens: some BidirectionalCollection<Token>) -> Bool {
    switch tokens.last {
    // of `main.name(…)`, and the end of what a name was given
    case .mark(let mark): mark != UInt8(ascii: ".") && mark != UInt8(ascii: ")")
    case let word?:
      word.isWord(among: [
        "SELECT", "DISTINCT", "ALL", "WHERE", "ON", "HAVING", "BY", "LIMIT", "OFFSET", "RETURNING",
        "OR", "NOT", "CASE", "WHEN", "THEN", "ELSE",
      ])
    case nil: false
    }
  }

  /// Whether the last token ends a comparison, a LIKE, a GLOB or a MATCH, or is the ESCAPE of one, or the BETWEEN or the AND
  /// before a bound. Which AND is a BETWEEN's is not told: SQLite takes one value after any other too, and asks whether that is 0.
  /// So the list in `BETWEEN 1 AND (…) IS NULL`, where the bound is the list alone, is taken for one that is asked whether it is
  /// empty.
  private static func takesOneValueNext(
    after tokens: some BidirectionalCollection<Token>
  ) -> Bool {
    let before = tokens.dropLast().last
    switch tokens.last {
    case .mark(UInt8(ascii: "=")): return true
    // and not `<<`
    case .mark(UInt8(ascii: "<")): return before != .mark(UInt8(ascii: "<"))
    // and not `>>`, `->` or `->>`
    case .mark(UInt8(ascii: ">")):
      return before != .mark(UInt8(ascii: ">")) && before != .mark(UInt8(ascii: "-"))
    case let word?:
      return word.isWord(among: ["IS", "LIKE", "GLOB", "MATCH", "ESCAPE", "BETWEEN", "AND"])
        || word.isWord("NOT") && before?.isWord("IS") == true
        // of IS DISTINCT FROM and IS NOT DISTINCT FROM: in a SELECT DISTINCT a column stands between the two
        || word.isWord("FROM") && before?.isWord("DISTINCT") == true
    case nil: return false
    }
  }

  /// Whether a statement that SQLite has run changes rows: it is an INSERT, a REPLACE, an UPDATE or a DELETE, after a WITH too.
  static func changesRows(_ statement: String) -> Bool {
    let tokens = tokens(of: [statement])
    func isWord(_ token: Token) -> Bool { if case .word = token { true } else { false } }
    var verb = tokens.first(where: isWord)
    if verb?.isWord("WITH") == true {
      // each table of the WITH ends in a parenthesis, and so do the names of its columns, before an AS: the statement's own
      // word is the first other one that follows a parenthesis outside of all
      var open = 0
      verb =
        zip(tokens, tokens.dropFirst()).first { token, next in
          if token == .mark(UInt8(ascii: "(")) { open += 1 }
          guard token == .mark(UInt8(ascii: ")")) else { return false }
          open -= 1
          return open == 0 && isWord(next) && !next.isWord("AS")
        }?.1
    }
    return verb?.isWord(among: ["INSERT", "REPLACE", "UPDATE", "DELETE"]) ?? false
  }

  /// Whether a `*` of a RETURNING stands for the columns of its table: one after the word itself or after a comma, which a
  /// product's and a `count(*)`'s never do. True also of such a `*` of a SELECT inside the statement.
  static func mayReturnTheColumnsOfATable(_ statement: String) -> Bool {
    let tokens = tokens(of: [statement])
    return tokens.indices.dropFirst().contains { i in
      tokens[i] == .mark(UInt8(ascii: "*"))
        && (tokens[i - 1] == .mark(UInt8(ascii: ",")) || tokens[i - 1].isWord("RETURNING"))
    }
  }

  /// What SQLite reads, its blanks and comments left out, by the bytes: to Swift a line's end is one Character with the CR
  /// before it, and a quote or the end of a comment with a mark after it.
  enum Token: Equatable {
    /// A word of SQLite's, a name without quotes, or a number.
    case word([UInt8])
    /// A text or a name, with its quotes.
    case quoted([UInt8])
    /// A byte of anything else: `<=` is two.
    case mark(UInt8)
    /// An interpolated value, by its number among them all, from 1.
    case value(Int)

    /// Whether it is `wanted`, a word of SQLite's in capitals, in letters of either case.
    func isWord(_ wanted: String) -> Bool {
      guard case .word(let bytes) = self else { return false }
      return bytes.elementsEqual(wanted.utf8) { byte, capital in
        byte == capital || byte == capital | 0x20
      }
    }
    func isWord(among wanted: [String]) -> Bool { wanted.contains(where: isWord) }
  }

  /// A piece begins outside quotes: a value never stands inside them.
  static func tokens(of pieces: [String]) -> [Token] {
    var tokens: [Token] = []
    for (n, piece) in pieces.enumerated() {
      if n > 0 { tokens.append(.value(n)) }
      noteTokens(of: piece, in: &tokens)
    }
    return tokens
  }

  private static func noteTokens(of piece: String, in tokens: inout [Token]) {
    var rest = Array(piece.utf8)[...]
    while let first = rest.first {
      if isBlank(first) {
        rest = rest.dropFirst()
      } else if rest.starts(with: "--".utf8) {
        rest = rest.drop { $0 != UInt8(ascii: "\n") }
      } else if rest.starts(with: "/*".utf8) {
        // the end is looked for after the opening: `/*/` ends none
        rest = rest.dropFirst(2)
        while !rest.isEmpty, !rest.starts(with: "*/".utf8) { rest = rest.dropFirst() }
        rest = rest.dropFirst(2)
      } else if let closing = closingQuotes[first] {
        let end = rest.dropFirst().firstIndex(of: closing) ?? rest.endIndex - 1
        tokens.append(.quoted(Array(rest[...end])))
        rest = rest[(end + 1)...]
      } else if rest.starts(with: byteOrderMark) {
        // a blank to SQLite but inside a word, whose letter it is
        rest = rest.dropFirst(byteOrderMark.count)
      } else if isOfAWord(first) {
        let word = rest.prefix(while: isOfAWord)
        tokens.append(.word(Array(word)))
        rest = rest[word.endIndex...]
      } else {
        tokens.append(.mark(first))
        rest = rest.dropFirst()
      }
    }
  }

  /// What SQLite passes over between two words, but for U+FEFF. Any other byte past ASCII is one of a name to it, that of a
  /// no-break space too.
  private static func isBlank(_ byte: UInt8) -> Bool {
    byte == 0x20 || (0x09...0x0D).contains(byte)
  }

  private static func isOfAWord(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
      UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "$"), 0x80...:
      true
    default: false
    }
  }

  private static let byteOrderMark = Array("\u{FEFF}".utf8)
  private static let closingQuotes = [
    UInt8(ascii: "'"): UInt8(ascii: "'"), UInt8(ascii: "\""): UInt8(ascii: "\""),
    UInt8(ascii: "`"): UInt8(ascii: "`"), UInt8(ascii: "["): UInt8(ascii: "]"),
  ]

  enum ParameterFault: Equatable {
    case valueNotAParameter(valueNumber: Int)
    case handParameter
  }

  /// SQLite numbers named parameters in the order they first stand.
  ///
  /// Compared as Strings here and in `writesAValuesParameterByHand`, and not by their bytes: to Swift no text but the very
  /// same is equal to a value's own name, as no character past ASCII is equal to `:`, to a digit or to a letter of `value`.
  static func parameterFault(names: [String?], valueCount: Int) -> ParameterFault? {
    let wanted = (0..<valueCount).map { parameter($0 + 1) }
    if names == wanted { return nil }
    let found = Set(names.compactMap { $0 })
    if let missing = wanted.firstIndex(where: { !found.contains($0) }) {
      return .valueNotAParameter(valueNumber: missing + 1)
    }
    return .handParameter
  }

  static let highestParameterNumber = 32766

  static func valuesApart(in pieces: [String]) -> (text: String, asParameters: Bool)? {
    let valueCount = pieces.count - 1
    guard valueCount > 0 else { return nil }
    let asParameters = valueCount * 2 <= highestParameterNumber
    var text = pieces[0]
    for (n, piece) in pieces.dropFirst().enumerated() {
      text += (asParameters ? " ?\(valueCount + n + 1) " : " NULL ") + piece
    }
    return (text, asParameters)
  }

  static func writesAValuesParameterByHand(
    valueCount: Int, names: [String?], namesApart: [String?]?, apartAsParameters: Bool
  ) -> Bool {
    let own = (0..<valueCount).map { parameter($0 + 1) }
    guard let namesApart else {
      // SQLite refused the text apart: a value is part of a quoted name. With every value's parameter there all the
      // same, one was written by hand; with one missing, the bind names it
      let found = Set(names.compactMap { $0 })
      return names.count == valueCount && own.allSatisfy(found.contains)
    }
    guard apartAsParameters else { return !namesApart.isEmpty }
    // apart, a value's own number or name is there only written by hand
    return namesApart.prefix(valueCount).contains { $0 != nil }
      || !Set(namesApart.compactMap { $0 }).isDisjoint(with: own)
  }

  public init(stringLiteral value: StaticString) {
    self.init(pieces: [value.description], binds: [])
  }

  public init(stringInterpolation: Interpolation) {
    self.init(pieces: stringInterpolation.pieces, binds: stringInterpolation.binds)
  }

  /// A value from outside the program never goes into `text`: nothing here can tell it from SQL.
  public init(trusted text: String) { self.init(pieces: [text], binds: []) }

  public struct Interpolation: StringInterpolationProtocol, Sendable {
    fileprivate var pieces = [""]
    fileprivate var binds: [(any SQLiteConvertible)?] = []

    public init(literalCapacity: Int, interpolationCount: Int) {
      pieces.reserveCapacity(interpolationCount + 1)
      binds.reserveCapacity(interpolationCount)
    }

    private mutating func write(_ text: String) { pieces[pieces.count - 1] += text }

    public mutating func appendLiteral(_ literal: StaticString) { write(literal.description) }

    /// One overload for each type of the closed set, so no type of a caller's own can join it.
    public mutating func appendInterpolation(_ value: Int64) { bind(value) }
    public mutating func appendInterpolation(_ value: Int64?) { bind(value) }
    public mutating func appendInterpolation(_ value: Int) { bind(value) }
    public mutating func appendInterpolation(_ value: Int?) { bind(value) }
    public mutating func appendInterpolation(_ value: Double) { bind(value) }
    public mutating func appendInterpolation(_ value: Double?) { bind(value) }
    public mutating func appendInterpolation(_ value: Bool) { bind(value) }
    public mutating func appendInterpolation(_ value: Bool?) { bind(value) }
    public mutating func appendInterpolation(_ value: String) { bind(value) }
    public mutating func appendInterpolation(_ value: String?) { bind(value) }
    public mutating func appendInterpolation(_ value: Data) { bind(value) }
    public mutating func appendInterpolation(_ value: Data?) { bind(value) }
    public mutating func appendInterpolation(_ value: Date) { bind(value) }
    public mutating func appendInterpolation(_ value: Date?) { bind(value) }
    public mutating func appendInterpolation(_ value: SQLiteValue) { bind(value) }
    public mutating func appendInterpolation(_ value: SQLiteValue?) { bind(value) }

    private mutating func bind(_ value: (any SQLiteConvertible)?) {
      binds.append(value)
      pieces.append("")
    }

    @available(
      *, unavailable,
      message:
        "a value interpolated into SQL is bound as Int64, Int, Double, Bool, String, Data, Date or SQLiteValue (or an Optional of one), or is a list [Int64], [Int] or [String]: convert this value to one of them (an enum's or an id's rawValue, Int64(x), String(x), a list of another element as ids.map(\\.rawValue) or ids.map(\\.uuidString)), or write \\(identifier:) for a name, \\(sql:) for a part of a statement, \\(literal:) for an integer where SQLite takes no parameter"
    )
    public mutating func appendInterpolation<T>(_ value: T) {}

    /// Written `IN (\(ids))`: one parameter whatever its length. Its values are compared as they are,
    /// without the column's type a written list gets: integers find nothing in a TEXT column holding their digits.
    public mutating func appendInterpolation(_ values: [Int64]) {
      appendList("[" + values.map { String($0) }.joined(separator: ",") + "]")
    }

    public mutating func appendInterpolation(_ values: [Int]) {
      appendList("[" + values.map { String($0) }.joined(separator: ",") + "]")
    }

    public mutating func appendInterpolation(_ values: [String]) {
      appendList("[" + values.map(jsonString).joined(separator: ",") + "]")
    }

    private mutating func appendList(_ json: String) {
      write(SQL.listOpening)
      bind(json)
      write(")")
    }

    public mutating func appendInterpolation(identifier: String) {
      write(quotedName(identifier))
    }

    public mutating func appendInterpolation(sql: SQL) {
      write(sql.pieces[0])
      pieces += sql.pieces.dropFirst()
      binds += sql.binds
    }

    @available(
      *, unavailable,
      message:
        "\\(sql:) takes a SQL value, not a String: declare the part as `let part: SQL = \"…\"`, each value written in it as \\(value), and write a table's or column's name as \\(identifier:)"
    )
    public mutating func appendInterpolation(sql: String) {}

    /// A negative one after a blank, so that a minus before it does not begin a comment.
    public mutating func appendInterpolation(literal: Int64) {
      write(literal < 0 ? " \(literal)" : "\(literal)")
    }

    public mutating func appendInterpolation(literal: Int) {
      appendInterpolation(literal: Int64(literal))
    }
  }
}

/// Each quote doubled by the scalar, as SQLite reads it: to Swift one with a combining mark after it is another Character.
private func quotedName(_ name: String) -> String {
  var out = "\"".unicodeScalars
  for scalar in name.unicodeScalars {
    if scalar == "\"" { out.append(scalar) }
    out.append(scalar)
  }
  out.append("\"")
  return String(out)
}

private func jsonString(_ value: String) -> String {
  var out = "\""
  for scalar in value.unicodeScalars {
    switch scalar {
    case "\"": out += "\\\""
    case "\\": out += "\\\\"
    case _ where scalar.value < 0x20:
      let hex = String(scalar.value, radix: 16)
      out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    default: out.unicodeScalars.append(scalar)
    }
  }
  return out + "\""
}
