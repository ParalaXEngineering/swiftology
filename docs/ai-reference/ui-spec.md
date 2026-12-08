# Swiftology — UI

The windows as built. The behaviour and data behind them are in [app.md](app.md); this file owns layout and copy.

- Design boards: copies of the artboard sources are in [`ui/`](ui/) (`Main`, `Restore`, `Backups`, `BackupStates`,
  `BackupDialogs`, `Icons`, `ShieldIcons` `.dc.html`, plus `canvas.json`). They render only inside the design tool;
  where the app differs from a board, the app and this file are right.
- UI language: French source strings, English translation (app.md, Localization).
- Style: native macOS 26 chrome (SF Pro, system materials), colours from `ParalaXTheme`; `.red` only for errors. No
  `.paralaxGlass` (hard rule 5). Dark mode follows the system.
- Every window is a separate `Window` scene, never a sheet on the menu bar panel (app.md, Wiring).

## Scenes

| Scene | Id | View | Opened from |
|---|---|---|---|
| Menu bar panel | `MenuBarExtra`, `.window` style | `MenuView.swift` | the status item |
| Sauvegardes | `backups` | `BackupsView.swift`, `BackupRulesView.swift` | menu "…" **Sauvegardes… ⌘B** |
| Restaurer des fichiers | `restore` | `RestoreView.swift` | menu header button, menu "…" **⌘R**, Services item, `swiftology://restore` |
| Journal | `journal` | `Windows.swift` | menu "…" **⌘L** |
| Problèmes | `issues` | `Windows.swift` | the status card, Sauvegardes |
| Confirmer | `confirm` | `Windows.swift` | the confirmation banner's **Vérifier** |
| Connexion au NAS | `login` | `LoginView.swift` | **Se connecter…** |
| Nouvelle sauvegarde | `setup` | `JobSetupView.swift` | menu "…", Sauvegardes sidebar |
| Réglages | `Settings` | `Windows.swift` | menu "…" **⌘,** (tabs Général, Compte) |

## Menu bar icon

SF Symbol from `menuSymbol` (`Format.swift`), a monochrome template:

| State | Symbol |
|---|---|
| no status | `icloud` |
| scanning, syncing | `arrow.triangle.2.circlepath.icloud`, rotating (half speed) unless Réduire les animations |
| paused | `pause.circle` |
| needs login, confirmation, blocked; idle with issues | `exclamationmark.icloud` |
| offline, root folder missing | `icloud.slash` |
| idle | `checkmark.icloud` |

## Menu bar panel (360 pt wide)

- **Header**: app symbol tile, "Swiftology", one status line ("Non connecté", "Sauvegarde à l’arrêt" or the job's
  status); buttons Ouvrir dans le Finder and Restaurer des fichiers…; "…" menu: Sauvegardes…, Journal…, Restaurer des
  fichiers…, Nouvelle sauvegarde…, À propos de Swiftology, Réglages…, Quitter Swiftology.
- **Confirmation banner** when a plan waits: "N éléments seront supprimés ou remplacés sur le NAS", **Vérifier** /
  **Continuer**.
- **Status card**: the job's state with its action (Démarrer cette sauvegarde, Reprendre, Réessayer, Se connecter…,
  Voir les problèmes); while working, the analysis phase or "N sur M opérations traitées" and sent bytes.
- **Activité récente**: the last journal lines, ↑ sent or deleted (`trash`).
- **Footer**: NAS host, "Drive Server <version>", **Suspendre / Reprendre**.

## Sauvegardes window

- **Sidebar**: **Nouvelle sauvegarde**, "Sauvegardes de ce Mac" with one row per job (name, red problem badge,
  `backupCard.sideStatus` in its tone colour with an SF Symbol per state; the running symbol rotates unless Réduire les
  animations). Bottom `StatusBar`: "Compte NAS et préférences générales : Réglages…" and `host · port 6690`. The
  selection is `AppModel.selectedJobID` (shared with the menu, Journal, Problèmes and Restaurer).
- **Header**: name, status dot and line. Toolbar, top right, icons with help: one lifecycle action (Démarrer /
  Suspendre / Reprendre / Réessayer / Se connecter…), **Modifier** (opens Règles), "…" menu with **Supprimer la
  sauvegarde…**. With unsaved edits, Démarrer saves the draft enabled, so the engine never starts on old rules.
- **Banner** (another job waits for a confirmation): counts of removals and replacements, **Examiner** selects it.
- **Mac → NAS** card: mono, selectable paths; Mac: Copier, Afficher dans le Finder; NAS (`host › remoteRoot`): Copier.
- **Tabs** Aperçu / Règles / Options (segmented). Règles and Options edit a per-job draft (kept when switching jobs); a
  dirty tab shows "•" in its label, the bar "Non enregistré · Annuler / Enregistrer" (⌘S) saves with `updateJob` and
  shows its error. On save the draft is merged three ways: a field changed elsewhere meanwhile (Démarrer, Ignorer in
  Problèmes) keeps its new value unless the user edited it too.
- **Aperçu**: the `BackupCard` (icon, title, description, progress with left/right labels, tiles, facts grid, path,
  actions), refreshed every second; the six-step strip when `stepIndex >= 0`; Activité récente; Pour cette sauvegarde:
  Journal, Problèmes (count), Restaurer….
- **Règles › Exclus du NAS**: `.git/` switch (= not `backupGit`), the presets the last analysis found as locked rows
  (no switch: the engine always applies them), "Autres motifs d’office (N)", custom patterns ("Nouveau" until saved),
  bars proportional to file counts, **Analyser** (cancellable, partial results flagged), suggestions ("N dossiers
  remplis de petits fichiers", Tout exclure, +, Ignorer), a pattern field with the live `patternReading` hint and a
  duplicate check, "+ N fichiers système exclus d’office" (tooltip).
- **Règles › Gardés hors d’iCloud**: a message when the source is not in iCloud; otherwise Auto / Activée / Désactivée,
  rows with size bars and status (Sur le Mac / En attente / Désactivée / Synchronisé), suggestions (Tout garder sur le
  Mac), a pattern field, **Ajouter un dossier…** (inside the source only, stored as an escaped relative `a/b/`), and
  **Appliquer** (the guard's sweep with the saved rules); the **Remettre dans iCloud ?** sheet (app.md, iCloud guard).
- **Options**: Sauvegarde activée, Télécharger les fichiers iCloud manquants, Confirmer au-delà de (±10 stepper and
  field), **Première synchronisation** (locked once started), **Supprimer la sauvegarde…** with its alert.
- **Confirmation sheet** when the selected job has a pending plan: paths, removals / replacements, threshold (or the
  plan's reason), the full list (SUPPRIMÉ / REMPLACÉ, `PlanPathList`: 500 more rows each time its end shows; also in
  the Confirmer window), **Suspendre <job>** (declines the plan and pauses), **Plus tard** (default), **Autoriser N
  opérations** (destructive).

## Restore window

- **Toolbar**: title "Restaurer des fichiers", path as window subtitle, job picker, **Tous / Supprimés** segmented
  filter (a view filter over the current folder: deleted items and the folders leading to some), search (`.searchable`).
- **Sidebar**: "Dossiers sauvegardés" folder tree (accent-tinted folders, file count on the job row, `icloud.slash` on
  folders kept out of iCloud), "NAS" section with **Supprimés** and a count capsule (journaled removals; switches to
  the filter at the job root), host with status dot, retention line.
- **Table**: Finder file icons, alternating rows, columns Nom / Modifié le / Taille / Versions (the count fills in once
  a file was selected), orange "Supprimé" capsule (white on the selected row), empty states, 28 pt bottom `StatusBar`
  (dot and count line or green result, trailing `host · port 6690`).
- **Inspector**: 40 pt tile (radius 11, `ParalaXTheme.tint`) with a 24 pt file icon, name, "taille · N versions",
  orange deleted note (date only), "HISTORIQUE DES VERSIONS" timeline (dot on a line, accent dot and bold date when
  selected, "Actuelle" capsule), full-width **Restaurer cette version** / **Version actuelle** (disabled) / **Récupérer**
  (`ModalButtonStyle` prominent), **Enregistrer une copie…** and, for a text file, **Comparer avec la version
  actuelle** / **précédente** (a sheet with a unified diff). A live folder (or no selection) shows **Revenir au …**
  (date, Aperçu, Appliquer); deleted items offer **Récupérer** only.

## Other windows

- **Connexion au NAS**: NAS, Utilisateur, Mot de passe, then Code de vérification when the NAS asks; on first use (or
  a changed certificate) the SHA-256 fingerprint to accept, with the old one when it changed.
- **Nouvelle sauvegarde**: local folder, NAS view and folder (with Nouveau dossier), the presets as locked rows, other
  patterns, Sauvegarder les dépôts Git, Télécharger les fichiers iCloud…; saved stopped. A Debug build warns about a NAS
  folder outside the developer sandbox.
- **Problèmes**: table Nom, Dossier, Problème, Message, Tentatives; Réessayer, Ignorer, Afficher dans le Finder.
- **Journal**: table Date, Action, Élément, Taille, Résultat; action filter, search; Voir les versions….
- **Confirmer**: the confirmation sheet's content, Annuler / Continuer.
- **Réglages**: Général; Compte (Se déconnecter).

## Components

- From `ParalaXSwiftUI`: `ParalaXTheme` tokens, `StatusBar`, `ModalShell` with `.modalSizing` (DSM login,
  confirmation, iCloud release and compare sheets), `ModalButtonStyle`, `inDock()`.
- Local (`Swiftology/Components.swift`): `StatusDot`, `CapsuleBadge`, `SectionHeader`.
- Not built (app.md, Ponytail cuts): NAS usage bar, Quick Look of a version, point-in-time picker, NAS recycle bin.
