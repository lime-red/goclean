# Contributing to GoClean

Thanks for helping. GoClean deletes files, so safety and clarity come first.

## Setup

Requirements: macOS 15+, Xcode 16+ (Swift 6).

```bash
git clone https://github.com/codzze/goclean.git
cd goclean
swift test                 # run unit tests
./scripts/bundle_app.sh    # build build/GoClean.app
open build/GoClean.app
```

## Project layout

- `Sources/GoCleanCore`: scanner, analyzers, app discovery and safety rules (unit tested).
- `Sources/GoClean`: SwiftUI and AppKit interface.
- `Tests/GoCleanCoreTests`: tests for the core library.

## Guidelines

- Keep zero third-party dependencies.
- New cleanup categories must classify every item (Safe, Likely Safe, Review, Danger) and go through `SafetyGuard`. Never bypass the protected-path denylist.
- Default to Move to Trash. Permanent deletion needs explicit confirmation.
- Add or update tests in `GoCleanCoreTests` for core changes. `swift test` must pass.
- Keep changes focused: one feature or fix per pull request.
- Include a screenshot for UI changes.

## Pull requests

1. Fork and create a branch (`feat/jetbrains-caches`, `fix/trash-path`).
2. Use a title like `feat(scope): what it does` (Conventional Commits).
3. Fill in the PR template.

## Reporting bugs

Open an issue with your macOS version, chip, steps to reproduce and what you expected. Never post personal file names you want kept private.
