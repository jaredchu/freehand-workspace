<a id="freehand-workspace-first-release-preparation"></a>

# Freehand Workspace: first release

**Published December 16, 2026.** [v0.1.0 — macOS Source Preview](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.1.0)
is an [MIT-licensed](../LICENSE) GitHub prerelease at `bcddc7d`. Its two
attached assets are `Freehand-Workspace-0.1.0-source.zip` and `SHA256SUMS`.
No prebuilt Mac app was published.

<a id="draft-release-notes"></a>

## Release summary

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
normal interactive launch.

## v0.2.0 source prerelease

Published [Workspace Productivity & Project Terminal](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.2.0)
on December 17, 2026. The annotated tag points to `31bf62f`. All [seven features](../tickets/README.md)
ship in source; no Mac app was attached. The extracted ZIP passed 173 tests and
an optimized build using all four locked SwiftPM dependencies. After publication,
both attachments downloaded without authentication and matched the originals.
The public ZIP passed `SHA256SUMS`. All 62 files matched the Git tag byte for byte,
including both project shell sources, the new icon and both license notices.

`Freehand-Workspace-0.2.0-source.zip` SHA-256:
`273b8a4a69ba3f4aae15697d232cdfd9de2773b8c29004347f957b15165df3df`.

## v0.3.0 source prerelease

Published [Focus, Flow & Terminal Comfort](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.3.0)
on December 18, 2026. The annotated tag points to `b793d6b`. This is a
source-only prerelease, not a Mac app download. See the [release notes](release-0.3.0.md).
The extracted ZIP passed 206 tests (160 Workspace, 46 Core) and an optimized
build with the locked dependencies. Both attachments downloaded without
signing in and matched the uploaded files. The public ZIP passed `SHA256SUMS`;
all 74 files matched the tag byte for byte.

`Freehand-Workspace-0.3.0-source.zip` SHA-256:
`f67eddb608c86eafa02a0269016efef6a7b81ae85dba2d2ab60b8dafeb0cdb57`.

## v0.4.0 source prerelease

Published [Scheduled sessions and Activity](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.4.0)
on December 18, 2026. The annotated tag points to `526e75f`. The extracted
source passed 218 tests (172 Workspace, 46 Core) and an optimized build.
Both attachments downloaded without signing in and matched the original files.
The public ZIP passed `SHA256SUMS` and all 77 files matched the tag byte for
byte. The dependency pins, notices, icon, screenshot and terminal concept were
unchanged from v0.3.0. See the [release notes](release-0.4.0.md).

`Freehand-Workspace-0.4.0-source.zip` SHA-256:
`955ee6d89e56087126f3bae981b75273c1a600f8bc5445aba208f99544f9f456`.

## v0.5.0 source prerelease

Published [Review scheduled work and manage sessions](https://github.com/jaredchu/freehand-workspace/releases/tag/v0.5.0)
on December 25, 2026 at `66f0f8a`. The extracted candidate at `a9bc02f` passed
239 tests and an optimized arm64 build. Only documentation changed before
tagging. Both public attachments matched the uploaded files;
all 81 source files matched the tag. See the [release notes](release-0.5.0.md).

`Freehand-Workspace-0.5.0-source.zip` SHA-256:
`d4d2cc247d6d255de06e231faad92b13916beeef6b9abf63b7a17396ddee7258`.

## Source distribution inventory

For **v0.3.0**, the [new screenshot](https://github.com/jaredchu/freehand-workspace/blob/v0.3.0/docs/images/freehand-workspace-macos.png)
shows a native macOS window with fictional sessions and simulated activity
at 16 pt. The icon, terminal concept, both MIT notices and SwiftPM lockfile
are unchanged from v0.2.0. No binary or dependencies were bundled.


For the **v0.2.0 source-only prerelease** (not a binary redistribution):

- Include the project [MIT license](../LICENSE) and Emil Löfquist’s
  [MIT notice](kitty-adwaita-LICENSE.txt) for the incorporated Adwaita Dark palette.
- The [icon](../Assets/AppIcon.png) was redrawn for Build 7 with Core Graphics
  paths and gradients, without third-party glyphs. It replaces the blue folder
  after the R2 source review. The final archive includes the Build 7 artwork.
  The [v0.2.0 screenshot](https://github.com/jaredchu/freehand-workspace/blob/v0.2.0/docs/images/freehand-workspace-macos.png)
  used demo data and was unchanged from v0.1.0. The [terminal concept](images/project-terminal-concept.png)
  matches the original project mockup drawn with synthetic content.
- [SwiftPM](../Package.resolved) fetches [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm/blob/2ac12e98beadedc67cd56e622285a38f369075b8/LICENSE)
  (MIT) and transitive dependencies [swift-png](https://github.com/tayloraswift/swift-png),
  [h](https://github.com/rarestype/h) and [swift-argument-parser](https://github.com/apple/swift-argument-parser)
  (Apache 2.0). These dependencies, Freehand CLI, `.build`, generated apps and
  signing material are not bundled in the source archive. Recheck the locked
  revisions, LICENSE and NOTICE files before any binary distribution.
- Before publishing, verify the final archive matches the reviewed source,
  retains both notices and contains no private fixtures. Asset provenance is
  evidence for the owner's rights review, not a substitute for approval.

## Before publishing

The checked items below apply to the source preview. The remaining checks
are follow-up work, not a claim that a binary was distributed.

- [x] Verify both metadata recovery cases and rerun the regression suites.
- [x] Verify hidden project aliases during discovery, metadata failure and recovery.
- [x] Resolve search filtering during a metadata rewrite and obtain a passing sync review.
- [x] Recheck rapid relaunch. On December 17 a native disposable window opened
  two successive new sessions in one folder, with one catalog entry per ID and
  distinct tab mappings. No table warning appeared on this run. Keep monitoring.
- [x] Adopt the [MIT License](../LICENSE) and link it from the [README](../README.md#license-and-credits).
- [x] Owner approved preparation of v0.2.0 as a source-only prerelease.
- [x] Owner confirmed the manual two-pane clipboard check on Build 7 and approved
  distribution of the [source and artwork](#source-distribution-inventory).
- [x] Verify source and notices against the tag, publish v0.2.0 and check the public downloads.
- [x] Confirm v0.1.0 as a source-only prerelease. Obtain approval for the push,
  tag, release notes and source attachments.
- [x] Verify the README and screenshot, demo startup, issue tracker and public
  source downloads.
- [ ] Before distributing a Mac app, build from the intended revision, include
  notices, sign with Developer ID, notarize, verify the downloaded app on a
  clean Mac and publish its SHA-256. The locally signed prototype is not a
  distribution build.

## GitHub discovery

The repository name and [About description](https://github.com/jaredchu/freehand-workspace)
describe the app. GitHub topics verified at publication: `freehand`, `freehand-cli`,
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

A clean local clone of `bcddc7d` passed 124 tests. The demo launched from the
extracted source archive with an empty Freehand home. Both public attachments
matched the local files byte for byte, and the downloaded ZIP passed the
published checksum. GitHub rendered the README with the mock screenshot.
These checks did not cover the minimum supported macOS version.

Before release, a December 16 local clone of `b336a31` on macOS 27.2.1 (Apple silicon,
Swift 6.4.4) passed 116 tests. `swift run freehand-workspace --demo` launched
with an empty isolated Freehand home and left it empty. This was not a test of
an unmodified public download or of the minimum supported macOS version.

The README image uses the app's SwiftUI views with an isolated test harness,
fictional session metadata and simulated terminal processes. The built-in demo
uses different sample data and does not start terminals.
