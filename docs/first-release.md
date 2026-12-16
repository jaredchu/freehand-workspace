# Freehand Workspace: first release preparation

**Draft, not published.** The December 16, 2026 checkpoint `b336a31` is a
macOS source preview. No tag, downloadable app or license decision is implied.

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

The ordinary paths passed native checks with synthetic projects. The following
cases came from static review and still need reproduction and a follow-up review.
Do not treat a green test suite as clearance for release.

1. **Cross-folder launch:** start B in another folder while A creates metadata
   and exits. A's final scan must still find its own saved row exactly once.
2. **Unhide a project:** restore the parent project of a selected worktree without
   changing session metadata. **Back to History** must show the restored session.
3. **Retarget a folder:** after discovery, rename A and make its old path point
   to B. B must not display or select A's terminal. A must remain reachable.

## Before publishing

- [ ] Resolve the sync cases above and repeat `swift test` and the native checks.
- [ ] Choose a project license and confirm rights to distribute source, icon,
  screenshot and third-party notices. Update the [license section](../README.md#license-and-credits).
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
