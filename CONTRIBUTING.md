# Contributing to Swiftology

Thank you for helping. Before you open a pull request:

- Read [docs/dev/setup.md](docs/dev/setup.md) and [docs/dev/development.md](docs/dev/development.md) first: setup,
  build, tests, trying a change on a NAS. [AGENTS.md](AGENTS.md) and [docs/ai-reference/](docs/ai-reference/) hold the
  hard rules, engine design and protocol facts.
- Keep a change small and focused; add or update a test for each behaviour change. Tests stay offline: NAS calls go
  through injected closures or the offline protocol server in `SprotoKit/Tests`.
- Swiftology deletes and overwrites data on a NAS. Never weaken the deletion threshold, the Mac-is-the-source rule or the
  restore checks without a test that shows the new behaviour is safe.
- Try protocol changes against a test folder of your own NAS, never against real data. The developer tools write only
  inside a sandbox folder: set `SWIFTOLOGY_TEST_VIEW` (the view id) and `SWIFTOLOGY_TEST_FOLDER` (an absolute,
  empty folder on that view) before using `tools/sproto.py` (protocol research script), the `sproto-scenarios` or
  the `swiftology-engine` CLI's `run` and `compare`. The defaults (view 4, `/test`) are the maintainers' sandbox.
- UI text: French source strings in code, with the English translation in `Swiftology/Localizable.xcstrings`.
- Never commit credentials, NAS addresses, certificate fingerprints or files you have no right to share.

## Developer Certificate of Origin

Swiftology uses the Developer Certificate of Origin (DCO) 1.1 instead of a contributor licence agreement. By adding a
`Signed-off-by` line to a commit you certify the statement below for that contribution.

Every commit must carry a sign-off with your real name and an email address you can be reached at:

```
Signed-off-by: Jane Doe <jane@example.org>
```

`git commit -s` adds it for you. Commits without a sign-off are not merged.

```
Developer Certificate of Origin
Version 1.1

Copyright (C) 2004, 2006 The Linux Foundation and its contributors.

Everyone is permitted to copy and distribute verbatim copies of this
license document, but changing it is not allowed.


Developer's Certificate of Origin 1.1

By making a contribution to this project, I certify that:

(a) The contribution was created in whole or in part by me and I
    have the right to submit it under the open source license
    indicated in the file; or

(b) The contribution is based upon previous work that, to the best
    of my knowledge, is covered under an appropriate open source
    license and I have the right under that license to submit that
    work with modifications, whether created in whole or in part
    by me, under the same open source license (unless I am
    permitted to submit under a different license), as indicated
    in the file; or

(c) The contribution was provided directly to me by some other
    person who certified (a), (b) or (c) and I have not modified
    it.

(d) I understand and agree that this project and the contribution
    are public and that a record of the contribution (including all
    personal information I submit with it, including my sign-off) is
    maintained indefinitely and may be redistributed consistent with
    this project or the open source license(s) involved.
```

## Licence of contributions

Swiftology is licensed under the [Mozilla Public License 2.0](LICENSE); contributions are accepted under the same licence.

New source files carry the MPL-2.0 notice at the top, in the file's comment syntax:

```
This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
```

Existing files are not mass-edited to add the notice: the [LICENSE](LICENSE) file at the repository root covers them
(MPL-2.0 Exhibit A allows the notice in a location where a recipient would look for it). A file you substantially rewrite
may gain the notice in the same change.

Third-party code needs the maintainer's approval first. Keep its own licence file and a provenance note beside it, and add it
to [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). Never copy or translate GPL or AGPL implementation code.
