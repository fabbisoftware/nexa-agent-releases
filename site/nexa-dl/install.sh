#!/usr/bin/env bash
#
# NEXA CLI installer — self-contained, install/update over curl.
#
#   curl -fsSL https://downloads.agilekit.cc/nexa-dl/install.sh | bash
#
# Options (pass after `| bash -s --`):
#   --version <v>   install a specific version (default: latest from versions.json)
#   --update        alias for a normal run (install is idempotent = update)
#   --help          show this help
#
set -euo pipefail

BASE_URL="${NEXA_DL_BASE_URL:-https://downloads.agilekit.cc/nexa-dl}"   # Pages: small files
TGZ_BASE="${NEXA_DL_TGZ_BASE:-https://dl.agilekit.cc}"                 # R2: tarball (>25MiB)
DEFAULT_VERSION="3.13.0"   # the latest version when this installer was rendered (shown in errors)
REQ_NODE_MAJOR=22

c_reset=$'\033[0m'; c_red=$'\033[31m'; c_grn=$'\033[32m'; c_ylw=$'\033[33m'; c_dim=$'\033[2m'
info()  { printf '%s\n' "$*"; }
ok()    { printf '%s✓%s %s\n' "$c_grn" "$c_reset" "$*"; }
warn()  { printf '%s⚠%s %s\n' "$c_ylw" "$c_reset" "$*" >&2; }
die()   { printf '%s✗%s %s\n' "$c_red" "$c_reset" "$*" >&2; exit 1; }

VERSION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --version=*) VERSION="${1#*=}" ;;
    --version)   shift; VERSION="${1:-}"; [ -n "$VERSION" ] || die "--version needs a value" ;;
    --update)    : ;;  # install is idempotent; a re-run upgrades in place
    --help|-h)
      sed -n '2,11p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) warn "ignoring unknown option $1" ;;
  esac
  shift
done
VERSION="${VERSION#v}"

# --- preflight -------------------------------------------------------------
command -v node >/dev/null 2>&1 || die "node not found. Install Node ${REQ_NODE_MAJOR}+ from https://nodejs.org and retry."
command -v npm  >/dev/null 2>&1 || die "npm not found. It ships with Node ${REQ_NODE_MAJOR}+ — reinstall Node and retry."

NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
if [ "$NODE_MAJOR" -lt "$REQ_NODE_MAJOR" ]; then
  die "Node ${REQ_NODE_MAJOR}+ required, found $(node -v). Upgrade Node and retry."
fi
ok "node $(node -v), npm $(npm -v)"

# --- resolve version and its sha256 from the index ---------------------------
# The index is the only source of the checksum: without it nothing is installed.
INDEX="$(curl -fsSL "$BASE_URL/versions.json" 2>/dev/null || true)"
[ -n "$INDEX" ] || die "cannot read $BASE_URL/versions.json (latest was ${DEFAULT_VERSION} when this installer was published); without it the tarball's sha256 cannot be checked, so nothing was installed. Retry shortly."
RESOLVED="$(printf '%s' "$INDEX" | node -e '
  let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
    let idx; try { idx = JSON.parse(s); } catch { console.log("ERR versions.json is not JSON"); return; }
    const want = process.argv[1] || idx.latest;
    const e = (idx.versions || []).find((v) => v.version === want);
    if (!e) { console.log(`ERR version ${want} is not listed in versions.json`); return; }
    if (!/^[0-9a-f]{64}$/.test(e.sha256 || "")) { console.log(`ERR versions.json has no sha256 for ${want}`); return; }
    console.log(`${e.version} ${e.sha256}`);
  });' "$VERSION")"
case "$RESOLVED" in
  ERR*) die "${RESOLVED#ERR } ($BASE_URL/versions.json); nothing was installed." ;;
  "")   die "could not read $BASE_URL/versions.json; nothing was installed." ;;
esac
VERSION="${RESOLVED%% *}"
WANT_SHA="${RESOLVED##* }"
TGZ_URL="$TGZ_BASE/nexa-${VERSION}.tgz"
info "${c_dim}Installing NEXA CLI ${VERSION} from ${TGZ_URL}${c_reset}"

# --- download and check sha256 before anything changes ----------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
TGZ="$WORK/nexa-${VERSION}.tgz"
curl -fsSL -o "$TGZ" "$TGZ_URL" || die "download failed ($TGZ_URL); nothing was installed. Retry shortly."
GOT_SHA="$(node -e 'const h = require("crypto").createHash("sha256"); h.update(require("fs").readFileSync(process.argv[1])); console.log(h.digest("hex"))' "$TGZ")"
if [ "$GOT_SHA" != "$WANT_SHA" ]; then
  die "checksum mismatch for nexa-${VERSION}.tgz: got ${GOT_SHA}, versions.json lists ${WANT_SHA}. Nothing was installed."
fi
ok "sha256 verified (${WANT_SHA})"

# already installed? → uninstall-then-install (#229): `npm i -g` OVER an existing
# global install of this self-contained bundle (bundledDependencies, 370+ pkgs)
# crashes some npm versions with "Cannot read properties of null (reading 'package')"
# while arborist diffs the old tree. Removing first avoids the diff entirely.
# Ordering is safe: the new tarball is already downloaded and checked, so a dead
# link or a bad file can never leave the machine without a CLI.
if command -v nexa >/dev/null 2>&1; then
  CUR="$(nexa --version 2>/dev/null || echo '?')"
  info "${c_dim}Found existing nexa ${CUR} → updating to ${VERSION}${c_reset}"
  if npm rm -g @fabbi-product-nexa/nexa-cli >/dev/null 2>&1; then
    ok "removed existing install (pre-clean for npm global-update quirk, #229)"
  else
    warn "pre-clean 'npm rm -g' failed — continuing with in-place install"
  fi
fi

# --- install ---------------------------------------------------------------
# The tarball bundles every dependency (bundledDependencies): no registry and no
# NEXA_NPM_TOKEN. All native addons (better-sqlite3, koffi, …) ship prebuilt and their
# install/postinstall scripts are stripped at pack time — so a plain install just works.
if ! npm install -g "$TGZ"; then
  die "npm install failed. If it is a permissions error, retry with sudo or set a user prefix:
  npm config set prefix ~/.npm-global && export PATH=\"\$HOME/.npm-global/bin:\$PATH\""
fi

# --- verify ----------------------------------------------------------------
if ! command -v nexa >/dev/null 2>&1; then
  warn "nexa installed but not on PATH. Add your npm global bin to PATH:"
  warn "  export PATH=\"\$(npm prefix -g)/bin:\$PATH\""
  exit 0
fi

INSTALLED="$(nexa --version 2>/dev/null || echo '?')"
ok "NEXA CLI ${INSTALLED} installed"
cat <<EOF

Next steps:
  ${c_dim}# scaffold a project in the current directory${c_reset}
  nexa init
  ${c_dim}# check environment + gates${c_reset}
  nexa doctor
  ${c_dim}# see all commands${c_reset}
  nexa --help

Docs: ${BASE_URL}/
EOF
