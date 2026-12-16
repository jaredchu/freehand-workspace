# Freehand Workspace: first release preparation

**Draft, not published.** The December 16, 2026 checkpoint `b336a31` is a
macOS source preview. The project uses the [MIT License](../LICENSE). No tag or downloadable app is published.

## Draft release notes

Browse Freehand conversations by project, pin folders and page through long
histories. Resume in an embedded terminal or Terminal.app. Track simultaneous
turns and unread results, open or copy links, and follow a newly created session
without manually refreshing the sidebar.

Requires macOS 14+ and Swift 6.2+ to build. The integration targets Freehand
0.1.5. [Try the generated demo](../README.md#try-the-demo) before opening local
history. The app cannot reliably detect idle sessions in other windows. Check
the folder and session ID before resuming. [Other limits](context.md#limitations)

## Session sync review

**Sync review passed.** Independent source review found all 12 prior
findings addressed and no new material regressions. This review covered
new-session synchronization, not release approval.

On December 16, isolated native checks reproduced and verified repairs for:

- Launching another project during an exit, restoring a hidden parent without
  changing metadata, and redirecting a renamed folder's old path.
- Incomplete metadata during the first scan after exit. Retries now stop after
  a complete scan or ten attempts and exclude IDs added after the first listing.
- A missed session or stale title during catalog refresh. Both recovered in
  about one second in the fixtures without a manual refresh or another edit.
- A hidden parent referenced through a symbolic link. The title and live count
  previously appeared at first discovery and during automatic and manual
  refreshes with unreadable metadata. After repair, both stayed hidden and
  unhiding restored one row and its live count without closing the terminal.
- Search during a metadata rewrite. A cached live title no longer appears in
  unrelated searches by ID or title. The correct row returns once when the
  query is cleared. The active terminal and project live count stay unchanged.

The checkout passed 124 Swift tests and 18 native scenarios using isolated data.
During rapid relaunch, AppKit logged an `NSTableView` reentrancy
warning on both the original and repaired builds. Check this separately on a
normal interactive launch. The installed app predates these changes.

## Before publishing

- [x] Verify both metadata recovery cases and rerun the regression suites.
- [x] Verify hidden project aliases during discovery, metadata failure and recovery.
- [x] Resolve search filtering during a metadata rewrite and obtain a passing sync review.
- [ ] Check the AppKit warning during interactive rapid relaunch.
- [x] Adopt the [MIT License](../LICENSE) and link it from the [README](../README.md#license-and-credits).
- [ ] Verify distribution rights for the source, icon and screenshot, and include
  the required third-party notices in the release.
- [ ] Confirm the version and whether to ship source only or a Mac app. For a
  binary, build from the intended revision, include notices, sign and notarize,
  verify the downloaded app on a clean Mac and publish its SHA-256. The locally
  signed prototype is not a distribution build.
- [ ] Confirm the target commit includes the README and screenshot. Check the
  public rendering, demo commands and support links from a fresh checkout.
- [ ] Obtain approval before pushing, tagging or publishing release notes.

## GitHub discovery

The repository name and [About description](https://github.com/jaredchu/freehand-workspace)
already describe the app. Suggested GitHub topics: `freehand`, `freehand-cli`,
`macos`, `swift`, `swiftui`, `swiftterm`, `session-manager`, `developer-tools`.
These are repository settings, not README keywords. Keep only topics that match
shipped behavior and avoid linking to a nonexistent download or product site.

On December 16 the GitHub repository search `user:jaredchu freehand-workspace in:name`
returned this repository. This scoped lookup verifies the name, not a ranking.
After publication, the maintainer should check `topic:freehand-cli language:Swift`
and `"Freehand Workspace" in:readme` separately, verify the mock image renders,
and collect reports of where users get stuck in the demo. Record the query and
date before comparing results. GitHub search does not establish Google visibility.

Method: [NavSEO’s GitHub SEO guide](https://navseo.com/learn/off-page-seo/github-repositories-as-authority-assets/)
and [repository checklist](https://navseo.com/templates/github-repository-readme-checklist.md).

## Verification so far

On December 16 a fresh local clone of `b336a31` on macOS 27.2.1 (Apple silicon,
Swift 6.4.4) passed 116 tests. `swift run freehand-workspace --demo` launched
with an empty isolated Freehand home and left it empty. This was not a test of
an unmodified public download or of the minimum supported macOS version.

The README image uses the app's SwiftUI views with an isolated test harness,
fictional session metadata and simulated terminal processes. The built-in demo
uses different sample data and does not start terminals.
