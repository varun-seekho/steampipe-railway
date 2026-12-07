#!/bin/sh
set -e

require() {
  for v in "$@"; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || { echo "Missing required variable: $v" >&2; exit 1; }
  done
}

require GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET PUBLIC_URL JWT_SIGNING_KEY

[ -n "${AWS_ACCOUNTS:-}" ] || [ -n "${GCP_PROJECTS:-}" ] || {
  echo "Set AWS_ACCOUNTS and/or GCP_PROJECTS; there is nothing to query otherwise." >&2
  exit 1
}

umask 077
mkdir -p "$HOME/.steampipe/config"
# Never fall back to static AWS keys, even if someone sets them
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE

# ---------------------------------------------------------------- AWS
AWS_CONFIG="$HOME/.steampipe/config/aws.spc"
if [ -n "${AWS_ACCOUNTS:-}" ]; then
  require RA_CERT_B64 RA_KEY_B64 RA_TRUST_ANCHOR_ARN RA_PROFILE_ARN RA_ROLE_ARN

  ROLE_NAME="${AWS_ROLE_NAME:-SteampipeReadOnly}"
  RA_REGION=$(echo "$RA_TRUST_ANCHOR_ARN" | cut -d: -f4)
  RA_DIR="$HOME/.roles-anywhere"
  HELPER="${SIGNING_HELPER:-/usr/local/bin/aws_signing_helper}"
  mkdir -p "$RA_DIR" "$HOME/.aws"

  # Certificate + key from Railway variables -> files only this user can read
  echo "$RA_CERT_B64" | base64 -d > "$RA_DIR/client.pem"
  echo "$RA_KEY_B64"  | base64 -d > "$RA_DIR/client.key"
  unset RA_CERT_B64 RA_KEY_B64

  echo "Certificate expires: $(openssl x509 -in "$RA_DIR/client.pem" -noout -enddate 2>/dev/null | cut -d= -f2 || echo unknown)"

  HELPER_CMD="$HELPER credential-process --certificate $RA_DIR/client.pem --private-key $RA_DIR/client.key --trust-anchor-arn $RA_TRUST_ANCHOR_ARN --profile-arn $RA_PROFILE_ARN --role-arn $RA_ROLE_ARN --region $RA_REGION"

  # Regions: "us-east-1,eu-west-1" -> ["us-east-1", "eu-west-1"]; default all.
  if [ -n "${AWS_REGIONS:-}" ]; then
    REGIONS="[$(echo "$AWS_REGIONS" | tr -d ' ' | sed 's/[^,][^,]*/"&"/g; s/,/, /g')]"
  else
    REGIONS='["*"]'
  fi

  # Base profile: short-lived SteampipeHub credentials from Roles Anywhere
  cat > "$HOME/.aws/config" <<BASE
[profile steampipe-hub]
credential_process = $HELPER_CMD
region = $RA_REGION

BASE
  : > "$HOME/.aws/credentials"

  # Aggregator named "aws" sorts first, so unqualified table names query ALL accounts.
  cat > "$AWS_CONFIG" <<AGG
connection "aws" {
  plugin      = "aws"
  type        = "aggregator"
  connections = ["aws_*"]
}
AGG

  # AWS_ACCOUNTS="prod=111111111111,staging=222222222222"
  for entry in $(echo "$AWS_ACCOUNTS" | tr ',' ' '); do
    name=$(echo "${entry%%=*}" | tr 'A-Z-' 'a-z_')
    id="${entry#*=}"
    echo "$name" | grep -Eq '^[a-z][a-z0-9_]*$' || { echo "Bad account name: $name" >&2; exit 1; }
    echo "$id" | grep -Eq '^[0-9]{12}$' || { echo "Bad account id for $name: $id" >&2; exit 1; }

    cat >> "$HOME/.aws/config" <<PROFILE
[profile $name]
role_arn = arn:aws:iam::$id:role/$ROLE_NAME
source_profile = steampipe-hub
role_session_name = steampipe-railway

PROFILE

    cat >> "$AWS_CONFIG" <<CONN

connection "aws_$name" {
  plugin  = "aws"
  profile = "$name"
  regions = $REGIONS
}
CONN
    echo "Configured account aws_$name ($id)"
  done
else
  rm -f "$AWS_CONFIG"
  echo "AWS_ACCOUNTS not set; AWS disabled."
fi

# ---------------------------------------------------------------- GCP
GCP_CONFIG="$HOME/.steampipe/config/gcp.spc"
GCP_NAMES=""
if [ -n "${GCP_PROJECTS:-}" ]; then
  require GCP_CREDENTIALS_B64

  GCP_DIR="$HOME/.gcp"
  GCP_CREDS="$GCP_DIR/credentials.json"
  mkdir -p "$GCP_DIR"
  echo "$GCP_CREDENTIALS_B64" | base64 -d > "$GCP_CREDS"
  unset GCP_CREDENTIALS_B64
  # Steampipe should use only the file below, never ambient credentials
  unset GOOGLE_APPLICATION_CREDENTIALS CLOUDSDK_CONFIG

  # Accept a service account key or a Workload Identity Federation config
  GCP_IDENTITY=$(python3 - "$GCP_CREDS" <<'PY'
import json, sys
try:
    c = json.load(open(sys.argv[1]))
except Exception:
    sys.exit("GCP_CREDENTIALS_B64 is not base64-encoded JSON.")
t = c.get("type")
if t == "service_account":
    print(c.get("client_email", "unknown service account"))
elif t == "external_account":
    print("workload identity federation (" + c.get("audience", "?") + ")")
else:
    sys.exit(f"GCP credentials type {t!r} not supported; use a service_account key or external_account config.")
PY
  ) || exit 1
  echo "GCP identity: $GCP_IDENTITY"

  # Aggregator named "gcp" sorts before "gcp_*", so unqualified tables query ALL projects.
  cat > "$GCP_CONFIG" <<AGG
connection "gcp" {
  plugin      = "gcp"
  type        = "aggregator"
  connections = ["gcp_*"]
}
AGG

  # GCP_PROJECTS="prod=my-prod-project,staging=my-staging-project"
  for entry in $(echo "$GCP_PROJECTS" | tr ',' ' '); do
    name=$(echo "${entry%%=*}" | tr 'A-Z-' 'a-z_')
    id="${entry#*=}"
    echo "$name" | grep -Eq '^[a-z][a-z0-9_]*$' || { echo "Bad project name: $name" >&2; exit 1; }
    echo "$id" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' || { echo "Bad project id for $name: $id" >&2; exit 1; }

    cat >> "$GCP_CONFIG" <<CONN

connection "gcp_$name" {
  plugin      = "gcp"
  project     = "$id"
  credentials = "$GCP_CREDS"
}
CONN
    GCP_NAMES="$GCP_NAMES gcp_$name"
    echo "Configured project gcp_$name ($id)"
  done
else
  rm -f "$GCP_CONFIG"
  echo "GCP_PROJECTS not set; GCP disabled."
fi

if [ "${DRY_RUN:-}" = "1" ]; then
  for f in "$AWS_CONFIG" "$GCP_CONFIG" "$HOME/.aws/config"; do
    [ -f "$f" ] && { echo "--- $f"; cat "$f"; }
  done
  exit 0
fi

# Fail fast with a clear message if the certificate setup is wrong
if [ -n "${AWS_ACCOUNTS:-}" ]; then
  if ! $HELPER_CMD > /dev/null; then
    echo "Roles Anywhere sign-in failed. Check the certificate, the three RA_* ARNs, and that the cert hasn't expired." >&2
    exit 1
  fi
  echo "Roles Anywhere OK."
fi

# Database only listens inside the container
steampipe service start --database-listen local

echo "Waiting for Steampipe..."
until steampipe query "select 1" >/dev/null 2>&1; do sleep 2; done
echo "Steampipe ready."

# Warn (don't stop) if a GCP project can't be read, so one bad project
# doesn't take down the whole server.
for conn in $GCP_NAMES; do
  if steampipe query "select project_id from $conn.gcp_project" >/dev/null 2>&1; then
    echo "GCP OK: $conn"
  else
    echo "WARNING: can't read $conn. Check the project ID, that the identity has roles/viewer there, and that the Cloud Resource Manager API is enabled." >&2
  fi
done

exec python /home/steampipe/server.py
