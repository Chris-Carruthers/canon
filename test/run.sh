#!/usr/bin/env bash
# test/run.sh — the sandbox lifecycle, automated.
#
#   ./test/run.sh
#
# Builds a throwaway vault and repo in a temp dir, exercises every script, and
# asserts on behaviour. No network, no installs, no side effects outside $TMPDIR.
# Runs under bash 3.2 (stock macOS) as well as modern bash.

set -uo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
SB=""

cleanup() { [ -n "$SB" ] && rm -rf "$SB"; }
trap cleanup EXIT

ok()   { PASS=$((PASS+1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
isnt() { if [ "$2" != "$3" ]; then ok "$1"; else bad "$1" "should not be '$3'"; fi; }
has()  { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "missing: $3" ;; esac; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

git_q() { git -c user.email=t@example.com -c user.name=Test "$@"; }

# ---------------------------------------------------------------------------
section "syntax + version"
for f in "$KIT"/install.sh "$KIT"/bin/canon-* "$KIT"/templates/repo/.claude/hooks/*.sh "$KIT"/test/run.sh; do
  if bash -n "$f" 2>/dev/null; then :; else bad "syntax: $(basename "$f")"; fi
done
ok "all scripts parse"

python3 -c "import json,sys;json.load(open('$KIT/templates/repo/.claude/settings.json'))" 2>/dev/null \
  && ok "settings.json is valid JSON" || bad "settings.json is invalid JSON"

VER="$(cat "$KIT/VERSION" 2>/dev/null || echo MISSING)"
mismatch=""
for f in "$KIT"/bin/canon-* "$KIT"/install.sh; do
  got="$("$f" --version 2>/dev/null | awk '{print $2}')"
  [ "$got" = "$VER" ] || mismatch="$mismatch $(basename "$f"):${got:-none}"
done
is "every script reports VERSION ($VER)" "${mismatch:-none}" "none"

# --help was tested nowhere, and five of the twelve bins mishandled it: they took
# the flag as a positional argument. canon-init-vault got as far as `mkdir --help`
# and surfaced "mkdir: illegal option -- -", which reads as a crash rather than a
# usage error. Asserted on the three things a reader actually needs.
badhelp=""
for f in "$KIT"/bin/canon-* "$KIT"/install.sh; do
  b="$(basename "$f")"
  out="$("$f" --help 2>&1)" || { badhelp="$badhelp $b:exit"; continue; }
  case "$out" in
    "")     badhelp="$badhelp $b:empty" ;;
    "#"*)   badhelp="$badhelp $b:leaks-comment-marker" ;;
    "$b"*)  : ;;
    *)      badhelp="$badhelp $b:does-not-name-itself" ;;
  esac
done
is "every script has usable --help" "${badhelp:-none}" "none"

# -h must be the same thing. A short flag that silently does something else is
# worse than one that does not exist.
shorthelp=""
for f in "$KIT"/bin/canon-* "$KIT"/install.sh; do
  [ "$("$f" -h 2>&1)" = "$("$f" --help 2>&1)" ] || shorthelp="$shorthelp $(basename "$f")"
done
is "-h matches --help" "${shorthelp:-none}" "none"

# ---------------------------------------------------------------------------
section "install staleness"
# Hooks and .canon/ tools are COPIES. Upgrading the kit does nothing to a repo
# wired weeks ago or a vault scaffolded last month, and nothing about the files
# says how old they are — so being behind was undetectable, not just unreported.
SBS="$(mktemp -d)"; VS="$SBS/vaultS"; RS="$SBS/repoS"   # $SB is not created until later
"$KIT/bin/canon-init-vault" "$VS" >/dev/null 2>&1
mkdir -p "$RS"; git -C "$RS" init -q
"$KIT/install.sh" "$RS" --vault "$VS" >/dev/null 2>&1

is "scaffold stamps the vault" "$(cat "$VS/.canon/.canon-version" 2>/dev/null)" "$VER"
is "install stamps the repo"   "$(cat "$RS/.claude/hooks/.canon-version" 2>/dev/null)" "$VER"

# An in-step install must say NOTHING. A staleness banner that always shows is a
# banner people stop reading, which is how the solo-vault nag went unnoticed.
export XDG_CACHE_HOME="$SBS/nocache"
(cd "$VS" && git status --porcelain | awk '{print $2}' | while read -r f; do git add "$f"; done)
git -C "$VS" -c user.email=t@t -c user.name=T commit -qm base >/dev/null 2>&1
is "in-step install is silent" "$(CANON_REPO="$RS" "$KIT/bin/canon-status" "$VS" 2>/dev/null || true)" ""

printf '0.0.1\n' > "$VS/.canon/.canon-version"
has "flags a stale vault"  "$(CANON_REPO="$RS" "$KIT/bin/canon-status" "$VS" 2>/dev/null)" "canon-init-vault"
printf '%s\n' "$VER" > "$VS/.canon/.canon-version"
printf '0.0.1\n' > "$RS/.claude/hooks/.canon-version"
has "flags stale repo hooks" "$(CANON_REPO="$RS" "$KIT/bin/canon-status" "$VS" 2>/dev/null)" "install.sh"
printf '%s\n' "$VER" > "$RS/.claude/hooks/.canon-version"

# The release check reads a cache canon-sync writes. canon-status must never make
# the network call itself — it runs in a SessionStart hook, and a hook that hangs
# on a bad connection is worse than a stale version number.
mkdir -p "$SBS/nocache/canon"; printf '99.0.0\n' > "$SBS/nocache/canon/latest-release"
has "reports a newer release"  "$("$KIT/bin/canon-status" "$VS" 2>/dev/null)" "99.0.0"
rm -f "$SBS/nocache/canon/latest-release"
is  "and is silent without it" "$("$KIT/bin/canon-status" "$VS" 2>/dev/null || true)" ""

# Both hooks must tell canon-status which repo invoked it, or the repo-hook check
# can never fire — that is the copy most likely to be stale.
noexport=""
for h in session-start.sh session-end-check.sh; do
  LC_ALL=C grep -q 'CANON_REPO' "$KIT/templates/repo/.claude/hooks/$h" || noexport="$noexport $h"
done
is "both hooks pass CANON_REPO" "${noexport:-none}" "none"
unset XDG_CACHE_HOME

# bash 3.2 compatibility — stock macOS ships 3.2.57
if grep -qnE 'declare -A|mapfile|readarray|\$\{[a-zA-Z_]+,,\}|globstar' \
     "$KIT"/bin/canon-* "$KIT"/install.sh 2>/dev/null; then
  bad "bash 3.2 compatible" "found a bash 4+ construct"
else
  ok "bash 3.2 compatible (no bash 4+ constructs)"
fi

# Unbraced "$VAR" followed by a multibyte character. bash 3.2 folds the UTF-8
# bytes into the variable name, so "origin/$BRANCH…" dies under set -u as
# "BRANCH<junk>: unbound variable". bash -n cannot see it — it is a runtime
# failure, and this kit is full of prose-y echoes with ellipses and em dashes.
if LC_ALL=C grep -n '\$[A-Za-z_][A-Za-z0-9_]*[^ -~]' \
     "$KIT"/bin/canon-* "$KIT"/install.sh \
     "$KIT"/templates/repo/.claude/hooks/*.sh 2>/dev/null; then
  bad "no unbraced \$VAR before a multibyte char" "brace it: \${VAR}…"
else
  ok "no unbraced \$VAR before a multibyte char"
fi

# ---------------------------------------------------------------------------
section "vault scaffold"
SB="$(mktemp -d)"; V="$SB/vault"; R="$SB/repo"
"$KIT/bin/canon-init-vault" "$V" >/dev/null 2>&1
is "creates the router"        "$([ -f "$V/Vision/Agent Router.md" ] && echo y)" "y"
is "creates 10 note templates" "$(find "$V/Templates" -name '*.md' | wc -l | tr -d ' ')" "10"
is "gitkeeps every folder"    "$(find "$V" -name .gitkeep | wc -l | tr -d ' ')" "13"
is "ships .canon-owners"      "$([ -f "$V/.canon-owners" ] && echo y)" "y"
is "ships a self-bootstrap"   "$([ -x "$V/.canon/bootstrap.sh" ] && echo y)" "y"
missing_tools=""
for t in canon-scan canon-guard canon-path canon-install-vault-hooks; do
  [ -x "$V/.canon/$t" ] || missing_tools="$missing_tools $t"
done
is "vendors its own tooling"  "${missing_tools:-none}" "none"

# every folder the router advertises must exist
missing=""
for d in Vision Projects Clients Decisions Reference Sessions Specs Handoffs Outputs Sources Templates; do
  [ -d "$V/$d" ] || missing="$missing $d"
done
is "all advertised folders exist" "${missing:-none}" "none"

# re-run must not clobber
echo "EDITED" > "$V/Vision/Agent Router.md"
"$KIT/bin/canon-init-vault" "$V" >/dev/null 2>&1
is "re-run is non-destructive" "$(cat "$V/Vision/Agent Router.md")" "EDITED"
"$KIT/bin/canon-init-vault" "$V" >/dev/null 2>&1   # restore-ish; content stays EDITED

cd "$V" && git_q add -A >/dev/null && git_q commit -qm init >/dev/null
git config user.email t@example.com; git config user.name Test

# ---------------------------------------------------------------------------
section "path resolution"
mkdir -p "$R" && cd "$R" && git init -q && git config user.email t@example.com && git config user.name Test
"$KIT/install.sh" "$R" --vault "$V" >/dev/null 2>&1
RES="$R/.claude/hooks/canon-path"
is "resolves via .canon marker" "$("$RES" 2>/dev/null | xargs -I{} sh -c 'cd {} && pwd -P')" "$(cd "$V" && pwd -P)"
is "CANON_HOME wins"            "$(CANON_HOME=/tmp "$RES" 2>/dev/null)" "$(cd /tmp && pwd -P)"
"$RES" >/dev/null 2>&1; is "exit 0 when configured" "$?" "0"
CANON_HOME=/nonexistent "$RES" >/dev/null 2>&1
is "invalid CANON_HOME fails, no fallback" "$?" "1"

# ---------------------------------------------------------------------------
section "install is non-destructive"
R2="$SB/repo2"; mkdir -p "$R2/.claude"; cd "$R2" || exit 1; git init -q
printf '# Mine\n\nnpm test\n' > CLAUDE.md
printf '{"hooks":{"PostToolUse":[{"matcher":"Edit","hooks":[{"type":"command","command":"echo keep-me"}]}]},"permissions":{"allow":["Bash(npm test)"]}}\n' > .claude/settings.json
"$KIT/install.sh" "$R2" --vault "$V" >/dev/null 2>&1
S="$R2/.claude/settings.json"
has "preserves existing hook" "$(cat "$S")" "keep-me"
has "preserves existing allow" "$(cat "$S")" "Bash(npm test)"
has "adds our SessionStart"    "$(cat "$S")" "session-start.sh"
has "preserves CLAUDE.md body" "$(cat CLAUDE.md)" "npm test"
has "also writes AGENTS.md"    "$(cat AGENTS.md 2>/dev/null)" "Shared knowledge vault"
is  "installs cursor rules"    "$([ -f "$R2/.cursor/rules/knowledge-vault.mdc" ] && echo y)" "y"
CB="$(grep -A200 'canon:knowledge-vault' CLAUDE.md | tail -n +2)"
AB="$(grep -A200 'canon:knowledge-vault' AGENTS.md | tail -n +2)"
is  "CLAUDE.md and AGENTS.md blocks are identical" "$([ "$CB" = "$AB" ] && echo same || echo DRIFTED)" "same"
L1="$(wc -l < CLAUDE.md)"; H1="$(python3 -c "
import json;d=json.load(open('$S'));print(sum(len(g['hooks']) for e in d['hooks'].values() for g in e))")"
"$KIT/install.sh" "$R2" --vault "$V" >/dev/null 2>&1
is "re-install does not duplicate CLAUDE.md" "$(wc -l < CLAUDE.md)" "$L1"
is "re-install does not duplicate hooks" "$(python3 -c "
import json;d=json.load(open('$S'));print(sum(len(g['hooks']) for e in d['hooks'].values() for g in e))")" "$H1"

# ---------------------------------------------------------------------------
section "SessionStart hook"
OUT="$(CLAUDE_PROJECT_DIR="$R" CANON_HOME="$V" bash "$R/.claude/hooks/session-start.sh" 2>/dev/null)"
python3 -c "
import json,sys
d=json.loads('''$OUT'''.replace(chr(10),' ')) if False else json.loads(sys.stdin.read())
o=d['hookSpecificOutput']
assert o['hookEventName']=='SessionStart', o
assert len(o['additionalContext'])<10000, len(o['additionalContext'])
" <<< "$OUT" 2>/dev/null && ok "emits valid JSON under the 10k cap" || bad "SessionStart JSON invalid or oversized"
has "names the vault path" "$OUT" "$(cd "$V" && pwd -P)"

OUT2="$(CANON_HOME=/nonexistent CLAUDE_PROJECT_DIR="$R" bash "$R/.claude/hooks/session-start.sh" 2>/dev/null)"
has "diagnoses a stale CANON_HOME" "$OUT2" "MISCONFIGURED"

# ---------------------------------------------------------------------------
section "Stop hook"
export CANON_HOME="$V"
GUARDDIR="${TMPDIR:-/tmp}/canon-hooks"; rm -rf "$GUARDDIR"
SEC="$R/.claude/hooks/session-end-check.sh"
stop() { CLAUDE_PROJECT_DIR="$R" bash "$SEC" <<< "{\"session_id\":\"$1\"}" 2>/dev/null; }

# Commit the install first — the documented workflow is to commit .claude/ and
# CLAUDE.md so teammates inherit them. Without this the repo has the installer's
# own files uncommitted, which correctly reads as "work happened".
cd "$R" && git_q add -A >/dev/null 2>&1 && git_q commit -qm "install canon" >/dev/null 2>&1

# Put the vault in step first. The hook now checks sync status before the
# repo-changes gate, so "silent" only means anything once there is nothing to say.
git_q -C "$V" add -A >/dev/null 2>&1; git_q -C "$V" commit -qm base >/dev/null 2>&1
: > "$V/.git/FETCH_HEAD"
is "silent on a clean tree, vault in step" "$(stop s1)" ""

# Clean repo, unshared vault work: worth saying, but never worth demanding a
# session note for — this session did not change any code.
echo stray > "$V/Projects/stray.md"
OUTV="$(stop s1b)"
# Asserted on behaviour, not on wording — the prose here gets revised, the
# contract does not: say something, name the command, demand nothing.
has "flags unshared vault work on a clean tree" "$OUTV" "systemMessage"
has "and names the command to fix it"           "$OUTV" "canon-sync"
case "$OUTV" in *"no note was written"*) bad "demands no note on a clean tree" ;; *) ok "demands no note on a clean tree" ;; esac
git_q -C "$V" add -A >/dev/null 2>&1; git_q -C "$V" commit -qm stray >/dev/null 2>&1

cd "$R" || exit 1
echo change > work.txt
has "reminds when nothing was written" "$(stop s2)" "systemMessage"
is "fires once per session" "$(stop s2)" ""
printf -- '---\ntype: session\n---\n# n\n' > "$V/Sessions/note.md"

# The note exists but is still on this laptop. Writing it and sharing it are two
# different failures; the hook must still say something, and must not block.
OUTN="$(stop s4)"
# This vault has no remote, so "not shared until it is pushed" would be false and
# --push unreachable. It must still nudge — the work is unsaved either way.
has "nudges when the note is unsaved"  "$OUTN" "unsaved work"
has "and the solo advice is reachable" "$OUTN" "no remote yet"
case "$OUTN" in *--push*) bad "solo nudge does not mention --push" ;; *) ok "solo nudge does not mention --push" ;; esac
case "$OUTN" in *'"decision"'*) bad "the unshared nudge never blocks" ;; *) ok "the unshared nudge never blocks" ;; esac

# With a remote, the team framing and the push command both come back.
git_q -C "$V" remote add origin /tmp/canon-test-remote.git
OUTP="$(stop s4b)"  # a session id nothing else uses — the guard is per session
has "with a remote, says out of step with the team" "$OUTP" "out of step with the team"
has "and suggests the push command"                 "$OUTP" "canon-sync --push"
git_q -C "$V" remote remove origin

# Note written AND shared — the fully-good session. Silence is the whole point.
git_q -C "$V" add -A >/dev/null 2>&1; git_q -C "$V" commit -qm notes >/dev/null 2>&1
: > "$V/.git/FETCH_HEAD"
is "silent once a note exists and is shared" "$(stop s5)" ""
rm -f "$V/Sessions/note.md"
has "block mode emits a decision" "$(CANON_ENFORCE_SESSION_NOTE=block CLAUDE_PROJECT_DIR="$R" bash "$SEC" <<< '{"session_id":"s5"}' 2>/dev/null)" '"block"'
is "off mode is silent" "$(CANON_ENFORCE_SESSION_NOTE=off CLAUDE_PROJECT_DIR="$R" bash "$SEC" <<< '{"session_id":"s6"}' 2>/dev/null)" ""

# ---------------------------------------------------------------------------
section "the secret gate"
"$KIT/bin/canon-install-vault-hooks" "$V" >/dev/null 2>&1
cd "$V" && git_q add -A >/dev/null && git_q commit -qm tools >/dev/null
is "pre-commit hook installed" "$([ -x "$V/.git/hooks/pre-commit" ] && echo y)" "y"

printf -- '---\ntype: session\n---\nChanged `api/auth.ts:42`.\n' > "$V/Sessions/clean.md"
"$KIT/bin/canon-sync" -m "clean" >/dev/null 2>&1
is "clean note commits" "$?" "0"

for pair in "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789:Anthropic" \
            "AKIA1234567890ABCDEF:AWS" \
            "ghp_aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789:GitHub" \
            "postgres://u:hunter2@db.example.com/x:URL" \
            "123-45-6789:SSN" \
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abc123:JWT"; do
  secret="${pair%:*}"; label="${pair##*:}"
  printf 'note %s here\n' "$secret" > "$V/Sessions/leak.md"
  cd "$V" && git add -A >/dev/null 2>&1
  if "$V/.canon/canon-scan" "$V" >/dev/null 2>&1; then bad "detects $label"; else ok "detects $label"; fi
  git reset -q
done
rm -f "$V/Sessions/leak.md"

# Conflict markers must be caught. This is the likeliest way a git-synced vault
# gets quietly damaged: a conflict is resolved by hand, the markers render as
# ordinary text in the editor, and they get committed into the note.
printf -- '# n\n<<<<<<< HEAD\nmine\n=======\ntheirs\n>>>>>>> branch\n' > "$V/Sessions/conflict.md"
cd "$V" && git add -A >/dev/null 2>&1
"$V/.canon/canon-scan" "$V" >/dev/null 2>&1
is "catches merge conflict markers" "$?" "1"
git reset -q; rm -f "$V/Sessions/conflict.md"

# ...but a run of = or - signs is a legitimate markdown setext heading underline.
printf -- 'A Heading\n=========\n\nprose\n\nSub\n---------\n' > "$V/Sessions/setext.md"
cd "$V" && git add -A >/dev/null 2>&1
"$V/.canon/canon-scan" "$V" >/dev/null 2>&1
is "allows markdown setext underlines" "$?" "0"
git reset -q; rm -f "$V/Sessions/setext.md"

# the scanner must not flag its own source
cd "$V" && git add -A >/dev/null 2>&1
"$V/.canon/canon-scan" "$V" >/dev/null 2>&1
is "does not flag its own source" "$?" "0"

# committed path exclusion must work (shared, not per-machine)
printf 'AKIA1234567890ABCDEF\n' > "$V/Reference/vendor-doc.md"
cd "$V" && git add -A >/dev/null 2>&1
"$V/.canon/canon-scan" "$V" >/dev/null 2>&1; before=$?
printf '(^|/)Reference/vendor-doc\\.md$\n' > "$V/.canon-scan-exclude"
git add -A >/dev/null 2>&1
"$V/.canon/canon-scan" "$V" >/dev/null 2>&1; after=$?
is "flags a vendored token by default" "$before" "1"
is ".canon-scan-exclude suppresses it" "$after" "0"
git reset -q; rm -f "$V/Reference/vendor-doc.md" "$V/.canon-scan-exclude"

# raw git commit is gated too
printf 'AKIA1234567890ABCDEF\n' > "$V/Sessions/sneak.md"
cd "$V" && git add -A >/dev/null 2>&1
git_q commit -qm sneak >/dev/null 2>&1
is "plain git commit is blocked" "$?" "1"
git reset -q; rm -f "$V/Sessions/sneak.md"

# ---------------------------------------------------------------------------
section "auto-pull is safe under an open editor"
# A dirty tree means someone is mid-edit, and those are exactly the files an
# editor is holding in memory. The hook must not touch git at all.
cd "$V" && git_q commit -qam "settle" >/dev/null 2>&1
printf 'mid-edit\n' > "$V/Projects/dirty.md"
HEAD_BEFORE="$(git -C "$V" rev-parse HEAD)"
CANON_AUTOPULL=1 CLAUDE_PROJECT_DIR="$R" bash "$R/.claude/hooks/session-start.sh" >/dev/null 2>&1
is "dirty tree: HEAD unchanged"      "$(git -C "$V" rev-parse HEAD)" "$HEAD_BEFORE"
is "dirty tree: local edit intact"   "$(cat "$V/Projects/dirty.md")" "mid-edit"
rm -f "$V/Projects/dirty.md"

# The unattended pull must be a fast-forward: it cannot rewrite local commits,
# cannot leave a half-finished rebase, and cannot write conflict markers.
if grep -q -- "--ff-only" "$R/.claude/hooks/session-start.sh"; then
  ok "hook pulls with --ff-only"; else bad "hook is not using --ff-only"; fi
if grep -q -- "pull --rebase" "$R/.claude/hooks/session-start.sh"; then
  bad "hook still rebases unattended"; else ok "hook never rebases unattended"; fi

# ---------------------------------------------------------------------------
section "an existing pre-commit hook survives install"
V2="$SB/vault2"
"$KIT/bin/canon-init-vault" "$V2" >/dev/null 2>&1
cd "$V2" && git_q add -A >/dev/null && git_q commit -qm init >/dev/null
git config user.email t@example.com; git config user.name Test
# a pre-existing check the repo already relied on
printf '#!/usr/bin/env bash\necho "PRIOR HOOK RAN"\nexit 0\n' > "$V2/.git/hooks/pre-commit"
chmod +x "$V2/.git/hooks/pre-commit"
"$KIT/bin/canon-install-vault-hooks" "$V2" >/dev/null 2>&1
is "prior hook is chained, not deleted" "$([ -x "$V2/.git/hooks/pre-commit.canon-chained" ] && echo y)" "y"
nbak=0
for f in "$V2/.git/hooks/"pre-commit.bak.*; do [ -e "$f" ] && nbak=$((nbak+1)); done
is "no redundant .bak duplicate"        "$nbak" "0"
# re-running must not overwrite the already-chained hook with our own
"$KIT/bin/canon-install-vault-hooks" "$V2" >/dev/null 2>&1
if grep -q 'canon-scan' "$V2/.git/hooks/pre-commit.canon-chained" 2>/dev/null; then
  bad "re-install does not chain our own hook"; else ok "re-install does not chain our own hook"; fi
printf -- '---\ntype: session\n---\nok\n' > "$V2/Sessions/a.md"
cd "$V2" && git add -A >/dev/null 2>&1
OUTH="$(git_q commit -m "chained" 2>&1)"
has "prior hook still executes"  "$OUTH" "PRIOR HOOK RAN"
has "canon checks also execute"  "$OUTH" "canon-scan"

# a failing prior hook must veto the commit before canon's checks run
printf '#!/usr/bin/env bash\necho "PRIOR SAYS NO"\nexit 1\n' > "$V2/.git/hooks/pre-commit.canon-chained"
chmod +x "$V2/.git/hooks/pre-commit.canon-chained"
printf -- 'x\n' > "$V2/Sessions/b.md"; git add -A >/dev/null 2>&1
git_q commit -qm "should be vetoed" >/dev/null 2>&1
is "failing prior hook vetoes the commit" "$?" "1"
git reset -q; cd "$V" || exit 1

# A repo with core.hooksPath set (husky, pre-commit framework, shared hooks dir)
# makes git ignore .git/hooks completely. Installing there = a silently inert
# gate, which is worse than none because you believe you are covered.
V3="$SB/vault3"
"$KIT/bin/canon-init-vault" "$V3" >/dev/null 2>&1
cd "$V3" || exit 1
git_q add -A >/dev/null && git_q commit -qm init >/dev/null
git config user.email t@example.com; git config user.name Test
mkdir -p "$V3/myhooks"; git config core.hooksPath myhooks
"$KIT/bin/canon-install-vault-hooks" "$V3" >/dev/null 2>&1
is "installs into core.hooksPath, not .git/hooks" "$([ -x "$V3/myhooks/pre-commit" ] && echo y)" "y"
is "does NOT write the ignored .git/hooks path"   "$([ -f "$V3/.git/hooks/pre-commit" ] && echo wrote || echo clean)" "clean"
printf 'AKIA1234567890ABCDEF\n' > "$V3/Sessions/leak.md"
git add -A >/dev/null 2>&1
git_q commit -qm "must be blocked" >/dev/null 2>&1
is "gate actually fires under core.hooksPath" "$?" "1"
git reset -q; cd "$V" || exit 1

section "connector safety (static)"
# Connectors are optional and need Node, so we cannot run them here. Their safety
# properties are static and MUST NOT regress: someone adding Bash "for
# convenience" turns a read-only Q&A bot into a remote shell over the vault.
CORE="$KIT/connectors/shared/agent.mjs"
VAULTMOD="$KIT/connectors/shared/vault.mjs"
MCP="$KIT/connectors/mcp/src/server.mjs"
APPS="$KIT/connectors/slack/src/app.mjs $KIT/connectors/discord/src/app.mjs $MCP"

if [ -f "$CORE" ]; then
  if command -v node >/dev/null 2>&1; then
    parse_fail=""
    for f in "$CORE" "$VAULTMOD" $APPS; do
      node --check "$f" >/dev/null 2>&1 || parse_fail="$parse_fail $(basename "$(dirname "$(dirname "$f")")")"
    done
    is "core + all connectors parse" "${parse_fail:-none}" "none"
  fi

  # The tool list lives in ONE place. Assert its exact contents.
  TOOLS="$(python3 -c "
import re
s=open('$CORE').read()
m=re.search(r'READ_ONLY_TOOLS\s*=\s*\[([^\]]*)\]', s)
print(','.join(t.strip().strip(chr(34)+chr(39)) for t in m.group(1).split(',') if t.strip()) if m else 'PARSE-FAIL')")"
  is "core tool list is read-only"  "$TOOLS" "Read,Grep,Glob"

  # And no connector may declare its own — that is how two platforms drift apart
  # and one of them quietly gains write access.
  own=0
  for f in $APPS; do
    [ -f "$f" ] && own=$((own + $(grep -c 'allowedTools:' "$f")))
  done
  is "no connector declares its own tools" "$own" "0"

  is "cwd pinned to the vault in core"     "$(grep -c 'cwd: vault' "$CORE")" "1"

  # vault.mjs must stay dependency-free, or the MCP server needs a model client it
  # does not use and the path-safety test stops being runnable without a network.
  is "vault.mjs has no external imports" "$(grep -cE '^import .* from "[^n.]' "$VAULTMOD")" "0"
  # The MCP server must expose no write tool. Not one that refuses — none at all.
  if grep -qE 'canon_(write|edit|delete|create)' "$MCP"; then
    bad "MCP server exposes a write tool"; else ok "MCP server has no write tool"; fi
  if command -v node >/dev/null 2>&1; then
    (cd "$KIT" && node test/links.test.mjs >/dev/null 2>&1) \
      && ok "markdown links and anchors resolve" \
      || bad "broken link or anchor — run: node test/links.test.mjs"
    node "$KIT/test/paths.test.mjs" >/dev/null 2>&1 \
      && ok "connector path and tool boundary holds" \
      || bad "MCP path-traversal tests FAILED — run test/paths.test.mjs"
  fi
  if grep -q "refusing to start with no allowlist" "$VAULTMOD"; then
    ok "fails closed without an allowlist"; else bad "no fail-closed allowlist check in core"; fi

  # Tokens must never be committable.
  miss=""
  for d in slack discord mcp; do
    grep -qE '^\.env$' "$KIT/connectors/$d/.gitignore" 2>/dev/null || miss="$miss $d"
  done
  is ".env gitignored in every connector" "${miss:-none}" "none"
fi

section "sync reminders"
V5="$SB/vault5"
"$KIT/bin/canon-init-vault" "$V5" >/dev/null 2>&1
cd "$V5" || exit 1; git init -q; git config user.email t@t; git config user.name Test
git add -A >/dev/null; git commit -qm init >/dev/null

is "vendors canon-status"          "$([ -x "$V5/.canon/canon-status" ] && echo y)" "y"
# NO REMOTE = SOLO, NOT BEHIND. canon-init-vault creates a repo with no remote,
# so this is the state of every vault on its first run and permanently for anyone
# working alone. Reporting "never pulled from the team" there is both false and
# unfixable — canon-sync has nothing to pull from — and the SessionStart hook tells
# the agent to raise it every session. The previous assertion here REQUIRED that
# message, so the test encoded the defect rather than catching it.
OUT0="$("$KIT/bin/canon-status" "$V5" 2>/dev/null)"
is "clean solo vault is silent"    "${OUT0:-silent}" "silent"
"$KIT/bin/canon-status" "$V5" >/dev/null 2>&1
is "and exits 0"                   "$?" "0"

# Uncommitted work is still worth saying, remote or not — but the advice must be
# reachable. Offering --push with nowhere to push reads as a broken tool.
echo scratch > "$V5/Projects/x.md"
has "flags uncommitted files"        "$("$KIT/bin/canon-status" "$V5" 2>/dev/null)" "uncommitted"
has "solo advice omits --push"       "$("$KIT/bin/canon-status" "$V5" 2>/dev/null)" "no remote yet"
lacks_push="$("$KIT/bin/canon-status" "$V5" 2>/dev/null | LC_ALL=C grep -c -- '--push')"
is "and does not mention --push"     "$lacks_push" "0"

# Give it a remote and the team signals come back.
git -C "$V5" remote add origin /tmp/canon-test-remote.git
has "with a remote, flags never pulled" "$("$KIT/bin/canon-status" "$V5" 2>/dev/null)" "never pulled"
has "and now suggests the push command" "$("$KIT/bin/canon-status" "$V5" 2>/dev/null)" "canon-sync --push"
git -C "$V5" remote remove origin
rm -f "$V5/Projects/x.md"

# A clean, freshly fetched vault must be SILENT — a reminder that always fires is
# a reminder people learn to ignore.
: > "$V5/.git/FETCH_HEAD"
OUTQ="$("$KIT/bin/canon-status" "$V5" 2>/dev/null)"
is "silent when nothing to do"     "${OUTQ:-silent}" "silent"
"$KIT/bin/canon-status" "$V5" >/dev/null 2>&1
is "exits 0 when in step"          "$?" "0"

# No network call, or a session start on a bad connection hangs.
is "makes no network call"          "$(grep -cE '^[^#]*git (-C [^ ]+ )?(fetch|ls-remote)' "$KIT/bin/canon-status")" "0"
cd "$V" || exit 1

# ---------------------------------------------------------------------------
section "provenance and trust"
V4="$SB/vault4"
"$KIT/bin/canon-init-vault" "$V4" >/dev/null 2>&1
cd "$V4" || exit 1; git init -q; git config user.email chris@example.com; git config user.name Chris

is "vendors canon-trust + canon-verify" \
   "$([ -x "$V4/.canon/canon-trust" ] && [ -x "$V4/.canon/canon-verify" ] && echo y)" "y"
# Counted against the templates present, not against a literal. The old form was
# pinned to 8 of 10 — it recorded the gap rather than catching it, and the two
# without provenance frontmatter (Handoff, Product Spec) stayed that way through
# every run.
is "EVERY template carries generated:" \
   "$(grep -L 'generated:' "$V4"/Templates/*.md | wc -l | tr -d ' ')" "0"

printf -- '---\ntype: decision\ngenerated: { by: some-agent/1, at: 2026-07-30T10:00:00Z }\n---\n# x\n' > "$V4/Decisions/a.md"
printf -- '---\ntype: reference\nverified: { by: process:ci, at: 2026-07-02T02:00:00Z }\nstale_after: 2020-01-01\n---\n# y\n' > "$V4/Reference/b.md"

T="$("$KIT/bin/canon-trust" "$V4" 2>/dev/null)"
has "reports the unverified tier"        "$T" "unverified"
has "flags an agent-written note"        "$T" "Decisions/a.md"
has "derives machine-confirmed"          "$T" "machine-confirmed"
has "flags a stale note"                 "$T" "Reference/b.md"
is  "--tier filters"                     "$("$KIT/bin/canon-trust" "$V4" --tier machine-confirmed --quiet 2>/dev/null)" "Reference/b.md"
"$KIT/bin/canon-trust" "$V4" --strict >/dev/null 2>&1
is  "--strict fails on rot"              "$?" "1"
is  "excludes Templates/ from the count" "$(printf '%s' "$T" | grep -c 'Templates/')" "0"

# canon-verify: adds, is idempotent per actor, promotes a bare mapping, never
# touches generated, and refuses a note with no frontmatter.
"$KIT/bin/canon-verify" "$V4/Decisions/a.md" >/dev/null 2>&1
is "verify adds a human entry"    "$(grep -c 'by: human:chris' "$V4/Decisions/a.md")" "1"
"$KIT/bin/canon-verify" "$V4/Decisions/a.md" >/dev/null 2>&1
is "re-verify does not duplicate" "$(grep -c 'by: human:chris' "$V4/Decisions/a.md")" "1"
"$KIT/bin/canon-verify" --actor process:ci "$V4/Decisions/a.md" >/dev/null 2>&1
is "a second actor stacks"        "$(grep -c '^  - { by:' "$V4/Decisions/a.md")" "2"
is "never writes a broken one-liner" "$(grep -c '^verified:  ' "$V4/Decisions/a.md")" "0"
is "leaves generated alone"       "$(grep -c 'by: some-agent/1' "$V4/Decisions/a.md")" "1"
has "tier becomes human-reviewed" "$("$KIT/bin/canon-trust" "$V4" --tier human-reviewed --quiet 2>/dev/null)" "Decisions/a.md"
"$KIT/bin/canon-verify" "$V4/Reference/b.md" >/dev/null 2>&1
is "promotes a bare mapping to a list" "$(grep -c '^  - { by:' "$V4/Reference/b.md")" "2"
printf '# no frontmatter\n' > "$V4/Projects/none.md"
"$KIT/bin/canon-verify" "$V4/Projects/none.md" >/dev/null 2>&1
is "refuses a note with no frontmatter" "$?" "1"
cd "$V" || exit 1

# ---------------------------------------------------------------------------
section "ownership guard"
cat > "$V/.canon-owners" <<'EOF'
Vision/**      lead@example.com
Sessions/**    *
EOF
cd "$V" && git add -A >/dev/null 2>&1 && git_q commit -qm owners >/dev/null 2>&1

echo "edit" >> "$V/Vision/How We Work.md"
git add -A >/dev/null 2>&1
G="$V/.canon/canon-guard"
OUTG="$(CANON_GUARD=warn "$G" "$V" 2>&1)"; rc=$?
is "warn mode allows the commit" "$rc" "0"
has "warn mode names the owner" "$OUTG" "lead@example.com"
CANON_GUARD=block "$G" "$V" >/dev/null 2>&1
is "block mode refuses" "$?" "1"
CANON_GUARD=off "$G" "$V" >/dev/null 2>&1
is "off mode is silent" "$?" "0"
git reset -q; cd "$V" && git checkout -- "Vision/How We Work.md" 2>/dev/null

printf -- '---\ntype: session\n---\nmine\n' > "$V/Sessions/ok.md"
git add -A >/dev/null 2>&1
CANON_GUARD=block "$G" "$V" >/dev/null 2>&1
is "open paths are unrestricted" "$?" "0"
git reset -q

# owner may edit their own governed path
git config user.email lead@example.com
echo "edit" >> "$V/Vision/How We Work.md"; git add -A >/dev/null 2>&1
CANON_GUARD=block "$G" "$V" >/dev/null 2>&1
is "the owner may edit it" "$?" "0"
git config user.email t@example.com
git reset -q

# ---------------------------------------------------------------------------
section "plugin packaging"
# Claude Code parses these before it will show the plugin at all, so a typo here
# is invisible until someone tries to install and gets nothing.
python3 -c "import json;json.load(open('$KIT/.claude-plugin/plugin.json'))" 2>/dev/null \
  && ok "plugin.json is valid JSON" || bad "plugin.json is invalid JSON"
python3 -c "import json;json.load(open('$KIT/.claude-plugin/marketplace.json'))" 2>/dev/null \
  && ok "marketplace.json is valid JSON" || bad "marketplace.json is invalid JSON"
python3 -c "import json;json.load(open('$KIT/hooks/hooks.json'))" 2>/dev/null \
  && ok "hooks.json is valid JSON" || bad "hooks.json is invalid JSON"

is "plugin version tracks VERSION" \
  "$(python3 -c "import json;print(json.load(open('$KIT/.claude-plugin/plugin.json'))['version'])" 2>/dev/null)" \
  "$(cat "$KIT/VERSION")"
is "marketplace lists the plugin" \
  "$(python3 -c "import json;print(json.load(open('$KIT/.claude-plugin/marketplace.json'))['plugins'][0]['name'])" 2>/dev/null)" \
  "canon"

# Every command the plugin hooks references must exist at the path it names,
# resolved from the plugin root. A hooks.json pointing at a moved script fails
# silently at session start, which is the worst place for it.
missing_hookfiles=""
for rel in $(python3 -c "
import json,re
d=json.load(open('$KIT/hooks/hooks.json'))
for ev in d['hooks'].values():
    for g in ev:
        for h in g['hooks']:
            m=re.search(r'\\\$\{CLAUDE_PLUGIN_ROOT\}/([^\"]+)', h['command'])
            if m: print(m.group(1))
" 2>/dev/null); do
  [ -f "$KIT/$rel" ] || missing_hookfiles="$missing_hookfiles $rel"
done
is "hooks.json points at files that exist" "${missing_hookfiles:-none}" "none"

# The same hook script must work whether canon was installed into a repo or added
# as a plugin. Assert the plugin-root fallback is present in both, because losing
# it breaks plugin mode without breaking any other test.
missing_fallback=""
for f in session-start.sh session-end-check.sh; do
  LC_ALL=C grep -q 'CLAUDE_PLUGIN_ROOT' "$KIT/templates/repo/.claude/hooks/$f" \
    || missing_fallback="$missing_fallback $f"
done
is "hooks resolve tools from the plugin root too" "${missing_fallback:-none}" "none"

# Plugin mode: no repo copy, nothing on PATH, only CLAUDE_PLUGIN_ROOT.
PLUGOUT="$(cd "$SB" && env -u CANON_HOME CLAUDE_PLUGIN_ROOT="$KIT" CANON_HOME="$V4" \
  bash "$KIT/templates/repo/.claude/hooks/session-start.sh" </dev/null 2>/dev/null)"
has "SessionStart works in plugin mode" "$PLUGOUT" "hookSpecificOutput"

missing_cmds=""
for c in canon-sync canon-status canon-setup; do
  [ -f "$KIT/commands/$c.md" ] || missing_cmds="$missing_cmds $c"
done
is "ships the slash commands" "${missing_cmds:-none}" "none"

# ---------------------------------------------------------------------------
section "Claude Desktop / Cowork bundle"
# The .mcpb is built by a script that needs node+npm, so CI cannot pack it. What
# CI CAN do is assert the manifest is coherent — which is where the mistakes are.
MB="$KIT/connectors/mcpb/manifest.json"
python3 -c "import json;json.load(open('$MB'))" 2>/dev/null \
  && ok "mcpb manifest is valid JSON" || bad "mcpb manifest is invalid JSON"

mb() { python3 -c "
import json,sys
d=json.load(open('$MB'))
for k in sys.argv[1].split('.'): d=d[k]
print(d)" "$1" 2>/dev/null; }

is "manifest version tracks VERSION"  "$(mb version)" "$(cat "$KIT/VERSION")"
is "declares the MCPB manifest spec"  "$(mb manifest_version)" "0.3"
is "declares a node server"           "$(mb server.type)" "node"
is "entry point exists in the repo"   "$([ -f "$KIT/$(mb server.entry_point)" ] && echo y)" "y"

# The whole reason this bundle beats a hand-edited config file: the user PICKS a
# folder in a dialog and it lands in CANON_HOME, which is what resolveVault reads.
is "asks the user for a vault directory" "$(mb user_config.vault_dir.type)" "directory"
is "the vault is required"               "$(mb user_config.vault_dir.required)" "True"
has "wires the pick into CANON_HOME"     "$(mb server.mcp_config.env)" 'user_config.vault_dir'
has "runs the entry point from the bundle" "$(mb server.mcp_config.args)" '__dirname'

# npm ships the version the MCP client reports in serverInfo. If it disagrees with
# the bundle, a user reporting "canon 0.1.0 is broken" sends you to the wrong code.
is "mcp package version tracks VERSION" \
  "$(python3 -c "import json;print(json.load(open('$KIT/connectors/mcp/package.json'))['version'])" 2>/dev/null)" \
  "$(cat "$KIT/VERSION")"

is "the built bundle is not committed" \
  "$(LC_ALL=C grep -q '^canon.mcpb$' "$KIT/.gitignore" && echo ignored)" "ignored"
is "build script is executable" "$([ -x "$KIT/connectors/mcpb/build.sh" ] && echo y)" "y"

# ---------------------------------------------------------------------------
section "other agent runtimes"
R3="$SB/repo3"; mkdir -p "$R3"; git init -q "$R3" 2>/dev/null
"$KIT/install.sh" "$R3" --vault "$V4" >/dev/null 2>&1
missing_rt=""
for f in CLAUDE.md AGENTS.md GEMINI.md .github/copilot-instructions.md \
         .windsurf/rules/knowledge-vault.md .clinerules/knowledge-vault.md \
         .cursor/rules/knowledge-vault.mdc; do
  [ -f "$R3/$f" ] || missing_rt="$missing_rt $f"
done
is "writes an instruction file per runtime" "${missing_rt:-none}" "none"

# Generated from ONE template, so they cannot drift. Six hand-maintained copies of
# the same instructions is six chances to disagree, silently.
drift=""
BASE="$(cat "$R3/CLAUDE.md")"
for f in AGENTS.md GEMINI.md .github/copilot-instructions.md \
         .windsurf/rules/knowledge-vault.md .clinerules/knowledge-vault.md; do
  [ "$(cat "$R3/$f")" = "$BASE" ] || drift="$drift $f"
done
is "every runtime file is byte-identical" "${drift:-none}" "none"

"$KIT/install.sh" "$R3" --vault "$V4" >/dev/null 2>&1
is "re-install does not duplicate the block" \
  "$(LC_ALL=C grep -c '<!-- canon:knowledge-vault' "$R3/GEMINI.md" | tr -d ' ')" "1"

is "--claude-only writes no extra runtimes" \
  "$(R4="$SB/repo4"; mkdir -p "$R4"; git init -q "$R4" 2>/dev/null; \
     "$KIT/install.sh" "$R4" --vault "$V4" --claude-only >/dev/null 2>&1; \
     [ -f "$R4/GEMINI.md" ] && echo present || echo absent)" "absent"

# Uninstall must not need the same flags it was installed with — nobody remembers
# them, and a tool you cannot cleanly remove is one people will not try.
"$KIT/install.sh" "$R3" --uninstall >/dev/null 2>&1
left=""
for f in GEMINI.md .github/copilot-instructions.md \
         .windsurf/rules/knowledge-vault.md .clinerules/knowledge-vault.md; do
  [ -e "$R3/$f" ] && left="$left $f"
done
is "uninstall removes every runtime file" "${left:-none}" "none"
is "and prunes the directories it created" \
  "$([ -d "$R3/.windsurf" ] || [ -d "$R3/.clinerules" ] && echo left || echo pruned)" "pruned"

# ---------------------------------------------------------------------------
section "cognitive coverage"
# The skill is prose, so what CI can check is that it is wired: discoverable by the
# plugin, writing somewhere the router advertises, and told the two things that make
# the record worth keeping — append-only, and one person per entry.
CC="$KIT/skills/cognitive-coverage/SKILL.md"
is "ships the skill"             "$([ -f "$CC" ] && echo y)" "y"
is "ships the note template"     "$([ -f "$KIT/templates/vault/Templates/Cognitive Coverage.md" ] && echo y)" "y"

# Skills are matched on their description, so a skill nobody can trigger is inert.
has "frontmatter names the skill"  "$(sed -n '1,6p' "$CC")" "name: cognitive-coverage"
has "description carries triggers" "$(sed -n '1,6p' "$CC")" "quiz me"

# The honesty rules are the whole feature. A quiz everyone passes is worse than none.
has "refuses to grade generously"  "$(cat "$CC")" "worse than no quiz"
has "treats I-do-not-know as a gap" "$(cat "$CC")" "never a partial"
has "bans a single averaged score" "$(cat "$CC")" "single number hides it"
has "requires a surprising question" "$(cat "$CC")" "surprising"

# Append-only, or the history — the actual value — is destroyed on the second run.
has "never overwrites an entry"    "$(cat "$CC")" "never overwrite"
has "records the questions asked"  "$(cat "$CC")" "measures memory"
has "one person per entry"         "$(cat "$CC")" "One person at a time"

# Routed, or agents never find it.
has "router advertises the folder" "$(cat "$KIT/templates/vault/Vision/Agent Router.md")" "Reference/Cognitive Coverage/"
missing_cc=""
for f in "$R2/.claude/rules/knowledge-vault.md" "$R2/.cursor/rules/knowledge-vault.mdc"; do
  LC_ALL=C grep -q "Cognitive Coverage" "$f" 2>/dev/null || missing_cc="$missing_cc $(basename "$f")"
done
is "BOTH rules files mention cognitive coverage" "${missing_cc:-none}" "none"

# It stores a result, against the kit's derived-never-stored rule, so it must say why.
has "justifies storing the result" "$(cat "$CC")" "cannot be recomputed"

# ---------------------------------------------------------------------------
section "code index"
# The skill fronts a separate tool, so what CI can check is that it is wired and that
# it degrades: an agent without the MCP server must still get an answer, and must not
# install an indexer over every checkout on the machine without asking.
CI_SK="$KIT/skills/code-index/SKILL.md"
is "ships the skill"                "$([ -f "$CI_SK" ] && echo y)" "y"
has "frontmatter names the skill"   "$(sed -n '1,6p' "$CI_SK")" "name: code-index"
has "description carries triggers"  "$(sed -n '1,6p' "$CI_SK")" "who calls X"
has "falls back when not installed" "$(cat "$CI_SK")" "use grep"
has "never installs on its own"     "$(cat "$CI_SK")" "Do not install it yourself"
has "flags unmerged hits"           "$(cat "$CI_SK")" "BRANCH ONLY"
has "plugin advertises it"          "$(cat "$KIT/.claude-plugin/plugin.json")" "code-index"
missing_ci=""
for f in "$R2/.claude/rules/knowledge-vault.md" "$R2/.cursor/rules/knowledge-vault.mdc"; do
  LC_ALL=C grep -q "code-index" "$f" 2>/dev/null || missing_ci="$missing_ci $(basename "$f")"
done
is "BOTH rules files mention code-index" "${missing_ci:-none}" "none"

# ---------------------------------------------------------------------------
section "house voice"
# The reference files are prose, so what CI can check is that they are WIRED: every
# template points at one, every one is reachable from the skill, and none of the
# pointers dangle. A registry entry only declares — the pointer is the thing that has
# to resolve, and a dead pointer is invisible until somebody follows it.
HV="$KIT/skills/house-voice/SKILL.md"
HVR="$KIT/skills/house-voice/references"
is "ships the skill" "$([ -f "$HV" ] && echo y)" "y"

# Skills are matched on their description, so a skill nobody can trigger is inert.
has "frontmatter names the skill"  "$(sed -n '1,6p' "$HV")" "name: house-voice"
has "description carries triggers" "$(sed -n '1,6p' "$HV")" "product spec"
has "description names more types" "$(sed -n '1,6p' "$HV")" "postmortem"

# One reference file per note template, plus the vision/strategy genre, which has no
# template of its own and is exactly the genre people wrongly write as a spec.
is "one reference file per doc type" \
   "$(find "$HVR" -name '*.md' | wc -l | tr -d ' ')" "22"
is "covers the strategy genre" "$([ -f "$HVR/strategy-narrative.md" ] && echo y)" "y"

# The six-part shape is what makes the files interchangeable. A file missing a part is
# still readable, which is why nothing else would catch it.
missing_part=""
for f in "$HVR"/*.md; do
  for part in "## Write it like" "## Why them" "## Do not write it like" \
              "## The moves" "## Go read" "## Before saving"; do
    LC_ALL=C grep -q "^$part" "$f" || missing_part="$missing_part $(basename "$f"):${part##* }"
  done
done
is "every reference file has all six parts" "${missing_part:-none}" "none"

# The anti-model does more work than the exemplar — it names the failure the writer is
# otherwise about to commit. A file that lost it has lost the teaching half.
short_anti=""
for f in "$HVR"/*.md; do
  n="$(awk '/^## Do not write it like/{g=1;next} /^## The moves/{g=0} g' "$f" | wc -w | tr -d ' ')"
  [ "$n" -ge 60 ] || short_anti="$short_anti $(basename "$f"):${n}w"
done
is "every anti-model is argued, not named" "${short_anti:-none}" "none"

# Five pre-save checks, answered literally on the draft. Fewer means the check was
# trimmed rather than written.
thin_check=""
for f in "$HVR"/*.md; do
  n="$(awk '/^## Before saving/{g=1;next} g' "$f" | LC_ALL=C grep -c '^[1-9]\.')"
  [ "$n" -eq 5 ] || thin_check="$thin_check $(basename "$f"):${n}"
done
is "every file ends in five checks" "${thin_check:-none}" "none"

# WIRING, BOTH WAYS. Every template points at a reference file that exists, and every
# reference file is reachable from the skill's table. Either direction alone passes
# while the feature is unusable.
dangling=""
pointed=""
for t in "$KIT"/templates/vault/Templates/*.md "$KIT"/templates/packs/*/Templates/*.md; do
  ref="$(LC_ALL=C sed -n 's|.*skills/house-voice/references/\([a-z-]*\.md\).*|\1|p' "$t" | head -1)"
  if [ -z "$ref" ]; then
    dangling="$dangling $(basename "$t"):no-pointer"
  elif [ ! -f "$HVR/$ref" ]; then
    dangling="$dangling $(basename "$t"):$ref"
  else
    pointed="$pointed $ref"
  fi
done
is "every template points at a real reference file" "${dangling:-none}" "none"

unreachable=""
for f in "$HVR"/*.md; do
  LC_ALL=C grep -q "references/$(basename "$f")" "$HV" || unreachable="$unreachable $(basename "$f")"
done
is "every reference file is reachable from the skill" "${unreachable:-none}" "none"

# The team's own note overrides the shipped defaults, and the skill has to say so or
# nobody will ever write one.
has "skill defers to the vault note" "$(cat "$HV")" "Reference/Writing/House Voice.md"
has "skill states the selection rule" "$(cat "$HV")" "Not fame"
has "skill warns against costume"     "$(cat "$HV")" "Costume"

# Seeded into a real scaffolded vault, or the override note is theory.
is "scaffolds House Voice into a vault" \
   "$([ -f "$V/Reference/Writing/House Voice.md" ] && echo y)" "y"
is "scaffolds the document ladder" \
   "$([ -f "$V/Reference/Writing/Choosing a Document.md" ] && echo y)" "y"

# Routed, or agents never find it.
has "router advertises the folder" \
    "$(cat "$KIT/templates/vault/Vision/Agent Router.md")" "Reference/Writing/"
has "How We Work carries the doctrine" \
    "$(cat "$KIT/templates/vault/Vision/How We Work.md")" "How our documents read"

# The vault router is not the only place agents look. An agent working inside a CODE
# repo loads the path-scoped rules, never the vault's router — so a feature wired only
# into the vault is invisible exactly where most work happens. Every other canon
# feature has a bullet in both files; this one shipped without either.
missing_hv=""
for f in "$R2/.claude/rules/knowledge-vault.md" "$R2/.cursor/rules/knowledge-vault.mdc"; do
  LC_ALL=C grep -q "Reference/Writing" "$f" 2>/dev/null || missing_hv="$missing_hv $(basename "$f")"
done
is "BOTH rules files mention house voice" "${missing_hv:-none}" "none"

# ---------------------------------------------------------------------------
section "feature wiring"
# THE ASSERTION THAT SHOULD HAVE EXISTED FIRST. A feature has to reach six
# surfaces, and every one of them shipped reaching a different subset:
# cognitive coverage never reached agent-instructions.md, house voice reached
# neither rules file, template packs reached nothing an agent reads. Nothing
# failed, because each surface was only ever checked one at a time.
#
# agent-instructions.md is the one that matters most: install.sh writes it into
# ALL SEVEN runtime files, so anything absent there is invisible to Gemini,
# Copilot, Windsurf, Cline and AGENTS.md — every runtime except Claude and Cursor.
ROUTER_T="$KIT/templates/vault/Vision/Agent Router.md"
HWW_T="$KIT/templates/vault/Vision/How We Work.md"
CRUL="$KIT/templates/repo/.claude/rules/knowledge-vault.md"
XRUL="$KIT/templates/repo/.cursor/rules/knowledge-vault.mdc"
AINS="$KIT/templates/repo/agent-instructions.md"

unwired=""
for feature in "Reference/Design/" "Reference/Testing/" "Reference/Writing/" "Reference/Cognitive Coverage/"; do
  for surface in "$ROUTER_T" "$CRUL" "$XRUL" "$AINS"; do
    LC_ALL=C grep -qF "$feature" "$surface" \
      || unwired="$unwired ${feature%/}->$(basename "$surface")"
  done
done
is "every vault surface is wired into every agent-facing file" "${unwired:-none}" "none"

# How We Work is the human reference; a feature missing there is one nobody can
# read the reasoning for.
undocumented=""
for feature in "Reference/Design/" "Reference/Testing/" "Reference/Writing/" "Reference/Cognitive Coverage/"; do
  LC_ALL=C grep -qF "$feature" "$HWW_T" || undocumented="$undocumented ${feature%/}"
done
is "and explained in How We Work" "${undocumented:-none}" "none"

# A template that files into a folder nothing creates sends notes nowhere. The
# Design Critique template shipped pointing at `Reviews/`, which canon-init-vault
# does not scaffold, no .gitkeep covers, and which appears in no other file — so a
# teammate cloning the vault would not even have the directory.
SCAFFOLDED="Vision Projects Clients Decisions Reference Sessions Specs Handoffs Outputs Sources Templates Attachments _Inbox"
badpath=""
for t in "$KIT"/templates/vault/Templates/*.md "$KIT"/templates/packs/*/Templates/*.md; do
  dest="$(LC_ALL=C sed -n 's|^File as: \([A-Za-z_][A-Za-z0-9_]*\)/.*|\1|p' "$t" | head -1)"
  [ -n "$dest" ] || { badpath="$badpath $(basename "$t"):no-File-as"; continue; }
  case " $SCAFFOLDED " in *" $dest "*) : ;; *) badpath="$badpath $(basename "$t"):$dest" ;; esac
done
is "every template files into a folder canon creates" "${badpath:-none}" "none"

# House Voice is an index note and index notes are read in full.
HVL="$(wc -l < "$V/Reference/Writing/House Voice.md" | tr -d ' ')"
if [ "$HVL" -le 200 ]; then ok "House Voice is within the index budget ($HVL lines)"
else bad "House Voice is within the index budget" "$HVL lines > 200"; fi

# ---------------------------------------------------------------------------
section "template packs"
# The core set has to be right for every team, so everything else is asked for. What
# CI can check is the two properties that make that safe: add never destroys, and
# remove only reclaims what it shipped.
PK="$KIT/bin/canon-pack"
is "ships canon-pack" "$([ -x "$PK" ] && echo y)" "y"
is "three packs" "$(find "$KIT/templates/packs" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" "3"

# Every pack needs the one-line description canon-pack list prints, or the catalogue
# is a list of names nobody can choose from.
nodesc=""
for d in "$KIT"/templates/packs/*/; do
  [ -f "$d/pack.md" ] && LC_ALL=C grep -q '^> ' "$d/pack.md" || nodesc="$nodesc $(basename "$d")"
done
is "every pack describes itself" "${nodesc:-none}" "none"

V9="$SB/vault9"; "$KIT/bin/canon-init-vault" "$V9" >/dev/null 2>&1
CORE="$(find "$V9/Templates" -name '*.md' | wc -l | tr -d ' ')"

# THE REGRESSION GUARD FOR THE WHOLE IDEA. A bare init must not gain a pack template;
# if packs ever leak into the core, every vault silently grows and the reason packs
# exist is gone.
is "a bare init installs no packs" "$CORE" "10"

"$PK" add product-ladder "$V9" >/dev/null 2>&1
is "add installs the pack" \
   "$(find "$V9/Templates" -name '*.md' | wc -l | tr -d ' ')" "14"
is "and the template is real" "$([ -f "$V9/Templates/One-pager.md" ] && echo y)" "y"

# Re-running must be safe — it is how you pick up new templates after an upgrade.
echo "MINE" >> "$V9/Templates/One-pager.md"
"$PK" add product-ladder "$V9" >/dev/null 2>&1
has "add never overwrites an edit" "$(cat "$V9/Templates/One-pager.md")" "MINE"

# remove reclaims only what it shipped. Without this an `add` typo followed by a
# `remove` silently destroys somebody's note.
OUT="$("$PK" remove product-ladder "$V9" 2>&1)"
is "remove keeps the edited file" "$([ -f "$V9/Templates/One-pager.md" ] && echo y)" "y"
has "and says why it kept it"     "$OUT" "edited"
is "remove reclaims the untouched" "$([ -f "$V9/Templates/PR-FAQ.md" ] && echo n || echo y)" "y"
is "back to the core count"        "$(find "$V9/Templates" -name '*.md' | wc -l | tr -d ' ')" "11"

# --pack on init is the same code path, so it must behave identically.
VA="$SB/vaultA"; "$KIT/bin/canon-init-vault" --pack engineering --pack research-craft "$VA" >/dev/null 2>&1
is "init --pack installs both" \
   "$(find "$VA/Templates" -name '*.md' | wc -l | tr -d ' ')" "17"

# An unknown pack must fail before it announces anything, and say what exists.
BAD="$("$PK" add nosuchpack "$VA" 2>&1 || true)"
has "unknown pack names the real ones" "$BAD" "available:"
is  "and announces nothing first"      "$(printf '%s' "$BAD" | LC_ALL=C grep -c 'adding nosuchpack')" "0"

# canon-pack is NOT self-contained, so it is not vendored. A vendored copy would
# resolve an empty pack directory and report "no packs" as though that were a fact.
is "not vendored into the vault" "$([ -f "$VA/.canon/canon-pack" ] && echo n || echo y)" "y"
cp "$PK" "$VA/.canon/canon-pack"
DETACHED="$("$VA/.canon/canon-pack" list "$VA" 2>&1 || true)"
has "a detached copy refuses loudly" "$DETACHED" "no pack directory"
rm -f "$VA/.canon/canon-pack"

# Pack templates are documents too — the voice pointer has to be there, and the
# wiring assertions above walk templates/packs as well as the core.
nopointer=""
for t in "$KIT"/templates/packs/*/Templates/*.md; do
  LC_ALL=C grep -q 'skills/house-voice/references/' "$t" || nopointer="$nopointer $(basename "$t")"
done
is "every pack template carries a voice pointer" "${nopointer:-none}" "none"

has "docs explain the packs" "$(cat "$KIT/docs/PACKS.md")" "only deletes what it shipped"

# ---------------------------------------------------------------------------
section "design canon"
# The design canon is the one note type whose machine-readable half ships with a
# validator, so the template and the tool must agree on the fence names. These
# assertions are the tripwire for the failure the kit already has once: a Product
# Spec template whose fence names never matched the validator written for it.
# A fresh vault on purpose. By this point $V has had its router overwritten with
# "EDITED" by the non-destructive-rerun check and its .canon-owners rewritten by
# the ownership-guard section, so asserting file shape against it tests the
# earlier tests' leftovers rather than the templates.
V8="$SB/vault8"; "$KIT/bin/canon-init-vault" "$V8" >/dev/null 2>&1
DSY="$V8/Templates/Design System.md"
DCO="$V8/Templates/Design Component.md"
is "ships a Design System template"    "$([ -f "$DSY" ] && echo y)" "y"
is "ships a Design Component template" "$([ -f "$DCO" ] && echo y)" "y"
has "declares the design-tokens fence"     "$(cat "$DSY")" '```design-tokens'
has "declares the design-components fence" "$(cat "$DSY")" '```design-components'
has "declares the design-tools fence"      "$(cat "$DSY")" '```design-tools'
has "marks the contract frozen"            "$(cat "$DSY")" "FROZEN"

# The component note's frontmatter IS one block row. If they drift, promoting a
# row to a note silently loses fields, so assert the shared keys exist in both.
missing_keys=""
for k in figma image impl tokens status; do
  LC_ALL=C grep -q "^${k}:" "$DCO" || missing_keys="$missing_keys $k"
done
is "component frontmatter carries the row keys" "${missing_keys:-none}" "none"
has "component template uses dash-form node ids" "$(cat "$DCO")" "dash-form-node-id"

# DESIGN.md is what makes a design tool target this repo's vocabulary instead of
# inventing one. It shipped as a template nothing installed.
is "does NOT write DESIGN.md by default" "$([ -e "$R2/DESIGN.md" ] && echo y || echo n)" "n"
RD="$SB/designrepo"; mkdir -p "$RD"; git -C "$RD" init -q 2>/dev/null
"$KIT/install.sh" "$RD" --vault "$V8" --design >/dev/null 2>&1
is "--design writes one"          "$([ -f "$RD/DESIGN.md" ] && echo y)" "y"
has "naming the vocabulary slot"  "$(cat "$RD/DESIGN.md")" "vocabulary-slug"
has "and pointing at the canon"   "$(cat "$RD/DESIGN.md")" "Reference/Design/"
# It becomes the user's content the moment they fill it in, so it is never
# clobbered and never removed.
printf 'MINE\n' > "$RD/DESIGN.md"
"$KIT/install.sh" "$RD" --vault "$V8" --design >/dev/null 2>&1
is "never overwrites an edited DESIGN.md" "$(cat "$RD/DESIGN.md")" "MINE"
"$KIT/install.sh" "$RD" --uninstall >/dev/null 2>&1
is "--uninstall leaves it in place"       "$(cat "$RD/DESIGN.md")" "MINE"

# The whole reason the canon can live in a vault: names, never values.
has "system template forbids token values" "$(cat "$DSY")" "Names in the vault"
missing_rules=""
for f in "$R2/.claude/rules/knowledge-vault.md" "$R2/.cursor/rules/knowledge-vault.mdc"; do
  LC_ALL=C grep -q "design-token values\|Design-token values" "$f" 2>/dev/null \
    || missing_rules="$missing_rules $(basename "$f")"
done
is "BOTH rules files ban token values" "${missing_rules:-none}" "none"

# Same discipline for the tools instruction. Six files carry a version of "read the
# design-tools block and target the vocabulary it names", and install.sh's own
# comment says six hand-maintained copies of an instruction is six chances to
# disagree, silently. Until they are generated from one source, assert they agree
# on the load-bearing words.
missing_tools=""
for f in "$R2/.claude/rules/knowledge-vault.md" "$R2/.cursor/rules/knowledge-vault.mdc"; do
  LC_ALL=C grep -q "design-tools" "$f" 2>/dev/null \
    || missing_tools="$missing_tools $(basename "$f"):block"
  LC_ALL=C grep -q "vocabulary" "$f" 2>/dev/null \
    || missing_tools="$missing_tools $(basename "$f"):vocab"
done
is "BOTH rules files name the design-tools block and the vocabulary rule" \
  "${missing_tools:-none}" "none"
# The generated runtime files inherit it from agent-instructions.md, so if the
# template loses the instruction every one of the seven loses it at once.
has "the generated instruction template carries it too" \
  "$(cat "$KIT/templates/repo/agent-instructions.md")" "design-tools"

# Router must advertise it, and must still fit the budget it advertises.
has "router routes Reference/Design"  "$(cat "$V8/Vision/Agent Router.md")" "Reference/Design/"
RL="$(wc -l < "$V8/Vision/Agent Router.md" | tr -d ' ')"
if [ "$RL" -lt 150 ]; then ok "router still under 150 lines ($RL)"; else bad "router still under 150 lines" "$RL"; fi
RB="$(wc -c < "$V8/Vision/Agent Router.md" | tr -d ' ')"
if [ "$RB" -lt 8000 ]; then ok "router still under the 8000-byte cap ($RB)"; else bad "router under 8000 bytes" "$RB"; fi

# .canon-owners is first-match-wins, so a design rule BELOW `Reference/** *` is
# dead. Assert the ordering, not merely the presence.
OWN="$V8/.canon-owners"
DL="$(LC_ALL=C grep -n 'Reference/Design/' "$OWN" | head -1 | cut -d: -f1)"
OL="$(LC_ALL=C grep -n '^Reference/\*\*' "$OWN" | head -1 | cut -d: -f1)"
if [ -n "$DL" ] && [ -n "$OL" ] && [ "$DL" -lt "$OL" ]; then
  ok "design owner rule sits above the open Reference rule"
else
  bad "design owner rule sits above the open Reference rule" "design@$DL open@$OL"
fi

# ---------------------------------------------------------------------------
section "design audit"
# A detector is only worth having if you trust it, and trust dies on false
# positives — the kit's own cautionary example is a token-parity script that
# reports 9 false results out of 26 and is therefore read by nobody. So most of
# these assertions are about what the tool must NOT report.
DA="$KIT/bin/canon-design-audit"
is "vendors canon-design-audit" "$([ -x "$V8/.canon/canon-design-audit" ] && echo y)" "y"

RP="$SB/coderepo"; mkdir -p "$RP/src/components/ui" "$RP/src/styles"
git -C "$RP" init -q 2>/dev/null
# The declared token file. It is SUPPOSED to contain literals.
printf ':root {\n  --primary: 222 47%% 11%%;\n  --background: 0 0%% 100%%;\n}\n' \
  > "$RP/src/styles/globals.css"
# A violator, plus two things that must not be flagged.
printf 'export const B = () => <button className="bg-blue-500 bg-primary" style={{color:"#ff0044"}} />\n' \
  > "$RP/src/components/ui/button.tsx"
printf '// commented out: #abcdef\nconst url = "https://x.example/#nope";\n' \
  > "$RP/src/components/ui/safe.tsx"

mkdir -p "$V8/Reference/Design"
cat > "$V8/Reference/Design/canon.md" <<'CANON'
```design-tokens
- vocabulary: demo
  source: coderepo/src/styles/globals.css
  format: hsl-triplet
  scope: ":root"
  names: [--primary, --background]
  status: canonical
```

```design-components
- slug: button
  name: Button
  vocabulary: demo
  impl: coderepo/src/components/ui/button.tsx
  tokens: [--primary]
  status: shipped
- slug: ghost
  name: Ghost
  vocabulary: demo
  impl: coderepo/src/components/ui/nope.tsx
  image: Attachments/Design/ghost--primary--default@light.png
  figma: { file: https://figma.com/design/abc?node-id=1-2&t=SESSIONTOKEN, node: 1-2 }
  status: shipped
- slug: page-header
  name: Page Header
  status: absent
```
CANON

AJ="$("$DA" --vault "$V8" --json "$RP" 2>/dev/null)"
pick() { printf '%s' "$AJ" | python3 -c "
import json,sys
d=json.load(sys.stdin); f=d['findings']
import os
q=os.environ['Q']
if q=='count': print(d['counts'].get(os.environ['R'],0))
elif q=='locs': print(' '.join(x['location'] for x in f if x['rule']==os.environ['R']))
elif q=='details': print(' | '.join(x['detail'] for x in f if x['rule']==os.environ['R']))
elif q=='cov': print(d['coverage'][os.environ['R']])
" 2>/dev/null; }

is "flags a Tailwind palette utility" "$(Q=count R=DS-PALETTE-UTILITY pick)" "1"
has "and names the utility" "$(Q=details R=DS-PALETTE-UTILITY pick)" "bg-blue-500"
has "citing repo/path:line" "$(Q=locs R=DS-PALETTE-UTILITY pick)" "coderepo/src/components/ui/button.tsx:1"
isnt "does NOT flag bg-primary" "$(Q=details R=DS-PALETTE-UTILITY pick)" "bg-primary"
is "flags a hex literal" "$(Q=count R=DS-COLOR-LITERAL pick)" "1"
isnt "does NOT flag the declared token file" "$(Q=locs R=DS-COLOR-LITERAL pick)" "coderepo/src/styles/globals.css:2"
isnt "does NOT flag a commented-out hex" "$(Q=details R=DS-COLOR-LITERAL pick)" "#abcdef"
is "reports a dead impl pointer" "$(Q=count R=DS-POINTER-DEAD pick)" "1"
is "reports a missing image" "$(Q=count R=DS-ASSET-MISSING pick)" "1"
is "rejects a pasted Figma URL with a session token" "$(Q=count R=DS-FIGMA-MALFORMED pick)" "1"
is "counts deliberately-absent components" "$(Q=cov R=absent pick)" "1"
is "derives impl coverage" "$(Q=cov R=impl pick)" "2"

# Placeholders defeat the design: absence is the signal, so TODO must be refused.
printf '\n```design-components\n- slug: todo-thing\n  name: Todo\n  impl: TODO\n```\n' >> "$V8/Reference/Design/canon.md"
AJ="$("$DA" --vault "$V8" --json "$RP" 2>/dev/null)"
is "refuses TODO instead of an omitted key" "$(Q=count R=DS-BLOCK-MALFORMED pick)" "1"
AJ="$("$DA" --vault "$V8" --json "$RP" 2>/dev/null)"

# Baseline, not zero: on a repo with thousands of pre-existing violations the
# useful signal is "did it get worse", and a tool that fails on run 1 is ignored
# by run 2.
"$DA" --vault "$V8" --strict "$RP" >/dev/null 2>&1
is "--strict fails with no baseline" "$?" "1"
"$DA" --vault "$V8" --baseline-write "$RP" > "$RP/.canon-design-baseline" 2>/dev/null
"$DA" --vault "$V8" --strict "$RP" >/dev/null 2>&1
is "--strict passes at baseline" "$?" "0"
printf 'export const C = () => <div className="text-rose-600" />\n' > "$RP/src/components/ui/more.tsx"
"$DA" --vault "$V8" --strict "$RP" >/dev/null 2>&1
is "--strict fails on a regression above baseline" "$?" "1"

# The report is generated, dated, stamped as a process, and stores no verdict.
"$DA" --vault "$V8" --report --quiet "$RP" >/dev/null 2>&1
is "writes exactly one dated report" "$(find "$V8/Outputs" -name '*Design System Audit*' | wc -l | tr -d ' ')" "1"
REP="$(find "$V8/Outputs" -name '*Design System Audit*' | head -1)"
has "stamps the report as a process"   "$(cat "$REP")" "process:canon-design-audit"
has "sets stale_after so rot surfaces" "$(cat "$REP")" "stale_after:"
is  "stores no score" \
  "$(LC_ALL=C grep -cE '^(compliance_score|design_coverage|a11y_grade|score):' "$REP" | tr -d ' ')" "0"

# Read-only in the scanned repo. This is a hard property, not a nice-to-have.
git -C "$RP" add -A >/dev/null 2>&1; git_q -C "$RP" commit -qm base >/dev/null 2>&1

# Build output is the biggest false-positive source there is — a framework build
# emits bundled CSS full of palette utilities, and counting it says nothing about
# what anyone wrote. Once the repo has an index, scan what git tracks: gitignored
# build output then disappears without needing a skip-list that keeps up with
# every framework's output directory naming.
mkdir -p "$RP/server"
printf 'const x = "bg-emerald-700 bg-emerald-800 bg-emerald-900";\n' > "$RP/server/entry.preview.js"
AJ="$("$DA" --vault "$V8" --json "$RP" 2>/dev/null)"
isnt "skips untracked build output in a git repo" \
  "$(Q=locs R=DS-PALETTE-UTILITY pick)" "coderepo/server/entry.preview.js:1"
isnt "and does not count it" "$(Q=details R=DS-PALETTE-UTILITY pick)" "bg-emerald-700"
# Compared before/after rather than asserted empty: the assertion is "the tool
# changed nothing", not "the repo happens to be clean". An earlier version of this
# check silently measured a fixture file created two lines above it.
BEFORE="$(git -C "$RP" status --porcelain)"
"$DA" --vault "$V8" --report "$RP" >/dev/null 2>&1
is "never writes in the scanned repo" "$(git -C "$RP" status --porcelain)" "$BEFORE"

# An unscanned repo is unknown, not broken — the tool's easiest false positive.
AJ="$("$DA" --vault "$V8" --json "$SB/nonexistent-elsewhere" 2>/dev/null)"
is "unscanned repo pointers are not called dead" "$(Q=count R=DS-POINTER-DEAD pick)" "1"

"$DA" >/dev/null 2>&1; is "refuses to run with no repo" "$?" "2"

# ---------------------------------------------------------------------------
section "spec canon"
# The scar itself: the Product Spec template's fences never matched the validator
# written against it, so every spec made from the template failed. The blank
# template passing its own tool is the assertion that would have caught it.
SA="$KIT/bin/canon-spec-audit"
PST="$V8/Templates/Product Spec.md"
"$SA" "$PST" >/dev/null 2>&1; is "the blank Product Spec template passes its own audit" "$?" "0"
SAJ="$("$SA" --json "$PST" 2>/dev/null)"
has "json output names the result count" "$SAJ" '"checked": 1'
SPD="$SB/specs"; mkdir -p "$SPD"
# Legacy fences fail, and the error names the exact rename rather than "missing".
sed -e 's/```productspec-scope/```scope/' "$PST" > "$SPD/legacy.product-spec.md"
OUTSA="$("$SA" "$SPD/legacy.product-spec.md" 2>&1)"; rc=$?
is  "a legacy fence fails"              "$rc" "1"
has "the failure names the rename"      "$OUTSA" "rename it to \`productspec-scope\`"
# Sections out of order.
python3 - "$PST" "$SPD/order.product-spec.md" <<'ORDPY'
import sys
s = open(sys.argv[1]).read()
s = s.replace("## Problem", "## TMP").replace("## Hypothesis", "## Problem").replace("## TMP", "## Hypothesis")
open(sys.argv[2], "w").write(s)
ORDPY
has "sections out of order fail" "$("$SA" "$SPD/order.product-spec.md" 2>&1)" "out of order"
# A provisional target with no owner.
sed -e '/target_owner:/d' "$PST" > "$SPD/owner.product-spec.md"
has "a provisional target needs an owner" "$("$SA" "$SPD/owner.product-spec.md" 2>&1)" "provisional requires target_owner"
# [NEEDS CLARIFICATION] is a GAP in a draft and a VIOLATION once accepted.
sed -e 's/^Who has the pain.*/Who has the pain [NEEDS CLARIFICATION: which team?]/' "$PST" > "$SPD/draft.product-spec.md"
OUTSA="$("$SA" "$SPD/draft.product-spec.md" 2>&1)"; rc=$?
is  "an open question in a draft does not fail" "$rc" "0"
has "an open question in a draft is a GAP"      "$OUTSA" "GAP        1 open [NEEDS CLARIFICATION]"
sed -e 's/^status: draft/status: accepted/' "$SPD/draft.product-spec.md" > "$SPD/acc.product-spec.md"
has "an open question in an accepted spec fails" "$("$SA" "$SPD/acc.product-spec.md" 2>&1)" "in a spec marked accepted"
# A directory is checked file by file.
"$SA" "$SPD" >/dev/null 2>&1; is "a directory with bad specs fails" "$?" "1"
"$SA" --vault "$V8" >/dev/null 2>&1; is "an empty Specs/ passes" "$?" "0"

# The gate must actually run: a broken staged spec cannot be committed.
V9="$SB/vault9"; "$KIT/bin/canon-init-vault" "$V9" >/dev/null 2>&1
( cd "$V9" && git init -q 2>/dev/null; git_q add -A >/dev/null; git_q commit -qm init >/dev/null )
"$KIT/bin/canon-install-vault-hooks" "$V9" >/dev/null 2>&1
is "the spec audit is vendored into the vault" "$([ -x "$V9/.canon/canon-spec-audit" ] && echo y)" "y"
cp "$SPD/legacy.product-spec.md" "$V9/Specs/bad.product-spec.md"
( cd "$V9" && git add Specs/bad.product-spec.md && git_q commit -qm bad >/dev/null 2>&1 )
is "the pre-commit hook blocks a broken spec" "$?" "1"
( cd "$V9" && CANON_SKIP_SPEC=1 git_q commit -qm bad >/dev/null 2>&1 )
is "CANON_SKIP_SPEC=1 lets it through" "$?" "0"
cp "$PST" "$V9/Specs/good.product-spec.md"
( cd "$V9" && git add Specs/good.product-spec.md && git_q commit -qm good >/dev/null 2>&1 )
is "the pre-commit hook passes a valid spec" "$?" "0"
# Staged content wins over the working tree: fixing the file without re-staging
# must not sneak a broken blob past the gate.
cp "$SPD/legacy.product-spec.md" "$V9/Specs/later.product-spec.md"
( cd "$V9" && git add Specs/later.product-spec.md && cp "$PST" Specs/later.product-spec.md && git_q commit -qm later >/dev/null 2>&1 )
is "the hook reads the staged blob, not the working tree" "$?" "1"
cd "$KIT" || exit 1

# ---------------------------------------------------------------------------
section "testing canon"
# Same tripwire as the design canon, for the same reason: the machine-readable
# half ships with a validator, so the template and the tool must agree on the
# fence names AND the key sets. The kit has been bitten twice — once by a Product
# Spec template whose fences never matched its validator, and once by an
# annotated block its own validator could not parse.
TCN="$V8/Templates/Test Canon.md"
is "ships a Test Canon template"    "$([ -f "$TCN" ] && echo y)" "y"
has "declares the test-suites fence" "$(cat "$TCN")" '```test-suites'
has "declares the test-gates fence"  "$(cat "$TCN")" '```test-gates'
has "marks the contract frozen"      "$(cat "$TCN")" "FROZEN"
# The two rules that carry the value must be IN the template, not only in the
# README. The template is what somebody copies.
has "template states the ratchet rule"    "$(cat "$TCN")" "RATCHET, NOT A TARGET"
has "template states the required rule"   "$(cat "$TCN")" "HUMAN ATTESTATION"
has "template warns on case-sensitivity"  "$(cat "$TCN")" "CASE-SENSITIVE"
has "template keeps percentages out"      "$(cat "$TCN")" "No percentage is written in this note"
TCL="$(wc -l < "$TCN" | tr -d ' ')"
if [ "$TCL" -lt 200 ]; then ok "test canon template under 200 lines ($TCL)"; else bad "test canon template under 200 lines" "$TCL"; fi

# The frozen key sets in the tool must match the keys the template documents. A
# key documented but unknown to the validator is the exact shape of the scar.
#
# Done entirely in python3 rather than sed/grep/tr: the first version of this
# passed on macOS and failed on ubuntu, because BSD and GNU disagree about
# bracket expressions in `tr`. A portability bug in a test is worse than one in
# the code — it makes the suite itself the thing you cannot trust.
TA="$KIT/bin/canon-test-audit"
keys_match() { python3 - "$TCN" "$TA" "$1" "$2" <<'KEYPY'
import re, sys
tpl_path, tool_path, fence, const = sys.argv[1:5]
body = re.search(r"```" + fence + r"\n(.*?)```", open(tpl_path).read(), re.S)
if not body:
    print("NO SUCH FENCE IN TEMPLATE: " + fence); sys.exit(0)
documented = sorted(set(re.findall(r"^\s*(?:- )?([a-z_]+):", body.group(1), re.M)))
frozen_src = re.search(r"^" + const + r" = \{(.*?)\}", open(tool_path).read(), re.S | re.M)
if not frozen_src:
    print("NO SUCH KEY SET IN TOOL: " + const); sys.exit(0)
frozen = sorted(set(re.findall(r'"([a-z_]+)"', frozen_src.group(1))))
if documented == frozen:
    print("MATCH")
else:
    print("documented-only=%s tool-only=%s"
          % (sorted(set(documented) - set(frozen)), sorted(set(frozen) - set(documented))))
KEYPY
}
is "test-suites keys match the tool" "$(keys_match test-suites SUITE_KEYS)" "MATCH"
is "test-gates keys match the tool"  "$(keys_match test-gates GATE_KEYS)"  "MATCH"

# THE ONE THAT MATTERS: the documented example is annotated on every line, and a
# reader copies it verbatim. If the validator cannot parse its own documentation
# it reports errors for correct input and disables the rule it is documenting.
VT="$SB/vault-tc"; mkdir -p "$VT/Reference/Testing"
cp "$TCN" "$VT/Reference/Testing/From Template.md"
mkdir -p "$SB/tc-empty"
TT="$("$TA" --vault "$VT" --quiet "$SB/tc-empty" 2>&1)"
is "the template's own example validates" "$(printf '%s' "$TT" | LC_ALL=C grep -c 'TEST-BLOCK-MALFORMED')" "0"

# Router must advertise it — a folder no router mentions is a folder no agent visits.
has "router routes Reference/Testing" "$(cat "$V8/Vision/Agent Router.md")" "Reference/Testing/"
has "How We Work explains the ratchet" "$(cat "$V8/Vision/How We Work.md")" "ratchet, not a target"
missing_tc=""
for f in "$R2/.claude/rules/knowledge-vault.md" "$R2/.cursor/rules/knowledge-vault.mdc"; do
  LC_ALL=C grep -q "Reference/Testing" "$f" 2>/dev/null || missing_tc="$missing_tc $(basename "$f")"
done
is "BOTH rules files carry the testing canon" "${missing_tc:-none}" "none"

# canon-init-vault's vendored-tool list is hand-maintained. A registry entry that
# nothing asserts is how a tool ships and never arrives.
missing_vendored=""
for t in "$KIT"/bin/canon-*-audit; do
  n="$(basename "$t")"
  LC_ALL=C grep -q "$n" "$KIT/bin/canon-init-vault" || missing_vendored="$missing_vendored $n"
  [ -x "$V8/.canon/$n" ] || missing_vendored="$missing_vendored $n(not-in-vault)"
done
is "every audit tool is vendored into the vault" "${missing_vendored:-none}" "none"

# ---------------------------------------------------------------------------
section "test audit"
# The tool's whole value rests on not crying wolf, so most of these assert what
# it must NOT report. Fixtures are built here rather than reused, because the
# earlier sections have deliberately mutated $V8.
TR="$SB/tc"; mkdir -p "$TR/vault/Reference/Testing"
cat > "$TR/vault/Reference/Testing/Canon.md" <<'TCEOF'
```test-suites
- suite: api-python
  repo: api
  command: pytest
  report: coverage.xml
  format: cobertura
  metric: lines
  floor: 62
  status: enforced
- suite: web-frontend
  repo: web-app
  report: coverage/coverage-summary.json
  format: json-summary
  metric: lines
  floor: 18
  status: advisory
- suite: mobile
  repo: mobile-app
  status: absent
```

```test-gates
- gate: api-ci
  repo: api
  workflow: .github/workflows/ci.yml
  job: test
  branches: [Dev]
  required: false
- gate: web-ci
  repo: web-app
  workflow: .github/workflows/ci.yml
  job: test
  branches: [dev]
  required: true
  verified: { by: human:cc, at: 2026-01-01T00:00:00Z }
```
TCEOF
# api: the workflow filters `dev`; the canon declares `Dev`. This is the scar.
mkdir -p "$TR/api/.github/workflows"
printf 'name: CI\non:\n  pull_request:\n    branches:\n      - dev\njobs:\n  test:\n    runs-on: ubuntu-latest\n' \
  > "$TR/api/.github/workflows/ci.yml"
printf '<?xml version="1.0" ?>\n<coverage line-rate="0.624" lines-valid="1000" lines-covered="624"/>\n' \
  > "$TR/api/coverage.xml"
# web-app: filter matches, and 6.9 is under the floor of 7.
mkdir -p "$TR/web-app/.github/workflows" "$TR/web-app/coverage"
printf 'name: CI\non:\n  pull_request:\n    branches: [dev, "release/**"]\njobs:\n  test:\n    runs-on: ubuntu-latest\n' \
  > "$TR/web-app/.github/workflows/ci.yml"
printf '{"total":{"lines":{"pct":17.6},"branches":{"pct":9.4}}}\n' \
  > "$TR/web-app/coverage/coverage-summary.json"
# svc: tested, and the canon says nothing about it at all.
mkdir -p "$TR/svc/tests"; : > "$TR/svc/pytest.ini"

TJ="$("$TA" --vault "$TR/vault" --json "$TR/api" "$TR/web-app" "$TR/svc" 2>/dev/null)"
tpick() { printf '%s' "$TJ" | python3 -c "
import json,os,sys
d=json.load(sys.stdin); f=d['findings']; q=os.environ['Q']
if q=='count': print(d['counts'].get(os.environ['R'],0))
elif q=='details': print(' | '.join(x['detail'] for x in f if x['rule']==os.environ['R']))
elif q=='sev': print(d['severity'].get(os.environ['R'],'-'))
elif q=='cov': print(d['coverage'][os.environ['R']])
elif q=='pct': print('%.1f' % d['measured'][os.environ['R']]['pct'])
" 2>/dev/null; }

is "catches the case-only branch mismatch" "$(Q=count R=TEST-GATE-BRANCH-MISMATCH tpick)" "1"
has "and names case-sensitivity as the cause" "$(Q=details R=TEST-GATE-BRANCH-MISMATCH tpick)" "CASE-SENSITIVE"
is "the mismatch is a VIOLATION" "$(Q=sev R=TEST-GATE-BRANCH-MISMATCH tpick)" "VIOLATION"
is "catches a floor breach" "$(Q=count R=TEST-FLOOR-BREACH tpick)" "1"
is "parses cobertura" "$(Q=pct R=api-python tpick)" "62.4"
is "parses json-summary" "$(Q=pct R=web-frontend tpick)" "17.6"
is "notices an undeclared tested repo" "$(Q=count R=TEST-SUITE-UNDECLARED tpick)" "1"
is "an undeclared repo is only a GAP" "$(Q=sev R=TEST-SUITE-UNDECLARED tpick)" "GAP"
# The matching gate is attested required by a human, so it must be SILENT. One
# advisory finding, not two.
is "an attested required gate is not flagged" "$(Q=count R=TEST-GATE-ADVISORY tpick)" "1"
is "advisory is never a VIOLATION" "$(Q=sev R=TEST-GATE-ADVISORY tpick)" "GAP"
# status: absent is a decision, not a gap. It must not be measured or reported.
is "a deliberately absent suite is counted, not flagged" "$(Q=cov R=absent tpick)" "1"
is "and is left out of the live denominator" "$(Q=cov R=suites tpick)" "2"
# Recency of the report is an explicit window, never inferred from commit time —
# "ran the suite, then committed" must not read as stale.
is "a fresh report is not called stale" "$(Q=count R=TEST-REPORT-STALE tpick)" "0"
touch -t 197001020000 "$TR/api/coverage.xml"
is "an old report IS called stale" \
  "$("$TA" --vault "$TR/vault" --quiet "$TR/api" 2>/dev/null | LC_ALL=C grep -c 'TEST-REPORT-STALE')" "1"
is "and the window is tunable" \
  "$("$TA" --vault "$TR/vault" --max-report-age 99999 --quiet "$TR/api" 2>/dev/null | LC_ALL=C grep -c 'TEST-REPORT-STALE')" "0"

# A ratchet only ratchets in one direction. Suggesting a lower floor is how it
# quietly becomes a target, so the tool must refuse to print one.
RAT="$("$TA" --vault "$TR/vault" --ratchet "$TR/api" "$TR/web-app" 2>/dev/null)"
has "ratchet reports the breach instead of a lower floor" "$RAT" "BREACH"
is "ratchet never suggests a floor below the declared one" \
  "$(printf '%s' "$RAT" | LC_ALL=C grep -c 'floor: 1[0-7]$')" "0"
is "ratchet writes nothing to the vault" \
  "$(find "$TR/vault/Outputs" -type f 2>/dev/null | wc -l | tr -d ' ')" "0"

# GAPs alone can never fail a build; that is the whole severity split.
mkdir -p "$TR/gapsonly/vault/Reference/Testing" "$TR/gapsonly/svc/tests"
: > "$TR/gapsonly/svc/pytest.ini"
"$TA" --vault "$TR/gapsonly/vault" --strict "$TR/gapsonly/svc" >/dev/null 2>&1
is "GAPs alone exit 0 under --strict" "$?" "0"
"$TA" --vault "$TR/vault" --strict "$TR/api" "$TR/web-app" >/dev/null 2>&1
is "a VIOLATION over baseline exits 1 under --strict" "$?" "1"
"$TA" --vault "$TR/vault" --baseline-write "$TR/api" "$TR/web-app" 2>/dev/null > "$TR/api/.canon-test-baseline"
"$TA" --vault "$TR/vault" --strict "$TR/api" "$TR/web-app" >/dev/null 2>&1
is "the same violations under a written baseline exit 0" "$?" "0"

# Read-only in every repo it scans. Asserted against git, so it means "changed
# nothing" rather than "the repo happens to be clean".
git_q -C "$TR/api" init --quiet 2>/dev/null
git_q -C "$TR/api" add coverage.xml .canon-test-baseline >/dev/null 2>&1
git_q -C "$TR/api" commit -qm fixture >/dev/null 2>&1
TBEFORE="$(git -C "$TR/api" status --porcelain)"
"$TA" --vault "$TR/vault" --report "$TR/api" >/dev/null 2>&1
is "never writes in the scanned repo" "$(git -C "$TR/api" status --porcelain)" "$TBEFORE"
is "writes exactly one report, into the vault" \
  "$(find "$TR/vault/Outputs" -name '*Test Canon Audit.md' | wc -l | tr -d ' ')" "1"
has "the report carries a staleness date" \
  "$(cat "$TR/vault/Outputs/"*'Test Canon Audit.md')" "stale_after:"
is "the report stores no score" \
  "$(LC_ALL=C grep -cE '^(coverage_score|grade|score):' "$TR/vault/Outputs/"*'Test Canon Audit.md' | tr -d ' ')" "0"

# An unscanned repo is unknown, not broken — the easiest false positive here.
TJ="$("$TA" --vault "$TR/vault" --json "$TR/api" 2>/dev/null)"
is "a row for an unscanned repo is not called broken" "$(Q=count R=TEST-REPORT-MISSING tpick)" "0"

"$TA" >/dev/null 2>&1; is "refuses to run with no repo" "$?" "2"
section "design tools registry"
# The registry answers "what do I use to MAKE one", which the token and component
# blocks do not. Its own fixture vault, not V8's: these assertions turn on exact
# counts, and sharing a vault with the section above would couple them.
#
# The rule that carries the weight is `vocabulary` being mandatory for a tool that
# writes UI. A generator with no named target does not abstain from choosing — it
# invents a vocabulary, and you meet the extra --primary months later, in a diff
# that looked fine.
V9="$SB/vault9"; "$KIT/bin/canon-init-vault" "$V9" >/dev/null 2>&1
RT="$SB/toolrepo"; mkdir -p "$RT/src/styles"
printf ':root {\n  --primary: 222 47%% 11%%;\n}\n' > "$RT/src/styles/tokens.css"
mkdir -p "$V9/Reference/Design"

# A vault that registers NO tools must behave exactly as one built without the
# feature. An unused registry should be invisible, not a row of zeroes.
cat > "$V9/Reference/Design/canon.md" <<'CANON'
```design-tokens
- vocabulary: demo
  source: toolrepo/src/styles/tokens.css
  format: hsl-triplet
  names: [--primary]
  status: canonical
```
CANON
TJ="$("$DA" --vault "$V9" --json "$RT" 2>/dev/null)"
tpick() { printf '%s' "$TJ" | python3 -c "
import json,os,sys
d=json.load(sys.stdin); q=os.environ['Q']
if q=='count': print(d['counts'].get(os.environ['R'],0))
elif q=='details': print(' | '.join(x['detail'] for x in d['findings'] if x['rule']==os.environ['R']))
elif q=='sev': print(d['severity'].get(os.environ['R'],''))
elif q=='haskey': print('y' if os.environ['R'] in d else 'n')
elif q=='tools': print(d.get('tools',{}).get(os.environ['R'],''))
" 2>/dev/null; }
is "omits the tools key when none are registered" "$(Q=haskey R=tools tpick)" "n"

# A well-formed row: parses silently and is counted.
cat >> "$V9/Reference/Design/canon.md" <<'CANON'

```design-tools
- slug: stitch
  name: Google Stitch
  kind: vendor
  roles: [generator]
  emits: [design-md, html-css]
  ingest: proposed
  vocabulary: demo
  checked: 2026-08-01
  hazard: "cannot hold a brand; re-state hex every time"
- slug: impeccable
  name: impeccable
  kind: skill
  roles: [critic]
  version: "3.9.1"
  checked: 2026-08-01
```
CANON
TJ="$("$DA" --vault "$V9" --json "$RT" 2>/dev/null)"
is "accepts a well-formed registry"      "$(Q=count R=DS-TOOL-MALFORMED tpick)" "0"
is "counts registered tools"             "$(Q=tools R=registered tpick)" "2"
is "counts only the ones that write UI"  "$(Q=tools R=writing tpick)" "1"
is "a critic-only tool needs no vocabulary" "$(Q=count R=DS-TOOL-MALFORMED tpick)" "0"

# Each malformed case on its own run: overlapping fixtures make a count assertion
# prove nothing about which rule actually fired.
tools_only() { printf '```design-tools\n%s\n```\n' "$1" > "$V9/Reference/Design/tools.md"
  TJ="$("$DA" --vault "$V9" --json "$RT" 2>/dev/null)"; }

tools_only "- slug: t1
  name: T1
  kind: vendor
  roles: [generator]
  vocabulary: demo
  checked: 2026-08-01
  bogus-key: x"
is "rejects an unknown key" "$(Q=count R=DS-BLOCK-MALFORMED tpick)" "1"

tools_only "- slug: t2
  name: T2
  kind: teleporter
  roles: [critic]
  checked: 2026-08-01"
has "rejects an unknown kind" "$(Q=details R=DS-TOOL-MALFORMED tpick)" "unknown kind"

tools_only "- slug: t3
  name: T3
  kind: skill
  roles: [critic, soothsayer]
  checked: 2026-08-01"
has "rejects an unknown role" "$(Q=details R=DS-TOOL-MALFORMED tpick)" "unknown role"

tools_only "- slug: t4
  name: T4
  kind: vendor
  roles: [generator]
  vocabulary: demo"
has "requires checked — a claim needs a date" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "checked is required"

tools_only "- slug: t5
  name: T5
  kind: vendor
  roles: [generator]
  checked: 2026-08-01"
has "requires a vocabulary when the tool writes UI" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "vocabulary is required"

tools_only "- slug: t6
  name: T6
  kind: vendor
  roles: [implementer]
  vocabulary: nosuchvocab
  checked: 2026-08-01"
has "rejects a vocabulary no design-tokens block declares" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "not declared in any design-tokens block"

# vocabulary is a LIST: one tool run across three repos targets three vocabularies,
# and a single value would force either a lie or three near-duplicate rows.
tools_only "- slug: t6b
  name: T6b
  kind: skill
  roles: [implementer]
  vocabulary: [demo, alsodemo]
  checked: 2026-08-01"
is "accepts a list of vocabularies" \
  "$(Q=count R=DS-TOOL-MALFORMED tpick)" "1"
has "and names only the one that does not exist" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "'alsodemo'"
tools_only "- slug: t6c
  name: T6c
  kind: skill
  roles: [implementer]
  vocabulary: demo
  checked: 2026-08-01"
is "a bare slug still reads as a one-item list" \
  "$(Q=count R=DS-TOOL-MALFORMED tpick)" "0"

tools_only "- slug: t7
  name: T7
  kind: skill
  roles: [critic]
  checked: last Tuesday"
has "rejects a checked date that is not YYYY-MM-DD" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "not a YYYY-MM-DD date"

tools_only "- slug: t8
  name: T8
  kind: skill
  roles: [critic]
  checked: TODO"
is "refuses TODO in checked" "$(Q=count R=DS-BLOCK-MALFORMED tpick)" "1"
tools_only "- slug: t8b
  name: T8b
  kind: skill
  roles: [critic]
  emits: TBD
  version: TODO
  checked: 2026-08-01"
is "refuses a placeholder in emits or version" \
  "$(Q=count R=DS-BLOCK-MALFORMED tpick)" "2"

# Where a tool writes values is DERIVED from the vocabulary's own source, not
# declared on the tool. An earlier draft had a values-to key that was a verbatim
# copy of one vocabulary's source, which is how it ended up single-valued for a
# tool used across three repos.
tools_only "- slug: t9
  name: T9
  kind: vendor
  roles: [generator]
  vocabulary: demo
  values-to: toolrepo/src/styles/nope.css
  checked: 2026-08-01"
has "refuses a hand-declared values-to" \
  "$(Q=details R=DS-BLOCK-MALFORMED tpick)" "values-to"

# A tool you evaluated and turned down is a row worth keeping, and it needs no
# target — recording the rejection is the whole point.
tools_only "- slug: t9b
  name: Rejected Thing
  kind: vendor
  roles: [generator]
  status: rejected
  owner: A Person
  checked: 2026-08-01"
is "a rejected tool needs no vocabulary" "$(Q=count R=DS-TOOL-MALFORMED tpick)" "0"
tools_only "- slug: t9c
  name: T9c
  kind: vendor
  roles: [critic]
  status: mulling-it-over
  checked: 2026-08-01"
has "rejects an unknown status" "$(Q=details R=DS-TOOL-MALFORMED tpick)" "unknown status"

# A future date is not a check that happened.
tools_only "- slug: t9d
  name: T9d
  kind: vendor
  roles: [critic]
  checked: 2099-01-01"
has "refuses a checked date in the future" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "in the future"

# Duplicates were reported and then silently overwritten, so every later check ran
# against the second row only and the first row's defects vanished.
tools_only "- slug: dup
  name: First
  kind: teleporter
  roles: [critic]
  checked: 2026-01-01
- slug: dup
  name: Second
  kind: vendor
  roles: [critic]
  checked: 2026-01-01"
has "still checks the first of two duplicate rows" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "unknown kind"

# Staleness is a GAP on purpose. A rule that can fail a build through the mere
# passage of time is a rule someone switches off, so an unchecked claim decays
# into a visible absence rather than a broken pipeline.
tools_only "- slug: t10
  name: T10
  kind: vendor
  roles: [critic]
  checked: 2001-01-01"
is  "flags a stale tool claim"            "$(Q=count R=DS-TOOL-STALE tpick)" "1"
is  "as a GAP, never a violation"         "$(Q=sev R=DS-TOOL-STALE tpick)" "GAP"
has "and says how long ago it was checked" "$(Q=details R=DS-TOOL-STALE tpick)" "2001-01-01"
"$DA" --vault "$V9" --strict "$RT" >/dev/null 2>&1
is "a stale claim cannot fail --strict" "$?" "0"

# THE COPY-PASTE TEST. The frozen contract in the template is annotated, and the
# obvious way to author a row is to copy it. Before comments were stripped, doing
# exactly that produced four malformed findings AND silently left `roles:`
# unparsed, which turned the vocabulary rule off — the Product Spec scar, again.
tools_only "- slug: my-tool                       # required, unique
  name: My Tool                       # required
  kind: vendor                        # vendor | skill | script
  roles: [generator]                  # generator | critic | implementer
  vocabulary: [demo]                  # required for generator / implementer
  checked: 2026-08-01                # required — capability rots"
is "accepts the annotated contract block, copied verbatim" \
  "$(Q=count R=DS-TOOL-MALFORMED tpick)" "0"
# 2, not 1: canon.md in this fixture already registers a generator alongside a
# critic, so the copied row is the second writing tool. The number is the point —
# before the fix `roles:` came back empty and this was 1.
is "and still parses roles through the comments" "$(Q=tools R=writing tpick)" "2"

# A `#` is only a comment when whitespace follows, so real values survive.
tools_only "- slug: hexy
  name: Hexy
  kind: vendor
  roles: [generator]
  vocabulary: [demo]
  hazard: \"defaults to #ffffff, see #123\"
  checked: 2026-08-01"
is "does not eat a hex value or an issue reference" \
  "$(Q=count R=DS-TOOL-MALFORMED tpick)" "0"

# rule 10 must not be disableable by omitting a key. Rule 1 ("omit a key you do
# not have") actively taught authors that leaving roles out was fine.
tools_only "- slug: rogue
  name: Rogue Generator
  kind: vendor
  checked: 2026-08-01"
has "requires roles, so the vocabulary rule cannot be switched off" \
  "$(Q=details R=DS-TOOL-MALFORMED tpick)" "roles is required"

rm -f "$V9/Reference/Design/tools.md"

# ---------------------------------------------------------------------------
section "canon as one document"
# Two audiences were each re-deriving the canon: a human by opening several notes
# and then a CSS file, an agent by reimplementing the subtree glob and the fence
# regexes. --export and --view are that work done once.
EJ="$("$DA" --vault "$V9" --export "$RT" 2>/dev/null)"
epick() { printf '%s' "$EJ" | python3 -c "
import json,os,sys
d=json.load(sys.stdin); c=d.get('canon',{}); q=os.environ['Q']
if q=='vocabs': print(len(c.get('vocabularies',[])))
elif q=='tools': print(len(c.get('tools',[])))
elif q=='val': print([t['value'] for v in c['vocabularies'] for t in v['tokens'] if t['name']==os.environ['R']][0])
elif q=='vstatus': print(c['vocabularies'][0]['values_status'])
elif q=='haskey': print('y' if os.environ['R'] in d else 'n')
" 2>/dev/null; }
is "exports the canon itself, not findings" "$(Q=haskey R=canon epick)" "y"
isnt "and not the findings list"            "$(Q=haskey R=findings epick)" "y"
is "exports every vocabulary"              "$(Q=vocabs epick)" "1"
is "exports registered tools"              "$(Q=tools epick)" "2"
# The point of the export: an agent gets the VALUE without reading the CSS itself.
is "resolves the value from the repo"      "$(Q=val R=--primary epick)" "222 47% 11%"
is "and records that it read it"           "$(Q=vstatus epick)" "read"

# An unscanned repo is unknown, not empty — the same distinction the pointer checks
# make. Exporting a null value for a repo nobody scanned would read as "no value".
EJ="$("$DA" --vault "$V9" --export "$SB/nonexistent-elsewhere" 2>/dev/null)"
is "marks values unverifiable when the repo was not scanned" "$(Q=vstatus epick)" "unverifiable"

# The view is one markdown file both audiences read: plain text so an agent greps
# it, tables so a human reads it in Obsidian.
"$DA" --vault "$V9" --view --quiet "$RT" >/dev/null 2>&1
VW="$(find "$V9/Outputs" -name '*Design System View*' | head -1)"
is  "writes exactly one dated view" "$(find "$V9/Outputs" -name '*Design System View*' | wc -l | tr -d ' ')" "1"
has "stamps it as a process"        "$(cat "$VW")" "process:canon-design-audit"
has "tells the reader not to hand-edit" "$(cat "$VW")" "Do not hand-edit"
has "lists the approved tools"      "$(cat "$VW")" "What to build UI with"
has "shows a resolved value"        "$(cat "$VW")" "222 47% 11%"
has "renders a browser-resolvable swatch" "$(cat "$VW")" "background:hsl(222 47% 11%)"
# With one vocabulary nothing can collide, so the section must NOT appear. A
# collision table listing nothing reads as "checked and fine" on a canon that has
# not been checked.
isnt "omits the collision table when nothing collides" \
  "$(cat "$VW")" "owned by more than one vocabulary"

# Now give it a second vocabulary that shares a name in a different colour space —
# the actual condition this whole canon exists to make visible.
cat >> "$V9/Reference/Design/canon.md" <<'CANON2'

```design-tokens
- vocabulary: rival
  source: toolrepo/src/styles/tokens.css
  format: oklch
  names: [--primary]
  status: divergent
```
CANON2
rm -f "$V9/Outputs"/*"Design System View"*
"$DA" --vault "$V9" --view --quiet "$RT" >/dev/null 2>&1
VW="$(find "$V9/Outputs" -name '*Design System View*' | head -1)"
has "surfaces a name two vocabularies both own" \
  "$(cat "$VW")" "owned by more than one vocabulary"
has "and flags the colour-space split"  "$(cat "$VW")" "hsl-triplet, oklch"
is  "stores no score"               "$(LC_ALL=C grep -cE '^(compliance_score|design_coverage|score):' "$VW" | tr -d ' ')" "0"
# The quotes in `hazard: "..."` are syntax that keeps a colon from splitting the
# record; rendering them looks like a typo.
isnt "strips the quotes from a quoted value" "$(cat "$VW")" '| "cannot'


# ---------------------------------------------------------------------------
section "concurrent writers"
# Two people and one shared branch, which is the whole point of a team vault.

SY="$KIT/bin/canon-sync"
# Pin the bare repo's HEAD instead of inheriting init.defaultBranch. Without this
# the fixture passes on a machine that defaults to `main` and fails on one that
# defaults to `master`: the clone below finds no matching branch, checks nothing
# out, and the teammate can never push — so the race these tests assert on never
# happens. symbolic-ref rather than `init -b`, which needs git >= 2.28.
RMT="$SB/team.git"; git init -q --bare "$RMT"; git -C "$RMT" symbolic-ref HEAD refs/heads/main
V6="$SB/vault6"                       # "us"
"$KIT/bin/canon-init-vault" "$V6" >/dev/null 2>&1
cd "$V6" || exit 1
git init -q; git config user.email us@t; git config user.name Us
git remote add origin "$RMT"
git add -A >/dev/null; git commit -qm init >/dev/null; git branch -M main
git push -q -u origin main

MATE="$SB/mate"                       # the teammate
git clone -q "$RMT" "$MATE"
git -C "$MATE" config user.email mate@t; git -C "$MATE" config user.name Mate
mate_pushes() {  # land a commit on the shared branch, the way a teammate would
  printf '%s\n' "$2" > "$MATE/$1"
  git -C "$MATE" add -A >/dev/null; git -C "$MATE" commit -qm "mate: $1" >/dev/null
  git -C "$MATE" push -q
}

# THE case this section exists for: our push is refused because someone landed
# work between our pull and our push. It must still end up shared.
mate_pushes "Sessions/mate-1.md" "theirs"
echo ours > "$V6/Sessions/ours-1.md"
OUT6="$(CANON_HOME="$V6" "$SY" --push --no-pull -m "ours 1" 2>&1)"
has "retries after losing a push race" "$OUT6" "a teammate pushed first"
has "and lands the work"               "$OUT6" "pushed"
is  "nothing left unshared"            "$(git -C "$V6" rev-list --count origin/main..HEAD)" "0"
is  "the teammate's work survived"     "$(git -C "$V6" cat-file -e origin/main:Sessions/mate-1.md 2>/dev/null && echo y)" "y"
is  "ours is on the shared branch"     "$(git -C "$MATE" fetch -q origin && git -C "$MATE" cat-file -e origin/main:Sessions/ours-1.md 2>/dev/null && echo y)" "y"

# A real conflict — same file, same line — must stop, keep the commit, and leave
# no half-finished rebase behind for the next command to trip over.
printf 'shared\n' > "$V6/Projects/hot.md"
git -C "$V6" add -A >/dev/null; git -C "$V6" commit -qm base >/dev/null; git -C "$V6" push -q
git -C "$MATE" pull -q --rebase
mate_pushes "Projects/hot.md" "their version"
printf 'our version\n' > "$V6/Projects/hot.md"
OUT7="$(CANON_HOME="$V6" "$SY" --push --no-pull -m "ours 2" 2>&1)"
has "explains a genuine conflict" "$OUT7" "two people edited the same lines"
is  "leaves no rebase in progress" "$([ -d "$V6/.git/rebase-merge" ] || [ -d "$V6/.git/rebase-apply" ] && echo stuck || echo clean)" "clean"
is  "keeps our commit"             "$(git -C "$V6" log -1 --format=%s)" "ours 2"
git -C "$V6" rebase --abort >/dev/null 2>&1
git -C "$V6" reset -q --hard origin/main; git -C "$V6" clean -qfd

# A failure that is NOT a race must fail fast and say what git said, not spin.
git -C "$V6" remote set-url origin "$SB/nope.git"
OUT8="$(CANON_HOME="$V6" "$SY" --push --no-pull -m x 2>&1; true)"
case "$OUT8" in *"a teammate pushed first"*) bad "does not retry a non-race failure" ;; *) ok "does not retry a non-race failure" ;; esac
git -C "$V6" remote set-url origin "$RMT"

# ---------------------------------------------------------------------------
section "--only, for shared machines"
# The scenario this exists for: a second agent session has left half-written notes
# in the vault. `git add -A` would sweep them into this commit under this message.
git -C "$V6" checkout -q main 2>/dev/null
echo "mine"   > "$V6/Sessions/mine.md"
echo "theirs" > "$V6/Sessions/another-session-wip.md"
CANON_HOME="$V6" "$SY" --only "Sessions/mine.md" --push -m "only mine" >/dev/null 2>&1
is "commits only the named path" \
   "$(git -C "$V6" show --name-only --format= HEAD | tr -d ' ')" "Sessions/mine.md"
is "leaves the other session's file alone" \
   "$(git -C "$V6" status --porcelain -- "Sessions/another-session-wip.md" | wc -l | tr -d ' ')" "1"

# A typo'd path must stop, not silently commit nothing or fall back to everything.
CANON_HOME="$V6" "$SY" --only "Sessions/does-not-exist.md" -m x >/dev/null 2>&1
is "refuses a path that does not exist" "$?" "2"
is "and stages nothing when it refuses" \
   "$(git -C "$V6" diff --cached --name-only | wc -l | tr -d ' ')" "0"

git -C "$V6" add -A >/dev/null 2>&1; git_q -C "$V6" commit -qm cleanup >/dev/null 2>&1
git -C "$V6" push -q 2>/dev/null

# ---------------------------------------------------------------------------
section "branch mode"
# Baseline the owner's world: a governed glob and a vision doc already on trunk.
printf 'Vision/**  boss@t\n' > "$V6/.canon-owners"
mkdir -p "$V6/Vision"; echo y > "$V6/Vision/Product Vision.md"
git -C "$V6" add -A >/dev/null; git -C "$V6" commit -qm owners >/dev/null; git -C "$V6" push -q

G6="$KIT/bin/canon-guard"
echo x > "$V6/Sessions/plain.md"; git -C "$V6" add -A >/dev/null
CANON_GUARD=warn "$G6" --check "$V6" >/dev/null 2>&1
is "--check passes an open path" "$?" "0"
OUTC="$(CANON_GUARD=warn "$G6" --check "$V6" 2>&1)"
is "--check is silent"           "${OUTC:-silent}" "silent"
echo edited > "$V6/Vision/Product Vision.md"; git -C "$V6" add -A >/dev/null
CANON_GUARD=warn "$G6" --check "$V6" >/dev/null 2>&1
is "--check flags a governed path" "$?" "1"
# Vault filenames have spaces by convention, so a whitespace-split path list
# reports fragments and can match a glob against the wrong string.
has "reports the whole filename, spaces and all" \
    "$(CANON_GUARD=warn "$G6" "$V6" 2>&1)" "Vision/Product Vision.md"
git -C "$V6" reset -q; git -C "$V6" checkout -q -- "Vision/Product Vision.md"

# auto: an ordinary note goes straight to the shared branch.
CANON_HOME="$V6" CANON_BRANCH_MODE=auto "$SY" --push -m "a note" >/dev/null 2>&1
is "auto pushes a plain note to trunk" "$(git -C "$V6" rev-parse --abbrev-ref HEAD)" "main"

# auto: a governed change routes to a review branch instead, and trunk stays clean.
echo changed > "$V6/Vision/Product Vision.md"
OUT9="$(CANON_HOME="$V6" CANON_BRANCH_MODE=auto "$SY" --push -m "vision edit" 2>&1)"
BR6="$(git -C "$V6" rev-parse --abbrev-ref HEAD)"
case "$BR6" in canon/*) ok "auto routes a governed change to a branch" ;; *) bad "auto routes a governed change to a branch" "on $BR6" ;; esac
has "names the base branch"   "$OUT9" "from main"
has "points at the pull request" "$OUT9" "review"
is  "trunk did not get the governed edit" \
    "$(git -C "$V6" show origin/main:Vision/Product\ Vision.md 2>/dev/null)" "y"
is  "the branch reached the remote" "$(git -C "$V6" rev-list --count "origin/$BR6..HEAD" 2>/dev/null || echo ?)" "0"

# The notes must still be on disk — a vault whose files vanish into a branch is
# a vault someone will stop trusting.
is "the edit is still on disk" "$(cat "$V6/Vision/Product Vision.md")" "changed"

# canon-status must not call a parked review branch "in step".
: > "$V6/.git/FETCH_HEAD"
has "status flags a parked review branch" "$("$KIT/bin/canon-status" "$V6" 2>&1)" "review branch"

# A second sync from the branch continues the same PR rather than stacking a new one.
echo more > "$V6/Vision/Product Vision.md"
OUT10="$(CANON_HOME="$V6" "$SY" --push -m "vision edit 2" 2>&1)"
has "continues the same review branch" "$OUT10" "continuing"
is  "and creates no second branch" "$(git -C "$V6" rev-parse --abbrev-ref HEAD)" "$BR6"
has "--trunk cannot strand commits on a branch" \
    "$(echo z > "$V6/Vision/Product Vision.md"; CANON_HOME="$V6" "$SY" --push --trunk -m z 2>&1)" \
    "--trunk ignored"

git -C "$V6" checkout -q main
is "an unpushed branch does not break the pull" \
   "$(git -C "$V6" checkout -q -b canon/us/fresh; CANON_HOME="$V6" "$SY" --status >/dev/null 2>&1; \
      echo hi > "$V6/Sessions/fresh.md"; CANON_HOME="$V6" "$SY" -m fresh 2>&1 | grep -c 'pull failed')" "0"
git -C "$V6" checkout -q main

is "rejects an unknown branch mode" \
   "$(CANON_HOME="$V6" CANON_BRANCH_MODE=nonsense "$SY" --status >/dev/null 2>&1; echo $?)" "2"

cd "$V" || exit 1

# ---------------------------------------------------------------------------
section "uninstall"
echo "## written after install" >> "$R2/CLAUDE.md"
"$KIT/install.sh" "$R2" --uninstall >/dev/null 2>&1
has "keeps what was written after our block" "$(cat "$R2/CLAUDE.md")" "written after install"
is "removes the version stamp" "$([ -e "$R2/.claude/hooks/.canon-version" ] && echo present || echo gone)" "gone"
is "removes our hooks"        "$([ -f "$R2/.claude/hooks/session-start.sh" ] && echo present || echo gone)" "gone"
is "removes cursor rules"     "$([ -f "$R2/.cursor/rules/knowledge-vault.mdc" ] && echo present || echo gone)" "gone"
if grep -q "canon:knowledge-vault" "$R2/AGENTS.md" 2>/dev/null; then
  bad "strips the AGENTS.md block"; else ok "strips the AGENTS.md block"; fi
has "leaves foreign hooks alone" "$(cat "$R2/.claude/settings.json")" "keep-me"
has "leaves CLAUDE.md body"      "$(cat "$R2/CLAUDE.md")" "npm test"
if grep -q "canon:knowledge-vault" "$R2/CLAUDE.md" 2>/dev/null; then
  bad "strips our CLAUDE.md block"; else ok "strips our CLAUDE.md block"; fi

# ---------------------------------------------------------------------------
section "argument and staging edge cases"
RG="$SB/regress"; mkdir -p "$RG/Sessions" "$RG/.canon" && git -C "$RG" init -q
( cd "$RG" && echo seed > seed.md && git add seed.md && git_q commit -qm seed )
# git quotes non-ASCII paths by default, and the session-note convention uses an em
# dash; a quoted header once let the previous file's exclusion carry over.
echo x > "$RG/.canon/x.sh"
printf 'ghp_%s\n' "$(printf 'a%.0s' $(seq 36))" > "$RG/Sessions/2026-01-01 — note (t).md"
( cd "$RG" && git add .canon/x.sh "Sessions/2026-01-01 — note (t).md" )
is "scanner reads non-ASCII paths after an excluded file" \
   "$( (cd "$RG" && "$KIT/bin/canon-scan" "$RG") >/dev/null 2>&1; echo $?)" "1"
( cd "$RG" && git reset -q && rm -f .canon/x.sh "Sessions/2026-01-01 — note (t).md" )
echo theirs > "$RG/Sessions/theirs.md"; git -C "$RG" add Sessions/theirs.md
echo mine > "$RG/Sessions/mine.md"
( cd "$RG" && CANON_HOME="$RG" CANON_CHECK_UPDATES=0 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com \
    GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com \
    "$KIT/bin/canon-sync" --no-pull --only Sessions/mine.md -m mine >/dev/null 2>&1 )
is "--only commits only the named path" "$(git -C "$RG" show --name-only --format= HEAD)" "Sessions/mine.md"
is "--only leaves another session's staging alone" "$(git -C "$RG" diff --cached --name-only)" "Sessions/theirs.md"
is "a flag missing its value exits instead of hanging" \
   "$(perl -e 'alarm 5; exec @ARGV' "$KIT/bin/canon-sync" -m >/dev/null 2>&1; echo $?)" "1"

# canon-verify keeps other people's entries whatever their key order.
printf -- '---\nverified:\n  - { at: 2026-01-02T00:00:00Z, by: human:alice }\n  - { by: human:bob, at: 2026-01-03T00:00:00Z, note: x }\n---\nbody\n' > "$RG/v.md"
"$KIT/bin/canon-verify" --actor human:carol "$RG/v.md" >/dev/null 2>&1
is "verify keeps an entry with keys reversed" "$(grep -c 'human:alice' "$RG/v.md")" "1"
is "verify keeps an entry with an extra key"  "$(grep -c 'human:bob' "$RG/v.md")" "1"
is "verify adds the new entry"                "$(grep -c 'human:carol' "$RG/v.md")" "1"

# Sync never stashes: the stash is shared by every session on the repo.
RB="$SB/remote.git"; git init -q --bare "$RB"
git -C "$RG" remote add origin "$RB"; git -C "$RG" push -q origin HEAD:main 2>/dev/null
git -C "$RG" branch -q -u origin/main 2>/dev/null || git -C "$RG" branch -q --set-upstream-to=origin/main
git clone -q -b main "$RB" "$SB/other" 2>/dev/null
( cd "$SB/other" && echo ahead > Sessions-ahead.md && git add Sessions-ahead.md && git_q commit -qm ahead && git push -q origin HEAD:main )
echo "half-written" > "$RG/Sessions/open.md"
( cd "$RG" && CANON_HOME="$RG" CANON_CHECK_UPDATES=0 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com \
    GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com \
    "$KIT/bin/canon-sync" --only Sessions/mine.md -m pull-test >/dev/null 2>&1 )
is "sync with local edits never touches the stash" "$(git -C "$RG" stash list | wc -l | tr -d ' ')" "0"
is "sync with local edits leaves them in place"    "$(cat "$RG/Sessions/open.md")" "half-written"
is "sync pulled the teammate's commit" "$([ -f "$RG/Sessions-ahead.md" ] && echo y || echo n)" "y"
is "sync never uses --autostash" "$(grep -c 'git pull.*--autostash' "$KIT/bin/canon-sync")" "0"

# A vault checked out as a linked worktree has a .git FILE, not a directory.
git -C "$RG" worktree add -q "$SB/wt" -b wt-test 2>/dev/null
is "status works in a worktree vault" "$(CANON_HOME="$SB/wt" "$KIT/bin/canon-sync" --status >/dev/null 2>&1; echo $?)" "0"
"$KIT/bin/canon-install-vault-hooks" "$SB/wt" >/dev/null 2>&1
printf 'AKIA1234567890ABCDEF\n' > "$SB/wt/leak.md"
( cd "$SB/wt" && git add leak.md && git_q commit -qm leak >/dev/null 2>&1 )
is "the gate fires in a worktree vault" "$?" "1"
is "the gate blocked the commit in a worktree vault" "$(git -C "$SB/wt" log --oneline -1 --format=%s)" "$(git -C "$RG" log --oneline -1 --format=%s)"

# ---------------------------------------------------------------------------
printf '\n\033[1m%d passed, %d failed\033[0m\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
