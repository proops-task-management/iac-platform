#!/usr/bin/env bash
# ===========================================================================
# seed-ssm.sh — one-time SSM Parameter Store seeding (IRD-019).
#
# Single source of truth for every secret value = SSM (SecureString). This
# script NEVER writes secrets through Terraform (keeps values out of tfstate),
# and never prints a value.
#
# IDEMPOTENT — re-running it changes nothing that already exists (MIN-17):
#   - a GENERATED value (passwords, JWT keypair) is created only when its
#     parameter is missing. Until 2026-12-12 every run regenerated all of them,
#     so adding one new secret silently rotated eight others.
#   - a SUPPLIED value (set in the env file) is always written: you asked for it.
#   - ROTATE=1 regenerates every generated value on purpose (rotation, ADR-008).
#
# Reads plaintext inputs from a gitignored env file (default ~/.proops-secrets.env,
# template: scripts/seed-ssm.env.example). Values not supplied are generated:
#   DB/Redis/Grafana passwords -> openssl rand -base64 24
#   JWT keypair                -> openssl genrsa 2048 (+ rsa -pubout)
# Inputs that must be supplied by you (external systems), skipped when absent:
#   DISCORD_WEBHOOK_URL, SONAR_TOKEN, GHCR_PULL_USERNAME + GHCR_PULL_TOKEN
#
# Usage:
#   ./scripts/seed-ssm.sh            # seed env=dev in ap-southeast-1
#   ENV=dev REGION=ap-southeast-1 SECRETS_FILE=~/.proops-secrets.env ./scripts/seed-ssm.sh
#   ROTATE=1 ./scripts/seed-ssm.sh   # deliberately regenerate every generated value
# ===========================================================================
set -euo pipefail

ENV="${ENV:-dev}"
REGION="${REGION:-ap-southeast-1}"
SECRETS_FILE="${SECRETS_FILE:-$HOME/.proops-secrets.env}"
ROTATE="${ROTATE:-0}"

# --- Secure scratch dir for values (0700; shredded on exit) ------------------
WORKDIR="$(mktemp -d)"
chmod 700 "$WORKDIR"
cleanup() {
  if command -v shred >/dev/null 2>&1; then
    find "$WORKDIR" -type f -exec shred -u {} + 2>/dev/null || true
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

# --- Load operator-supplied inputs (optional overrides) ----------------------
if [[ -f "$SECRETS_FILE" ]]; then
  set -a
  # SECRETS_FILE is an operator-supplied runtime path, so shellcheck cannot follow it to
  # verify what it defines; the [[ -f ]] guard above already proves it exists. The directive
  # must sit immediately above `source` and `source` must be its own statement — it was
  # previously above `set -a; source ...; set +a`, where it bound to `set -a` and suppressed
  # nothing at all. Nobody could see that, because no gate ran shellcheck (MIN-60).
  # shellcheck disable=SC1090
  source "$SECRETS_FILE"
  set +a
  echo "Loaded inputs from $SECRETS_FILE"
else
  echo "No $SECRETS_FILE found — generating all passwords, skipping externally-supplied secrets."
fi

gen_pw() { openssl rand -base64 24; }

# Write a value to a temp file (never echoed) and return its path.
val_file() {
  local value="$2" f="$WORKDIR/$1"   # no `name` local — $1 is used directly (was dead, SC2034)
  printf '%s' "$value" > "$f"
  chmod 600 "$f"
  printf '%s' "$f"
}

# put a SecureString from a file (file:// keeps the value off the process list).
put_secure() {
  local path="$1" file="$2"
  aws ssm put-parameter \
    --region "$REGION" \
    --name "$path" \
    --type SecureString \
    --overwrite \
    --value "file://$file" \
    --output text --query 'Version' >/dev/null
  echo "  seeded $path"
}

echo "== Seeding SSM (env=$ENV, region=$REGION, rotate=$ROTATE) =="

# --- What already exists (names only — never values) -------------------------
# Deliberately NOT `|| true`: if this lookup fails, every parameter would look
# missing and the generated ones would all be regenerated — the exact silent
# rotation this check exists to prevent. Fail loudly instead.
EXISTING="$(aws ssm get-parameters-by-path --region "$REGION" --path "/proops" --recursive \
  --query 'Parameters[].Name' --output text | tr '\t' '\n')"
exists() { grep -qxF "$1" <<<"$EXISTING"; }

# A value counts as supplied only if it is set AND is not the template's
# `change_me` placeholder — a copied-but-unedited env file must not overwrite a
# real secret with the word "change_me".
supplied() { [[ -n "$1" && "$1" != "change_me" ]]; }

# GHCR accepts only a CLASSIC PAT (ghp_…). A fine-grained one (github_pat_…) is
# accepted by the GitHub API, seeds fine, and then fails every image pull with a
# 403 that reads like a permission problem ("Resource not accessible by personal
# access token"), not like a wrong token type. Found on 2026-12-12 at $0, before
# any pod hit ImagePullBackOff. Refuse it here, before anything is written.
if supplied "${GHCR_PULL_TOKEN:-}" && [[ "$GHCR_PULL_TOKEN" == github_pat_* ]]; then
  echo "ERROR: GHCR_PULL_TOKEN is a fine-grained PAT (github_pat_...)." >&2
  echo "       GHCR accepts only a CLASSIC PAT (ghp_...) with read:packages." >&2
  echo "       Nothing was written to SSM." >&2
  exit 1
fi

# --- Generated passwords (override via env file) -----------------------------
# NO associative arrays — macOS ships bash 3.2, which lacks `declare -A` (that
# fails with "operand expected"). Portable helper + explicit calls instead.
seed_generated() {
  local path="$1" var="$2" value
  eval "value=\${$var:-}"                 # read $MYSQL_ROOT_PASSWORD etc. (var name is a trusted literal)
  if ! supplied "$value" && exists "$path" && [[ "$ROTATE" != "1" ]]; then
    echo "  kept   $path (exists; ROTATE=1 regenerates)"
    return 0
  fi
  supplied "$value" || value="$(gen_pw)"  # blank/unset/placeholder -> generate
  put_secure "$path" "$(val_file "$(echo "$path" | tr '/' '_')" "$value")"
}

seed_generated "/proops/$ENV/mysql/root_password"      MYSQL_ROOT_PASSWORD
seed_generated "/proops/$ENV/mysql/user_svc_password"  MYSQL_USER_SVC_PASSWORD
seed_generated "/proops/$ENV/mysql/task_svc_password"  MYSQL_TASK_SVC_PASSWORD
seed_generated "/proops/$ENV/mysql/notif_svc_password" MYSQL_NOTIF_SVC_PASSWORD
seed_generated "/proops/$ENV/redis/password"           REDIS_PASSWORD
seed_generated "/proops/global/grafana/admin_password" GRAFANA_ADMIN_PASSWORD

# --- JWT keypair (RS256, IRD-019) -------------------------------------------
# Reuse the D6 keypair if pointed at it; otherwise generate a fresh 2048-bit key.
JWT_PRIV="$WORKDIR/jwt_private.pem"
JWT_PUB="$WORKDIR/jwt_public.pem"
if [[ -n "${JWT_PRIVATE_KEY_FILE:-}" && -f "${JWT_PRIVATE_KEY_FILE}" ]]; then
  cp "$JWT_PRIVATE_KEY_FILE" "$JWT_PRIV"
  openssl rsa -in "$JWT_PRIV" -pubout -out "$JWT_PUB" 2>/dev/null
  echo "  using JWT private key from $JWT_PRIVATE_KEY_FILE"
elif exists "/proops/$ENV/jwt/private_key" && exists "/proops/$ENV/jwt/public_key" && [[ "$ROTATE" != "1" ]]; then
  # The pair is kept or replaced TOGETHER — never one half, or the gateway's
  # public key stops matching user-service's signing key.
  JWT_PRIV="" JWT_PUB=""
  echo "  kept   /proops/$ENV/jwt/{private,public}_key (exist; ROTATE=1 regenerates)"
else
  openssl genrsa -out "$JWT_PRIV" 2048 2>/dev/null
  openssl rsa -in "$JWT_PRIV" -pubout -out "$JWT_PUB" 2>/dev/null
  echo "  generated fresh JWT keypair"
fi
if [[ -n "$JWT_PRIV" ]]; then
  chmod 600 "$JWT_PRIV" "$JWT_PUB"
  put_secure "/proops/$ENV/jwt/private_key" "$JWT_PRIV"
  put_secure "/proops/$ENV/jwt/public_key" "$JWT_PUB"
fi

# --- Externally-supplied secrets (skip with a warning if absent) -------------
if supplied "${DISCORD_WEBHOOK_URL:-}"; then
  put_secure "/proops/global/discord/webhook_url" "$(val_file discord "$DISCORD_WEBHOOK_URL")"
else
  echo "  SKIP /proops/global/discord/webhook_url (set DISCORD_WEBHOOK_URL in $SECRETS_FILE)"
fi
if supplied "${SONAR_TOKEN:-}"; then
  put_secure "/proops/ci/sonar_token" "$(val_file sonar "$SONAR_TOKEN")"
else
  echo "  SKIP /proops/ci/sonar_token (set SONAR_TOKEN in $SECRETS_FILE)"
fi
# GHCR pull credential (ADR-013): ESO renders it into the per-namespace
# `ghcr-pull` dockerconfigjson Secret. A CLASSIC PAT with ONLY read:packages —
# GHCR does not accept fine-grained PATs. Both halves or neither.
if supplied "${GHCR_PULL_USERNAME:-}" && supplied "${GHCR_PULL_TOKEN:-}"; then
  put_secure "/proops/global/ghcr/pull_username" "$(val_file ghcr_user "$GHCR_PULL_USERNAME")"
  put_secure "/proops/global/ghcr/pull_token" "$(val_file ghcr_token "$GHCR_PULL_TOKEN")"
else
  echo "  SKIP /proops/global/ghcr/pull_{username,token} (set GHCR_PULL_USERNAME + GHCR_PULL_TOKEN in $SECRETS_FILE)"
fi

# --- Inventory diff (present vs the IRD-019 inventory) -----------------------
echo
echo "== Inventory check (IRD-019) =="
EXPECTED=(
  "/proops/$ENV/mysql/root_password"
  "/proops/$ENV/mysql/user_svc_password"
  "/proops/$ENV/mysql/task_svc_password"
  "/proops/$ENV/mysql/notif_svc_password"
  "/proops/$ENV/redis/password"
  "/proops/$ENV/jwt/private_key"
  "/proops/$ENV/jwt/public_key"
  "/proops/global/grafana/admin_password"
  "/proops/global/discord/webhook_url"
  "/proops/global/ghcr/pull_username"
  "/proops/global/ghcr/pull_token"
  "/proops/ci/sonar_token"
)
PRESENT="$(aws ssm get-parameters-by-path --region "$REGION" --path "/proops" --recursive \
  --query 'Parameters[].Name' --output text | tr '\t' '\n')"
for p in "${EXPECTED[@]}"; do
  if grep -qxF "$p" <<<"$PRESENT"; then echo "  ✅ $p"; else echo "  ❌ MISSING $p"; fi
done
echo
echo "  ℹ  /proops/dev/k3s/token + /proops/dev/k3s/server-ip are written by"
echo "     Ansible at D10 (IRD-016) — not by this script. Inventory reaches 14 then."
echo "== Done =="
