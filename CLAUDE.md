# AIMeter

macOS 14+ menu bar app (Swift 5.10, SwiftUI/AppKit, no Dock icon) that shows Cursor, Claude and OpenAI (ChatGPT Plus Codex) usage by scraping the user's signed-in provider web dashboards in a `WKWebView`. There are no official APIs and no API keys. The scraping is unofficial and breaks when provider pages change.

## Build and test

The Xcode project is generated from `project.yml` by XcodeGen. After adding, removing or renaming source files, or editing `project.yml`, run `xcodegen generate` and commit the regenerated `AIMeter.xcodeproj/project.pbxproj` along with the change.

```bash
xcodegen generate
xcodebuild -project AIMeter.xcodeproj -scheme AIMeter -destination "platform=macOS" -derivedDataPath ./.derived build
xcodebuild -project AIMeter.xcodeproj -scheme AIMeter -destination "platform=macOS" -derivedDataPath ./.derived test
```

To run a single test class, add `-only-testing:AIMeterTests/ClaudeDashboardParserTests` to the test command.

CI (`.github/workflows/macos-ci.yml`) runs the same generate, build and test steps on `macos-15`.

## Architecture

- `App/`: `AppEnvironment` is the single dependency-wiring point (settings store, session managers, clients, coordinators, `DashboardStore`, window controllers). `AppDelegate` starts everything.
- `Core/`: shared models (`Models.swift`), `ProviderUsageClient` protocol (in `CursorUsageClient.swift`), `ProviderUsageCoordinator` (in `CursorUsageCoordinator.swift`; `Cursor/Claude/OpenAIUsageCoordinator` are typealiases of it), `DashboardStore`, display formatting, and reusable parser primitives in `DashboardParserSupport`.
- One folder per provider (`Cursor/`, `Claude/`, `OpenAI/`), each with the same five pieces:
  - `*URLValidator`: allowlist of HTTPS hosts the web view may load
  - `*WebViewScraper`: drives the `WKWebView` and captures DOM text and JSON responses
  - `*DashboardParser`: turns captured data into a usage snapshot
  - `*SessionManager`: the provider's isolated web session and its cookies
  - `*DashboardClient`: conforms to `ProviderUsageClient` and ties the above together
- `Storage/SettingsStore`: persisted settings, including migrations of old saved values.
- `UI/`: `MenuBarController` (status item), `MenuPopoverView`, `SettingsView`, and the connection window.

A new provider follows the same pattern end to end: models and settings, the five provider files, wiring in `AppEnvironment`/`AppDelegate`/`DashboardStore`, UI, then tests. `.cursor/plans/openai_plus_usage_*.plan.md` (gitignored, local only) is a worked example of how OpenAI was added.

## Conventions

- Match the style of nearby Swift files. Prefer small, focused changes over broad refactors.
- Keep provider-specific parsing inside that provider's parser. Put reusable primitives in `DashboardParserSupport`.
- For scraper bugs, update or add parser fixtures and tests first. Add tests for any new page or response structure.
- Cursor: read only the spending dashboard's `get-current-period-usage` response and the Included usage section of the DOM. `planUsage.totalPercentUsed`, `autoPercentUsed` and `apiPercentUsed` are already 0–100; don't run them through fractional percent normalization.
- Claude: utilization may arrive as a fraction or a whole percentage. Don't turn `1` (meaning 1%) into 100% (see the v0.6.2 fix).
- Keep UI copy short and concrete; this is a utility.
- Never commit cookies, account details, live usage values or unredacted screenshots. Screenshots in `docs/screenshots` use synthetic data.
- Don't commit generated artifacts: `.derived/`, `.derived-release/`, `dist/`.
- Update `README.md` when behavior or setup changes, and `CHANGELOG.md` (Keep a Changelog style: Added/Changed/Fixed under a version and date) for user-visible changes.

## Releases

A release commit (`Release vX.Y.Z`) bumps `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml` (build number is the version without dots, for example 0.6.2 → 602), adds the dated `CHANGELOG.md` entry, and includes the regenerated `project.pbxproj`. The full checklist, including notarization, is in `docs/release-checklist.md`.

`docs/release-checklist.md` refers to `./scripts/build_dmg.sh`, but `scripts/` is gitignored and not currently in this checkout.

## Git remotes

- `origin`: `acceleroto/aimeter` (this fork; work lands on `main` here)
- `upstream`: `divyanshub024/aimeter` (original project). `pr-upstream-description.md` is a gitignored local draft for upstream PRs.
