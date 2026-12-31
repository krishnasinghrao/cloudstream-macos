#!/usr/bin/env python3
"""Refuses work that breaks a rule of AGENTS.md a program can check.

    check_contribution.py range --base REF [--head REF] [--branch NAME] [--opened-by LOGIN]
    check_contribution.py pull-request [--repo OWNER/NAME]   (title and body as JSON on stdin)
    check_contribution.py message FILE                       (the commit-msg hook)

`range` judges what a pull request adds: every commit that is in HEAD but in
neither BASE, Development nor main, so old history is never judged. It checks

- who wrote and who committed it: the project's anonymous identity, always;
- the message: no co-author, sign-off or AI line, no bare `@name`, no e-mail
  address;
- the `## Unreleased` section of CHANGELOG.md, with the release's own rule;
- the version numbers, which only a release raises.

Three kinds of commit are made by GitHub and pass as they are: Dependabot's,
on a pull request that Dependabot opened; the release workflows', on their own
release/ and back-merge/ branches; and the merge commits GitHub makes when
someone presses "Update branch" or "Merge".

What no program can check stays a written rule: naming an extension or a video
host, and a missing changelog line.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import release_version

ROOT = Path(__file__).resolve().parents[1]
ANONYMOUS = ("Anonymous Contributor", "anonymous@cloudstream-macos.invalid")
GITHUB = ("GitHub", "noreply@github.com")
DEPENDABOT = ("dependabot[bot]", "49699333+dependabot[bot]@users.noreply.github.com")
ACTIONS = ("github-actions[bot]", "41898282+github-actions[bot]@users.noreply.github.com")
RELEASE_BRANCHES = ("release/", "back-merge/")

# Lines that credit someone or something, whatever tool wrote them.
CREDIT_LINE = re.compile(
    r"^\W*(co-?authored-by|co-?developed-by|signed-off-by|assisted-by|generated-by|created-by|written-by|"
    r"authored-by|made-with|made-by|reviewed-by|suggested-by|reported-by|on-behalf-of|"
    r"ai[ -](use|usage|assistance|assisted|generated|model|tool)|[a-z]+-session(-id)?)\s*:", re.I)
AI_NAMES = (r"claude|codex|chatgpt|gpt-?\d|openai|anthropic|copilot|gemini|antigravity|cursor|windsurf|devin|jules|"
            r"aider|an? (ai|llm)|ai")
AI_CREDIT = re.compile(
    rf"\b(generated|written|authored|created|made|coded|assisted|produced)\b.{{0,20}}\b(with|by|using|via)\b.{{0,12}}\b({AI_NAMES})\b"
    r"|\N{ROBOT FACE}|\bclaude\.(ai|com)/|\bchatgpt\.com/", re.I)
EMAIL = re.compile(r"[\w.+-]+@([\w-]+\.)+[A-Za-z]{2,}")  # not `tool@1.2.3`

FIX_PUBLISHED = """\
How to fix it: run `make setup` once in your clone, so that commits carry the
project's identity and a hook checks each message. Published commits are never
rewritten here, so commit the same work again on a new branch and open a new
pull request from it. A title or description can be edited on GitHub; then
re-run the failed job. The rules are in AGENTS.md."""
FIX_LOCAL = """\
Nothing was published. Correct it and try again; `make setup` sets the identity,
and `git commit --amend --reset-author` corrects the last commit. The rules are
in AGENTS.md."""


class Git:
    def __init__(self, root: Path):
        self.root = root

    def __call__(self, *args) -> str:
        done = subprocess.run(["git", *args], cwd=self.root, capture_output=True, text=True, encoding="utf-8")
        if done.returncode != 0:
            raise RuntimeError(f"git {' '.join(args)}: {done.stderr.strip()}")
        return done.stdout

    def has(self, ref: str) -> bool:
        return subprocess.run(["git", "rev-parse", "--verify", "--quiet", ref + "^{commit}"], cwd=self.root,
                              capture_output=True).returncode == 0

    def file(self, ref: str, path: Path) -> str | None:
        done = subprocess.run(["git", "show", f"{ref}:{path.as_posix()}"], cwd=self.root, capture_output=True)
        return done.stdout.decode("utf-8") if done.returncode == 0 else None


def message_problems(text: str) -> list[str]:
    problems = []
    for line in text.splitlines():
        if CREDIT_LINE.search(line):
            problems.append(f"a line that credits someone or something: '{line.strip()[:80]}'")
        elif AI_CREDIT.search(line):
            problems.append(f"an AI attribution: '{line.strip()[:80]}'")
    plain = release_version.without_code(text)
    problems += [f"a bare {name} (GitHub links it to that account; put it in backticks)"
                 for name in release_version.bare_names(plain)]
    if EMAIL.search(plain):
        problems.append("an e-mail address")
    return problems


def identity_problems(author: tuple, committer: tuple) -> list[str]:
    # The name found is not repeated: this log is public.
    return [f"its {role} is not '{ANONYMOUS[0]} <{ANONYMOUS[1]}>'"
            for role, who in (("author", author), ("committer", committer)) if who != ANONYMOUS]


def made_by_github(author: tuple, committer: tuple, parents: int, branch: str, opened_by: str) -> bool:
    if author == DEPENDABOT and committer in (DEPENDABOT, GITHUB):
        return opened_by == DEPENDABOT[0]
    if author == committer == ACTIONS:
        return branch.startswith(RELEASE_BRANCHES)
    return committer == GITHUB and parents > 1


def new_commits(git: Git, base: str, head: str) -> list[str]:
    known = [base] + [ref for ref in ("origin/Development", "origin/main") if git.has(ref)]
    return git("rev-list", "--reverse", head, *("^" + ref for ref in known)).split()


def commit_problems(git: Git, commit: str, branch: str = "", opened_by: str = "") -> list[str]:
    name, email, by, by_email, parents, message = git(
        "show", "-s", "--format=%an%x00%ae%x00%cn%x00%ce%x00%P%x00%B", commit).split("\0", 5)
    author, committer = (name, email), (by, by_email)
    if made_by_github(author, committer, len(parents.split()), branch, opened_by):
        return []
    return identity_problems(author, committer) + message_problems(message)


def version_numbers(text: str | None) -> tuple | None:
    if text is None:
        return None
    return tuple(match.group(2) if (match := pattern.search(text)) else None
                 for pattern in (release_version.YML_VERSION, release_version.YML_BUILD))


def version_problems(git: Git, base: str, head: str, branch: str) -> list[str]:
    if branch.startswith(RELEASE_BRANCHES):
        return []
    now = version_numbers(git.file(head, release_version.PROJECT_YML))
    known = [git("merge-base", base, head).strip(), base, "origin/main", "origin/Development"]
    if now in [version_numbers(git.file(ref, release_version.PROJECT_YML)) for ref in known]:
        return []
    return ["MARKETING_VERSION or CURRENT_PROJECT_VERSION changed: the prepare-release workflow raises them"]


def changelog_problems(git: Git, head: str, repo: str) -> list[str]:
    text = git.file(head, release_version.CHANGELOG) or ""
    bounds = release_version.section_bounds(text, release_version.UNRELEASED)
    if bounds is None:
        return [f"CHANGELOG.md has no '{release_version.UNRELEASED}' section"]
    try:
        release_version.check_anonymous(text[bounds[0]:bounds[1]], repo)
    except release_version.ReleaseError as error:
        return [str(error).replace("release notes would name", f"'{release_version.UNRELEASED}' in CHANGELOG.md names")]
    return []


def check_range(git: Git, base: str, head: str, branch: str = "", opened_by: str = "", repo: str = "") -> tuple:
    """(commits judged, problems)"""
    commits = new_commits(git, base, head)
    problems = [f"commit {commit[:9]}: {problem}" for commit in commits
                for problem in commit_problems(git, commit, branch, opened_by)]
    return commits, problems + version_problems(git, base, head, branch) + changelog_problems(git, head, repo)


def pull_request_problems(title: str, body: str, opened_by: str) -> list[str]:
    """The description says which AI helped (AI-POLICY.md), so only the title is
    checked for that: it becomes the message of the merge commit."""
    if opened_by == DEPENDABOT[0]:
        return []
    return ([f"the title has {problem}" for problem in message_problems(title)]
            + [f"the description has a bare {name} (put it in backticks)"
               for name in release_version.bare_names(release_version.without_code(body))])


def hook_problems(git: Git, message: str) -> list[str]:
    def who(variable):
        name, email = re.match(r"(.*) <(.*)> \d+ [+-]\d+$", git("var", variable).strip()).groups()
        return name, email
    text = "\n".join(line for line in message.split("\n# ------------------------ >8", 1)[0].splitlines()
                     if not line.startswith("#"))
    return identity_problems(who("GIT_AUTHOR_IDENT"), who("GIT_COMMITTER_IDENT")) + message_problems(text)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=ROOT, help=argparse.SUPPRESS)
    commands = parser.add_subparsers(dest="command", required=True)
    range_parser = commands.add_parser("range")
    range_parser.add_argument("--base", default="origin/Development")
    range_parser.add_argument("--head", default="HEAD")
    range_parser.add_argument("--branch", default="", help="the pull request's branch")
    range_parser.add_argument("--opened-by", default="", help="the account that opened the pull request")
    pull_parser = commands.add_parser("pull-request")
    message_parser = commands.add_parser("message")
    message_parser.add_argument("file", type=Path)
    for command in (range_parser, pull_parser):
        command.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""), help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    git = Git(args.root)
    try:
        if args.command == "range":
            commits, problems = check_range(git, args.base, args.head, args.branch, args.opened_by, args.repo)
            passed = f"{len(commits)} new commit(s), the changelog and the version follow the rules"
        elif args.command == "pull-request":
            pull = json.load(sys.stdin)
            problems = pull_request_problems(pull["title"], pull.get("body") or "", pull["user"]["login"])
            passed = "the title and description follow the rules"
        else:
            problems = hook_problems(git, args.file.read_text(encoding="utf-8"))
            passed = ""
    except RuntimeError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    if problems:
        in_ci = bool(os.environ.get("GITHUB_ACTIONS"))
        prefix = "::error::" if in_ci else "error: "
        for problem in problems:
            print(prefix + problem.replace("\n", " "), file=sys.stderr)
        print("\n" + (FIX_PUBLISHED if in_ci else FIX_LOCAL), file=sys.stderr)
        return 1
    if passed:
        print(passed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
