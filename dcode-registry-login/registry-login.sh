#!/usr/bin/env bash
# Usage: registry-login.sh --role <arn> [--registry <host>] [--json|--export|--terraformrc]
set -euo pipefail

REGISTRY="${REGISTRY_HOST:-registry.dcode.tech}"
ROLE_ARN=""
OUTPUT="export"
SESSION_NAME="registry-login-${CODEBUILD_BUILD_ID:-${GITHUB_RUN_ID:-$$}}"
SESSION_NAME="${SESSION_NAME//[^A-Za-z0-9=,.@_-]/-}"
SESSION_NAME="${SESSION_NAME:0:64}"

tf_token_suffix() {
  # Terraform: '.' -> '_', '-' -> '__' (see TF_TOKEN_<host> docs).
  printf '%s' "$1" | sed 's/-/__/g; s/\./_/g'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --role) ROLE_ARN="$2"; shift 2 ;;
    --registry) REGISTRY="$2"; shift 2 ;;
    --terraformrc) OUTPUT="terraformrc"; shift ;;
    --export) OUTPUT="export"; shift ;;
    --json) OUTPUT="json"; shift ;;
    -h|--help)
      printf '%s\n' \
        "Usage: registry-login.sh --role <arn> [--registry <host>] [--json|--export|--terraformrc]" \
        "  --role       IAM role to assume in the Dcode registry account" \
        "  --registry   Registry host (default: registry.dcode.tech)" \
        "  --json       Print the login JSON response" \
        "  --export     Print export TF_TOKEN_<host>=... (default)" \
        "  --terraformrc Write ~/.terraformrc credentials block"
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

log() { printf 'registry-login: %s\n' "$*" >&2; }

# --- 1. credentials ------------------------------------------------------------
if [[ -n "$ROLE_ARN" ]]; then
  log "assuming $ROLE_ARN"
  creds="$(aws sts assume-role --role-arn "$ROLE_ARN" --role-session-name "$SESSION_NAME" \
            --duration-seconds 900 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<<"$creds"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
elif [[ -z "${AWS_ACCESS_KEY_ID:-}" ]]; then
  # profile / container / instance credentials: let the CLI resolve them once
  log "exporting current AWS credentials"
  creds="$(aws configure export-credentials --format process)"
  AWS_ACCESS_KEY_ID="$(printf '%s' "$creds" | python3 -c 'import json,sys; print(json.load(sys.stdin)["AccessKeyId"])')"
  AWS_SECRET_ACCESS_KEY="$(printf '%s' "$creds" | python3 -c 'import json,sys; print(json.load(sys.stdin)["SecretAccessKey"])')"
  AWS_SESSION_TOKEN="$(printf '%s' "$creds" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("SessionToken",""))')"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
fi

# --- 2 + 3. sign GetCallerIdentity, exchange it ----------------------------------
# Always sign against sts.us-east-1 (not the runner region). Opt-in regions like
# il-central-1 may not have STS enabled; registry-auth accepts regional STS URLs
# but us-east-1 is always available.
response="$(REGISTRY_HOST="$REGISTRY" python3 - <<'PY'
import datetime, hashlib, hmac, json, os, sys, time, urllib.error, urllib.request

registry = os.environ["REGISTRY_HOST"]
akid, secret = os.environ["AWS_ACCESS_KEY_ID"], os.environ["AWS_SECRET_ACCESS_KEY"]
token = os.environ.get("AWS_SESSION_TOKEN", "")
region = "us-east-1"
host = "sts.us-east-1.amazonaws.com"
url = f"https://{host}/"
body = "Action=GetCallerIdentity&Version=2011-06-15"
now = datetime.datetime.now(datetime.timezone.utc)
amz_date, date = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")

headers = {
    "host": host,
    "x-amz-date": amz_date,
    "content-type": "application/x-www-form-urlencoded; charset=utf-8",
    "x-registry-audience": registry,          # audience binding: the proof only works for this registry
}
if token:
    headers["x-amz-security-token"] = token
signed = ";".join(sorted(headers))
canonical = "\n".join(["POST", "/", "", "".join(f"{k}:{headers[k]}\n" for k in sorted(headers)),
                       signed, hashlib.sha256(body.encode()).hexdigest()])
scope = f"{date}/{region}/sts/aws4_request"
string_to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
k = ("AWS4" + secret).encode()
for part in (date, region, "sts", "aws4_request"):
    k = hmac.new(k, part.encode(), hashlib.sha256).digest()
signature = hmac.new(k, string_to_sign.encode(), hashlib.sha256).hexdigest()
headers["authorization"] = f"AWS4-HMAC-SHA256 Credential={akid}/{scope}, SignedHeaders={signed}, Signature={signature}"

proof = json.dumps({"method": "POST", "url": url, "headers": headers, "body": body}).encode()
login_url = f"https://{registry}/v1/iam/login"

last_err = None
for attempt in range(1, 6):
    req = urllib.request.Request(
        login_url, data=proof, method="POST",
        headers={"Content-Type": "application/json", "User-Agent": "registry-login/1"},
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            sys.stdout.write(r.read().decode())
        break
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:200].replace("\r", " ").replace("\n", " ")
        last_err = f"HTTP {e.code} from /v1/iam/login: {detail}"
        # Retry transient server errors; 4xx is a real reject.
        if e.code < 500 or attempt == 5:
            sys.stderr.write(f"registry-login: {last_err}\n")
            sys.exit(1)
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        last_err = f"could not reach {login_url}: {e}"
        if attempt == 5:
            sys.stderr.write(f"registry-login: {last_err}\n")
            sys.exit(1)
    time.sleep(min(2 ** (attempt - 1), 8))
else:
    sys.stderr.write(f"registry-login: {last_err}\n")
    sys.exit(1)
PY
)"

token="$(printf '%s' "$response" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')"
tenant="$(printf '%s' "$response" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["tenant"], "expires_in", d["expires_in"], "s")')"
log "ok: tenant $tenant"

if [[ -n "${GITHUB_ACTIONS:-}" && "$OUTPUT" != "json" ]]; then echo "::add-mask::${token}"; fi

case "$OUTPUT" in
  export)
    printf 'export TF_TOKEN_%s=%q\n' "$(tf_token_suffix "$REGISTRY")" "$token" ;;
  terraformrc)
    umask 077
    printf 'credentials "%s" {\n  token = "%s"\n}\n' "$REGISTRY" "$token" > "${HOME}/.terraformrc"
    log "wrote ${HOME}/.terraformrc" ;;
  json)
    printf '%s\n' "$response" ;;
esac
