# OneSQLite

- The gate is `one-gate test`, OneGate's command, which one-gate.json describes: run before each stage's commit, it runs
  every check and the test steps whose `reads` hold a change. `one-gate test --all`, every step of the system it runs on,
  runs at a push to main, Linux's on GitHub's machine (.github/workflows/gate.yml, OneGate's workflow) and macOS's on the
  mini, by its `one-gate test-main`. Each notes the commit's pass, and a tag waits for `one-gate passed origin/main` to say
  so for both; a run by hand before a tag notes it only as `one-gate test --all --note`. It needs the network. Built and
  gated on boss (x86_64).
- A rule on the repository's own files that no regex over lines says whole is a test in Tests/RepositoryTests, whose
  error says what to write; the tests of scripts/ stand there too. one-gate.json runs each of its suites as a check.
- NOTICE's first section and Tests/OneSQLiteTests/Pinned.swift are written by `scripts/update-sqlite.sh` alone; never
  edit them by hand: of NOTICE the gate reads only the SHA-256 lines, and a wrong Pinned.swift fails VersionTests with no
  word of the script.
- A new way for a caller to get the API wrong gets its refusal before it ships: a planted file in CompileTests when
  the compiler can refuse it (compiled with `-emit-sil`: a typecheck alone passes a transaction escaping into a Task),
  an error case whose words name the fix otherwise. Read swiftc's own words for the mistake first: where it says only
  "failed to produce diagnostic for expression", an `@available(*, unavailable, message:)` overload says the fix
  (SQL.swift has one).
- A test that goes in and out through the public API alone is an acceptance test, in Tests/OneSQLiteAcceptanceTests,
  never in Tests/OneSQLiteTests, which no check refuses. Tests/TestSupport holds the helpers both share.

## On macOS

Run from the checkout on boss with `on-mini` (dotfiles bin/on-mini), on what that checkout holds, a change not committed yet
too: the same gate (arm64), `on-mini one-gate test`, and a build for iOS,
`on-mini xcodebuild -scheme OneSQLite -destination 'generic/platform=iOS' build`.
