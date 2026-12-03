#!/usr/bin/env bash
# release.sh: cut a release from the squash-merge titles.
#
#   cut             the version, an annotated tag on the shipped sha, a GitHub
#                   Release, one Slack post, then CHANGELOG.md and the version
#                   file committed to the default branch (kind hotfix: no commit);
#                   kinds deploy and hotfix then edit the merge post of each PR
#                   they ship to say prod has it
#   render A B      print the CHANGELOG entry the range A..B gives today
#   render-history  print (or --write) the retro section: every first-parent
#                   commit, by month
#   post vX.Y.Z     post (again) the Slack message for an existing Release and
#                   record it in the Release (the one edit a Release gets)
#   backfill-ext    tag a browser extension's history at its manifest bump commits
#   check-title T   exit 0 when T is a valid PR title (it becomes the squash title)
#   check-note      exit 0 when the PR body (stdin) has a valid `## Release note`
#   post-merge      post one message per merge to the merge channel (staging), edit
#                   it as its state changes, and record its ts on the PR
#
# Needs bash 3.2+, git, gh, jq and curl. Nothing about the calling repository is
# stored here: everything is read from it at run time. See README.md.
set -euo pipefail

KNOWN_TYPES=" feat fix chore docs refactor test ci perf infra build style revert "
MARK_HISTORY='<!-- release-tools history-through:'

log() { printf 'release: %s\n' "$*" >&2; }
warn() { printf 'release: warning: %s\n' "$*" >&2; }
die() {
	printf 'release: error: %s\n' "$*" >&2
	exit 1
}

usage() {
	sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
	cat <<'EOF'

Options (any subcommand):
  --kind deploy|store|apply|hotfix
                              what "released" means: on prod / live on the Chrome
                              Web Store / applied / on prod as a patch of the
                              release prod runs (default: deploy)
  --sha SHA                   the shipped commit (default: HEAD; store: the bump
                              commit of --version)
  --version X.Y.Z             an explicit version (1.0.0 by hand; store: the
                              manifest's)
  --version-file PATH         bumped by the release commit: pyproject.toml,
                              package.json, package-lock.json, or a plain file
                              such as VERSION; repeatable; "none" for none
  --name NAME                 the name in the Slack post (default: the repo name)
  --repo OWNER/NAME           default: $GITHUB_REPOSITORY, else the remote URL
  --branch BRANCH             where the release commit goes (default: the
                              remote's default branch)
  --remote NAME               default: origin
  --changelog PATH            default: CHANGELOG.md
  --run-url URL               default: this Actions run
  --run-label TEXT            default: "CD run #N" (deploy) / "run #N"
  --dry-run                   render the entry and the Slack text; write nothing
  --no-gh                     do not read PR labels or bodies (offline render)
  --through REF               render-history: the last commit of the retro
                              section (default: the remote's default branch)
  --heading TEXT              render-history: default "Before v0.1.0"
  --write                     render-history: write it into the changelog file
  --bump-file PATH            backfill-ext / store: default manifest.config.ts
  --retro-note TEXT           backfill-ext: the line each retro Release carries
  --force                     post: post although the Release records a post
  --before SHA                post-merge: the push's previous head; every merge in
                              SHA..--sha is posted (default: --sha alone)
  --migrations PATH           post-merge, cut: a directory whose new files are
                              migrations (alembic/versions); repeatable. The cut
                              needs the post-merge's value to keep the post's
                              `migration <id>` field when it edits the post
  --staging STATE             post-merge: how the staging deploy ended: success
                              (default), failure or held
  --base vX.Y.Z               hotfix: the release the hotfix patches; must be the
                              one the shipped sha sits on (default: found there)
  --reason TEXT               hotfix: why, usually the urgent thread's link (required)
  --by TEXT                   hotfix: who triggered it, as the post reads it
                              (default: the actor)
  --suite TEXT                hotfix: the post's `suite:` line (default: none)

Environment: SLACK_RELEASES_BOT_TOKEN, SLACK_RELEASES_CHANNEL (post-merge reads
SLACK_MERGES_CHANNEL instead; the cut edits each merge post in the channel its
handle names), SLACK_API_URL, RELEASE_PAUSED (post-merge: "true"
says "releases paused" in place of the next release time), RELEASE_CRON (post-merge: the
release's daily cron, "M H * * *", when release.yml at the commit has none),
GH_TOKEN, RELEASE_NOW (an ISO time, for tests), RELEASE_GIT_NAME/EMAIL.
EOF
}

# ---------------------------------------------------------------- options --

KIND=deploy
SHA=""
VERSION=""
VERSION_FILES=""
NAME=""
REPO=""
BRANCH=""
REMOTE=origin
CHANGELOG=CHANGELOG.md
DRY_RUN=0
NO_GH=0
RUN_URL=""
RUN_LABEL=""
THROUGH=""
HEADING=""
WRITE=0
BUMP_FILE=manifest.config.ts
RETRO_NOTE=""
FORCE=0
BEFORE=""
MIGRATIONS=""
STAGING=success
BASE=""
REASON=""
BY=""
SUITE=""
HF_BASE=""
HF_LOADED=""
PROD_TAG=""
PROD_KIND=""
POS1=""
POS2=""
NPOS=0

parse_opts() {
	while [ $# -gt 0 ]; do
		case $1 in
		--dry-run) DRY_RUN=1 ;;
		--no-gh) NO_GH=1 ;;
		--write) WRITE=1 ;;
		--force) FORCE=1 ;;
		-h | --help)
			usage
			exit 0
			;;
		--kind | --sha | --version | --version-file | --name | --repo | --branch | --remote | \
			--changelog | --run-url | --run-label | --through | --heading | --bump-file | --retro-note | \
			--before | --migrations | --staging | --base | --reason | --by | --suite)
			[ $# -ge 2 ] || die "$1 needs a value"
			case $1 in
			--kind) KIND=$2 ;;
			--sha) SHA=$2 ;;
			--version) VERSION=${2#v} ;;
			--version-file) VERSION_FILES="$VERSION_FILES $2" ;;
			--name) NAME=$2 ;;
			--repo) REPO=$2 ;;
			--branch) BRANCH=$2 ;;
			--remote) REMOTE=$2 ;;
			--changelog) CHANGELOG=$2 ;;
			--run-url) RUN_URL=$2 ;;
			--run-label) RUN_LABEL=$2 ;;
			--through) THROUGH=$2 ;;
			--heading) HEADING=$2 ;;
			--bump-file) BUMP_FILE=$2 ;;
			--retro-note) RETRO_NOTE=$2 ;;
			--before) BEFORE=$2 ;;
			--migrations) MIGRATIONS="$MIGRATIONS $2" ;;
			--staging) STAGING=$2 ;;
			--base) BASE=v${2#v} ;;
			--reason) REASON=$2 ;;
			--by) BY=$2 ;;
			--suite) SUITE=$2 ;;
			esac
			shift
			;;
		--*) die "unknown option $1 (see --help)" ;;
		*)
			NPOS=$((NPOS + 1))
			case $NPOS in
			1) POS1=$1 ;;
			2) POS2=$1 ;;
			*) die "too many arguments: $1" ;;
			esac
			;;
		esac
		shift
	done
	case $KIND in deploy | store | apply | hotfix) ;; *) die "--kind must be deploy, store, apply or hotfix" ;; esac
	case $STAGING in success | failure | held) ;; *) die "--staging must be success, failure or held" ;; esac
	if [ -n "$VERSION" ] && ! is_semver "$VERSION"; then die "--version $VERSION is not X.Y.Z"; fi
	return 0
}

# ---------------------------------------------------------------- context --

WORK=""
WORKTREES=""

cleanup() {
	local wt
	for wt in $WORKTREES; do
		git worktree remove --force "$wt" >/dev/null 2>&1 || true
	done
	[ -z "$WORK" ] || rm -rf "$WORK"
}

init_context() {
	git rev-parse --git-dir >/dev/null 2>&1 || die "not inside a git repository"
	command -v jq >/dev/null || die "jq is required"
	if [ -z "$REPO" ]; then REPO=${GITHUB_REPOSITORY:-}; fi
	if [ -z "$REPO" ]; then
		local url
		url=$(git remote get-url "$REMOTE" 2>/dev/null || true)
		REPO=$(printf '%s\n' "$url" | sed -nE 's#^.*github\.com[:/]+([^/]+/[^/]+)$#\1#p' | sed 's/\.git$//')
	fi
	[ -n "$REPO" ] || die "cannot tell the GitHub repository: pass --repo OWNER/NAME"
	[ -n "$NAME" ] || NAME=${REPO##*/}
	SERVER=${GITHUB_SERVER_URL:-https://github.com}
	REPO_URL="$SERVER/$REPO"
	if [ -z "$RUN_URL" ] && [ -n "${GITHUB_RUN_ID:-}" ]; then
		RUN_URL="$SERVER/${GITHUB_REPOSITORY:-$REPO}/actions/runs/$GITHUB_RUN_ID"
	fi
	if [ -z "$RUN_LABEL" ]; then
		case $KIND in deploy | hotfix) RUN_LABEL="CD run" ;; *) RUN_LABEL="run" ;; esac
		[ -z "${GITHUB_RUN_NUMBER:-}" ] || RUN_LABEL="$RUN_LABEL #$GITHUB_RUN_NUMBER"
	fi
	NOW_ISO=${RELEASE_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
	TODAY=${NOW_ISO%%T*}
	ACTOR=${GITHUB_ACTOR:-$(git config user.name 2>/dev/null || echo someone)}
	GIT_NAME=${RELEASE_GIT_NAME:-github-actions[bot]}
	GIT_EMAIL=${RELEASE_GIT_EMAIL:-41898282+github-actions[bot]@users.noreply.github.com}
	WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-tools.XXXXXX")
	trap cleanup EXIT
	case $KIND in
	deploy | hotfix) VERB="is on prod" FACT="Deployed" ;;
	store) VERB="is live on the Chrome Web Store" FACT="Published" ;;
	apply) VERB="is applied" FACT="Applied" ;;
	esac
}

resolve_branch() {
	[ -z "$BRANCH" ] || return 0
	local head
	head=$(git symbolic-ref -q --short "refs/remotes/$REMOTE/HEAD" 2>/dev/null || true)
	if [ -n "$head" ]; then
		BRANCH=${head#"$REMOTE"/}
		return 0
	fi
	head=$(git ls-remote --symref "$REMOTE" HEAD 2>/dev/null | sed -n 's#^ref: refs/heads/\([^[:space:]]*\)[[:space:]]*HEAD$#\1#p')
	if [ -n "$head" ]; then BRANCH=$head; else BRANCH=master; fi
}

fetch_remote() {
	git fetch -q --tags --force "$REMOTE" "+refs/heads/$BRANCH:refs/remotes/$REMOTE/$BRANCH" ||
		die "git fetch $REMOTE $BRANCH failed"
}

write_output() {
	[ -z "${GITHUB_OUTPUT:-}" ] || printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
}

summary() {
	[ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s\n' "$@" >>"$GITHUB_STEP_SUMMARY"
}

# ----------------------------------------------------------------- semver --

is_semver() { printf '%s' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; }

# semver_gt A B: A > B
semver_gt() {
	local a1 a2 a3 b1 b2 b3
	IFS=. read -r a1 a2 a3 <<<"$1"
	IFS=. read -r b1 b2 b3 <<<"$2"
	[ "$a1" -gt "$b1" ] && return 0
	[ "$a1" -lt "$b1" ] && return 1
	[ "$a2" -gt "$b2" ] && return 0
	[ "$a2" -lt "$b2" ] && return 1
	[ "$a3" -gt "$b3" ]
}

bump_version() {
	local m n p
	IFS=. read -r m n p <<<"$1"
	case $2 in
	major) echo "$((m + 1)).0.0" ;;
	minor) echo "$m.$((n + 1)).0" ;;
	*) echo "$m.$n.$((p + 1))" ;;
	esac
}

# ------------------------------------------------------------------- tags --

release_tags() {
	git for-each-ref --sort=-v:refname --format='%(refname:strip=2)' 'refs/tags/v*' |
		grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true
}

tags_at() {
	git for-each-ref --sort=-v:refname --points-at="$1" --format='%(refname:strip=2)' 'refs/tags/v*' |
		grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true
}

tag_exists() { git rev-parse -q --verify "refs/tags/$1" >/dev/null; }
tag_commit() { git rev-parse "$1^{commit}"; }
tag_date() { TZ=UTC git for-each-ref --format='%(creatordate:format-local:%Y-%m-%d)' "refs/tags/$1"; }

# the release tag just below $1 by version, or nothing
prev_tag() {
	local t seen=0
	for t in $(release_tags); do
		if [ "$seen" = 1 ]; then
			echo "$t"
			return 0
		fi
		[ "$t" != "$1" ] || seen=1
	done
	return 0
}

# ---------------------------------------------------------------- hotfixes --
# A hotfix tag is a release tag that is not an ancestor of the branch's head: the
# hotfix is the base release plus cherry-picks (git cherry-pick -x, run in CI),
# and nothing merges it back. Versions still run through every tag; "what the
# branch released" runs through the tags that are on the branch.

# the remote branch's head commit, or nothing (and 1) when it is not known here
head_ref() {
	[ -n "$BRANCH" ] || return 1
	git rev-parse -q --verify "refs/remotes/$REMOTE/$BRANCH^{commit}" 2>/dev/null
}

is_hotfix_tag() {
	local h
	h=$(head_ref) || return 1
	! git merge-base --is-ancestor "$(tag_commit "$1")" "$h"
}

# the newest release tag that is on the branch: what the branch released. The
# newest of all when the branch is not known here.
released_tag() {
	local h t
	if ! h=$(head_ref); then
		release_tags | sed -n 1p
		return 0
	fi
	for t in $(release_tags); do
		if git merge-base --is-ancestor "$(tag_commit "$t")" "$h"; then
			echo "$t"
			return 0
		fi
	done
	return 0
}

# hotfix_base COMMIT: the highest release tag below COMMIT, the release (or the
# hotfix) it patches
hotfix_base() {
	local t c
	for t in $(release_tags); do
		c=$(tag_commit "$t")
		[ "$c" != "$1" ] || continue
		if git merge-base --is-ancestor "$c" "$1"; then
			echo "$t"
			return 0
		fi
	done
	return 0
}

# $WORK/hf.map, once per run: "<picked sha> <hotfix tag>" for every commit a
# hotfix tag cherry-picked, read from the "(cherry picked from commit …)" trailer
# that -x writes
hotfix_load() {
	[ -z "$HF_LOADED" ] || return 0
	HF_LOADED=1
	: >"$WORK/hf.map"
	local t c base picked
	head_ref >/dev/null || return 0
	for t in $(release_tags); do
		is_hotfix_tag "$t" || continue
		c=$(tag_commit "$t")
		base=$(hotfix_base "$c")
		[ -n "$base" ] || continue
		git log --format=%B "$(tag_commit "$base")..$c" >"$WORK/hf.log"
		grep -Eo 'cherry picked from commit [0-9a-f]{40}' "$WORK/hf.log" >"$WORK/hf.picked" || true
		while read -r _ _ _ _ picked <&3; do
			printf '%s %s\n' "$picked" "$t" >>"$WORK/hf.map"
		done 3<"$WORK/hf.picked"
	done
	return 0
}

# the hotfix tag that already carries commit $1, or nothing (after hotfix_load, in
# this shell: a $(...) would load it again for every commit)
hotfix_of() {
	awk -v s="$1" '$1 == s { print $2; exit }' "$WORK/hf.map"
}

history_marker() {
	local content
	content=$(git show "$1:$CHANGELOG" 2>/dev/null) || return 0
	printf '%s\n' "$content" | sed -n "s/^$MARK_HISTORY \\([0-9a-f]\\{7,\\}\\) -->\$/\\1/p" | sed -n 1p
}

# where the range of a release ending at $1 starts: the previous tag, else the
# retro section's last commit, else the root (empty). The retro marker is read
# at the branch head first: an extension's retro section lands long after its
# first bump commits, where no CHANGELOG exists yet. Then at $1 itself.
range_start() {
	local end=$1 prev=$2 marker ref
	if [ -n "$prev" ]; then
		echo "$prev"
		return 0
	fi
	for ref in ${BRANCH:+"refs/remotes/$REMOTE/$BRANCH"} "$end"; do
		marker=$(history_marker "$ref")
		if [ -n "$marker" ] && git merge-base --is-ancestor "$marker" "$end" 2>/dev/null; then
			echo "$marker"
			return 0
		fi
	done
	return 0
}

# first-parent "sha<TAB>subject" lines in start..end, newest first, without the
# release commits
range_lines() {
	local spec=$2
	[ -z "$1" ] || spec="$1..$2"
	git log --first-parent --format='%H%x09%s' "$spec" -- | awk -F '\t' '$2 !~ /^chore\(release\):/'
}

# ----------------------------------------------------------------- titles --

# sets P_VISUAL P_PR P_DISPLAY P_TYPE P_BANG (an unknown type reads as Other)
parse_title() {
	local t=$1
	local re_visual='^\[visual review missing\] (.*)$'
	local re_pr='^(.*) \(#([0-9]+)\)$'
	local re_conv='^([a-z]+)(\([^)]*\))?(!)?: .+$'
	P_VISUAL=0 P_PR="" P_TYPE="" P_BANG=0 P_SCOPE=""
	# P_SCOPE: the conventional-commit scope, without its parentheses
	if [[ $t =~ $re_visual ]]; then
		P_VISUAL=1
		t=${BASH_REMATCH[1]}
	fi
	if [[ $t =~ $re_pr ]]; then
		t=${BASH_REMATCH[1]}
		P_PR=${BASH_REMATCH[2]}
	fi
	P_DISPLAY=$t
	if [[ $t =~ $re_conv ]]; then
		P_TYPE=${BASH_REMATCH[1]}
		P_SCOPE=${BASH_REMATCH[2]}
		P_SCOPE=${P_SCOPE#\(}
		P_SCOPE=${P_SCOPE%\)}
		if [ -n "${BASH_REMATCH[3]}" ]; then P_BANG=1; fi
	fi
	return 0
}

body_is_breaking() {
	local body
	body=$(git log -1 --format=%b "$1")
	grep -Eq '^BREAKING[ -]CHANGE:' <<<"$body"
}

# ------------------------------------------------------------- PR metadata --

GH_FAILS=0

# pr_fetch N: gh pr view into $WORK/pr-N.json, once. Call it in this shell, not
# in $(...): it counts failures.
pr_fetch() {
	local f="$WORK/pr-$1.json"
	if [ ! -f "$f" ]; then
		if [ "$NO_GH" = 1 ]; then
			echo '{}' >"$f"
		elif gh pr view "$1" --repo "$REPO" --json labels,body >"$f" 2>"$WORK/gh.err" </dev/null; then
			GH_FAILS=0
		else
			warn "gh pr view $1: $(sed -n 1p "$WORK/gh.err"); read as no labels and no release note"
			echo '{}' >"$f"
			GH_FAILS=$((GH_FAILS + 1))
			if [ "$GH_FAILS" -ge 3 ]; then
				warn "three gh failures in a row: not reading PR metadata for the rest of this run"
				NO_GH=1
			fi
		fi
	fi
	return 0
}

pr_has_label() {
	jq -e --arg l "$2" '(.labels // []) | map(.name) | index($l) != null' "$WORK/pr-$1.json" >/dev/null
}

# note_section_of FILE: the "## Release note" section of a PR body (a file, with no
# carriage returns), without HTML comments. The awk stops at the next heading, so it
# reads a file: on a pipe, whatever was still writing would take SIGPIPE, and
# pipefail would fail the release.
note_section_of() {
	awk '
		/^##[ \t]+[Rr]elease [Nn]otes?[ \t]*$/ { ins = 1; next }
		ins && /^#{1,2}[ \t]/ { exit }
		ins {
			line = $0; out = ""
			while (length(line) > 0) {
				if (inc) {
					p = index(line, "-->"); if (p == 0) { line = ""; break }
					line = substr(line, p + 3); inc = 0
				} else {
					p = index(line, "<!--")
					if (p == 0) { out = out line; line = "" }
					else { out = out substr(line, 1, p - 1); line = substr(line, p + 4); inc = 1 }
				}
			}
			n++; l[n] = out
		}
		END {
			first = 0; last = 0
			for (i = 1; i <= n; i++) if (l[i] ~ /[^ \t]/) { if (!first) first = i; last = i }
			if (first) for (i = first; i <= last; i++) print l[i]
		}' "$1"
}

# the "## Release note" section of PR $1, from the body gh gave
pr_release_note() {
	jq -r '.body // ""' "$WORK/pr-$1.json" | tr -d '\r' >"$WORK/pr-$1.body"
	note_section_of "$WORK/pr-$1.body"
}

# ---------------------------------------------------------------- collect --

# classify start..end into $WORK/c.{breaking,feat,fix,other} ("pr<TAB>visual<TAB>hotfix<TAB>title", pr and
# hotfix "-" when none; hotfix is the tag that already put the change on prod)
# and $WORK/notes; sets N_TOTAL N_BREAKING N_FEAT N_FIX N_OTHER VISUAL_PRS
collect() {
	local start=$1 end=$2 sha title cat note hf
	: >"$WORK/c.breaking"
	: >"$WORK/c.feat"
	: >"$WORK/c.fix"
	: >"$WORK/c.other"
	: >"$WORK/notes"
	VISUAL_PRS=""
	N_TOTAL=0 N_BREAKING=0 N_FEAT=0 N_FIX=0 N_OTHER=0
	range_lines "$start" "$end" >"$WORK/range"
	hotfix_load
	while IFS="$(printf '\t')" read -r sha title <&3; do
		[ -n "$sha" ] || continue
		parse_title "$title"
		cat=other
		if [ "$P_BANG" = 1 ] || body_is_breaking "$sha"; then
			cat=breaking N_BREAKING=$((N_BREAKING + 1))
		elif [ "$P_TYPE" = feat ]; then
			cat=feat N_FEAT=$((N_FEAT + 1))
		elif [ "$P_TYPE" = fix ]; then
			cat=fix N_FIX=$((N_FIX + 1))
		else
			N_OTHER=$((N_OTHER + 1))
		fi
		N_TOTAL=$((N_TOTAL + 1))
		hf=$(hotfix_of "$sha")
		# "-" for no PR: a leading empty field would vanish into IFS whitespace
		printf '%s\t%s\t%s\t%s\n' "${P_PR:--}" "$P_VISUAL" "${hf:--}" "$P_DISPLAY" >>"$WORK/c.$cat"
		if [ -n "$P_PR" ]; then
			pr_fetch "$P_PR"
			if pr_has_label "$P_PR" release:visual; then VISUAL_PRS="$VISUAL_PRS #$P_PR"; fi
			note=$(pr_release_note "$P_PR")
			if [ -n "$note" ]; then
				printf '%s ([#%s](%s/pull/%s))\n\n' "$note" "$P_PR" "$REPO_URL" "$P_PR" >>"$WORK/notes"
			fi
		fi
	done 3<"$WORK/range"
	return 0
}

# ------------------------------------------------------------- rendering --

# in_prod_note hotfix-tag: the marking of a change a hotfix already put on prod
in_prod_note() {
	case ${1:--} in - | "") ;; *) printf ' (already in prod as %s)' "$1" ;; esac
}

md_line() { # pr ("-" or empty: none) visual title [hotfix tag ("-": none)]
	local s="- $3"
	[ -z "$1" ] || [ "$1" = - ] || s="$s ([#$1]($REPO_URL/pull/$1))"
	[ "$2" != 1 ] || s="$s ⚠ visual review missing"
	printf '%s%s\n' "$s" "$(in_prod_note "${4:--}")"
}

md_section() { # heading file
	[ -s "$2" ] || return 0
	printf '### %s\n' "$1"
	local pr vis hf title
	while IFS="$(printf '\t')" read -r pr vis hf title; do md_line "$pr" "$vis" "$title" "$hf"; done <"$2"
	printf '\n'
}

render_sections() {
	md_section Breaking "$WORK/c.breaking"
	md_section Features "$WORK/c.feat"
	md_section Fixes "$WORK/c.fix"
	md_section Other "$WORK/c.other"
	if [ -s "$WORK/notes" ]; then
		printf '### Release notes\n'
		cat "$WORK/notes"
	fi
}

# facts_line verb sha run_url run_label slack_permalink [retro]
facts_line() {
	local s
	s="$1 \`$(git rev-parse --short=7 "$2")\`"
	[ -z "$3" ] || s="$s · [$4]($3)"
	[ -z "$5" ] || s="$s · [Slack thread]($5)"
	[ -z "${6:-}" ] || s="$s · retro"
	printf '%s\n' "$s"
}

# render_entry label date facts  (after collect)
render_entry() {
	printf '## [%s] — %s\n' "$1" "$2"
	[ -z "$3" ] || printf '%s\n' "$3"
	printf '\n'
	render_sections
}

# a marker value from a Release body file: marker_value file key
marker_value() {
	sed -n "s/^<!-- release-tools $2: \\(.*\\) -->\$/\\1/p" "$1" | sed -n 1p
}

# the Release body of a tag into $2; 1 when there is none
release_body() {
	[ "$NO_GH" = 0 ] || return 1
	gh release view "$1" --repo "$REPO" --json body >"$WORK/rel.json" 2>/dev/null </dev/null || return 1
	jq -r '.body // ""' "$WORK/rel.json" | tr -d '\r' >"$2"
}

# the CHANGELOG entry of an existing tag, facts from its Release when there is one
render_tag_entry() {
	local tag=$1 end start body="$WORK/body.$1" run_url="" run_label="" permalink="" retro=""
	end=$(tag_commit "$tag")
	start=$(range_start "$end" "$(prev_tag "$tag")")
	collect "$start" "$end"
	if release_body "$tag" "$body"; then
		run_url=$(marker_value "$body" run_url)
		run_label=$(marker_value "$body" run_label)
		permalink=$(marker_value "$body" slack_permalink)
		! grep -q '^<!-- release-tools retro -->' "$body" || retro=1
	fi
	local verb=$FACT
	if is_hotfix_tag "$tag"; then verb="Hotfix on $(hotfix_base "$end"), deployed"; fi
	render_entry "${tag#v}" "$(tag_date "$tag")" "$(facts_line "$verb" "$end" "$run_url" "${run_label:-run}" "$permalink" "$retro")"
}

# ----------------------------------------------------- the release note --

# the area a conventional-commit scope reads as in a merge post: the scopes the map
# knows, else nothing (area_of then shows the scope as it is, and `pr-title` warns)
area_map() {
	case $1 in
	contacts | contact-modal) printf 'Contacts' ;;
	crm-shell) printf 'CRM look' ;;
	bot) printf 'Bot' ;;
	broadcast) printf 'Broadcasts' ;;
	listing-send) printf 'Listings' ;;
	calls) printf 'Calls' ;;
	agreements) printf 'Agreements' ;;
	release | ci) printf 'Release & CI' ;;
	esac
}

# area_of SCOPE: the mapped area, else the scope with its first letter capitalised
area_of() {
	local a
	[ -n "$1" ] || return 0
	a=$(area_map "$1")
	if [ -n "$a" ]; then
		printf '%s' "$a"
	else
		printf '%s%s' "$(printf '%s' "${1:0:1}" | tr '[:lower:]' '[:upper:]')" "${1:1}"
	fi
}

trim() {
	local v=$1
	v=${v#"${v%%[![:space:]]*}"}
	v=${v%"${v##*[![:space:]]}"}
	printf '%s' "$v"
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# characters, not bytes: UTF-8 continuation bytes are not characters
char_len() { printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | LC_ALL=C wc -c | tr -d ' '; }

# Hebrew and Arabic letters: the UTF-8 lead bytes D6-DB cover U+0580-06FF
has_rtl_letters() {
	[ "$(printf '%s' "$1" | LC_ALL=C tr -cd '\326-\333' | LC_ALL=C wc -c | tr -d ' ')" -gt 0 ]
}

NOTE_AUDIENCE="" NOTE_TEXT="" NOTE_ASKED="" NOTE_ERR=""

# note_parse FILE TITLE: FILE is the "## Release note" section. Sets NOTE_AUDIENCE
# (users, internal or tests), NOTE_TEXT and NOTE_ASKED and returns 0, or sets NOTE_ERR
# to the first rule broken and returns 1.
note_parse() {
	local l n=0 first="" second="" text len core subject name cmp
	local re_first='^(users|internal|tests):[[:space:]]+(.+)$'
	local re_asked='^asked-by:[[:space:]]*(.*)$'
	local re_tid='(^|[^A-Za-z0-9])T-[0-9]+'
	local re_file='[A-Za-z0-9_/-]+\.(py|ts|tsx|js|jsx|yml|yaml|sh|json|md|sql|toml)([^A-Za-z0-9]|$)'
	local re_pr='^(.*) \(#[0-9]+\)$'
	NOTE_AUDIENCE="" NOTE_TEXT="" NOTE_ASKED="" NOTE_ERR=""
	while IFS= read -r l || [ -n "$l" ]; do
		l=$(trim "$l")
		[ -n "$l" ] || continue
		n=$((n + 1))
		case $n in 1) first=$l ;; 2) second=$l ;; esac
	done <"$1"
	if [ "$n" = 0 ]; then
		NOTE_ERR='the PR body has no "## Release note" line: add the heading and one line, "users:", "internal:" or "tests:" and a plain sentence'
		return 1
	fi
	if [ "$n" -gt 2 ]; then
		NOTE_ERR="the section holds $n lines: it holds one line, and optionally an \"asked-by:\" line"
		return 1
	fi
	if ! [[ $first =~ $re_first ]]; then
		NOTE_ERR='the line must start with "users: ", "internal: " or "tests: "'
		return 1
	fi
	NOTE_AUDIENCE=${BASH_REMATCH[1]}
	text=${BASH_REMATCH[2]}
	len=$(char_len "$text")
	if [ "$len" -lt 20 ] || [ "$len" -gt 200 ]; then
		NOTE_ERR="the sentence after the prefix is $len characters: it is 20 to 200"
		return 1
	fi
	if has_rtl_letters "$text"; then
		NOTE_ERR="the sentence has Hebrew or Arabic letters: the channels are English"
		return 1
	fi
	if [[ $text =~ $re_tid ]]; then
		NOTE_ERR="the sentence has a T- id: the post adds the task itself"
		return 1
	fi
	if [[ $text =~ $re_file ]]; then
		NOTE_ERR="the sentence names a file: say what a person can now do, or what is fixed"
		return 1
	fi
	if [ -n "$2" ]; then
		core=${2#\[visual review missing\] }
		if [[ $core =~ $re_pr ]]; then core=${BASH_REMATCH[1]}; fi
		subject=${core#*: }
		cmp=$(lower "${text%.}")
		if [ "$cmp" = "$(lower "$core")" ] || [ "$cmp" = "$(lower "$subject")" ]; then
			NOTE_ERR="the sentence repeats the PR title: write it for a reader who has not seen the title"
			return 1
		fi
	fi
	if [ -n "$second" ]; then
		if ! [[ $second =~ $re_asked ]]; then
			NOTE_ERR='the second line must read "asked-by: <name>"'
			return 1
		fi
		name=$(trim "${BASH_REMATCH[1]}")
		if [ -z "$name" ]; then
			NOTE_ERR='"asked-by:" has no name'
			return 1
		fi
		if [ "$(char_len "$name")" -gt 40 ]; then
			NOTE_ERR="asked-by is up to 40 characters, this one is $(char_len "$name")"
			return 1
		fi
		NOTE_ASKED=$name
	fi
	NOTE_TEXT=$text
	return 0
}

# ---------------------------------------------------------------- dates --

# epoch_of 2026-11-20T12:00:00Z (GNU date, else BSD date)
epoch_of() {
	date -u -d "$1" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null
}

fmt_epoch() { # epoch format
	LC_ALL=C date -u -d "@$1" +"$2" 2>/dev/null || LC_ALL=C date -u -r "$1" +"$2"
}

# next_release_text SHA: the prod field of a merge post. The next scheduled release is
# read from RELEASE_CRON when set (a repository whose release is chained from another's
# schedule says that schedule), else from the cron in .github/workflows/release.yml at SHA
# (a daily "M H * * *"); with neither it says "next release" without a time.
next_release_text() {
	local cron m="" h="" dom="" mon="" dow="" now today0 cand
	if [ "${RELEASE_PAUSED:-}" = true ]; then
		printf 'prod ⏸ releases paused'
		return 0
	fi
	cron=${RELEASE_CRON:-}
	if [ -z "$cron" ]; then
		cron=$(git show "$1:.github/workflows/release.yml" 2>/dev/null |
			sed -nE "s/^[[:space:]-]*cron:[[:space:]]*['\"]?([^'\"#]*).*/\1/p" | sed -n 1p || true)
	fi
	read -r m h dom mon dow _ <<<"$cron" || true
	if [[ $m =~ ^[0-9]+$ && $h =~ ^[0-9]+$ && "$dom$mon$dow" == '***' ]] && [ "$m" -lt 60 ] && [ "$h" -lt 24 ]; then
		now=$(epoch_of "$NOW_ISO") || now=""
		today0=$(epoch_of "${TODAY}T00:00:00Z") || today0=""
		if [ -n "$now" ] && [ -n "$today0" ]; then
			cand=$((today0 + 10#$h * 3600 + 10#$m * 60))
			[ "$cand" -gt "$now" ] || cand=$((cand + 86400))
			printf 'prod ⏳ next release %sZ' "$(fmt_epoch "$cand" '%a %d %b %H:%M')"
			return 0
		fi
	fi
	printf 'prod ⏳ next release'
}

# prod_text: the prod field of a merge post the cut marked, from PROD_TAG and PROD_KIND.
# A release says when it was cut; a hotfix says only which patch.
prod_text() {
	if [ "$PROD_KIND" = hotfix ]; then
		printf 'prod 🩹 %s' "$PROD_TAG"
	else
		printf 'prod ✅ %s, %sZ' "$PROD_TAG" "$(fmt_epoch "$(epoch_of "$NOW_ISO")" '%a %d %b %H:%M')"
	fi
}

# ------------------------------------------------------------------ slack --

mrkdwn_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

slack_bullet() { # pr ("-": none) visual title [hotfix tag ("-": none)]
	local pr=${1#-} t=$3 s re_tail='^(.*) \(([^()]+)\)$'
	if [ -n "$pr" ] && [[ $t =~ $re_tail ]]; then
		s="$(mrkdwn_escape "${BASH_REMATCH[1]}") ($(mrkdwn_escape "${BASH_REMATCH[2]}"), #$pr)"
	elif [ -n "$pr" ]; then
		s="$(mrkdwn_escape "$t") (#$pr)"
	else
		s=$(mrkdwn_escape "$t")
	fi
	[ "$2" != 1 ] || s="$s ⚠ visual review missing"
	printf '• %s%s\n' "$s" "$(in_prod_note "${4:--}")"
}

plural() { # n singular plural
	if [ "$1" = 1 ]; then printf '1 %s' "$2"; else printf '%s %s' "$1" "$3"; fi
}

counts_phrase() {
	local parts=""
	[ "$N_BREAKING" = 0 ] || parts="$parts, $(plural "$N_BREAKING" "breaking change" "breaking changes")"
	[ "$N_FEAT" = 0 ] || parts="$parts, $(plural "$N_FEAT" feature features)"
	[ "$N_FIX" = 0 ] || parts="$parts, $(plural "$N_FIX" fix fixes)"
	[ "$N_OTHER" = 0 ] || parts="$parts, $(plural "$N_OTHER" "other change" "other changes")"
	parts=${parts#, }
	printf '%s' "${parts:-no changes}"
}

# slack_release_text tag sha  (after collect)
slack_release_text() {
	local tag=$1 links shown=0 pr vis hf title cat
	if [ "$KIND" = hotfix ]; then
		slack_hotfix_text "$tag" "$2"
		return 0
	fi
	links="<$REPO_URL/releases/tag/$tag|Release>"
	[ -z "$RUN_URL" ] || links="$links · <$RUN_URL|$RUN_LABEL>"
	links="$links · \`$(git rev-parse --short=7 "$2")\`"
	printf '🚀 *%s %s* %s — %s  (%s)\n' "$(mrkdwn_escape "$NAME")" "$tag" "$VERB" "$(counts_phrase)" "$links"
	for cat in breaking feat fix other; do
		while IFS="$(printf '\t')" read -r pr vis hf title; do
			shown=$((shown + 1))
			[ "$shown" -le 8 ] || continue
			slack_bullet "$pr" "$vis" "$title" "$hf"
		done <"$WORK/c.$cat"
	done
	[ "$shown" -le 8 ] || printf '+ %s more in the Release\n' "$((shown - 8))"
	if [ -n "$VISUAL_PRS" ]; then
		printf '📸 screenshots follow in this thread (release:visual on %s)\n' "$(echo "$VISUAL_PRS" | sed 's/^ //; s/ /, /g')"
	fi
}

slack_redeploy_text() { # label sha detail
	local s
	s="♻️ *$(mrkdwn_escape "$NAME") $1* re-deployed to prod ($3) by $(mrkdwn_escape "$ACTOR")"
	[ -z "$RUN_URL" ] || s="$s  (<$RUN_URL|$RUN_LABEL>)"
	printf '%s\n' "$s"
}

# hotfix_note pr: sets HF_PLAIN HF_ASKED from the PR's release note: its first line
# without the audience prefix (users:, internal:, tests:), and an `asked-by:` line
hotfix_note() {
	local note
	HF_PLAIN="" HF_ASKED=""
	[ -n "$1" ] || return 0
	pr_fetch "$1"
	note=$(pr_release_note "$1")
	HF_ASKED=$(printf '%s\n' "$note" | sed -nE 's/^[[:space:]]*asked-by:[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p' | sed -n 1p)
	HF_PLAIN=$(printf '%s\n' "$note" | grep -Ev '^[[:space:]]*asked-by:' | sed -n 1p |
		sed -E 's/^[[:space:]]*(users|internal|tests):[[:space:]]*//; s/[[:space:]]+$//')
	return 0
}

# slack_hotfix_text tag sha  (after collect): the post that tells a hotfix is on prod
slack_hotfix_text() {
	local tag=$1 sha=$2 links total=0 s refs task commit subject
	[ -n "$HF_BASE" ] || HF_BASE=$(hotfix_base "$(git rev-parse "$sha")")
	links="<$REPO_URL/releases/tag/$tag|Release>"
	[ -z "$RUN_URL" ] || links="$links · <$RUN_URL|$RUN_LABEL>"
	links="$links · \`$(git rev-parse --short=7 "$sha")\`"
	printf '🩹 *%s %s* — hotfix on %s (%s)\n' "$(mrkdwn_escape "$NAME")" "$tag" "${HF_BASE:-?}" "$links"
	while IFS="$(printf '\t')" read -r commit subject <&4; do
		[ -n "$commit" ] || continue
		total=$((total + 1))
		[ "$total" -le 8 ] || continue
		parse_title "$subject"
		hotfix_note "$P_PR"
		if [ -z "$HF_PLAIN" ]; then
			slack_bullet "${P_PR:--}" "$P_VISUAL" "$P_DISPLAY" | tr -d '\n'
		else
			task=$(printf '%s\n' "$P_DISPLAY" | grep -Eo 'T-[0-9]+' | sed -n 1p || true)
			[ -n "$task" ] || task=$(git log -1 --format=%b "$commit" | grep -Eo 'T-[0-9]+' | sed -n 1p || true)
			refs=""
			[ -z "$P_PR" ] || refs="#$P_PR"
			[ -z "$task" ] || refs="${refs:+$refs, }$task"
			printf '• %s%s' "$(mrkdwn_escape "$HF_PLAIN")" "${refs:+ ($refs)}"
		fi
		[ -z "$HF_ASKED" ] || printf ' · asked by %s' "$(mrkdwn_escape "$HF_ASKED")"
		printf '\n'
	done 4<"$WORK/range"
	[ "$total" -le 8 ] || printf '+ %s more in the Release\n' "$((total - 8))"
	s=$(printf '%s' "$REASON" | tr '\n' ' ')
	printf 'reason: %s · by %s\n' "$(mrkdwn_escape "$s")" "$(mrkdwn_escape "${BY:-$ACTOR}")"
	[ -z "$SUITE" ] || printf 'suite: %s\n' "$(mrkdwn_escape "$SUITE")"
	return 0
}

# merge_render SHA PR VISUAL MIGS FORM: sets MERGE_TEXT, the message of one merge, after
# parse_title on its subject and note_parse on its note (NOTE_ERR says there is none).
# FORM top is two lines; reply (a line in the daily thread) and compact (the same line at
# the top, prefixed 🧰) hold an internal or test merge, and fall back to top without a note.
merge_render() {
	local sha=$1 pr=$2 visual=$3 migs=$4 form=$5
	local icon sicon sword repo task="" area aud first second link stg rest m
	case $STAGING in
	success) icon=🟢 sicon=✅ sword=deployed ;;
	failure) icon=🟥 sicon=🟥 sword="not updated" ;;
	held) icon=🟨 sicon=🟨 sword=held ;;
	esac
	[ -z "$PROD_TAG" ] || icon=✅
	repo=${REPO##*/}
	repo=${repo#dxb-}
	task=$(printf '%s\n' "$P_DISPLAY" | grep -Eo 'T-[0-9]+' | sed -n 1p || true)
	[ -n "$task" ] || task=$(git log -1 --format=%b "$sha" | grep -Eo 'T-[0-9]+' | sed -n 1p || true)
	if [ -n "$pr" ]; then link="<$REPO_URL/pull/$pr|#$pr>"; else link="\`$(git rev-parse --short=7 "$sha")\`"; fi
	if [ "$form" != top ] && [ -z "$NOTE_ERR" ]; then
		first="$NOTE_AUDIENCE · $repo $link"
		[ -z "$task" ] || first="$first · $task"
		first="$first — $(mrkdwn_escape "$NOTE_TEXT")"
		[ -z "$NOTE_ASKED" ] || first="$first (asked by $(mrkdwn_escape "$NOTE_ASKED"))"
		stg="staging $sicon"
		[ "$STAGING" = success ] || stg="$stg $sword"
		if [ -n "$RUN_URL" ]; then stg="<$RUN_URL|$stg>"; fi
		first="$first · $stg"
		[ -z "$PROD_TAG" ] || first="$first · $(prod_text)"
		[ "$P_VISUAL" != 1 ] || first="$first ⚠ visual review missing"
		if [ "$form" = compact ]; then first="🧰 $first"; fi
		MERGE_TEXT=$first
		return 0
	fi
	area=$(area_of "$P_SCOPE")
	first=$icon
	[ -z "$area" ] || first="$first *$(mrkdwn_escape "$area")*"
	if [ -z "$NOTE_ERR" ]; then
		case $NOTE_AUDIENCE in users) aud="for users" ;; *) aud=$NOTE_AUDIENCE ;; esac
		first="$first · $aud — $(mrkdwn_escape "$NOTE_TEXT")"
	else
		first="$first — $(mrkdwn_escape "$P_DISPLAY" | tr '|' '¦') (no release note)"
	fi
	[ "$P_VISUAL" != 1 ] || first="$first ⚠ visual review missing"
	second="$repo $link"
	[ -z "$task" ] || second="$second · $task"
	[ -z "$NOTE_ASKED" ] || second="$second · asked by $(mrkdwn_escape "$NOTE_ASKED")"
	if [ -n "$RUN_URL" ]; then stg="<$RUN_URL|$sword>"; else stg=$sword; fi
	if [ -n "$PROD_TAG" ]; then rest=$(prod_text); else rest=$(next_release_text "$sha"); fi
	second="$second · staging $sicon $stg · $rest"
	if [ -n "$migs" ]; then
		rest=$migs
		m=""
		while [ -n "$rest" ]; do
			m="$m, \`${rest%%,*}\`"
			case $rest in *,*) rest=${rest#*,} ;; *) rest="" ;; esac
		done
		case $migs in *,*) second="$second · migrations ${m#, }" ;; *) second="$second · migration ${m#, }" ;; esac
	fi
	[ "$visual" != 1 ] || second="$second · 🖼 screenshots in thread"
	MERGE_TEXT=$(printf '%s\n%s' "$first" "$second")
}

# slack_channel_id: SLACK_POST_CHANNEL, when set (even empty), replaces the releases
# channel: post-merge must never fall back to it, which is another channel once
# #releases is renamed.
slack_channel_id() { printf '%s' "${SLACK_POST_CHANNEL-${SLACK_RELEASES_CHANNEL:-}}"; }

# slack_ready: resets SLACK_*; status 1 and SLACK_ERROR when there is nothing to post with
slack_ready() {
	SLACK_TS="" SLACK_PERMALINK="" SLACK_ERROR="" SLACK_CHANNEL=""
	if [ -z "${SLACK_RELEASES_BOT_TOKEN:-}" ]; then
		SLACK_ERROR="no token"
		return 1
	fi
	if [ -z "$(slack_channel_id)" ]; then
		SLACK_ERROR="no channel"
		return 1
	fi
	return 0
}

# slack_check: SLACK_RESP says ok, else SLACK_ERROR is Slack's error
slack_check() {
	if [ "$(jq -r '.ok // false' <<<"$SLACK_RESP" 2>/dev/null)" != true ]; then
		SLACK_ERROR=$(jq -r '.error // "unreadable response"' <<<"$SLACK_RESP" 2>/dev/null || echo "unreadable response")
		return 1
	fi
	return 0
}

# slack_call METHOD FILE: POST the JSON file; the answer is in SLACK_RESP
slack_call() {
	local api=${SLACK_API_URL:-https://slack.com/api}
	if ! SLACK_RESP=$(slack_curl --data-binary "@$2" -H 'Content-Type: application/json; charset=utf-8' "$api/$1"); then
		SLACK_ERROR="request failed"
		return 1
	fi
	slack_check
}

# slack_link CHANNEL TS: sets SLACK_PERMALINK
slack_link() {
	local api=${SLACK_API_URL:-https://slack.com/api} resp
	resp=$(slack_curl -G --data-urlencode "channel=$1" --data-urlencode "message_ts=$2" \
		"$api/chat.getPermalink" || true)
	SLACK_PERMALINK=$(jq -r '.permalink // ""' <<<"$resp" 2>/dev/null || true)
	[ -n "$SLACK_PERMALINK" ] || SLACK_PERMALINK="https://slack.com/archives/$1/p$(printf '%s' "$2" | tr -d .)"
}

# slack_post TEXT [THREAD_TS]: sets SLACK_TS SLACK_CHANNEL SLACK_PERMALINK SLACK_ERROR. The
# token goes to curl on stdin, never on its command line and never to the log.
slack_post() {
	local channel
	slack_ready || return 1
	channel=$(slack_channel_id)
	jq -n --arg c "$channel" --arg t "$1" --arg th "${2:-}" \
		'{channel: $c, text: $t, mrkdwn: true, unfurl_links: false, unfurl_media: false}
		 + (if $th != "" then {thread_ts: $th} else {} end)' >"$WORK/slack.json"
	slack_call chat.postMessage "$WORK/slack.json" || return 1
	SLACK_TS=$(jq -r '.ts // ""' <<<"$SLACK_RESP")
	SLACK_CHANNEL=$(jq -r --arg c "$channel" '.channel // $c' <<<"$SLACK_RESP")
	slack_link "$SLACK_CHANNEL" "$SLACK_TS"
	return 0
}

# slack_update TS TEXT [CHANNEL]: chat.update of a message this tool posted
slack_update() {
	local channel
	slack_ready || return 1
	channel=${3:-$(slack_channel_id)}
	jq -n --arg c "$channel" --arg ts "$1" --arg t "$2" '{channel: $c, ts: $ts, text: $t}' >"$WORK/slack.json"
	slack_call chat.update "$WORK/slack.json" || return 1
	SLACK_TS=$1
	SLACK_CHANNEL=$channel
	slack_link "$channel" "$1"
	return 0
}

# slack_find_parent LINE: SLACK_TS is the oldest message of a bot in the channel's recent
# history whose first line is LINE. Status 0 found, 1 none, 2 the history cannot be read
# (the bot lacks channels:history, or is not in the channel).
slack_find_parent() {
	local api=${SLACK_API_URL:-https://slack.com/api}
	slack_ready || return 2
	if ! SLACK_RESP=$(slack_curl -G --data-urlencode "channel=$(slack_channel_id)" --data-urlencode "limit=200" \
		"$api/conversations.history"); then
		SLACK_ERROR="request failed"
		return 2
	fi
	slack_check || return 2
	SLACK_TS=$(jq -r --arg l "$1" '[.messages[]? | select((.bot_id // "") != "")
		| select(((.text // "") | split("\n")[0]) == $l) | .ts] | min // ""' <<<"$SLACK_RESP")
	[ -n "$SLACK_TS" ]
}

slack_curl() {
	printf 'header = "Authorization: Bearer %s"\n' "$SLACK_RELEASES_BOT_TOKEN" |
		curl -sS --max-time 20 --config - "$@"
}

# ---------------------------------------------------------------- release --

# release_body_new tag sha  (after collect): the notes a new Release starts with
release_body_new() {
	render_sections
	printf -- '---\n'
	local s
	s="$FACT \`$(git rev-parse "$2")\`"
	[ -z "$RUN_URL" ] || s="$s · [$RUN_LABEL]($RUN_URL)"
	printf '%s · %s\n' "$s" "$NOW_ISO"
	if [ "$KIND" = hotfix ]; then
		[ -n "$HF_BASE" ] || HF_BASE=$(hotfix_base "$(git rev-parse "$2")")
		printf 'Hotfix on %s · reason: %s\n' "${HF_BASE:-?}" "$(printf '%s' "$REASON" | tr '\n' ' ')"
		[ -z "$SUITE" ] || printf 'Suite: %s\n' "$SUITE"
	fi
	printf 'Slack: pending\n'
	if [ -n "$VISUAL_PRS" ]; then
		printf 'Screenshots: pending (release:visual on %s)\n' "$(echo "$VISUAL_PRS" | sed 's/^ //; s/ /, /g')"
	fi
	[ -z "$RUN_URL" ] || printf '<!-- release-tools run_url: %s -->\n' "$RUN_URL"
	printf '<!-- release-tools run_label: %s -->\n' "$RUN_LABEL"
}

push_tag() { # tag sha message [date]
	if [ -n "${4:-}" ]; then
		GIT_COMMITTER_DATE=$4 git -c user.name="$GIT_NAME" -c user.email="$GIT_EMAIL" tag -a "$1" -m "$3" "$2"
	else
		GIT_COMMITTER_DATE=$NOW_ISO git -c user.name="$GIT_NAME" -c user.email="$GIT_EMAIL" tag -a "$1" -m "$3" "$2"
	fi
	if ! git push -q "$REMOTE" "refs/tags/$1" 2>"$WORK/push.err"; then
		# the local tag is ours and proves nothing: only the remote's counts
		git tag -d "$1" >/dev/null 2>&1 || true
		if git ls-remote --exit-code "$REMOTE" "refs/tags/$1" >/dev/null 2>&1 &&
			git fetch -q --force "$REMOTE" "+refs/tags/$1:refs/tags/$1" 2>/dev/null &&
			[ "$(tag_commit "$1" 2>/dev/null)" = "$(git rev-parse "$2")" ]; then
			log "$1 was pushed meanwhile, on the same commit"
			return 0
		fi
		die "pushing $1: $(cat "$WORK/push.err")"
	fi
	log "tagged $1 on $(git rev-parse --short=7 "$2")"
}

create_release() { # tag sha notes-file [extra gh flags]
	local tag=$1 sha=$2 notes=$3 title=$1
	shift 3
	if [ "$KIND" = hotfix ]; then
		[ -n "$HF_BASE" ] || HF_BASE=$(hotfix_base "$(git rev-parse "$sha")")
		title="$tag (hotfix on ${HF_BASE:-?})"
	fi
	gh release create "$tag" --repo "$REPO" --verify-tag --target "$(git rev-parse "$sha")" \
		--title "$title" --notes-file "$notes" "$@" >/dev/null </dev/null || die "gh release create $tag failed"
	log "GitHub Release $tag created"
}

# announce tag sha: post the release text, then record it in the Release
announce() {
	local tag=$1 sha=$2 line body="$WORK/announce.body"
	slack_release_text "$tag" "$sha" >"$WORK/slack.txt"
	if slack_post "$(cat "$WORK/slack.txt")"; then
		line="Slack: $SLACK_PERMALINK"
		log "posted to Slack (ts $SLACK_TS)"
		write_output slack_ts "$SLACK_TS"
	else
		line="Slack: not posted ($SLACK_ERROR)"
		warn "Slack not posted: $SLACK_ERROR. Re-post with: release.sh post $tag"
	fi
	release_body "$tag" "$body" || die "cannot read the Release $tag to record the Slack post"
	awk -v line="$line" '/^Slack: / && !d { print line; d = 1; next } { print } END { if (!d) print line }' \
		"$body" >"$body.new"
	if [ -n "$SLACK_TS" ]; then
		printf '<!-- slack_ts: %s -->\n<!-- release-tools slack_permalink: %s -->\n' "$SLACK_TS" "$SLACK_PERMALINK" >>"$body.new"
	fi
	gh release edit "$tag" --repo "$REPO" --notes-file "$body.new" >/dev/null </dev/null ||
		warn "could not record the Slack line in the Release $tag"
	summary "Slack: ${line#Slack: }"
}

redeploy_post() { # label sha detail
	local text
	text=$(slack_redeploy_text "$1" "$2" "$3")
	if [ "$DRY_RUN" = 1 ]; then
		printf '== Slack ==\n%s\n' "$text"
		return 0
	fi
	if slack_post "$text"; then log "posted the re-deploy line to Slack"; else warn "re-deploy line not posted: $SLACK_ERROR"; fi
	summary "Re-deploy: ${text}"
}

# ------------------------------------------------------- version files --

bump_file() { # path version (in cwd)
	local f=$1 v=$2
	case ${f##*/} in
	pyproject.toml)
		[ -f "$f" ] || {
			warn "$f not found; not bumped"
			return 0
		}
		awk -v v="$v" '
			/^\[/ { sect = $0 }
			sect == "[project]" && !done && /^version[ \t]*=/ { print "version = \"" v "\""; done = 1; next }
			{ print }
			END { if (!done) exit 3 }' "$f" >"$f.rt" || {
			rm -f "$f.rt"
			die "$f has no [project] version"
		}
		;;
	package.json)
		[ -f "$f" ] || {
			warn "$f not found; not bumped"
			return 0
		}
		awk -v v="$v" '
			!done && /^(  |\t)"version"[ \t]*:/ { sub(/"version"[ \t]*:[ \t]*"[^"]*"/, "\"version\": \"" v "\""); done = 1 }
			{ print }
			END { if (!done) exit 3 }' "$f" >"$f.rt" || {
			rm -f "$f.rt"
			die "$f has no top-level version"
		}
		;;
	package-lock.json)
		[ -f "$f" ] || {
			warn "$f not found; not bumped"
			return 0
		}
		jq --arg v "$v" '.version = $v | if (.packages // {}) | has("") then .packages[""].version = $v else . end' "$f" >"$f.rt"
		;;
	*) printf '%s\n' "$v" >"$f.rt" ;;
	esac
	mv "$f.rt" "$f"
}

# ------------------------------------------------------------- changelog --

default_header() {
	cat <<'EOF'
# Changelog

Every release, newest first. Generated by release-tools from the squash-merge titles: do not edit it by hand. A human-facing line goes in the PR body under `## Release note`.
EOF
}

trim_blank() { # print a file without leading/trailing blank lines
	awk '{ l[NR] = $0 } END { f = 0; e = 0; for (i = 1; i <= NR; i++) if (l[i] ~ /[^ \t]/) { if (!f) f = i; e = i }
		if (f) for (i = f; i <= e; i++) print l[i] }' "$1"
}

# write_changelog file: give every release tag an entry; keep the existing ones
# byte for byte. Prints the number of entries added.
write_changelog() {
	local f=$1 d tag v added=0
	d=$(mktemp -d "$WORK/cl.XXXXXX")
	mkdir -p "$d/blk"
	: >"$d/header"
	: >"$d/tail"
	if [ -f "$f" ]; then
		awk -v d="$d" '
			BEGIN { out = d "/header"; mode = "h" }
			/^## \[[0-9]+\.[0-9]+\.[0-9]+\]/ && mode != "t" { v = $2; gsub(/[][]/, "", v); close(out); out = d "/blk/" v; mode = "b" }
			/^## / && $0 !~ /^## \[[0-9]+\.[0-9]+\.[0-9]+\]/ && mode != "t" { close(out); out = d "/tail"; mode = "t" }
			{ print > out }' "$f"
	fi
	if ! grep -q '[^[:space:]]' "$d/header"; then default_header >"$d/header"; fi
	for tag in $(release_tags); do
		v=${tag#v}
		[ ! -f "$d/blk/$v" ] || continue
		render_tag_entry "$tag" >"$d/blk/$v"
		added=$((added + 1))
	done
	{
		trim_blank "$d/header"
		for v in $(find "$d/blk" -type f -exec basename {} \; | sort -t. -k1,1nr -k2,2nr -k3,3nr); do
			printf '\n'
			trim_blank "$d/blk/$v"
		done
		if grep -q '[^[:space:]]' "$d/tail"; then
			printf '\n'
			trim_blank "$d/tail"
		fi
	} >"$f.rt"
	mv "$f.rt" "$f"
	echo "$added"
}

# changelog_commit: on the remote branch's head, write every missing entry and
# the version file, commit, push; on a refused push start again from the new
# head, three times. Returns 1 when it gave up.
changelog_commit() {
	local attempt newest wt added f msg
	newest=$(release_tags | sed -n 1p)
	[ -n "$newest" ] || return 0
	msg="chore(release): $newest [skip ci]"
	for attempt in 1 2 3; do
		fetch_remote
		wt=$(mktemp -d "$WORK/wt.XXXXXX")
		git worktree add -q --detach "$wt" "refs/remotes/$REMOTE/$BRANCH" || die "git worktree add failed"
		WORKTREES="$WORKTREES $wt"
		added=$(write_changelog "$wt/$CHANGELOG")
		for f in $VERSION_FILES; do
			[ "$f" = none ] || (cd "$wt" && bump_file "$f" "${newest#v}")
		done
		if [ -z "$(git -C "$wt" status --porcelain)" ]; then
			log "CHANGELOG.md already has every release"
			return 0
		fi
		git -C "$wt" add -A
		git -C "$wt" -c user.name="$GIT_NAME" -c user.email="$GIT_EMAIL" commit -q -m "$msg"
		if git -C "$wt" push -q "$REMOTE" "HEAD:refs/heads/$BRANCH" 2>"$WORK/push.err"; then
			log "committed $msg to $BRANCH ($added entr$([ "$added" = 1 ] && echo y || echo ies) added)"
			return 0
		fi
		warn "push to $BRANCH refused (attempt $attempt): $(sed -n 1p "$WORK/push.err")"
	done
	warn "gave up on the CHANGELOG commit; the next release writes every missing entry"
	return 1
}

# ---------------------------------------------------------- extension ---

file_version_at() { # sha
	local content
	content=$(git show "$1:$BUMP_FILE" 2>/dev/null) || return 0
	awk 'match($0, /(^|[^A-Za-z0-9_])version:[ \t]*["\047][0-9]+\.[0-9]+\.[0-9]+["\047]/) {
		s = substr($0, RSTART, RLENGTH); sub(/^[^v]*version:[ \t]*["\047]/, "", s); sub(/["\047]$/, "", s); print s; exit }' <<<"$content"
}

# "sha version" for each first-parent commit that changed the version in
# $BUMP_FILE, oldest first; a version that comes back later keeps its first commit
bump_commits() {
	local sha v prev="" seen=" "
	git log --first-parent --reverse --format=%H "$1" -- "$BUMP_FILE" >"$WORK/bumps"
	while read -r sha <&3; do
		v=$(file_version_at "$sha")
		[ -n "$v" ] || continue
		if [ "$v" != "$prev" ]; then
			case $seen in *" $v "*) ;; *)
				echo "$sha $v"
				seen="$seen$v "
				;;
			esac
		fi
		prev=$v
	done 3<"$WORK/bumps"
}

# reads to the end: an awk that left at the match would take bump_commits down
# with SIGPIPE on the next bump, and bump_commits lists a version only once
bump_commit_of() { # version head
	bump_commits "$2" | awk -v v="$1" '$2 == v { print $1 }'
}

# ----------------------------------------------------------- subcommands --

cmd_cut() {
	init_context
	resolve_branch
	fetch_remote
	local newest existing tag start version level released ok=0
	if [ "$KIND" = store ]; then
		[ -n "$VERSION" ] || die "--kind store needs --version (the manifest's)"
		if [ -z "$SHA" ]; then
			SHA=$(bump_commit_of "$VERSION" "refs/remotes/$REMOTE/$BRANCH")
			[ -n "$SHA" ] || die "no commit sets version $VERSION in $BUMP_FILE"
		fi
	fi
	SHA=$(git rev-parse --verify -q "${SHA:-HEAD}^{commit}") || die "unknown commit ${SHA:-HEAD}"
	newest=$(release_tags | sed -n 1p)
	existing=$(tags_at "$SHA" | sed -n 1p)
	if [ "$KIND" = store ] && tag_exists "v$VERSION"; then
		[ "$(tag_commit "v$VERSION")" = "$SHA" ] || die "v$VERSION exists on another commit"
		existing="v$VERSION"
	fi
	write_output sha "$SHA"

	if [ -n "$existing" ]; then
		cut_existing "$existing" "$newest"
		return
	fi
	if [ "$KIND" = hotfix ]; then
		cut_hotfix "$newest"
		return
	fi
	released=$(released_tag)
	if [ -n "$newest" ]; then
		if git merge-base --is-ancestor "$SHA" "$newest"; then
			write_output action redeploy
			write_output released false
			local after
			after=$(git describe --tags --abbrev=0 --match 'v[0-9]*' "$SHA" 2>/dev/null || true)
			if [ "$KIND" = deploy ]; then
				redeploy_post "$(git rev-parse --short=7 "$SHA")" "$SHA" \
					"rollback from $newest${after:+, after $after}"
			else
				log "$(git rev-parse --short=7 "$SHA") is older than $newest: nothing to release"
			fi
			return 0
		fi
		# a hotfix tag is the newest by version but is not on the branch: the release
		# descends from what the branch released
		git merge-base --is-ancestor "${released:-$newest}" "$SHA" ||
			die "$(git rev-parse --short=7 "$SHA") does not descend from ${released:-$newest}; not releasing"
	fi
	start=$(range_start "$SHA" "$newest")
	collect "$start" "$SHA"
	if [ "$N_TOTAL" = 0 ] && [ -n "$newest" ]; then
		write_output action redeploy
		write_output released false
		if [ "$KIND" = deploy ]; then
			redeploy_post "$newest" "$SHA" "sha \`$(git rev-parse --short=7 "$SHA")\`, no changes since $newest"
		else
			log "nothing new since $newest"
		fi
		return 0
	fi

	if [ -n "$VERSION" ]; then
		version=$VERSION
		if [ -n "$newest" ] && ! semver_gt "$version" "${newest#v}"; then
			die "--version $version is not above $newest"
		fi
	elif [ -z "$newest" ]; then
		version=0.1.0
	else
		level='patch'
		[ "$N_FEAT" = 0 ] || level=minor
		if [ "$N_BREAKING" != 0 ]; then
			case ${newest#v} in 0.*) level=minor ;; *) level=major ;; esac
		fi
		version=$(bump_version "${newest#v}" "$level")
	fi
	tag="v$version"
	tag_exists "$tag" && die "$tag exists on another commit"
	write_output version "$version"
	write_output tag "$tag"
	write_output release_url "$REPO_URL/releases/tag/$tag"

	if [ "$DRY_RUN" = 1 ]; then
		printf '== plan ==\n'
		printf 'tag %s (annotated) on %s, pushed to %s\n' "$tag" "$(git rev-parse --short=7 "$SHA")" "$REMOTE"
		printf 'GitHub Release %s on %s\n' "$tag" "$REPO"
		printf 'Slack post to %s\n' "${SLACK_RELEASES_CHANNEL:-(SLACK_RELEASES_CHANNEL unset)}"
		printf '%s%s, committed "chore(release): %s [skip ci]" to %s\n' "$CHANGELOG" \
			"$(for f in $VERSION_FILES; do [ "$f" = none ] || printf ' + %s' "$f"; done)" "$tag" "$BRANCH"
		printf '\n== CHANGELOG entry ==\n'
		render_entry "$version" "$TODAY" "$(facts_line "$FACT" "$SHA" "$RUN_URL" "$RUN_LABEL" "")"
		printf '== Slack ==\n'
		slack_release_text "$tag" "$SHA"
		write_output action dry-run
		write_output released false
		return 0
	fi

	push_tag "$tag" "$SHA" "$tag"
	release_body_new "$tag" "$SHA" >"$WORK/notes.md"
	create_release "$tag" "$SHA" "$WORK/notes.md"
	summary "### $NAME $tag" "" "$(cat "$WORK/notes.md")"
	announce "$tag" "$SHA"
	mark_in_prod "$start" "$SHA" "$tag" release
	write_output action release
	write_output released true
	changelog_commit || ok=1
	return "$ok"
}

# the hotfix: $SHA is the base release plus the cherry-picks, on a branch of its own
# (hotfix/vX.Y.Z), never on the default branch. A tag, a Release, one post; the
# CHANGELOG and the version file are not committed (the next release's cut lists it).
cut_hotfix() {
	local newest=$1 base head version tag prs="" sha subject msg
	[ -n "$REASON" ] || die "--kind hotfix needs --reason (the urgent thread's link)"
	head=$(head_ref) || die "cannot read $REMOTE/$BRANCH here: a hotfix is told from a release by it"
	if git merge-base --is-ancestor "$SHA" "$head"; then
		die "$(git rev-parse --short=7 "$SHA") is on $BRANCH: that is a release, not a hotfix (--kind deploy)"
	fi
	base=$(hotfix_base "$SHA")
	[ -n "$base" ] || die "no release tag below $(git rev-parse --short=7 "$SHA"): a hotfix patches a release"
	if [ -n "$BASE" ] && [ "$BASE" != "$base" ]; then
		die "$(git rev-parse --short=7 "$SHA") sits on $base, not on $BASE"
	fi
	if [ "$base" != "$newest" ]; then
		die "$newest was cut after the base $base: not cutting a hotfix on a stale base"
	fi
	HF_BASE=$base
	collect "$base" "$SHA"
	[ "$N_TOTAL" != 0 ] || die "no commit between $base and $(git rev-parse --short=7 "$SHA"): nothing to patch"
	if [ -n "$VERSION" ]; then
		version=$VERSION
		semver_gt "$version" "${newest#v}" || die "--version $version is not above $newest"
	else
		version=$(bump_version "${newest#v}" patch)
	fi
	tag="v$version"
	tag_exists "$tag" && die "$tag exists on another commit"
	while IFS="$(printf '\t')" read -r sha subject <&3; do
		parse_title "$subject"
		[ -z "$P_PR" ] || prs="$prs, #$P_PR"
	done 3<"$WORK/range"
	msg="hotfix on $base${prs:+: ${prs#, }}"
	write_output version "$version"
	write_output tag "$tag"
	write_output release_url "$REPO_URL/releases/tag/$tag"

	if [ "$DRY_RUN" = 1 ]; then
		printf '== plan ==\n'
		printf 'tag %s (annotated, "%s") on %s, pushed to %s\n' "$tag" "$msg" "$(git rev-parse --short=7 "$SHA")" "$REMOTE"
		printf 'GitHub Release %s (hotfix on %s) on %s\n' "$tag" "$base" "$REPO"
		printf 'Slack post to %s\n' "${SLACK_RELEASES_CHANNEL:-(SLACK_RELEASES_CHANNEL unset)}"
		printf 'no CHANGELOG commit: the next release lists %s\n' "$tag"
		printf '== Slack ==\n'
		slack_hotfix_text "$tag" "$SHA"
		write_output action dry-run
		write_output released false
		return 0
	fi

	push_tag "$tag" "$SHA" "$msg"
	release_body_new "$tag" "$SHA" >"$WORK/notes.md"
	create_release "$tag" "$SHA" "$WORK/notes.md"
	summary "### $NAME $tag (hotfix on $base)" "" "$(cat "$WORK/notes.md")"
	announce "$tag" "$SHA"
	mark_in_prod "$base" "$SHA" "$tag" hotfix
	write_output action release
	write_output released true
	return 0
}

# mark_recovered TAG START: a release finished after a crash marks its merge posts too
mark_recovered() {
	if [ "$KIND" = hotfix ]; then
		mark_in_prod "$(hotfix_base "$SHA")" "$SHA" "$1" hotfix
	else
		mark_in_prod "$2" "$SHA" "$1" release
	fi
}

# the sha already carries a release tag: finish what a crash left undone, else
# it is a re-deploy
cut_existing() {
	local tag=$1 newest=$2 body="$WORK/existing.body" posted=0 start
	write_output version "${tag#v}"
	write_output tag "$tag"
	write_output release_url "$REPO_URL/releases/tag/$tag"
	write_output released false
	if [ "$tag" = "$newest" ] && [ "$DRY_RUN" = 0 ]; then
		start=$(range_start "$(tag_commit "$tag")" "$(prev_tag "$tag")")
		if ! release_body "$tag" "$body"; then
			collect "$start" "$SHA"
			release_body_new "$tag" "$SHA" >"$WORK/notes.md"
			create_release "$tag" "$SHA" "$WORK/notes.md"
			announce "$tag" "$SHA"
			mark_recovered "$tag" "$start"
			posted=1
		elif grep -q '^Slack: pending$' "$body"; then
			collect "$start" "$SHA"
			announce "$tag" "$SHA"
			mark_recovered "$tag" "$start"
			posted=1
		fi
	fi
	if [ "$posted" = 1 ]; then
		write_output action recovered
	elif [ "$KIND" = deploy ] || [ "$KIND" = hotfix ]; then
		write_output action redeploy
		if [ "$tag" = "$newest" ]; then
			redeploy_post "$tag" "$SHA" "sha \`$(git rev-parse --short=7 "$SHA")\`"
		else
			redeploy_post "$tag" "$SHA" "rollback from $newest, sha \`$(git rev-parse --short=7 "$SHA")\`"
		fi
	else
		write_output action noop
		log "$tag is already released"
	fi
	# a hotfix commits nothing to the branch: the next release's CHANGELOG lists it
	[ "$DRY_RUN" = 1 ] || [ "$KIND" = hotfix ] || changelog_commit
}

cmd_render() {
	init_context
	resolve_branch
	[ "$NPOS" -ge 1 ] || die "usage: release.sh render <from|''> <to>"
	local from=$POS1 to=${POS2:-$POS1} end label date run_url="" run_label="" permalink="" body="$WORK/render.body"
	[ "$NPOS" -ge 2 ] || from=""
	end=$(git rev-parse --verify -q "$to^{commit}") || die "unknown revision $to"
	if [ -n "$from" ]; then git rev-parse --verify -q "$from^{commit}" >/dev/null || die "unknown revision $from"; fi
	[ -n "$from" ] || from=$(range_start "$end" "")
	collect "$from" "$end"
	if tag_exists "$to" && is_semver "${to#v}"; then
		label=${to#v}
		date=$(tag_date "$to")
		if release_body "$to" "$body"; then
			run_url=$(marker_value "$body" run_url)
			run_label=$(marker_value "$body" run_label)
			permalink=$(marker_value "$body" slack_permalink)
		fi
	else
		label=Unreleased
		date=$TODAY
	fi
	render_entry "$label" "$date" "$(facts_line "$FACT" "$end" "$run_url" "${run_label:-run}" "$permalink")"
}

render_history_section() { # through
	local through=$1 sha date title month="" cur
	printf '## %s\n%s %s -->\n' "${HEADING:-Before v0.1.0}" "$MARK_HISTORY" "$(git rev-parse "$through")"
	TZ=UTC git log --first-parent --date=format-local:%Y-%m-%d --format='%H%x09%cd%x09%s' "$through" -- |
		awk -F '\t' '$3 !~ /^chore\(release\):/' >"$WORK/history"
	while IFS="$(printf '\t')" read -r sha date title <&3; do
		cur=${date%-*}
		if [ "$cur" != "$month" ]; then
			printf '\n### %s\n' "$cur"
			month=$cur
		fi
		parse_title "$title"
		md_line "$P_PR" "$P_VISUAL" "$P_DISPLAY" | sed "s/^- /- $date /"
	done 3<"$WORK/history"
}

cmd_render_history() {
	init_context
	local through=$THROUGH
	if [ -z "$through" ]; then
		resolve_branch
		if git rev-parse -q --verify "refs/remotes/$REMOTE/$BRANCH" >/dev/null; then
			through="refs/remotes/$REMOTE/$BRANCH"
		else
			through=HEAD
		fi
	fi
	git rev-parse -q --verify "$through^{commit}" >/dev/null || die "unknown revision $through"
	if [ "$WRITE" = 0 ]; then
		render_history_section "$through"
		return 0
	fi
	# keep the header and the release entries; replace everything from the
	# first non-release "## " heading on
	local d
	d=$(mktemp -d "$WORK/rh.XXXXXX")
	if [ -f "$CHANGELOG" ]; then
		awk '/^## / && $0 !~ /^## \[[0-9]+\.[0-9]+\.[0-9]+\]/ { exit } { print }' "$CHANGELOG" >"$d/head"
	fi
	if [ ! -s "$d/head" ] || ! grep -q '[^[:space:]]' "$d/head"; then default_header >"$d/head"; fi
	{
		trim_blank "$d/head"
		printf '\n'
		render_history_section "$through"
	} >"$d/out"
	mv "$d/out" "$CHANGELOG"
	log "wrote the retro section ($(grep -c '^- ' "$WORK/history" 2>/dev/null || wc -l <"$WORK/history" | tr -d ' ') commits through $(git rev-parse --short=7 "$through")) into $CHANGELOG"
}

cmd_post() {
	init_context
	[ "$NPOS" = 1 ] || die "usage: release.sh post vX.Y.Z"
	local tag=v${POS1#v} body="$WORK/post.body" sha
	resolve_branch
	fetch_remote
	tag_exists "$tag" || die "no tag $tag"
	release_body "$tag" "$body" || die "no GitHub Release for $tag (or gh cannot read it)"
	if grep -q '^<!-- slack_ts: ' "$body" && [ "$FORCE" = 0 ]; then
		die "the Release $tag already records a post ($(sed -n 's/^<!-- slack_ts: \(.*\) -->$/\1/p' "$body")); --force posts again"
	fi
	[ -n "$RUN_URL" ] || RUN_URL=$(marker_value "$body" run_url)
	local label
	label=$(marker_value "$body" run_label)
	[ -z "$label" ] || RUN_LABEL=$label
	sha=$(tag_commit "$tag")
	collect "$(range_start "$sha" "$(prev_tag "$tag")")" "$sha"
	if [ "$DRY_RUN" = 1 ]; then
		printf '== Slack ==\n'
		slack_release_text "$tag" "$sha"
		return 0
	fi
	announce "$tag" "$sha"
	[ -n "$SLACK_TS" ] || return 1
}

# ------------------------------------------------------------- post-merge --

# the ids of the migrations $1 added under --migrations, comma separated: the
# file's `revision = "…"`, else its name without the extension
merge_migrations() {
	local sha=$1 f id out="" p
	[ -n "$MIGRATIONS" ] || return 0
	if ! git rev-parse -q --verify "$sha^" >/dev/null 2>&1; then
		warn "$(git rev-parse --short=7 "$sha") has no parent here (a shallow checkout?): migrations not read; check out with fetch-depth: 2"
		return 0
	fi
	local paths=()
	for p in $MIGRATIONS; do paths+=("$p"); done
	git diff-tree -r --no-commit-id --name-only --diff-filter=A "$sha^" "$sha" -- "${paths[@]}" >"$WORK/mig.list"
	while read -r f; do
		[ -n "$f" ] || continue
		git show "$sha:$f" >"$WORK/mig.file"
		id=$(sed -nE "s/^revision(: *str)? *= *['\"]([^'\"]+)['\"].*/\2/p" "$WORK/mig.file" | sed -n 1p)
		if [ -z "$id" ]; then
			id=${f##*/}
			id=${id%.*}
		fi
		out="$out,$id"
	done <"$WORK/mig.list"
	printf '%s' "${out#,}"
}

# before_usable HEAD: --before is a commit this checkout has, and an ancestor of HEAD
before_usable() {
	[ -n "$BEFORE" ] && ! printf '%s' "$BEFORE" | grep -Eq '^0+$' &&
		git cat-file -e "$BEFORE^{commit}" 2>/dev/null &&
		git merge-base --is-ancestor "$BEFORE" "$1" 2>/dev/null
}

# the merges to post, oldest first: --before..sha when the push's previous head is
# known here, else sha alone
merge_commits() {
	local head=$1
	if before_usable "$head"; then
		git log --first-parent --reverse -n 20 --format=%H "$BEFORE..$head" -- >"$WORK/merge.list"
		if [ -s "$WORK/merge.list" ]; then
			cat "$WORK/merge.list"
			return 0
		fi
	fi
	git rev-parse "$head"
}

# merge_handle PR SHA: the merge's handle, the last comment this tool wrote for SHA on
# the PR. Sets H_TS H_CHANNEL H_STATE H_FORM H_STG H_RUN. Status 0 found, 1 none, 2 gh
# cannot say. A comment written before the state and the form were recorded reads as top
# and success. H_STATE is success, failure or held (what staging did), or prod (the
# release cut marked the post): then H_STG is what staging did, and H_RUN is the
# staging run's link, so the post can be written again.
merge_handle() {
	local line
	H_TS="" H_CHANNEL="" H_STATE="" H_FORM="" H_STG="" H_RUN=""
	[ "$NO_GH" = 0 ] || return 1
	if ! gh pr view "$1" --repo "$REPO" --json comments >"$WORK/comments-$1.json" 2>"$WORK/gh.err" </dev/null; then
		warn "gh pr view $1: $(sed -n 1p "$WORK/gh.err"); cannot tell whether this merge was posted"
		return 2
	fi
	jq -r --arg m "release-tools merge-post: sha=$2 " \
		'[.comments[]? | (.body // "") | select(contains($m))] | last // ""' "$WORK/comments-$1.json" >"$WORK/handle.body"
	line=$(grep -o '<!-- release-tools merge-post:[^>]*-->' "$WORK/handle.body" | tail -1 || true)
	H_TS=$(sed -nE 's/.* ts=([^ ]*).*/\1/p' <<<"$line")
	[ -n "$H_TS" ] || return 1
	H_CHANNEL=$(sed -nE 's/.* channel=([^ ]*).*/\1/p' <<<"$line")
	H_STATE=$(sed -nE 's/.* state=([^ ]*).*/\1/p' <<<"$line")
	H_FORM=$(sed -nE 's/.* form=([^ ]*).*/\1/p' <<<"$line")
	H_STG=$(sed -nE 's/.* stg=([^ ]*).*/\1/p' <<<"$line")
	H_RUN=$(sed -nE 's/.* run=([^ ]*).*/\1/p' <<<"$line")
	[ -n "$H_STATE" ] || H_STATE=success
	[ -n "$H_FORM" ] || H_FORM=top
	return 0
}

# merge_record PR SHA FORM [TAG]: the handle goes on the PR, where the PM finds the ts to
# thread the screenshots and where the next run finds the message to edit. With TAG the
# release cut marked the post as in prod: state=prod, and stg= keeps what staging did.
merge_record() {
	local state=$STAGING extra=""
	[ -z "$RUN_URL" ] || extra=" run=$RUN_URL"
	if [ -n "${4:-}" ]; then
		state=prod
		extra="$extra stg=$STAGING tag=$4"
	fi
	printf 'Posted to the merge channel: %s\n\n<!-- release-tools merge-post: sha=%s ts=%s channel=%s state=%s form=%s%s -->\n' \
		"$SLACK_PERMALINK" "$(git rev-parse "$2")" "$SLACK_TS" "$SLACK_CHANNEL" "$state" "$3" "$extra" >"$WORK/record.md"
	gh pr comment "$1" --repo "$REPO" --body-file "$WORK/record.md" >/dev/null </dev/null ||
		warn "could not record the post's ts on PR #$1 (the job needs pull-requests: write)"
}

# merge_send TEXT FORM: post a new merge message. A reply goes in the thread of today's
# parent, which the first such merge of the UTC day creates; with no readable history
# (no channels:history) it goes to the top as a compact line. Sets MERGE_FORM.
merge_send() {
	local form=$2 text=$1 parent rc=0 thread=""
	if [ "$form" = reply ]; then
		parent="🧰 Internal and test changes, $(fmt_epoch "$(epoch_of "${TODAY}T00:00:00Z")" '%a %d %b') (UTC)"
		slack_find_parent "$parent" || rc=$?
		case $rc in
		0) thread=$SLACK_TS ;;
		1) if slack_post "$parent"; then thread=$SLACK_TS; else warn "daily thread not created: $SLACK_ERROR"; fi ;;
		*) warn "no daily thread for internal and test merges ($SLACK_ERROR): posting them as compact lines" ;;
		esac
		if [ -z "$thread" ]; then
			form=compact
			text="🧰 $text"
		fi
	fi
	MERGE_FORM=$form
	slack_post "$text" "$thread"
}

POSTED=0 UPDATED=0 FAILED=0

# handle_merge SHA MODE: post, or edit, the message of one merge. MODE new: a merge of
# this push; catchup: an earlier merge, edited only when its message still says staging
# lacks it. Status 2 (catchup) when gh cannot say, so the caller stops asking.
handle_merge() {
	local sha=$1 mode=$2 subject pr visual=0 migs form short hrc=1
	subject=$(git log -1 --format=%s "$sha")
	case $subject in "chore(release):"*) return 0 ;; esac
	parse_title "$subject"
	pr=$P_PR
	short=$(git rev-parse --short=7 "$sha")
	H_TS="" H_STATE="" H_FORM="" H_CHANNEL=""
	if [ -n "$pr" ] && [ "$DRY_RUN" = 0 ]; then merge_handle "$pr" "$sha" || hrc=$?; fi
	if [ -n "$H_TS" ]; then
		# a message that says "staging has it" (or "in prod") stays; red and held are edited
		if [ "$H_STATE" = "$STAGING" ] || { [ "$H_STATE" != failure ] && [ "$H_STATE" != held ]; }; then
			if [ "$mode" = new ]; then log "$short (#$pr) was already posted"; fi
			return 0
		fi
	elif [ "$mode" = catchup ]; then
		[ "$hrc" != 2 ] || return 2
		return 0
	fi
	if [ -n "$pr" ]; then
		pr_fetch "$pr"
		if pr_has_label "$pr" release:visual; then visual=1; fi
		pr_release_note "$pr" >"$WORK/note.txt"
		note_parse "$WORK/note.txt" "$subject" || true
	else
		note_parse /dev/null "$subject" || true
	fi
	migs=$(merge_migrations "$sha")
	if [ -n "$H_TS" ]; then
		form=$H_FORM
	elif [ -z "$NOTE_ERR" ] && [ "$NOTE_AUDIENCE" != users ] && [ -z "$migs" ] && [ "$visual" != 1 ]; then
		form=reply
	else
		form=top
	fi
	merge_render "$sha" "$pr" "$visual" "$migs" "$form"
	if [ "$DRY_RUN" = 1 ]; then
		if [ "$form" = reply ]; then printf '== Slack (daily thread) ==\n%s\n' "$MERGE_TEXT"; else printf '== Slack ==\n%s\n' "$MERGE_TEXT"; fi
		return 0
	fi
	if [ -n "$H_TS" ]; then
		if slack_update "$H_TS" "$MERGE_TEXT" "$H_CHANNEL"; then
			UPDATED=$((UPDATED + 1))
			log "updated $short (#$pr) to staging $STAGING (ts $H_TS)"
			write_output slack_ts "$SLACK_TS"
			summary "Merge post updated: $SLACK_PERMALINK"
			merge_record "$pr" "$sha" "$H_FORM"
		else
			FAILED=$((FAILED + 1))
			warn "merge $short not updated: $SLACK_ERROR"
		fi
	elif merge_send "$MERGE_TEXT" "$form"; then
		POSTED=$((POSTED + 1))
		log "posted $short to Slack (ts $SLACK_TS)"
		write_output slack_ts "$SLACK_TS"
		summary "Merge post: $SLACK_PERMALINK"
		if [ -n "$pr" ]; then merge_record "$pr" "$sha" "$MERGE_FORM"; fi
	else
		FAILED=$((FAILED + 1))
		warn "merge $short not posted: $SLACK_ERROR"
	fi
	return 0
}

# ------------------------------------------------------ the cut marks posts --

# mark_one SUBJECT SHA: edit the merge post of the PR in SUBJECT to say prod has it
# (PROD_TAG, PROD_KIND), and record that on the PR. SHA is the commit on the branch that
# the merge post was written for. Status 2 when gh cannot say, so the caller stops
# asking; else 0: a commit with no PR, a PR with no handle and one already in prod are
# skipped, and a failed edit is counted.
mark_one() {
	local subject=$1 sha=$2 pr visual=0 migs hrc=0 saved_run=$RUN_URL saved_staging=$STAGING
	parse_title "$subject"
	pr=$P_PR
	[ -n "$pr" ] || return 0
	git cat-file -e "$sha^{commit}" 2>/dev/null || return 0
	merge_handle "$pr" "$sha" || hrc=$?
	[ "$hrc" != 2 ] || return 2
	[ "$hrc" = 0 ] || return 0
	# a post that already says prod stays: a hotfix's, when the daily release comes
	[ "$H_STATE" != prod ] || return 0
	STAGING=${H_STG:-$H_STATE}
	case $STAGING in success | failure | held) ;; *) STAGING=success ;; esac
	RUN_URL=$H_RUN
	pr_fetch "$pr"
	if pr_has_label "$pr" release:visual; then visual=1; fi
	pr_release_note "$pr" >"$WORK/note.txt"
	note_parse "$WORK/note.txt" "$subject" || true
	migs=$(merge_migrations "$sha")
	merge_render "$sha" "$pr" "$visual" "$migs" "$H_FORM"
	# the post lives in the channel its handle names, which is not the releases channel
	SLACK_POST_CHANNEL=${H_CHANNEL:-${SLACK_MERGES_CHANNEL:-}}
	if slack_update "$H_TS" "$MERGE_TEXT" "$H_CHANNEL"; then
		MARKED=$((MARKED + 1))
		log "marked #$pr in prod as $PROD_TAG (ts $H_TS)"
		merge_record "$pr" "$sha" "$H_FORM" "$PROD_TAG"
	else
		MARK_FAILED=$((MARK_FAILED + 1))
		warn "merge post of #$pr not marked: $SLACK_ERROR"
	fi
	RUN_URL=$saved_run
	STAGING=$saved_staging
	return 0
}

MARKED=0 MARK_FAILED=0

# mark_in_prod START END TAG KIND: the release (KIND release) or the hotfix (KIND hotfix)
# TAG is on prod: edit the merge post of every PR in START..END. Best effort, after the
# deploy and the Slack post: never fails the cut. A hotfix's commits are cherry-picks, so
# the post is found by the commit the "(cherry picked from commit …)" trailer names.
mark_in_prod() {
	local start=$1 end=$2 sha subject orig rc
	case $KIND in deploy | hotfix) ;; *) return 0 ;; esac
	[ "$DRY_RUN" = 0 ] || return 0
	if [ -z "${SLACK_RELEASES_BOT_TOKEN:-}" ]; then
		log "no merge posts marked: no Slack token"
		return 0
	fi
	PROD_TAG=$3 PROD_KIND=$4
	MARKED=0 MARK_FAILED=0
	range_lines "$start" "$end" >"$WORK/mark.range"
	while IFS="$(printf '\t')" read -r sha subject <&5; do
		[ -n "$sha" ] || continue
		if [ "$PROD_KIND" = hotfix ]; then
			orig=$(git log -1 --format=%B "$sha" | grep -Eo 'cherry picked from commit [0-9a-f]{40}' | tail -1 | awk '{print $5}' || true)
			[ -n "$orig" ] || continue
			sha=$orig
		fi
		rc=0
		mark_one "$subject" "$sha" || rc=$?
		[ "$rc" != 2 ] || break
	done 5<"$WORK/mark.range"
	PROD_TAG="" PROD_KIND=""
	unset SLACK_POST_CHANNEL
	if [ "$MARKED" -gt 0 ] || [ "$MARK_FAILED" -gt 0 ]; then
		summary "Merge posts marked in prod: $MARKED$([ "$MARK_FAILED" = 0 ] || printf ', failed: %s' "$MARK_FAILED")"
	fi
	return 0
}

cmd_post_merge() {
	init_context
	[ "$NPOS" = 0 ] || die "usage: release.sh post-merge [--sha SHA] [--before SHA] [--migrations PATH]... [--staging success|failure|held]"
	local head sha rc
	head=$(git rev-parse --verify -q "${SHA:-HEAD}^{commit}") || die "unknown commit ${SHA:-HEAD}"
	SLACK_POST_CHANNEL=${SLACK_MERGES_CHANNEL:-}
	merge_commits "$head" >"$WORK/merges"
	while read -r sha <&3; do
		handle_merge "$sha" new || true
	done 3<"$WORK/merges"
	# the push that follows a red or held deploy carries the merges it did not deploy: the
	# last ten merges before this push are looked at, and edited to 🟢 when this deploy is
	if [ "$STAGING" = success ] && [ "$DRY_RUN" = 0 ] && before_usable "$head"; then
		git log --first-parent -n 10 --format=%H "$BEFORE" -- >"$WORK/earlier"
		while read -r sha <&3; do
			rc=0
			handle_merge "$sha" catchup || rc=$?
			[ "$rc" != 2 ] || break
		done 3<"$WORK/earlier"
	fi
	write_output posted "$POSTED"
	write_output updated "$UPDATED"
	if [ "$FAILED" -gt 0 ]; then summary "Merge post failed for $FAILED merge(s)"; fi
	return 0
}

cmd_backfill_ext() {
	init_context
	resolve_branch
	fetch_remote
	local head current sha v tag date note made=0
	head=$(git rev-parse --verify -q "${SHA:-refs/remotes/$REMOTE/$BRANCH}^{commit}") || die "unknown commit $SHA"
	current=$(file_version_at "$head")
	bump_commits "$head" >"$WORK/bump-list"
	while read -r sha v <&3; do
		tag="v$v"
		[ "$v" != "$current" ] || continue
		tag_exists "$tag" && continue
		if [ "$DRY_RUN" = 1 ]; then
			printf 'would tag %s on %s (retro, no Slack)\n' "$tag" "$(git rev-parse --short=7 "$sha")"
			continue
		fi
		date=$(git log -1 --format=%cI "$sha")
		push_tag "$tag" "$sha" "$tag (retro)" "$date"
		collect "$(range_start "$sha" "$(prev_tag "$tag")")" "$sha"
		note=${RETRO_NOTE:-"retro — cut on $TODAY from the bump commit; the build that shipped $v is this commit's."}
		{
			render_sections
			# shellcheck disable=SC2016 # the backquotes are Markdown
			printf -- '---\n%s `%s`\n\n%s\n' "$FACT" "$(git rev-parse "$sha")" "$note"
			printf 'Slack: none (retro)\n<!-- release-tools retro -->\n'
		} >"$WORK/notes.md"
		create_release "$tag" "$sha" "$WORK/notes.md" --latest=false
		made=$((made + 1))
	done 3<"$WORK/bump-list"
	log "backfill: $made retro tag(s); the manifest's current $current is left to cut"
	if [ "$DRY_RUN" = 0 ]; then changelog_commit; fi
}

cmd_check_title() {
	[ "$NPOS" = 1 ] || die "usage: release.sh check-title '<title>'"
	local t=$POS1 re='^(\[visual review missing\] )?([a-z]+)(\([^)]+\))?(!)?: [^[:space:]].*$' type
	if [[ $t =~ $re ]]; then
		type=${BASH_REMATCH[2]}
		case $KNOWN_TYPES in *" $type "*)
			echo "ok: $t"
			parse_title "$t"
			if [ -n "$P_SCOPE" ] && [ -z "$(area_map "$P_SCOPE")" ]; then
				# a warning, not a failure: the merge post shows the scope as it is
				local w="the scope \"$P_SCOPE\" is not in the area map of the merge post: add it to area_map in release-tools' release.sh"
				echo "warning: $w" >&2
				[ "${GITHUB_ACTIONS:-}" != true ] || echo "::warning::$w"
			fi
			return 0
			;;
		esac
		echo "PR title type \"$type\" is not one of:$KNOWN_TYPES" >&2
	else
		echo "PR title does not read 'type(scope)!: subject' (scope and ! optional): $t" >&2
	fi
	echo "the PR title becomes the squash title, the version bump and the release note" >&2
	return 1
}

# check-note ['<PR title>']: the PR body on stdin must hold a valid "## Release note"
cmd_check_note() {
	[ "$NPOS" -le 1 ] || die "usage: release.sh check-note ['<PR title>'] < body"
	WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-tools.XXXXXX")
	trap cleanup EXIT
	tr -d '\r' >"$WORK/body"
	note_section_of "$WORK/body" >"$WORK/note"
	if note_parse "$WORK/note" "$POS1"; then
		echo "ok: $NOTE_AUDIENCE: $NOTE_TEXT${NOTE_ASKED:+ (asked by $NOTE_ASKED)}"
		return 0
	fi
	[ "${GITHUB_ACTIONS:-}" != true ] || echo "::error title=Release note::$NOTE_ERR"
	{
		echo "Release note check failed: $NOTE_ERR"
		echo "The \"## Release note\" section I read:"
		if [ -s "$WORK/note" ]; then sed 's/^/    | /' "$WORK/note"; else echo "    (empty, or no such section)"; fi
		echo "It reads one line, for Stas, Leon or Max:"
		echo "    ## Release note"
		echo "    users: Brokers see a Call log tab in Contacts, with missed calls and voicemails."
		echo "(users: a broker or client sees it; internal: the team sees it; tests: tests or tooling only.)"
		echo "Optional second line: asked-by: <name>. Edit the PR body: the check runs again."
	} >&2
	return 1
}

main() {
	[ $# -gt 0 ] || {
		usage >&2
		exit 2
	}
	local cmd=$1
	shift
	parse_opts "$@"
	case $cmd in
	cut) cmd_cut ;;
	render) cmd_render ;;
	render-history) cmd_render_history ;;
	post) cmd_post ;;
	post-merge) cmd_post_merge ;;
	backfill-ext) cmd_backfill_ext ;;
	check-title) cmd_check_title ;;
	check-note) cmd_check_note ;;
	-h | --help | help) usage ;;
	*) die "unknown subcommand $cmd (see --help)" ;;
	esac
}

main "$@"
