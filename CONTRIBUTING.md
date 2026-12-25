# Contributing to server-guard

[English](CONTRIBUTING.md) | [日本語](CONTRIBUTING.ja.md)

This project follows a unified development workflow. Please read this before
opening a pull request.

## Development workflow

1. **Open an issue first.** Every change starts with an issue (use the issue
   templates). Describe the purpose, the planned work, and the definition of done.
2. **Create a branch from `main`** named `<type>/<issue-number>-<slug>`
   (e.g. `feat/12-disk-check`, `fix/9-board-dup`, `docs/3-readme`).
3. **Implement and test.** Run `./build.sh` locally and confirm the syntax
   checks and stub tests all pass.
4. **Open a pull request.** Fill in the PR template and link the issue with
   `Closes #<number>`.
5. **Merge with "Rebase and merge"** to keep `main` linear, then delete the branch.

## Commit messages

Commit messages use **Conventional Commits with English subjects**:

```
feat: add swap usage check
fix: stop duplicate recovery notices
docs: record the notice state machine in DESIGN.md
```

Types in use: `feat`, `fix`, `docs`, `test`, `chore`, `refactor`.

## Releases

Releases are cut from `main`: bump the version, tag `vX.Y.Z`, and publish a
GitHub Release (notes only, no binaries attached).

## Notes

- Never commit secrets. Discord webhook URLs go only in each server's
  `webhook.txt` / `public_webhook.txt` (both gitignored, chmod 600).
- Notification wording, for both users and admins, stays plain; user-facing
  notices contain no jargon or error codes.
- Production deployment means placing `guard.sh` into each server's
  `/root/server-guard/` again (see "Installation" in the README).

## Issues and pull requests

- Create one issue per small topic. Split large work into small topics,
  open an issue for each, and link the child issues from the parent issue,
  which keeps only the overall picture.
- As work progresses, add memo comments to the issue at each milestone:
  progress, decisions and their reasons, verification results, and
  remaining work. Before closing an issue, comment the outcome (commits,
  tests/CI, anything unverified) so the issue alone tells the story.
- Use the issue templates (bug report / feature request / task).
  Labels: type `bug` / `enhancement` / `task` / `documentation`,
  priority `priority: high` / `priority: low`,
  state `blocked` / `needs decision`.
- Keep pull requests small and scoped to one issue; link it with
  `Closes #<number>`. Write verification results in the pull request
  and merge only with CI green.
- Commit messages are in English
  [Conventional Commits](https://www.conventionalcommits.org/) format
  and commits are GPG-signed.
- Never write secrets or personal information in issues or pull
  requests; mask them first.
