#!/usr/bin/env bash
# -*- coding: utf-8 -*-
#
# jodie-enrich.sh - enrich a contact via Clearbit, then save it with jodie.
#
# Accepts the same contact-field flags as `jodie new`. If an email address is
# supplied (via --email or as a positional token), Clearbit is queried and any
# fields it returns override the caller's values. Pending responses are retried;
# null (not found) and error responses fall back to the caller's input.

set -euo pipefail

PROG="$(basename "$0")"

usage() {
  cat <<EOF
$PROG - enrich contact info with Clearbit and save it with jodie

Usage:
    $PROG [TEXT...] [options]
    $PROG --email EMAIL [--full-name NAME] [--title TITLE] [options]

Contact Fields (same as jodie new):
    -E EMAIL --email=EMAIL              Email address (triggers Clearbit lookup).
    -F FIRST --first=FIRST              First name (also --first-name, --firstname).
    -L LAST --last=LAST                 Last name (also --last-name, --lastname).
    -U NAME --full-name=NAME            Full name (also --name).
    -P PHONE --phone=PHONE              Phone number.
    -T TITLE --title=TITLE              Job title.
    -C COMPANY --company=COMPANY        Company name.
    -W WEBSITES --websites=WEBSITES     Comma-separated websites (also --website).
    --linkedin=URL                      LinkedIn profile URL.

Enrichment:
    --retries=N                         Retries while Clearbit reports pending (default: 5).
    --wait=SECONDS                      Seconds to sleep between retries (default: 3).
    --no-enrich                         Skip Clearbit and pass fields straight to jodie.
    --json                              Print the raw Clearbit response to stderr.

Output:
    -D --dry-run                        Preview with jodie instead of saving.
    -h --help                           Show this screen.

Positional TEXT is scanned for an email address to enrich and is otherwise
passed to jodie unchanged for automatic parsing.

Examples:
    $PROG --email jane.doe@example.com
    $PROG --full-name "john doe" --email foo@bar.com --title "business analyst" --dry-run
    $PROG "Jane Doe" jane.doe@example.com
EOF
}

die()  { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
warn() { printf '%s: %s\n' "$PROG" "$*" >&2; }

# --------------------------------------------------------------------------
# Argument parsing
# --------------------------------------------------------------------------

EMAIL="" FIRST="" LAST="" FULL_NAME="" PHONE="" TITLE="" COMPANY="" WEBSITES="" LINKEDIN=""
RETRIES=5 WAIT=3 ENRICH=1 SHOW_JSON=0 DRY_RUN=0
POSITIONAL=()

# need_val FLAG VALUE  - ensures a flag that takes a value actually got one
need_val() { [[ $# -ge 2 ]] || die "option '$1' requires a value"; }

while [[ $# -gt 0 ]]; do
  arg="$1"
  val=""
  # Normalise --flag=value into --flag value
  case "$arg" in
    --*=*)
      val="${arg#*=}"
      arg="${arg%%=*}"
      set -- "$arg" "$val" "${@:2}"
      ;;
  esac

  case "$arg" in
    -E|--email)                        need_val "$@"; EMAIL="$2";     shift 2 ;;
    -F|--first|--first-name|--firstname) need_val "$@"; FIRST="$2";   shift 2 ;;
    -L|--last|--last-name|--lastname)  need_val "$@"; LAST="$2";      shift 2 ;;
    -U|--full-name|--name)             need_val "$@"; FULL_NAME="$2"; shift 2 ;;
    -P|--phone)                        need_val "$@"; PHONE="$2";     shift 2 ;;
    -T|--title)                        need_val "$@"; TITLE="$2";     shift 2 ;;
    -C|--company)                      need_val "$@"; COMPANY="$2";   shift 2 ;;
    -W|--websites|--website)           need_val "$@"; WEBSITES="$2";  shift 2 ;;
    --linkedin)                        need_val "$@"; LINKEDIN="$2";  shift 2 ;;
    --retries)                         need_val "$@"; RETRIES="$2";   shift 2 ;;
    --wait)                            need_val "$@"; WAIT="$2";      shift 2 ;;
    --no-enrich)                       ENRICH=0;      shift ;;
    --json)                            SHOW_JSON=1;   shift ;;
    -D|--dry-run)                      DRY_RUN=1;     shift ;;
    -h|-H|--help)                      usage; exit 0 ;;
    --)                                shift; POSITIONAL+=("$@"); break ;;
    -*)                                die "unknown option '$arg' (see --help)" ;;
    *)                                 POSITIONAL+=("$arg"); shift ;;
  esac
done

[[ "$RETRIES" =~ ^[0-9]+$ ]] || die "--retries must be a non-negative integer"
[[ "$WAIT" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "--wait must be a number of seconds"

if [[ ${#POSITIONAL[@]} -eq 0 && -z "$EMAIL$FIRST$LAST$FULL_NAME$PHONE$TITLE$COMPANY$WEBSITES$LINKEDIN" ]]; then
  usage >&2
  exit 1
fi

# If no --email was given, look for one in the positional text so we can
# still enrich when the caller used jodie's auto-parse style.
EMAIL_RE='[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
LOOKUP_EMAIL="$EMAIL"
if [[ -z "$LOOKUP_EMAIL" && ${#POSITIONAL[@]} -gt 0 ]]; then
  LOOKUP_EMAIL="$(printf '%s\n' "${POSITIONAL[@]}" | grep -oE "$EMAIL_RE" | head -n1 || true)"
fi

# --------------------------------------------------------------------------
# Clearbit lookup
# --------------------------------------------------------------------------

CB_JSON=""      # populated with the enrichment document on success
CB_STATUS="skipped"

fetch_clearbit() {
  local email="$1" attempt=0 out rc
  while :; do
    attempt=$((attempt + 1))
    set +e
    out="$(clearbit -e "$email" 2>/dev/null)"
    rc=$?
    set -e

    if [[ $rc -ne 0 ]]; then
      CB_STATUS="error"
      warn "clearbit exited with status $rc for $email; using caller-supplied fields only"
      return 0
    fi

    if ! printf '%s' "$out" | jq . >/dev/null 2>&1; then
      CB_STATUS="error"
      warn "clearbit returned non-JSON output; using caller-supplied fields only"
      return 0
    fi

    # Literal null => Clearbit has never seen this address.
    if [[ "$(printf '%s' "$out" | jq -r 'type')" == "null" ]]; then
      CB_STATUS="not_found"
      warn "clearbit has no record for $email; using caller-supplied fields only"
      return 0
    fi

    if [[ "$(printf '%s' "$out" | jq -r '.pending // false')" == "true" ]]; then
      if [[ $attempt -gt $RETRIES ]]; then
        CB_STATUS="pending"
        warn "clearbit still pending after $attempt attempt(s); using caller-supplied fields only"
        return 0
      fi
      warn "clearbit lookup pending for $email; retrying in ${WAIT}s (attempt $attempt of $((RETRIES + 1)))"
      sleep "$WAIT"
      continue
    fi

    # A real document. Clearbit may know the company (from the domain) but
    # not the person; in that case we still use the company fields.
    local has_person has_company
    has_person="$(printf '%s' "$out" | jq -r '.person | type')"
    has_company="$(printf '%s' "$out" | jq -r '.company | type')"
    if [[ "$has_person" != "object" && "$has_company" != "object" ]]; then
      CB_STATUS="not_found"
      warn "clearbit response has neither person nor company for $email; using caller-supplied fields only"
      return 0
    fi

    CB_JSON="$out"
    if [[ "$has_person" == "object" ]]; then
      CB_STATUS="found"
    else
      CB_STATUS="company_only"
      warn "clearbit has no person record for $email; using company data only"
    fi
    return 0
  done
}

if [[ $ENRICH -eq 1 && -n "$LOOKUP_EMAIL" ]]; then
  if ! command -v clearbit >/dev/null 2>&1; then
    warn "clearbit not found on PATH; skipping enrichment"
    CB_STATUS="error"
  elif ! command -v jq >/dev/null 2>&1; then
    warn "jq not found on PATH; skipping enrichment"
    CB_STATUS="error"
  else
    fetch_clearbit "$LOOKUP_EMAIL"
  fi
elif [[ $ENRICH -eq 1 ]]; then
  warn "no email address supplied; skipping Clearbit enrichment"
fi

if [[ $SHOW_JSON -eq 1 && -n "$CB_JSON" ]]; then
  printf '%s\n' "$CB_JSON" | jq . >&2
fi

# --------------------------------------------------------------------------
# Merge: Clearbit values are authoritative, caller values fill the gaps.
# --------------------------------------------------------------------------

# cb FILTER - run a jq filter against the Clearbit doc, printing "" for null.
cb() {
  [[ -n "$CB_JSON" ]] || return 0
  printf '%s' "$CB_JSON" | jq -r "$1 // empty" 2>/dev/null \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:],]*$//'
}

CB_FIRST="$(cb '.person.name.givenName')"
CB_LAST="$(cb '.person.name.familyName')"
CB_FULL="$(cb '.person.name.fullName')"
CB_EMAIL="$(cb '.person.email')"
CB_PHONE="$(cb '.person.phone')"
CB_TITLE="$(cb '.person.employment.title')"
CB_COMPANY="$(cb '.person.employment.name')"
[[ -n "$CB_COMPANY" ]] || CB_COMPANY="$(cb '.company.name')"
CB_DOMAIN="$(cb '.person.employment.domain')"
[[ -n "$CB_DOMAIN" ]] || CB_DOMAIN="$(cb '.company.domain')"
CB_SITE="$(cb '.person.site')"
CB_LI_HANDLE="$(cb '.person.linkedin.handle')"

# Final values live in OUT_<key>, their provenance in SRC_<key>
# (plain variables rather than associative arrays: macOS ships bash 3.2).
FIELD_KEYS="first last full_name email phone title company websites linkedin"
for _k in $FIELD_KEYS; do printf -v "OUT_$_k" ''; printf -v "SRC_$_k" ''; done

setf() { printf -v "OUT_$1" '%s' "$2"; printf -v "SRC_$1" '%s' "$3"; }
getf() { local v="OUT_$1"; printf '%s' "${!v:-}"; }
getsrc() { local v="SRC_$1"; printf '%s' "${!v:-}"; }

pick() {
  # pick KEY CLEARBIT_VALUE CALLER_VALUE
  local key="$1" cbv="$2" uv="$3"
  if [[ -n "$cbv" ]]; then
    setf "$key" "$cbv" clearbit
  elif [[ -n "$uv" ]]; then
    setf "$key" "$uv" caller
  fi
}

# Name: prefer Clearbit's split name; otherwise whatever the caller gave.
if [[ -n "$CB_FIRST" || -n "$CB_LAST" ]]; then
  pick first "$CB_FIRST" "$FIRST"
  pick last  "$CB_LAST"  "$LAST"
elif [[ -n "$CB_FULL" ]]; then
  pick full_name "$CB_FULL" ""
else
  pick first     "" "$FIRST"
  pick last      "" "$LAST"
  pick full_name "" "$FULL_NAME"
fi

pick email   "$CB_EMAIL"   "$EMAIL"
pick phone   "$CB_PHONE"   "$PHONE"
pick title   "$CB_TITLE"   "$TITLE"
pick company "$CB_COMPANY" "$COMPANY"

# LinkedIn: Clearbit gives a handle like "in/jane-doe-1a2b3c4d".
if [[ -n "$CB_LI_HANDLE" ]]; then
  pick linkedin "https://www.linkedin.com/${CB_LI_HANDLE#/}" "$LINKEDIN"
else
  pick linkedin "" "$LINKEDIN"
fi

# Websites: union of Clearbit's company domain / personal site and the
# caller's list. The LinkedIn URL is passed separately via --linkedin
# (requires jodie >= 0.1.4; earlier versions crash when --linkedin and
# --websites are combined).
site_list=()
sites_from_cb=0
sites_from_caller=0
add_site() {
  # add_site URL SOURCE
  local s="$1" src="$2" existing
  s="$(printf '%s' "$s" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -n "$s" ]] || return 0
  [[ "$s" =~ ^https?:// ]] || s="https://$s"
  for existing in "${site_list[@]-}"; do
    [[ "${existing%/}" == "${s%/}" ]] && return 0
  done
  site_list+=("$s")
  if [[ "$src" == clearbit ]]; then sites_from_cb=1; else sites_from_caller=1; fi
}
[[ -n "$CB_DOMAIN" ]] && add_site "$CB_DOMAIN" clearbit
[[ -n "$CB_SITE"   ]] && add_site "$CB_SITE"   clearbit
if [[ -n "$WEBSITES" ]]; then
  IFS=',' read -r -a user_sites <<< "$WEBSITES"
  for s in "${user_sites[@]}"; do add_site "$s" caller; done
fi
if [[ ${#site_list[@]} -gt 0 ]]; then
  joined="$(IFS=','; printf '%s' "${site_list[*]}")"
  if [[ $sites_from_cb -eq 1 && $sites_from_caller -eq 1 ]]; then
    setf websites "$joined" "clearbit+caller"
  elif [[ $sites_from_cb -eq 1 ]]; then
    setf websites "$joined" clearbit
  else
    setf websites "$joined" caller
  fi
fi

# --------------------------------------------------------------------------
# Build and run the jodie command
# --------------------------------------------------------------------------

JODIE_ARGS=(new)
[[ ${#POSITIONAL[@]} -gt 0 ]] && JODIE_ARGS+=("${POSITIONAL[@]}")

add_flag() {
  # add_flag KEY FLAG
  local key="$1" flag="$2" v
  v="$(getf "$key")"
  [[ -n "$v" ]] && JODIE_ARGS+=("$flag" "$v")
  return 0
}
add_flag first     --first
add_flag last      --last
add_flag full_name --full-name
add_flag email     --email
add_flag phone     --phone
add_flag title     --title
add_flag company   --company
add_flag websites  --websites
add_flag linkedin  --linkedin
[[ $DRY_RUN -eq 1 ]] && JODIE_ARGS+=(--dry-run)

command -v jodie >/dev/null 2>&1 || die "jodie not found on PATH"

{
  printf 'clearbit: %s\n' "$CB_STATUS"
  for key in $FIELD_KEYS; do
    v="$(getf "$key")"
    [[ -n "$v" ]] && printf '  %-10s %-16s %s\n' "$key" "[$(getsrc "$key")]" "$v"
  done
  printf 'running: jodie'
  printf ' %q' "${JODIE_ARGS[@]}"
  printf '\n'
} >&2

exec jodie "${JODIE_ARGS[@]}"
