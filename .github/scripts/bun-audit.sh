#!/usr/bin/env bash
# Bun dependency audit, part of the shared maintenance standard (.github/MAINTENANCE.md).
# Identical in every repository.
#
#   bun-audit.sh gate   With BASE_SHA or BASE_REF: fail only when advisories at or above
#                       AUDIT_LEVEL are new compared with the lockfile of that base.
#                       Without a base: fail on any advisory at or above AUDIT_LEVEL.
#                       Runs as a step in the CI workflow.
#   bun-audit.sh fix    Run `bun audit fix` on FIX_BRANCH (reset to the default branch),
#                       push it, open or update its PR and start CI_WORKFLOWS on it.
#
# Environment:
#   AUDIT_LEVEL     low | moderate | high | critical (default: high)
#   AUDIT_IGNORE    space-separated advisory IDs to ignore, e.g. "GHSA-xxxx-xxxx-xxxx", in
#                   addition to the IDs in .github/audit-ignore (one per line, # comments)
#   BASE_SHA        gate: commit to compare with
#   BASE_REF        gate: branch to compare with when BASE_SHA is empty
#   DEFAULT_BRANCH  fix: base branch of the PR
#   FIX_BRANCH      fix: branch for the fix (default: audit/bun-audit-fix)
#   CI_WORKFLOWS    fix: workflow files to start on FIX_BRANCH. Pushes made with
#                   GITHUB_TOKEN don't trigger workflows, so the job starts them itself.
#   GH_TOKEN        fix: token for gh (contents, pull-requests and actions: write)
set -euo pipefail
export LC_ALL=C

level=${AUDIT_LEVEL:-high}
summary=${GITHUB_STEP_SUMMARY:-/dev/stderr}
# Advisories without a fix yet. The file is the place for them: CI and the daily job both read it.
ignore_ids=${AUDIT_IGNORE:-}
if [[ -f .github/audit-ignore ]]; then
  ignore_ids+=" $(sed 's/#.*//' .github/audit-ignore | tr -s '[:space:]' ' ')"
fi
ignore_args=()
for id in $ignore_ids; do
  ignore_args+=("--ignore=$id")
done

# One sorted line per advisory at or above $level: url, package, severity, title (tab-separated).
advisories() {
  local dir=$1 json rc=0 err
  err=$(mktemp)
  json=$(cd "$dir" && bun audit --json "${ignore_args[@]}" 2>"$err") || rc=$?
  if ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$json"; then
    echo "::error::bun audit did not return a report (exit $rc)" >&2
    cat "$err" >&2
    return 2
  fi
  # `bun audit --json` doesn't apply --ignore to its report, so the IDs are filtered here: the
  # GHSA ID at the end of the advisory URL, or bun's numeric advisory ID.
  jq -r --arg level "$level" --arg ignore "$ignore_ids" '
    def rank: {"low": 1, "moderate": 2, "high": 3, "critical": 4}[.] // 0;
    ($ignore | split(" ") | map(select(. != ""))) as $ignored
    | to_entries[] | .key as $pkg | .value[]
    | select((.severity | rank) >= ($level | rank))
    | select((.url | split("/") | last | IN($ignored[])) or (.id | tostring | IN($ignored[])) | not)
    | [.url, $pkg, .severity, (.title | gsub("[\t\n]"; " "))] | @tsv' <<<"$json" | sort -u
}

# Markdown table from advisories() lines on stdin.
table() {
  printf '| Severity | Package | Advisory |\n| --- | --- | --- |\n'
  while IFS=$'\t' read -r url pkg sev title; do
    [[ -n $url ]] || continue
    # shellcheck disable=SC2016 # backticks are Markdown
    printf '| %s | `%s` | [%s](%s) |\n' "$sev" "$pkg" "${title//|/\\|}" "$url"
  done
}

count() {
  grep -c . <<<"$1" || true
}

gate() {
  local current base base_list new base_dir files
  current=$(advisories .)

  base=${BASE_SHA:-}
  if [[ -z $base && -n ${BASE_REF:-} ]]; then
    # A checkout with full history already has it (and may have no credentials left to fetch).
    if ! base=$(git rev-parse --verify --quiet "refs/remotes/origin/$BASE_REF^{commit}"); then
      git fetch --no-tags --depth=1 origin "$BASE_REF"
      base=$(git rev-parse FETCH_HEAD)
    fi
  fi

  if [[ -z $base ]]; then
    if [[ -z $current ]]; then
      echo "bun audit: no advisories at or above $level." >>"$summary"
      return 0
    fi
    {
      echo "### bun audit: $(count "$current") advisories at or above $level"
      echo
      table <<<"$current"
    } >>"$summary"
    echo "::error::bun audit found advisories at or above $level, see the job summary"
    return 1
  fi

  git cat-file -e "$base^{commit}" 2>/dev/null || git fetch --no-tags --depth=1 origin "$base"
  base_list=""
  mapfile -t files < <(git ls-tree -r --name-only "$base" | grep -E '(^|/)(package\.json|bun\.lock)$' || true)
  if printf '%s\n' "${files[@]}" | grep -qx 'bun.lock'; then
    base_dir=$(mktemp -d)
    git archive "$base" -- "${files[@]}" | tar -x -C "$base_dir"
    base_list=$(advisories "$base_dir")
  fi

  new=$(comm -23 <(printf '%s\n' "$current" | sed '/^$/d') <(printf '%s\n' "$base_list" | sed '/^$/d'))
  if [[ -z $new ]]; then
    {
      echo "bun audit: no new advisories at or above $level."
      if [[ -n $current ]]; then
        echo
        echo "<details><summary>$(count "$current") advisories already on the base branch</summary>"
        echo
        table <<<"$current"
        echo
        echo "</details>"
      fi
    } >>"$summary"
    return 0
  fi
  {
    echo "### bun audit: $(count "$new") new advisories at or above $level"
    echo
    table <<<"$new"
  } >>"$summary"
  echo "::error::This change adds advisories at or above $level, see the job summary"
  return 1
}

fix() {
  : "${DEFAULT_BRANCH:?DEFAULT_BRANCH is required}" "${GH_TOKEN:?GH_TOKEN is required}"
  local branch=${FIX_BRANCH:-audit/bun-audit-fix}
  local before after fixed authors pr body remote=""
  local bot_name="github-actions[bot]"
  local bot_email="41898282+github-actions[bot]@users.noreply.github.com"

  before=$(advisories .)
  if [[ -z $before ]]; then
    echo "bun audit: no advisories at or above $level on $DEFAULT_BRANCH." >>"$summary"
    return 0
  fi

  # Leave the branch alone once someone else (the AI fix or a person) committed to it.
  if git ls-remote --exit-code --heads origin "$branch" >/dev/null; then
    git fetch --no-tags origin "$DEFAULT_BRANCH" "$branch"
    remote="refs/remotes/origin/$branch"
    authors=$(git log --format='%an' "origin/$DEFAULT_BRANCH..$remote" | sort -u)
    if [[ -n $authors && $authors != "$bot_name" ]]; then
      echo "::warning::$branch has commits by other authors ($(tr '\n' ' ' <<<"$authors")); leaving it as it is"
      echo "bun audit: $branch has commits by other authors, not overwritten. Merge or close its PR first." >>"$summary"
      return 0
    fi
  fi

  git switch -C "$branch"
  # Security fixes skip the minimumReleaseAge wait from bunfig.toml on purpose. No lifecycle
  # scripts run (--ignore-scripts): this job holds a write token, so it must not execute
  # dependency code. bun audit fix exits 1 while advisories remain (e.g. ones only a major
  # fixes), so the diff decides below.
  bun audit fix --minimum-release-age=0 --ignore-scripts "${ignore_args[@]}" || true

  if git diff --quiet; then
    {
      echo "### bun audit fix: nothing to fix within the declared version ranges"
      echo
      table <<<"$before"
      echo
      echo "Fixes outside the ranges (\`bun audit fix --latest --dry-run\`):"
      echo
      echo '```'
      bun audit fix --latest --dry-run "${ignore_args[@]}" 2>&1 || true
      echo '```'
    } >>"$summary"
    echo "::error::bun audit found advisories that bun audit fix can't fix within the declared ranges, see the job summary"
    return 1
  fi

  after=$(advisories .)
  fixed=$(comm -23 <(printf '%s\n' "$before") <(printf '%s\n' "$after" | sed '/^$/d'))

  # Only manifests and lockfiles; hooks off, since nothing from the repository should run here.
  git add -u -- ':(glob)**/package.json' ':(glob)**/bun.lock'
  git -c core.hooksPath=/dev/null -c user.name="$bot_name" -c user.email="$bot_email" commit --quiet \
    -m "fix(deps): bun audit fix" \
    -m "Fixes $(count "$fixed") advisories at or above $level."

  if [[ -n $remote ]] &&
    [[ $(git rev-parse "HEAD^{tree}") == $(git rev-parse "$remote^{tree}") ]] &&
    git merge-base --is-ancestor "origin/$DEFAULT_BRANCH" "$remote"; then
    echo "bun audit: $branch is already up to date." >>"$summary"
    return 0
  fi
  git push --force origin "$branch"

  body=$(mktemp)
  {
    echo "\`bun audit fix\` raised vulnerable packages to the lowest version that every declared range still allows."
    echo
    echo "### Fixed ($(count "$fixed"))"
    echo
    table <<<"$fixed"
    if [[ -n $after ]]; then
      echo
      echo "### Still open ($(count "$after")), needs a change outside the declared ranges"
      echo
      table <<<"$after"
    fi
    echo
    echo "Opened by the daily audit workflow. If CI fails, the AI fix workflow tries to repair the branch. Merge this PR yourself after review."
  } >"$body"

  pr=$(gh pr list --head "$branch" --base "$DEFAULT_BRANCH" --state open --json number --jq '.[0].number // empty')
  if [[ -n $pr ]]; then
    gh pr edit "$pr" --body-file "$body"
  else
    gh pr create --head "$branch" --base "$DEFAULT_BRANCH" \
      --title "fix(deps): fix vulnerable dependencies (bun audit fix)" --body-file "$body"
  fi

  for workflow in ${CI_WORKFLOWS:-}; do
    gh workflow run "$workflow" --ref "$branch"
  done
  {
    echo "### bun audit fix: $(count "$fixed") advisories fixed on \`$branch\`"
    echo
    table <<<"$fixed"
  } >>"$summary"
}

case ${1:-} in
  gate) gate ;;
  fix) fix ;;
  *)
    echo "usage: $0 gate|fix" >&2
    exit 64
    ;;
esac
