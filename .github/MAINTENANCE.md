# Dependency maintenance

Every repository uses the same setup. When you change one of the files below, change it in all
repositories the same way.

| Part | Files | What it does |
| --- | --- | --- |
| Renovate | `renovate.json` | Update PRs, collected once a week: on Monday before 6:00 (Europe/Berlin) Renovate opens one PR for all minor, patch, pin and digest updates from 1.0 on, one for 0.x updates and one per major. The first one merges automatically once every check is green, Monday to Thursday between 8:00 and 17:00. Lockfile maintenance comes on the 1st of the month and merges the same way. Security updates come at any time and merge right away. New releases wait 3 days; security updates don't wait. |
| CI gate | the CI workflow in `.github/workflows` | Frozen install, typecheck, lint, tests and build. Its green checks are the condition for every automerge. |
| Audit | `.github/scripts/bun-audit.sh`, a step in the CI workflow, `.github/workflows/audit.yml` | In CI on PRs: fails when the change adds advisories rated high or critical. Daily (`audit.yml`): runs `bun audit fix` and opens a PR from `audit/bun-audit-fix`; fails when advisories remain that it can't fix. |
| AI fix | `.github/workflows/ai-fix.yml` | When CI fails on a `renovate/*` or `audit/*` branch, Claude fixes the code in a read-only job. A separate job checks the patch (no workflow, hook or config files, no binaries), pushes it to the branch, labels the PR `ai-fix` and starts CI again. |
| Release age | `minimumReleaseAge` in `bunfig.toml` | Bun installs no version younger than 3 days. This also covers lockfile maintenance, where Renovate's own wait doesn't apply. |

## One-time setup per repository

- Add the secret `CLAUDE_CODE_OAUTH_TOKEN` (from `claude setup-token`, uses a Claude subscription)
  or `ANTHROPIC_API_KEY`. Without one of them the AI fix only leaves a notice.
- Settings → Actions → General → Workflow permissions: tick "Allow GitHub Actions to create and
  approve pull requests". The audit job needs it to open its PR.

## What you merge yourself

- Major updates and the weekly 0.x PR from Renovate.
- PRs labelled `ai-fix`. Renovate never merges a branch someone else committed to.
- The audit PR from `audit/bun-audit-fix`.

Renovate merges with its own automerge (`platformAutomerge: false`). It merges only when every
check on the PR passed and never when a PR has no checks, so it doesn't depend on branch
protection.

## Actions minutes

GitHub bills every job for at least one full minute, rounded up per job. Short checks therefore
run as steps in an existing CI job, not as jobs of their own (the audit gate takes ten seconds).
Renovate's weekly batch keeps update PRs, and the deploys their merges start, to a few per week.

## Limits

- Automerge is only as safe as the tests. `tsc` catches removed APIs; changed runtime behaviour
  needs a test.
- A security fix younger than 3 days can't be installed under `minimumReleaseAge`. Renovate's
  security PR then fails until the release is old enough. The daily audit job installs fixes
  without the wait (`bun audit fix --minimum-release-age=0`).
- Advisories without a fix can be ignored in `.github/audit-ignore` (one GHSA ID per line,
  `#` starts a comment). CI and the daily job both read it. Remove them once a fix exists.
- GitHub turns off scheduled workflows in public repositories after 60 days without activity.
  Renovate's merges count as activity.
- Dependabot doesn't read `bun.lock`, so its alerts only cover direct dependencies. The audit
  workflow covers transitive ones.
