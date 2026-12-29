#!/usr/bin/env bash
# The release gate for Loupe.
#
#   scripts/release-check.sh --ci          quality only, no release state:
#                                          Tools, Versions, Docs, Sources, Tests.
#                                          The tree may be dirty and VERSION need
#                                          not be bumped. For PR/main CI and
#                                          `make check`.
#   scripts/release-check.sh               before tagging: may HEAD be released
#                                          as v$(cat VERSION)? The quality gate
#                                          plus a clean working tree, VERSION ==
#                                          mods/loupe/VERSION, a CHANGELOG
#                                          section headed '## [$(cat VERSION)]',
#                                          and the release state against the
#                                          newest v* tag: candidate, tagged, same
#                                          or unbumped.
#   scripts/release-check.sh --out DIR     the same, and pack the four release
#                                          assets (archive, .sha256, install.sh,
#                                          install.ps1) into DIR to upload. The
#                                          archive is packed from HEAD, and both
#                                          loose installers are extracted from
#                                          that packed archive, so the loose
#                                          files and the archive members are
#                                          byte for byte the same, per the
#                                          repository's own .gitattributes.
#                                          Never the working tree, whose line
#                                          endings depend on the checkout.
#                                          In state `same` nothing that ships
#                                          changed, so the export is skipped.
#   scripts/release-check.sh --published [X.Y.Z]
#                                          after publishing: is vX.Y.Z on GitHub
#                                          the release the tag carries?
#
# The three main modes are mutually exclusive: --ci takes neither --published
# nor --out (exit 2).
#
# Exits 0 only when every check passed. The last line says what that means:
#   CI OK           the quality gate passed
#   READY           HEAD may be tagged vX.Y.Z / the assets are packed in DIR
#   NOTHING TO DO   vX.Y.Z is already out and nothing that ships changed since
#   PUBLISHED       vX.Y.Z is on GitHub exactly as tagged
#   NOT READY       something failed; each failure is listed above
#
# LOUPE_REQUIRE_HERDR_APP=1 (or --require-herdr-app) turns a missing `herdr-app`
# into a failure instead of a skip. The switch only applies to --ci and the
# default gate mode; --published never takes it (exit 2).
#
# Needs git, node 22+, python3, curl and tar. `herdr-app check` runs when Herdr
# is installed and is reported as skipped when it is not.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
REPO=dorokuma/loupe
# what install.sh and install.ps1 put on a person's machine: the release state
# compares only these, so a docs-only commit after a tag is not a missed bump
SHIPPED=(mods install.sh install.ps1)

MODE=gate OUT="" ASKED="" SEEN_CI=0 SEEN_PUBLISHED=0 SEEN_REQUIRE_HERDR_APP=0
REQUIRE_HERDR_APP=${LOUPE_REQUIRE_HERDR_APP:-0}
while [ $# -gt 0 ]; do
  case "$1" in
    --published) MODE=published; SEEN_PUBLISHED=1; if [ $# -gt 1 ] && [[ "$2" != -* ]]; then ASKED="${2#v}"; shift; fi ;;
    --ci) MODE=ci; SEEN_CI=1 ;;
    --out) [ $# -gt 1 ] && [ -n "$2" ] && [[ "$2" != -* ]] || { echo "--out needs a folder" >&2; exit 2; }; OUT="$2"; shift ;;
    --require-herdr-app) REQUIRE_HERDR_APP=1; SEEN_REQUIRE_HERDR_APP=1 ;;
    -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

if [ "$SEEN_CI" -eq 1 ] && [ "$SEEN_PUBLISHED" -eq 1 ]; then echo "--ci and --published cannot be combined" >&2; exit 2; fi
if [ "$MODE" = ci ] && [ -n "$OUT" ]; then echo "--ci does not take --out" >&2; exit 2; fi
if [ "$MODE" = published ] && [ -n "$OUT" ]; then echo "--published does not take --out" >&2; exit 2; fi
if [ "$MODE" = published ] && [ "$SEEN_REQUIRE_HERDR_APP" = 1 ]; then echo "--published does not take --require-herdr-app" >&2; exit 2; fi

pass=0 fail=0 skip=0
ok()      { printf '  ok    %s\n' "$1"; pass=$((pass + 1)); }
bad()     { printf '  FAIL  %s\n' "$1"; shift; for l in "$@"; do printf '        %s\n' "$l"; done; fail=$((fail + 1)); }
skipped() { printf '  skip  %s\n' "$1"; skip=$((skip + 1)); }
section() { printf '\n%s\n' "$1"; }
check()   { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }
sha()     { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
is_semver() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
# the connection to github.com drops now and then: four tries
retry()   { local n=0; until "$@"; do n=$((n + 1)); [ "$n" -lt 4 ] || return 1; sleep 2; done; }
# newer A B: A is a later version than B
newer() {
  local a b i; IFS=. read -r -a a <<<"$1"; IFS=. read -r -a b <<<"$2"
  for i in 0 1 2; do
    [ "${a[$i]}" -gt "${b[$i]}" ] && return 0
    [ "${a[$i]}" -lt "${b[$i]}" ] && return 1
  done
  return 1
}
# api_get URL OUTFILE: one GitHub API document. GH_TOKEN/GITHUB_TOKEN lifts the
# anonymous rate limit when it is exported, and is never required: a bad or
# expired token falls back to the anonymous call instead of failing the gate.
api_get() {
  local url="$1" out="$2" token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
  if [ -n "$token" ] && curl -fsSL --proto =https --proto-redir =https --max-time 30 -H "Authorization: Bearer $token" -o "$out" -- "$url"; then return 0; fi
  curl -fsSL --proto =https --proto-redir =https --max-time 30 -o "$out" -- "$url"
}
# crlf_only A B: says so when two files differ only in their line endings
crlf_only() {
  local a b
  a=$(tr -d '\r' <"$1" | cksum); b=$(tr -d '\r' <"$2" | cksum)
  [ "$a" = "$b" ] && printf ', only the CRLF line endings differ'
  return 0
}
verdict() {
  printf '\n%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
  if [ "$fail" -gt 0 ]; then echo "NOT READY: $1"; exit 1; fi
  if [ "$skip" -gt 0 ]; then echo "$2 ($skip skipped, see 'skip' above)"; else echo "$2"; fi
  exit 0
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

section "Tools"
for t in git node python3 tar; do command -v "$t" >/dev/null 2>&1 || bad "$t is installed"; done
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR=$(node -p 'process.versions.node.split(".")[0]')
  if [ "$NODE_MAJOR" -ge 22 ]; then ok "node $(node -p process.versions.node)"; else bad "node 22 or newer" "found $(node --version)"; fi
fi
if [ "$MODE" = published ]; then command -v curl >/dev/null 2>&1 || bad "curl is installed"; fi
[ "$fail" -eq 0 ] || verdict "a tool is missing" ""

V=$(tr -d '[:space:]' < VERSION 2>/dev/null || true)

# ------------------------------------------------------------------------------
if [ "$MODE" = published ]; then
  V="${ASKED:-$V}"
  section "Published release v$V"
  is_semver "$V" || { bad "the version is X.Y.Z" "got '$V'"; verdict "no version to check" ""; }

  TAGC=$(git rev-parse -q --verify "refs/tags/v$V^{commit}" 2>/dev/null || true)
  if [ -z "$TAGC" ]; then
    bad "tag v$V exists in this checkout" "git fetch --tags, or the release has not been tagged"
    verdict "v$V is not tagged here" ""
  fi

  REMOTE_URL=$(git remote get-url origin 2>/dev/null || true)
  case "$REMOTE_URL" in
    https://github.com/$REPO.git|https://github.com/$REPO|git@github.com:$REPO.git|git@github.com:$REPO) ;;
    *) bad "origin points at github.com/$REPO" "origin is '${REMOTE_URL:-none}': --published only verifies this repository. Set origin to https://github.com/$REPO.git (a local redirect, e.g. git config url.<target>.insteadOf https://github.com/$REPO, keeps the remote name honest)" ;;
  esac
  REMOTE=$(retry git ls-remote origin "refs/tags/v$V" "refs/tags/v$V^{}" refs/heads/main 2>/dev/null) || REMOTE=""
  if [ -z "$REMOTE" ]; then
    bad "origin answers" "git ls-remote origin failed four times"
  else
    RTAG=$(awk -v r="refs/tags/v$V^{}" '$2 == r {print $1}' <<<"$REMOTE")
    [ -n "$RTAG" ] || RTAG=$(awk -v r="refs/tags/v$V" '$2 == r {print $1}' <<<"$REMOTE")
    RMAIN=$(awk '$2 == "refs/heads/main" {print $1}' <<<"$REMOTE")
    if [ -z "$RTAG" ]; then bad "origin has tag v$V" "git push origin v$V"
    elif [ "$RTAG" = "$TAGC" ]; then ok "origin has v$V, at the same commit as here (${TAGC:0:7})"
    else bad "origin's v$V is the commit tagged here" "origin ${RTAG:0:7}, here ${TAGC:0:7}"; fi
    if [ -n "$RMAIN" ]; then
      if ! git cat-file -e "${RMAIN}^{commit}" 2>/dev/null; then
        git fetch --no-tags --quiet origin main 2>/dev/null || true
      fi
      if git cat-file -e "${RMAIN}^{commit}" 2>/dev/null && git merge-base --is-ancestor "$TAGC" "$RMAIN"; then
        ok "the tagged commit is on origin/main"
      elif ! git cat-file -e "${RMAIN}^{commit}" 2>/dev/null; then
        bad "the tagged commit is on origin/main" "this local repository lacks the origin/main commit object (origin/main is ${RMAIN:0:7}): run git fetch origin main first"
      else
        bad "the tagged commit is on origin/main" "origin/main is ${RMAIN:0:7}; git fetch origin, or the release commit was not pushed"
      fi
    fi
  fi

  # the release object is the only place that says `draft` and `prerelease`
  if retry api_get "https://api.github.com/repos/$REPO/releases/tags/v$V" "$WORK/release.json" 2>/dev/null; then
    DRAFT=""; PRERELEASE=""
    if FLAGS=$(python3 -c 'import json,sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print(d.get("draft"), d.get("prerelease"))' "$WORK/release.json" 2>/dev/null); then
      read -r DRAFT PRERELEASE <<<"$FLAGS"
    fi
    if [ "$DRAFT" = "False" ] && [ "$PRERELEASE" = "False" ]; then ok "github.com/$REPO/releases/tag/v$V exists, is not a draft and not a prerelease"
    elif [ "$DRAFT" = "True" ]; then bad "github.com/$REPO/releases/tag/v$V exists, is not a draft and not a prerelease" "it is still a draft: publish it"
    elif [ "$PRERELEASE" = "True" ]; then bad "github.com/$REPO/releases/tag/v$V exists, is not a draft and not a prerelease" "it is marked as a prerelease: unmark it"
    else bad "github.com/$REPO/releases/tag/v$V exists, is not a draft and not a prerelease" "the API answered, but no release object came out of it"; fi
  else
    bad "github.com/$REPO/releases/tag/v$V exists, is not a draft and not a prerelease" "the GitHub API answered nothing for v$V" "a missing or unpublished release is a 404"
  fi

  A="loupe-$V.tar.gz"
  U="https://github.com/$REPO/releases/download/v$V/$A"
  if retry curl -fsSL --proto =https --proto-redir =https --max-time 120 -o "$WORK/$A" -- "$U" 2>/dev/null && retry curl -fsSL --proto =https --proto-redir =https --max-time 30 -o "$WORK/$A.sha256" -- "$U.sha256" 2>/dev/null; then
    ok "the release carries $A and $A.sha256"
    WANT=$(awk '{print $1; exit}' "$WORK/$A.sha256" | tr -d '[:space:]' | tr 'A-F' 'a-f')
    ACTUAL=$(sha "$WORK/$A")
    if [ -n "$WANT" ] && [ "$WANT" = "$ACTUAL" ]; then ok "the archive matches its .sha256"
    else bad "the archive matches its .sha256" "published $WANT" "actual    $ACTUAL"; fi
    # the reference tree comes from the tag itself, read with the tag's own
    # .gitattributes and never through this machine's checkout settings
    TAGT="$WORK/tag-tree"
    rm -rf "$TAGT" && mkdir -p "$TAGT"
    if git -c core.autocrlf=false archive --format=tar "v$V" -- "${SHIPPED[@]}" VERSION 2>/dev/null | tar x -C "$TAGT"; then
      TAGT_OK=1
      ok "the tagged tree v$V was unpacked for comparison"
    else
      TAGT_OK=0
      bad "the tagged tree v$V was unpacked for comparison" "git archive of v$V failed: the tag is corrupt or incomplete"
    fi
    # bind the downloaded archive payload to the tag tree, byte for byte: only
    # the shipping paths (SHIPPED + VERSION) are compared, so unrelated files
    # in older archives do not matter, and any tampering with mods/ (or a
    # stray generated file like gpui-kit.d.ts/jsconfig.json) is caught
    if [ "$TAGT_OK" = 1 ]; then
      rm -rf "$WORK/pub-tree" && mkdir -p "$WORK/pub-tree"
      if tar xzf "$WORK/$A" -C "$WORK/pub-tree" 2>/dev/null; then
        PUBT="$WORK/pub-tree"
        [ -d "$PUBT/loupe-$V" ] && PUBT="$PUBT/loupe-$V"
        # the payload must be real files: diff -r --brief follows symbolic
        # links, so a published main.js that is a symlink into another tree
        # would compare equal and pass --published. Any link among the
        # compared paths, or a loupe-$V directory that is itself a link, is a
        # failure on its own, before diff ever runs; --no-dereference where
        # diff has it is a second, independent guard.
        DIFF_ARGS=(-r --brief)
        if diff --no-dereference /dev/null /dev/null >/dev/null 2>&1; then DIFF_ARGS=(-r --no-dereference --brief); fi
        DIFFERR=""
        if [ -L "$WORK/pub-tree/loupe-$V" ]; then
          DIFFERR+="the archive carries loupe-$V as a symbolic link instead of a directory"$'\n'
        fi
        LINKS=$(for P in "${SHIPPED[@]}" VERSION; do { [ -L "$PUBT/$P" ] || [ -e "$PUBT/$P" ]; } && find "$PUBT/$P" -type l; done)
        if [ -n "$LINKS" ]; then
          DIFFERR+="the archive carries symbolic links where only regular files belong:"$'\n'
          while IFS= read -r L; do [ -n "$L" ] && DIFFERR+="$L"$'\n'; done <<<"$LINKS"
        fi
        DIFFERR=$(head -5 <<<"$DIFFERR")
        if [ -z "$DIFFERR" ]; then
          for P in "${SHIPPED[@]}" VERSION; do
            D=$(diff "${DIFF_ARGS[@]}" "$PUBT/$P" "$TAGT/$P" 2>&1) && D=""
            [ -n "$D" ] && DIFFERR+="$D"$'\n'
          done
          DIFFERR=$(head -5 <<<"$DIFFERR")
        fi
        if [ -z "$DIFFERR" ]; then ok "the archive's shipped payload matches the tagged tree v$V byte for byte"
        else bad "the archive's shipped payload matches the tagged tree v$V byte for byte" "$DIFFERR"
        fi
      else
        bad "the archive unpacks for comparison" "tar could not unpack $A"
      fi
    fi
    INV=$(tar xzOf "$WORK/$A" "loupe-$V/mods/loupe/VERSION" 2>/dev/null | tr -d '[:space:]')
    if [ "$INV" = "$V" ]; then ok "the archive's mods/loupe/VERSION is $V"
    else bad "the archive's mods/loupe/VERSION is $V" "it is '${INV:-missing}'"; fi
    # compare against the tagged tree, never HEAD and never this checkout's
    # working tree: the tag is what was published, and the loose installer an
    # upload machine serves must be byte for byte the one the tag carries
    for I in install.sh install.ps1; do
      if retry curl -fsSL --proto =https --proto-redir =https --max-time 30 -o "$WORK/dl-$I" -- "https://github.com/$REPO/releases/download/v$V/$I" 2>/dev/null; then
        if [ -f "$TAGT/$I" ] && cmp -s "$WORK/dl-$I" "$TAGT/$I"; then
          ok "the release carries $I, byte for byte the one tagged v$V"
        else
          bad "the release carries $I, byte for byte the one tagged v$V" "the published asset differs from what the tagged commit carries: $(wc -c <"$WORK/dl-$I" | tr -d ' ') bytes published, $(wc -c <"$TAGT/$I" 2>/dev/null | tr -d ' ') tagged$(crlf_only "$WORK/dl-$I" "$TAGT/$I")"
        fi
      else
        bad "the release carries $I, byte for byte the one tagged v$V" "could not download https://github.com/$REPO/releases/download/v$V/$I" "without it, the one-line installer has nothing to fetch"
      fi
    done
  else
    bad "the release carries $A and $A.sha256" "could not download $U (or its .sha256)" "without both, there is nothing to verify"
  fi

  verdict "v$V is not published correctly" "PUBLISHED: v$V is on GitHub exactly as tagged"
fi

# ------------------------------------------------------------------------------
if [ "$MODE" != ci ]; then
section "Tree"
DIRTY=$(git status --porcelain)
if [ -z "$DIRTY" ]; then ok "the working tree is clean"
else bad "the working tree is clean" "a release is cut from a commit; commit or remove:" $(head -8 <<<"$DIRTY" | awk '{print $NF}'); fi
fi

section "Versions"
if is_semver "$V"; then ok "VERSION is $V"; else bad "VERSION is X.Y.Z" "got '$V'"; verdict "no version to check" ""; fi
MV=$(tr -d '[:space:]' < mods/loupe/VERSION 2>/dev/null || true)
if [ "$MV" = "$V" ]; then ok "mods/loupe/VERSION is $V too"
else bad "mods/loupe/VERSION equals VERSION" "it is '${MV:-missing}': the installed mod would report the wrong version"; fi

if [ "$MODE" != ci ]; then
  if ! git rev-parse --git-dir >/dev/null 2>&1; then
    bad "this is a git checkout" "the gate reads tags and history; an unpacked release archive has neither"
    STATE=unknown
  else
    HEADC=$(git rev-parse HEAD)
    TAGC=$(git rev-parse -q --verify "refs/tags/v$V^{commit}" 2>/dev/null || true)
    if [ -z "$TAGC" ]; then STATE=candidate
    elif [ "$TAGC" = "$HEADC" ]; then STATE=tagged
    elif git diff --quiet "v$V" HEAD -- "${SHIPPED[@]}"; then STATE=same
    else STATE=unbumped; fi
    case "$STATE" in
      candidate)
        NEWEST=""
        for t in $(git tag -l 'v*'); do
          is_semver "${t#v}" || continue
          if [ -z "$NEWEST" ] || newer "${t#v}" "$NEWEST"; then NEWEST="${t#v}"; fi
        done
        if [ -z "$NEWEST" ] || newer "$V" "$NEWEST"; then ok "$V is newer than every tag here${NEWEST:+ (newest: v$NEWEST)}"
        else bad "$V is newer than every tag here" "v$NEWEST exists"; fi
        if ! git remote get-url origin >/dev/null 2>&1; then
          bad "origin has no tag v$V yet" "this checkout has no origin remote to ask"
        elif RT=$(retry git ls-remote origin "refs/tags/v$V" 2>/dev/null); then
          if [ -z "$RT" ]; then ok "origin has no tag v$V yet"; else bad "origin has no tag v$V yet" "a published tag is never reused: bump VERSION"; fi
        else
          bad "origin answers" "git ls-remote origin failed four times; the tag could not be checked against origin"
        fi
        ;;
      tagged) ok "HEAD is the commit tagged v$V" ;;
      same)   ok "v$V is tagged, and nothing in ${SHIPPED[*]} changed since" ;;
      unbumped)
        bad "VERSION was bumped for what changed" "these changed since v$V, and they are what gets installed:" \
          $(git diff --name-only "v$V" HEAD -- "${SHIPPED[@]}" | head -8) \
          "bump VERSION and mods/loupe/VERSION, and give the change a CHANGELOG section" ;;
    esac
  fi

  section "Changelog"
  if grep -qE "^## \[$V\]" CHANGELOG.md 2>/dev/null; then ok "CHANGELOG.md has a '## [$V]' section"
  else bad "CHANGELOG.md has a '## [$V]' section" "the release notes for $V are missing"; fi
fi

section "Docs"
DOC_FILES=()
for d in README.md README.zh-CN.md; do [ -f "$d" ] && DOC_FILES+=("$d"); done
if [ "${#DOC_FILES[@]}" -eq 0 ]; then
  ok "no README present to pin a release version"
else
  PINNED=$(grep -nE 'releases/download/v[0-9]|img\.shields\.io/badge/release-|loupe-[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz' "${DOC_FILES[@]}" || true)
  if [ -z "$PINNED" ]; then ok "READMEs name no release version (badge and install lines read releases/latest)"
  else bad "READMEs name no release version" "these would go stale at the next release:" $(cut -d: -f1,2 <<<"$PINNED"); fi
fi

section "Sources"
for f in mods/loupe/*.js; do
  if ERR=$(node --check "$f" 2>&1); then ok "$f parses"; else bad "$f parses" "$(head -3 <<<"$ERR")"; fi
done
if PURITY_HITS=$(node -e '
const fs = require("fs"), path = require("path");
function stripComments(src) {
  let out = "", i = 0, n = src.length, canRegex = true;
  const tplStack = [];
  const prevWord = () => { const m = out.slice(-32).match(/([A-Za-z0-9_$]+)\s*$/); return m ? m[1] : ""; };
  while (i < n) {
    const ch = src[i], nx = src[i + 1];
    if (tplStack.length > 0 && ch === "}" && tplStack[tplStack.length - 1] === 0) {
      tplStack.pop(); out += "}"; i++;
      while (i < n) {
        const tc = src[i];
        if (tc === "\\") { out += src.slice(i, i + 2); i += 2; continue; }
        if (tc === "`") { out += "`"; i++; canRegex = false; break; }
        if (tc === "$" && src[i + 1] === "{") { out += "${"; i += 2; tplStack.push(0); canRegex = true; break; }
        out += tc; i++;
      }
      continue;
    }
    if (ch === "/" && nx === "/") { out += "  "; i += 2; while (i < n && src[i] !== "\n") { out += " "; i++; } continue; }
    if (ch === "/" && nx === "*") {
      out += "  "; i += 2;
      while (i < n && !(src[i] === "*" && src[i + 1] === "/")) { out += src[i] === "\n" ? "\n" : " "; i++; }
      if (i < n) { out += "  "; i += 2; }
      continue;
    }
    if (ch === "\x27" || ch === "\"") {
      const q = ch; out += ch; i++;
      while (i < n) {
        if (src[i] === "\\") { out += src.slice(i, i + 2); i += 2; continue; }
        if (src[i] === q) { out += q; i++; break; }
        out += src[i]; i++;
      }
      canRegex = false; continue;
    }
    if (ch === "`") {
      out += "`"; i++;
      while (i < n) {
        const tc = src[i];
        if (tc === "\\") { out += src.slice(i, i + 2); i += 2; continue; }
        if (tc === "`") { out += "`"; i++; canRegex = false; break; }
        if (tc === "$" && src[i + 1] === "{") { out += "${"; i += 2; tplStack.push(0); canRegex = true; break; }
        out += tc; i++;
      }
      continue;
    }
    if (ch === "/" && canRegex) {
      out += "/"; i++; let inClass = false;
      while (i < n) {
        const rc = src[i];
        if (rc === "\\") { out += src.slice(i, i + 2); i += 2; continue; }
        if (rc === "[") inClass = true;
        else if (rc === "]" && inClass) inClass = false;
        else if (rc === "/" && !inClass) { out += "/"; i++; break; }
        else if (rc === "\n") break;
        out += rc; i++;
      }
      while (i < n && /[a-z]/i.test(src[i])) { out += src[i]; i++; }
      canRegex = false; continue;
    }
    if (tplStack.length > 0) {
      if (ch === "{") tplStack[tplStack.length - 1]++;
      else if (ch === "}") tplStack[tplStack.length - 1]--;
    }
    out += ch;
    if (!/\s/.test(ch)) {
      if (/[A-Za-z0-9_$\])]/.test(ch)) {
        canRegex = /^(return|throw|case|default|typeof|void|delete|in|instanceof|of|await|yield|else|do|new)$/.test(prevWord());
      } else { canRegex = true; }
    }
    i++;
  }
  return out;
}
function walk(dir, res = []) {
  for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, ent.name);
    if (ent.isDirectory()) walk(p, res);
    else if (ent.isFile() && ent.name.endsWith(".js")) res.push(p);
  }
  return res.sort();
}
const re = /\bfrom\s*["\x27]node:|(?<![.\w$])import\s*(?:\(\s*["\x27`]|["\x27])node:|(?<![.\w$])require\s*\(|\bBuffer\b|\bTextDecoder\b|\bTextEncoder\b|\batob\s*\(|\bbtoa\s*\(|\bsetTimeout\s*\(|\bsetInterval\s*\(|\bprocess\.|(?<![.\w$])new\s+URL\s*\(|\boverflow_(?:[xy]_)?scrollbar\s*\(/g;
const hits = [];
for (const f of walk("mods")) {
  const clean = stripComments(fs.readFileSync(f, "utf8"));
  for (const m of clean.matchAll(re)) {
    const ln = clean.slice(0, m.index).split("\n").length;
    hits.push(`${f}:${ln}: ${m[0].replace(/\s+/g, " ")}`);
  }
}
if (hits.length) { console.log(hits.join("\n")); process.exit(1); }
' 2>&1); then
  ok "mods/*.js stay pure QuickJS ESM (no node:, require(), Buffer, timers, TextDecoder, new URL, process)"
else
  PURITY_LINES=()
  while IFS= read -r l; do [ -n "$l" ] && PURITY_LINES+=("$l"); done <<<"$PURITY_HITS"
  bad "mods/*.js stay pure QuickJS ESM" "${PURITY_LINES[@]}"
fi
for f in mods/loupe/mod.json; do
  check "$f is valid JSON" python3 -c 'import json,sys;json.load(open(sys.argv[1],encoding="utf-8"))' "$f"
done
HERDR_BIN=$(PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin" command -v herdr-app 2>/dev/null || true)
if [ -n "$HERDR_BIN" ]; then
  if ERR=$("$HERDR_BIN" check mods/loupe 2>&1); then ok "herdr-app check mods/loupe"; else bad "herdr-app check mods/loupe" "$(tail -5 <<<"$ERR")"; fi
elif [ "$REQUIRE_HERDR_APP" = 1 ]; then
  bad "herdr-app check mods/loupe" "herdr-app is not installed here, and LOUPE_REQUIRE_HERDR_APP=1 (or --require-herdr-app) requires it" "install Herdr, or drop the requirement"
else
  skipped "herdr-app check (Herdr is not installed here): run this gate once on a machine that has it"
fi
# The Windows installer must at least parse; CI parses it with the real AST.
if command -v pwsh >/dev/null 2>&1; then
  if pwsh -NoProfile -Command '$e=$null;[void][System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path "install.ps1").Path,[ref]$null,[ref]$e);if($e){exit 1}' >/dev/null 2>&1; then
    ok "install.ps1 parses (PowerShell AST)"
  else bad "install.ps1 parses (PowerShell AST)"; fi
else
  skipped "install.ps1 PowerShell AST parse (pwsh not installed; windows-latest CI parses it)"
fi

section "Tests"
if env -u FORCE_COLOR NO_COLOR=1 NODE_OPTIONS=--experimental-vm-modules node --test --test-reporter=spec tests/*.test.mjs >"$WORK/tests" 2>&1; then
  N=$(awk '$1 == "ℹ" && $2 == "pass" {print $3}' "$WORK/tests")
  S=$(awk '$1 == "ℹ" && $2 == "skipped" {print $3}' "$WORK/tests")
  if [[ "${N:-}" =~ ^[0-9]+$ ]] && [[ "${S:-}" =~ ^[0-9]+$ ]]; then
    if [ "$S" -eq 0 ]; then
      ok "node --test tests/*.test.mjs: $N passed"
    else
      SKIP_LINES=$(grep -E '^[[:space:]]*﹣' "$WORK/tests" || true)
      SKIP_LINE_COUNT=$(printf '%s\n' "$SKIP_LINES" | awk 'NF {n++} END {print n+0}')
      UNEXPECTED_SKIPS=$(printf '%s\n' "$SKIP_LINES" | grep -Ev '# Linux-only([[:space:]]|$)' || true)
      if [ "$(uname -s)" != "Linux" ] && [ "$SKIP_LINE_COUNT" -eq "$S" ] && [ -z "$UNEXPECTED_SKIPS" ]; then
        ok "node --test tests/*.test.mjs: $N passed"
        skipped "$S Linux-only test(s) skipped on $(uname -s)"
      else
        bad "no test is skipped under the gate" "$S skipped:" "$(printf '%s\n' "$SKIP_LINES" | head -5)"
      fi
    fi
  else
    bad "node --test summary was parsed" "expected numeric pass/skipped counts, got pass='${N:-}' skipped='${S:-}'"
  fi
else
  cat "$WORK/tests"
  bad "node --test tests/*.test.mjs" "see the output above"
fi

# ------------------------------------------------------------------------------
if [ "$MODE" != ci ] && [ -n "$OUT" ] && [ "$fail" -eq 0 ] && { [ "$STATE" = candidate ] || [ "$STATE" = tagged ]; }; then
  section "Release assets"
  A="loupe-$V.tar.gz"
  PACKROOT="loupe-$V"
  # Pack HEAD, never the working tree: a dirty or newline-mangled working file
  # must not reach an upload set. The two generated editor artifacts are dropped
  # even if someone committed them.
  if git -c core.autocrlf=false archive --format=tar.gz --prefix="$PACKROOT/" -o "$WORK/$A" HEAD -- . \
      ':(exclude)mods/loupe/gpui-kit.d.ts' ':(exclude)mods/loupe/jsconfig.json' 2>"$WORK/err"; then
    printf '%s  %s\n' "$(sha "$WORK/$A")" "$A" > "$WORK/$A.sha256"
    ok "packed HEAD as $A ($(sha "$WORK/$A" | cut -c1-12)…)"
    INV=$(tar xzOf "$WORK/$A" "$PACKROOT/mods/loupe/VERSION" 2>/dev/null | tr -d '[:space:]')
    if [ "$INV" = "$V" ]; then ok "the archive's mods/loupe/VERSION is $V"; else bad "the archive's mods/loupe/VERSION is $V" "it is '${INV:-missing}': is the file committed?"; fi
  else
    bad "git archive packs HEAD as $A" "$(head -3 "$WORK/err")"
  fi
  # every step of the export is checked on its own: a failed write must never
  # end up behind a READY verdict
  EXPORTED=yes
  mkdir -p "$OUT" 2>"$WORK/out-err" || { bad "the export folder $OUT can be created" "$(head -2 "$WORK/out-err")"; EXPORTED=no; }
  if [ "$EXPORTED" = yes ]; then
    for I in "$WORK/$A" "$WORK/$A.sha256"; do
      if ! cp "$I" "$OUT/" 2>"$WORK/out-err"; then bad "$(basename "$I") is exported to $OUT" "$(head -2 "$WORK/out-err")"; EXPORTED=no; fi
    done
  fi
  if [ "$EXPORTED" = yes ]; then
    for I in install.sh install.ps1; do
      if ! tar xzOf "$WORK/$A" "$PACKROOT/$I" > "$OUT/$I" 2>"$WORK/out-err"; then bad "$I is extracted from the packed archive into $OUT" "$(head -2 "$WORK/out-err")"; EXPORTED=no; fi
    done
    chmod +x "$OUT/install.sh" 2>/dev/null || true
  fi
  if [ "$EXPORTED" = yes ]; then
    printf '\nLeft in %s:\n  %s\n  %s\n  %s\n  %s\n' "$OUT" "$A" "$A.sha256" install.sh install.ps1
  fi
elif [ "$MODE" != ci ] && [ -n "$OUT" ] && [ "$fail" -eq 0 ]; then
  echo "Skipping export to $OUT (state=$STATE): nothing that ships changed since v$V"
fi

if [ "$MODE" = ci ]; then
  verdict "the quality gate found failures" "CI OK: syntax, JSON, docs and tests all pass"
fi

case "$STATE" in
  candidate) verdict "HEAD is not ready to be v$V" "READY: tag HEAD as v$V (git tag -a v$V -m v$V), publish, then run: scripts/release-check.sh --published" ;;
  tagged)    verdict "v$V is tagged here, but the tree it tags does not pass" "READY: HEAD is already tagged v$V. After publishing, run: scripts/release-check.sh --published" ;;
  same)      verdict "the tree does not pass" "NOTHING TO DO: v$V is already out and nothing that ships changed since. To release, bump VERSION first." ;;
  unbumped)  verdict "what gets installed changed since v$V, but VERSION is still $V" "" ;;
  *)         verdict "the release state could not be determined" "" ;;
esac