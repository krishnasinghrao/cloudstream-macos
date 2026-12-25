# Working in this repository

Rules for every Claude session that changes this repository.

## Branches

- Start from `Development`. All work lands there through a pull request.
- Push only your own `claude/…` branch. Never push to `Development` or `main`.
- Open the pull request into `Development`, never `main`. `main` changes only
  through a release pull request (`release/<version>`) or a hotfix.
- A pull request merges only when the `ci-ok` check passes. Merged branches
  are deleted automatically.

## Every pull request

- Add a line for any change a user would notice under `## Unreleased` at the
  top of `CHANGELOG.md`, in the style of the entries below it. The release
  notes are built from that section.
- Write `@` names, Swift attributes and code in backticks (`` `@MainActor` ``):
  the release check refuses a bare `@name`, because GitHub turns it into a
  link to that account.
- Keep the project anonymous: commits use `Anonymous Contributor
  <anonymous@cloudstream-macos.invalid>`, an address no GitHub account can
  own, so commits add no one to the contributors list. No commit, pull
  request or changelog line names a person or account.
- Never name an extension, its provider or a video host anywhere in the
  repository, a commit or a pull request; say what the change does instead.
- Commit messages carry no AI attribution: no `AI use` line and no
  `Co-authored-by` trailer.
- Build and test what you changed (`make build`, `make test`) and say in the
  commit message what you ran.

## Releases

Maintainers release with the Prepare release workflow; see "Releasing" in
docs/Maintenance.md. Don't bump `MARKETING_VERSION` or
`CURRENT_PROJECT_VERSION` by hand.
