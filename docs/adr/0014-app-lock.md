# ADR-0014: App lock via system owner authentication

**Status:** Accepted (2026-09-30) · **Decides:** Offline-Features-Plan Phase 7.3

## Context

Users asked for a lock on the app and on individual profiles (kids,
shared Macs). A custom PIN would mean storing and protecting a secret,
rate-limiting guesses, and a recovery path.

## Decision

Use LocalAuthentication's `.deviceOwnerAuthentication` policy — Touch ID
when available, otherwise the Mac account password. The app stores no
secret, only booleans (global lock, per-profile lock) and an idle timeout.

* Locks on launch, after the idle timeout in the background, when the
  display sleeps or the user session switches, and before switching into a
  locked profile. Locking closes the player (saving progress).
* The idle timeout runs on a timer while the app is in the background
  (checked every 30 s, time asleep included), so the library locks and the
  engine drops its secrets without anyone coming back. A playing video holds
  it back: the timeout starts again when playback stops.
* Deleting a locked profile asks for authentication, as opening it does.
* Switching profiles ends the authority of anything still waiting for an
  answer (an import, a deletion, an AI assistant's call), as locking does.
* The lock screen covers the main window **and** Settings (which can export
  backups and delete profiles). The Dock menu, menu bar extra, URL links,
  Spotlight results, Handoff and App Intents all route through
  `AppState.perform`, which ignores routes while locked.
* What the lock screen can't cover goes instead. The toolbar is hidden (it
  sits above the window's content), window and tab titles say "CloudStream",
  and every sheet, question, popover, confirmation and Undo notice closes;
  sheets are windows of their own. What was typed in them is lost, but a note
  being typed on a title page is saved first. The content behind the lock
  screen is disabled and hidden from VoiceOver, so shortcuts don't reach it,
  and errors wait until it opens. A new sheet needs `closesOnLock()`, a
  question held in view state `onLock(_:)`, one held by the window belongs in
  `WindowSession.closePresentations()`. Switching profiles closes the same.
* Enabling a lock first requires a successful authentication, so it can
  never be switched on for a Mac that cannot authenticate.
* The engine keeps finding links for queued downloads while locked, so the
  hidden web pages some extensions need run then too. Nothing of them shows.
* Authentication is behind a test seam; unit tests never prompt.

## Consequences

* No PIN storage, brute-force handling or recovery flow to get wrong; the
  OS owns all of it.
* It is a privacy screen, not encryption: the SwiftData files on disk are
  protected only by the user account and FileVault. The Settings footer
  says so.
* Anyone who knows the Mac password can unlock — intended for a shared
  family Mac, not for hostile users.
