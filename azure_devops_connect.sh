#!/usr/bin/env bash
# Connect this checkout to an Azure DevOps (Azure Repos) repository over HTTPS.
#
# Azure DevOps SSH (ssh.dev.azure.com) is blocked in some sandboxed/CI
# environments, so this script deliberately uses HTTPS + a Personal Access
# Token (PAT). The PAT is passed to git through GIT_ASKPASS, so it never lands
# in argv, in .git/config, or in any remote URL on disk.
#
# Usage:
#   ./azure_devops_connect.sh check                 # verify PAT + reachability
#   ./azure_devops_connect.sh list-repos            # list repos in the project
#   ./azure_devops_connect.sh clone [dir]           # clone the repo
#   ./azure_devops_connect.sh add-remote [name]     # add remote (default: azdo)
#   ./azure_devops_connect.sh push [name] [branch]  # push current branch
#
# Environment (a .env file next to this script is loaded automatically):
#   AZDO_ORG      Azure DevOps organization, e.g. "my-org"
#   AZDO_PROJECT  Project name, e.g. "My Project"
#   AZDO_REPO     Repository name (defaults to AZDO_PROJECT)
#   AZDO_PAT      Personal Access Token with Code (read) or (read & write)
#                 AZURE_DEVOPS_EXT_PAT and SYSTEM_ACCESSTOKEN are also accepted.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
API_VERSION="7.1"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*" >&2; }

# Load .env without exporting it to the log or clobbering existing values.
load_dotenv() {
  local env_file="$SCRIPT_DIR/.env" line key value
  [[ -f "$env_file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" != *=* ]] && continue
    key="${line%%=*}"; value="${line#*=}"
    key="${key#"${key%%[![:space:]]*}"}"; key="${key%"${key##*[![:space:]]}"}"
    key="${key#export }"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [[ "$key" == AZDO_* || "$key" == AZURE_DEVOPS_EXT_PAT || "$key" == SYSTEM_ACCESSTOKEN ]] || continue
    [[ -n "${!key:-}" ]] && continue
    # strip one layer of matching quotes
    if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then value="${value:1:${#value}-2}"; fi
    export "$key=$value"
  done < "$env_file"
}

resolve_config() {
  load_dotenv
  AZDO_PAT="${AZDO_PAT:-${AZURE_DEVOPS_EXT_PAT:-${SYSTEM_ACCESSTOKEN:-}}}"
  [[ -n "${AZDO_ORG:-}" ]] || die "AZDO_ORG is not set (organization name)."
  [[ -n "${AZDO_PROJECT:-}" ]] || die "AZDO_PROJECT is not set (project name)."
  AZDO_REPO="${AZDO_REPO:-$AZDO_PROJECT}"
  [[ -n "$AZDO_PAT" ]] || die "AZDO_PAT is not set (Personal Access Token)."
  export AZDO_PAT
}

# URL-encode a single path segment (project/repo names may contain spaces).
urlencode() {
  local s="$1" out="" i c
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9.~_-]) out+="$c" ;;
      *) out+="$(printf '%%%02X' "'$c")" ;;
    esac
  done
  printf '%s' "$out"
}

repo_url() {
  printf 'https://dev.azure.com/%s/%s/_git/%s' \
    "$(urlencode "$AZDO_ORG")" "$(urlencode "$AZDO_PROJECT")" "$(urlencode "$AZDO_REPO")"
}

# A one-shot GIT_ASKPASS helper: git asks for username, then password.
make_askpass() {
  local helper; helper="$(mktemp)"
  cat > "$helper" <<'ASKPASS'
#!/usr/bin/env bash
case "$1" in
  *[Uu]sername*) printf '%s\n' "pat" ;;
  *) printf '%s\n' "$AZDO_PAT" ;;
esac
ASKPASS
  chmod 700 "$helper"
  printf '%s' "$helper"
}

git_authed() {
  local helper rc=0
  helper="$(make_askpass)"
  # shellcheck disable=SC2064
  trap "rm -f '$helper'" RETURN
  GIT_ASKPASS="$helper" GIT_TERMINAL_PROMPT=0 git "$@" || rc=$?
  return $rc
}

api() {
  # api <path-and-query>; on success sets API_BODY to the JSON payload.
  # Azure DevOps answers an invalid/expired PAT with a 302 to a sign-in page
  # rather than a 401, so redirects are treated as auth failures, not followed.
  local path="$1" raw url code
  url="https://dev.azure.com/$(urlencode "$AZDO_ORG")/$path"
  raw="$(curl -sS --max-time 60 -w $'\n%{http_code}' -u ":$AZDO_PAT" \
    -H 'Accept: application/json' "$url")" || die "curl failed for $url"
  code="${raw##*$'\n'}"
  API_BODY="${raw%$'\n'*}"
  case "$code" in
    30[1278]|203|401)
      die "Azure DevOps rejected the PAT (HTTP $code redirect to sign-in). Check that it is valid, unexpired, and has Code (Read) scope for org '$AZDO_ORG'." ;;
    404) die "Not found (HTTP 404). Check AZDO_ORG / AZDO_PROJECT / AZDO_REPO spelling." ;;
    403) die "Access denied (HTTP 403). The PAT lacks permission, or egress policy blocked the host." ;;
    2*) ;;
    *) die "Azure DevOps API returned HTTP $code." ;;
  esac
  printf '%s' "$API_BODY" | python3 -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null \
    || die "Azure DevOps returned a non-JSON body (HTTP $code) — usually an unauthenticated sign-in page."
}

api_field() { printf '%s' "$API_BODY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1],""))' "$1"; }

cmd_check() {
  resolve_config
  info "org=$AZDO_ORG project=$AZDO_PROJECT repo=$AZDO_REPO"
  api "_apis/projects/$(urlencode "$AZDO_PROJECT")?api-version=$API_VERSION"
  info "project ok: $(api_field name)"
  api "$(urlencode "$AZDO_PROJECT")/_apis/git/repositories/$(urlencode "$AZDO_REPO")?api-version=$API_VERSION"
  info "repo ok: $(api_field name) (default branch: $(api_field defaultBranch))"
  info "clone url: $(api_field remoteUrl)"
  if git_authed ls-remote --heads "$(repo_url)" >/dev/null 2>&1; then
    info "git auth: ok"
  else
    die "API auth succeeded but 'git ls-remote' failed. The PAT may lack Code (Read) for git, or git egress to dev.azure.com is blocked."
  fi
}

cmd_list_repos() {
  resolve_config
  api "$(urlencode "$AZDO_PROJECT")/_apis/git/repositories?api-version=$API_VERSION"
  printf '%s' "$API_BODY" \
    | python3 -c 'import json,sys; [print(r["name"]) for r in json.load(sys.stdin).get("value",[])]'
}

cmd_clone() {
  resolve_config
  local dest="${1:-$AZDO_REPO}"
  [[ -e "$dest" ]] && die "destination '$dest' already exists."
  git_authed clone "$(repo_url)" "$dest"
  # Persist the credential-free URL; auth stays in the environment.
  git -C "$dest" remote set-url origin "$(repo_url)"
  info "cloned into $dest"
}

cmd_add_remote() {
  resolve_config
  local name="${1:-azdo}" url; url="$(repo_url)"
  if git remote get-url "$name" >/dev/null 2>&1; then
    git remote set-url "$name" "$url"
    info "updated remote '$name' -> $url"
  else
    git remote add "$name" "$url"
    info "added remote '$name' -> $url"
  fi
  git_authed ls-remote --heads "$name" >/dev/null && info "auth ok against $name"
}

cmd_push() {
  resolve_config
  local name="${1:-azdo}" branch="${2:-$(git rev-parse --abbrev-ref HEAD)}"
  git remote get-url "$name" >/dev/null 2>&1 || cmd_add_remote "$name"
  git_authed push -u "$name" "$branch"
}

case "${1:-check}" in
  check)       shift || true; cmd_check "$@" ;;
  list-repos)  shift || true; cmd_list_repos "$@" ;;
  clone)       shift || true; cmd_clone "$@" ;;
  add-remote)  shift || true; cmd_add_remote "$@" ;;
  push)        shift || true; cmd_push "$@" ;;
  -h|--help|help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown command '$1' (try: check, list-repos, clone, add-remote, push)" ;;
esac
