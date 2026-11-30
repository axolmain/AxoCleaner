# Writing tests worth keeping

Read this before adding or changing a test.

## What a good test is

A good test checks behaviour a user or caller can observe, through the same entry point they use. It reads like a statement of what the app does, and it still passes after the code underneath is rewritten.

```swift
// Good: says what the app does, through the real entry point.
func testInstalledAppDataIsNotReportedAsOrphaned() {
    let home = try makeHome(apps: ["com.example.owner"], libraryItems: ["com.example.owner"])
    XCTAssertFalse(try orphans(in: home).contains("com.example.owner"))
}

// Bad: pins how it works. Breaks on a refactor that changes nothing a user sees.
func testSearcherCachesFormattedIdentifiers() {
    XCTAssertEqual(searcher.cachedAppIdentifiers.count, 1)
}
```

## Before writing one

- **Work test-first.** Write the failing test, watch it fail for the right reason, then write only enough code to pass it. One test, one change, repeat. A test that has never failed has never been shown to work.
- **Decide where to test.** Prefer the outermost entry point that is practical: the command line (an end-to-end scenario) over a function, a public function over a private one. Say in the commit which entry points the change is tested at.
- **Start from the bug.** For a fix, the first test reproduces the report with its real input.

## Mistakes to avoid

- **Recomputing the answer.** If the expected value is produced the same way the code produces it, the test passes by construction. Expected values come from somewhere independent: a literal you worked out by hand, the bug report, the spec. A reference implementation in a differential test is only useful when it is plainly simpler than the code under test.
- **Testing the inside.** No assertions on private state, call counts or call order. No making something internal just so a test can reach it; test through what already calls it.
- **Faking your own code.** Substitute only what the app does not control: the network, the clock, other processes. For the file system, build a real folder under the temp directory instead of faking it.
- **One test doing five jobs.** One behaviour per test, named for that behaviour, so a failure says what broke.
- **Depending on this Mac.** Nothing may rely on which apps are installed, what is in the real Library, or the real `/Library`. Build what the test needs.
- **Sleeping and retrying.** If a test needs a pause or a second attempt to pass, the code or the test has a timing bug. Find it.

## Checking the test itself

Break the code on purpose and confirm the new test fails. Then restore it. A check that cannot fail tells you nothing.
