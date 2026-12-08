# AGENTS.md: Swiftology

<!-- paralax:shared:start -->
## ParalaX shared rules

- **Owner's global rules** (`~/.claude/CLAUDE.md`): never install anything system-wide without explicit
  consent; no new dependency without the owner.
- **Branches and commits:** work on the branch the repo's own part names (a feature branch by default), never
  commit on a protected branch. One commit per unit of work, its docs in the same commit, with the trailers
  the repo requires. Never push a protected branch, never force-push, never merge: the merger or the owner
  merges.
- **Visual checks are the owner's:** never launch the app, take screenshots or drive its UI, unless the
  repo's own part says otherwise.
- **Ponytail mode:** shortest correct diff; a `ponytail:` comment on every deliberate shortcut with a known
  ceiling. No emoji in code. Code, docs and commits in English (the product's UI language is per repo).
- **Kit tools:** `<kit>/tools/...` paths in this repo's docs: `<kit>` is the `paralax kit root:` line of the
  session context.
- **Prerequisites:** ponytail, caveman (local mode only) and graphify are set up. Ask
  `graphify query "<question>"` before grepping; run `graphify update .` after code changes.
- **Files hold current state; git holds history:** no dates, incident stories or "was / used to / since"
  wording in docs, agent files, skills, tracking files or code comments. A rule's reason is one timeless line.
- **Docs:** `AGENTS.md` is the index; one reference file per area, under 500 lines, facts not narrative,
  exact identifiers, each fact stated once at the level that owns it. The dev manual holds only facts the AI
  doc also holds. Tracking files list open items only; a closed item is deleted and its ID never reused.
  Every change updates its doc in the same commit.
- **Bug protocol:** reproduce or locate the root cause first, grep every caller of the code you change, fix
  it once where all callers route through, add the smallest test that fails without the fix, then update the
  docs.
- **Done checklist:** builds for every platform the product ships; the focused tests pass (quote the result
  line, never paraphrase a pass); docs updated; no stray files or debug output; `git status` shows only the
  intended paths.
<!-- paralax:shared:end -->

## Swiftology workflow

- Kit: the `paralax` plugin (kit 2, `.claude/paralax.json`); procedure `<kit>/docs/workflow.md`. Tests through
  `python3 "<kit>/tools/run_tests.py"`; the commands per changed file come from `python3 "<kit>/tools/test_map.py" --changed`.
- Main branch `main` (protected). Commits need the `Co-Authored-By:` trailer and a DCO sign-off (`git commit -s`).
- **Docs.** The AI doc is this file and `docs/ai-reference/`. The public human docs live in the repo: the dev manual in
  `docs/dev/` and the user help in `docs/user/`, both derived from the AI doc and updated in the same commit as it. The
  maintainer's notes (product, roadmap, release plan) live in the maintainer's wiki, outside this repo (its location
  comes from the maintainer's own agent setup); when it cannot be reached, write the change to
  `docs/ai-reference/private/wiki-update.md` and tell the owner. Contributors without it skip the wiki.
- **Public and private repos:** this is the private repo. The public repo gets one commit per release, exported by
  `tools/private/export_public.py` (see `docs/ai-reference/private/release.md`). Whether a file is public is decided by
  where it sits: the export leaves out `.claude/`, `graphify-out/` and every `private/` folder
  (`docs/ai-reference/private/`, `tools/private/`). A public file never links into a private folder.
- **Shared UI** (status bar, modal buttons, theme tokens, `inDock()`) comes from the public package `ParalaXSwiftUI` (module
  `ParalaXSwiftUI`); do not copy it into the app.

## Swiftology hard rules

1. **Never write to the NAS outside the developer sandbox** while developing or probing: `SWIFTOLOGY_TEST_VIEW` and `SWIFTOLOGY_TEST_FOLDER`, default view 4 `/test` (the maintainers' `drives/test`). `tools/sproto.py`'s `guard`, the scenarios' `testGuard`, the CLI's `--allow-any-view` refusal and the Debug job setup warning exist for this. Read-only probes are fine.
2. The Mac is the source of truth: the engine never writes NAS-only content to the Mac, and never deletes on the NAS beyond the deletion threshold without the user's confirmation.
3. Screenshots: only the owner runs `tools/capture-screenshots.sh` (it quits and relaunches the real app).
   Do not launch a second Swiftology while the user's copy runs: two engines would sync the same job. Verify UI by building and reading the view code.
4. UI copy: French source strings with an English translation in `Swiftology/Localizable.xcstrings`; every new UI string gets its English entry. Code, comments, docs and commits are English.
5. No explicit Liquid Glass (`.paralaxGlass`): native chrome only.

## What this project is

**Swiftology** is a macOS menu bar app that backs a Mac folder up one way to a Synology Drive team folder, over Drive's native sync protocol (port 6690), with version history, restore and recovery of deleted items. Recovering a deleted item goes through the DSM WebAPI (port 5001), the only interface that can restore it.

## Read next

| File | Read it when |
|---|---|
| `docs/ai-reference/architecture.md` | changing the engine, the state DB, the planner or executor, or a protocol call (verified protocol facts, §9) |
| `docs/ai-reference/app.md` | changing the app: wiring, data locations, restore and DSM rules, localization, build setup, "Ponytail cuts" (known shortcuts) |
| `docs/ai-reference/ui-spec.md` | changing a window's layout or copy (`ui/*.dc.html` are the design boards it was drawn from) |
| `docs/ai-reference/private/release.md` | making a release or touching the public export (private) |
| `docs/dev/` | after any change to a fact it repeats: it is derived from the files above |

## Repo layout

```
swiftology/
  AGENTS.md, README.md, CONTRIBUTING.md, SECURITY.md, CHANGELOG.md, LICENSE, THIRD-PARTY-NOTICES.md
  .claude/                     settings.json (paralax plugin), paralax.json (commit hook rules)
  .github/ISSUE_TEMPLATE/      issue forms
  Swiftology.xcconfig          bundle prefix and team defaults; includes the gitignored Local.xcconfig
                               (Local.xcconfig.example)
  SwiftologyInfo.plist         URL type, NSServices, merged into the generated Info.plist
  Swiftology/                  the app (SwiftUI, menu bar, windows, restore, DSM client)
  SwiftologyTests/             app tests (Swift Testing, offline: NAS calls are injected closures)
  Swiftology.xcodeproj/        file-system synchronized groups: new files are picked up
  SprotoKit/                   Swift package
    Sources/CMD4/              MD4 in C
    Sources/SprotoKit/         Drive protocol: codec, TLS channel, Drive calls
    Sources/SwiftologyEngine/  backup engine: scanner, watcher, planner, executor, state DB
    Sources/swiftology-engine/ CLI wrapper of the engine
    Sources/sproto-scenarios/  protocol scenarios against the NAS (sandbox only)
    Tests/                     engine and protocol tests (offline fakes)
  tools/                       sproto.py (protocol research script: login, probes, scenarios in the sandbox),
                               capture-screenshots.sh (website shots, demo mode)
  tools/private/               not exported: export_public.py, public_guard.py, release.sh
  docs/ai-reference/           specs (above); private/: release procedure, wiki handoff (not exported)
  docs/dev/                    dev manual: setup, architecture, development (derived from the AI doc)
  docs/user/                   user help
```

## Build and test

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Swiftology.xcodeproj -scheme Swiftology -destination 'platform=macOS' test CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO
cd SprotoKit && DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

Both must pass before a commit. Tests never reach the network or the user's Keychain.

## Conventions

- Default actor isolation is MainActor in the app target: pure helpers are `nonisolated`.
- Deliberate shortcuts carry a `ponytail:` comment naming the limit and the upgrade path; list user-visible ones in `app.md` "Ponytail cuts".
- Protocol facts are recorded only once verified against the NAS (`architecture.md` §9, `app.md`); mark guesses as unverified.
