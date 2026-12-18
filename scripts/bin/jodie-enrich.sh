#!/usr/bin/env bash
# -*- coding: utf-8 -*-
#
# jodie-enrich.sh - enrich a contact via Clearbit, then save it with jodie.
#
# Requires jodie >= 0.3.0. Accepts the same contact-field flags as `jodie new`.
# If an email address is supplied (via --email or as a positional token),
# Clearbit is queried and its fields fill in whatever the caller did not pass:
# a flag the caller passes always wins over Clearbit for the same field.
# Pending responses are retried; null (not found) and error responses leave
# only the caller's input.
#
# jodie is run non-interactively, so ambiguous text is never guessed at: jodie
# saves nothing and exits 2, and this script prints the command to re-run with
# the flag that settles it.
#
# Exit status: jodie's own (0 saved or previewed, 1 error, 2 ambiguous and
# nothing saved), or 1 when this script refuses before running jodie.

set -euo pipefail

PROG="$(basename "$0")"
MIN_JODIE_VERSION="0.3.0"
ORIG_ARGS=("$@")

usage() {
  cat <<EOF
$PROG - enrich contact info with Clearbit and save it with jodie (>= $MIN_JODIE_VERSION)

Usage:
    $PROG [TEXT...] [options]
    $PROG --email EMAIL [--full-name NAME] [--title TITLE] [options]

Contact Fields (same as jodie new; a flag always wins over Clearbit):
    -E EMAIL --email=EMAIL              Email address (triggers Clearbit lookup).
    -F FIRST --first=FIRST              First name (also --given-name, --first-name, --firstname).
    -L LAST --last=LAST                 Last name (also --family-name, --last-name, --lastname).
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
    -D --dry-run                        Preview with jodie; nothing is saved.
    -h --help                           Show this screen.

Positional TEXT is scanned for an email address to enrich and is otherwise
passed to jodie unchanged for automatic parsing.

If jodie can read the text more than one way it saves nothing, and this
script prints the command to re-run with the flag that picks one reading,
for example --family-name Ruiz or --company Ruiz.

Exit Status:
    0 saved or previewed, 1 an error (nothing saved), 2 ambiguous (nothing saved).

Examples:
    $PROG --email jane.doe@example.com
    $PROG --full-name "john doe" --email john.doe@example.com --title "business analyst" --dry-run
    $PROG "Jane Doe" jane.doe@example.com
    $PROG "Maria del Carmen" Ruiz maria@example.com --family-name Ruiz
EOF
}

die()  { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
warn() { printf '%s: %s\n' "$PROG" "$*" >&2; }

# looks_like_option TOKEN - true for '--', '--word' and '-x', as jodie judges
# them. '-555' and 'Jean-Luc' are not options.
looks_like_option() {
  local t="${1#"${1%%[![:space:]]*}"}"
  [[ "$t" =~ ^-[-[:alpha:]] ]]
}

# shell_quote WORD - print WORD so it can be pasted into a shell as one word.
shell_quote() {
  local bare='^[A-Za-z0-9_./@+:,=-]+$'
  if [[ "$1" =~ $bare ]]; then
    printf '%s' "$1"
  else
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
  fi
}

# version_ge A B - true when dotted version A >= B, compared numerically.
version_ge() {
  local IFS=.
  local -a a b
  read -r -a a <<< "$1"
  read -r -a b <<< "$2"
  local i x y n=${#a[@]}
  [[ ${#b[@]} -gt $n ]] && n=${#b[@]}
  for ((i = 0; i < n; i++)); do
    x=$((10#${a[i]:-0})); y=$((10#${b[i]:-0}))
    [[ $x -gt $y ]] && return 0
    [[ $x -lt $y ]] && return 1
  done
  return 0
}

require_jodie() {
  local out ver
  command -v jodie >/dev/null 2>&1 \
    || die "jodie not found on PATH; install jodie >= $MIN_JODIE_VERSION with: pip install -U jodie"
  out="$(jodie --version 2>/dev/null)" || out=""
  ver="$(printf '%s\n' "$out" | grep -oE '[0-9]+(\.[0-9]+)*' | head -n1 || true)"
  [[ -n "$ver" ]] \
    || die "could not read jodie's version (got '$out'); need jodie >= $MIN_JODIE_VERSION: pip install -U jodie"
  version_ge "$ver" "$MIN_JODIE_VERSION" \
    || die "jodie $ver is too old; this script needs jodie >= $MIN_JODIE_VERSION: pip install -U jodie"
}

# --------------------------------------------------------------------------
# Argument parsing
# --------------------------------------------------------------------------

# Each field's value, and in <FIELD>_FLAG the flag spelling that set it.
EMAIL="" FIRST="" LAST="" FULL_NAME="" PHONE="" TITLE="" COMPANY="" WEBSITES="" LINKEDIN=""
# The _FLAG variables are read indirectly, by set_field.
# shellcheck disable=SC2034
EMAIL_FLAG="" FIRST_FLAG="" LAST_FLAG="" FULL_NAME_FLAG="" PHONE_FLAG="" TITLE_FLAG="" \
  COMPANY_FLAG="" WEBSITES_FLAG="" LINKEDIN_FLAG=""
RETRIES=5 WAIT=3 ENRICH=1 SHOW_JSON=0 DRY_RUN=0
POSITIONAL=()

# need_val FLAG VALUE - ensures a flag that takes a value got a real one.
need_val() {
  [[ $# -ge 2 ]] || die "option '$1' requires a value"
  [[ -n "${2//[[:space:]]/}" ]] || die "option '$1' requires a non-empty value"
  if looks_like_option "$2"; then die "option '$1' needs a value but got the option '$2'"; fi
  return 0
}

# set_field VAR FLAG VALUE - set a contact field once; two flags (or two
# spellings of one flag) with different values are an error, as in jodie.
set_field() {
  local var="$1" flag="$2" value="$3" fvar="${1}_FLAG"
  local cur="${!var}" prev="${!fvar}"
  if [[ -n "$cur" && "$cur" != "$value" ]]; then
    die "$prev '$cur' and $flag '$value' set the same field; pass one of them"
  fi
  printf -v "$var" '%s' "$value"
  printf -v "$fvar" '%s' "$flag"
}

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
    -E|--email)
      need_val "$@"; set_field EMAIL "$arg" "$2"; shift 2 ;;
    -F|--first|--given-name|--first-name|--firstname)
      need_val "$@"; set_field FIRST "$arg" "$2"; shift 2 ;;
    -L|--last|--family-name|--last-name|--lastname)
      need_val "$@"; set_field LAST "$arg" "$2"; shift 2 ;;
    -U|--full-name|--name)
      need_val "$@"; set_field FULL_NAME "$arg" "$2"; shift 2 ;;
    -P|--phone)
      need_val "$@"; set_field PHONE "$arg" "$2"; shift 2 ;;
    -T|--title)
      need_val "$@"; set_field TITLE "$arg" "$2"; shift 2 ;;
    -C|--company)
      need_val "$@"; set_field COMPANY "$arg" "$2"; shift 2 ;;
    -W|--websites|--website)
      need_val "$@"; set_field WEBSITES "$arg" "$2"; shift 2 ;;
    --linkedin)
      need_val "$@"; set_field LINKEDIN "$arg" "$2"; shift 2 ;;
    --retries)    need_val "$@"; RETRIES="$2"; shift 2 ;;
    --wait)       need_val "$@"; WAIT="$2";    shift 2 ;;
    --no-enrich)  ENRICH=0;    shift ;;
    --json)       SHOW_JSON=1; shift ;;
    -D|--dry-run) DRY_RUN=1;   shift ;;
    -h|-H|--help) usage; exit 0 ;;
    --)           shift; POSITIONAL+=("$@"); break ;;
    -*)           die "unknown option '$arg' (see --help)" ;;
    *)            POSITIONAL+=("$arg"); shift ;;
  esac
done

[[ "$RETRIES" =~ ^[0-9]+$ ]] || die "--retries must be a non-negative integer"
[[ "$WAIT" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "--wait must be a number of seconds"

if [[ ${#POSITIONAL[@]} -eq 0 && -z "$EMAIL$FIRST$LAST$FULL_NAME$PHONE$TITLE$COMPANY$WEBSITES$LINKEDIN" ]]; then
  usage >&2
  exit 1
fi

# jodie would read an option-like token in the text as a real flag, so refuse
# it here rather than let it change what gets saved.
for tok in ${POSITIONAL[@]+"${POSITIONAL[@]}"}; do
  if looks_like_option "$tok"; then
    die "'$tok' looks like an option, not contact text; nothing was saved"
  fi
done

require_jodie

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
# Merge: a flag the caller passed wins; Clearbit fills the gaps.
# --------------------------------------------------------------------------

# cb FILTER - run a jq filter against the Clearbit doc, printing "" for null.
# A value starting with a dash is dropped: jodie would read it as an option.
cb() {
  [[ -n "$CB_JSON" ]] || return 0
  local v
  v="$(printf '%s' "$CB_JSON" | jq -r "$1 // empty" 2>/dev/null \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:],]*$//')" || v=""
  if [[ "$v" == -* ]]; then
    warn "ignoring Clearbit value for $1 because it starts with a dash: $v"
    return 0
  fi
  printf '%s' "$v"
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
  # pick KEY CALLER_VALUE CLEARBIT_VALUE
  local key="$1" uv="$2" cbv="$3"
  if [[ -n "$uv" ]]; then
    setf "$key" "$uv" flag
  elif [[ -n "$cbv" ]]; then
    setf "$key" "$cbv" clearbit
  fi
}

# Name: each name flag the caller passed wins over Clearbit's value for it.
# A caller's --full-name settles the whole name, so Clearbit adds none.
if [[ -n "$FULL_NAME" ]]; then
  pick first     "$FIRST"     ""
  pick last      "$LAST"      ""
  pick full_name "$FULL_NAME" ""
elif [[ -n "$FIRST$LAST$CB_FIRST$CB_LAST" ]]; then
  pick first "$FIRST" "$CB_FIRST"
  pick last  "$LAST"  "$CB_LAST"
else
  pick full_name "" "$CB_FULL"
fi

pick email   "$EMAIL"   "$CB_EMAIL"
pick phone   "$PHONE"   "$CB_PHONE"
pick title   "$TITLE"   "$CB_TITLE"
pick company "$COMPANY" "$CB_COMPANY"

# LinkedIn: Clearbit gives a handle like "in/jane-doe-1a2b3c4d".
if [[ -n "$CB_LI_HANDLE" ]]; then
  pick linkedin "$LINKEDIN" "https://www.linkedin.com/${CB_LI_HANDLE#/}"
else
  pick linkedin "$LINKEDIN" ""
fi

# Websites: union of the caller's list and Clearbit's company domain /
# personal site, caller's first. The LinkedIn URL goes separately via --linkedin.
site_list=()
sites_from_cb=0
sites_from_caller=0
add_site() {
  # add_site URL SOURCE
  local s="$1" src="$2" existing
  s="$(printf '%s' "$s" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -n "$s" ]] || return 0
  [[ "$s" =~ ^https?:// ]] || s="https://$s"
  for existing in ${site_list[@]+"${site_list[@]}"}; do
    [[ "${existing%/}" == "${s%/}" ]] && return 0
  done
  site_list+=("$s")
  if [[ "$src" == clearbit ]]; then sites_from_cb=1; else sites_from_caller=1; fi
}
if [[ -n "$WEBSITES" ]]; then
  IFS=',' read -r -a user_sites <<< "$WEBSITES"
  for s in ${user_sites[@]+"${user_sites[@]}"}; do add_site "$s" flag; done
fi
[[ -n "$CB_DOMAIN" ]] && add_site "$CB_DOMAIN" clearbit
[[ -n "$CB_SITE"   ]] && add_site "$CB_SITE"   clearbit
if [[ ${#site_list[@]} -gt 0 ]]; then
  joined="$(IFS=','; printf '%s' "${site_list[*]}")"
  if [[ $sites_from_cb -eq 1 && $sites_from_caller -eq 1 ]]; then
    setf websites "$joined" "flag+clearbit"
  elif [[ $sites_from_cb -eq 1 ]]; then
    setf websites "$joined" clearbit
  else
    setf websites "$joined" flag
  fi
fi

# --------------------------------------------------------------------------
# Build and run the jodie command
# --------------------------------------------------------------------------

JODIE_ARGS=(new)
[[ ${#POSITIONAL[@]} -gt 0 ]] && JODIE_ARGS+=("${POSITIONAL[@]}")

add_flag() {
  # add_flag KEY FLAG - never an empty value, never one jodie would read as an option.
  local key="$1" flag="$2" v
  v="$(getf "$key")"
  [[ -n "$v" ]] || return 0
  if [[ "$v" == -* ]]; then
    warn "not passing $flag '$v': it starts with a dash"
    return 0
  fi
  JODIE_ARGS+=("$flag" "$v")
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

{
  printf 'clearbit: %s\n' "$CB_STATUS"
  for key in $FIELD_KEYS; do
    v="$(getf "$key")"
    [[ -n "$v" ]] && printf '  %-10s %-16s %s\n' "$key" "[$(getsrc "$key")]" "$v"
  done
  printf 'running: jodie'
  for a in "${JODIE_ARGS[@]}"; do printf ' %s' "$(shell_quote "$a")"; done
  printf '\n'
} >&2

# rerun_command FLAGS - this script's original command line plus FLAGS
# (already shell-quoted by jodie), placed before any '--'.
rerun_command() {
  local extra="$1" out tok inserted=0
  out="$PROG"
  for tok in ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}; do
    if [[ $inserted -eq 0 && "$tok" == "--" ]]; then
      out+=" $extra"
      inserted=1
    fi
    out+=" $(shell_quote "$tok")"
  done
  [[ $inserted -eq 1 ]] || out+=" $extra"
  printf '%s' "$out"
}

# print_rerun_hints JODIE_STDERR - one re-run command per reading jodie listed
# ("  1. given name ..., company Ruiz  (--company Ruiz)").
print_rerun_hints() {
  local line num flags found=0
  while IFS= read -r line; do
    flags="$(printf '%s\n' "$line" | sed -nE 's/^[[:space:]]+[0-9]+\. .*  \((--.+)\)$/\1/p')"
    [[ -n "$flags" ]] || continue
    num="$(printf '%s\n' "$line" | sed -nE 's/^[[:space:]]+([0-9]+)\..*/\1/p')"
    if [[ $found -eq 0 ]]; then
      printf '%s: to save one of the readings above, re-run with its flag:\n' "$PROG" >&2
      found=1
    fi
    printf '  %s. %s\n' "$num" "$(rerun_command "$flags")" >&2
  done <<< "$1"
  if [[ $found -eq 0 ]]; then
    printf '%s: re-run with the flag jodie suggests above (--given-name, --family-name, --company or --title), e.g.:\n' "$PROG" >&2
    printf '  %s\n' "$(rerun_command '--family-name NAME')" >&2
  fi
}

# stdin from /dev/null keeps jodie non-interactive: an ambiguous contact exits
# 2 instead of prompting. jodie's stdout passes through; stderr is captured so
# it can be shown together with this script's explanation.
rc=0
exec 3>&1
jodie_err="$(jodie "${JODIE_ARGS[@]}" </dev/null 2>&1 >&3 3>&-)" || rc=$?
exec 3>&-
if [[ -n "$jodie_err" ]]; then printf '%s\n' "$jodie_err" >&2; fi

case $rc in
  0)
    if [[ $DRY_RUN -eq 1 ]]; then
      warn "dry run: nothing was saved"
    else
      warn "saved the contact to Contacts"
    fi
    exit 0
    ;;
  2)
    warn "nothing was saved: jodie can read this contact more than one way"
    print_rerun_hints "$jodie_err"
    exit 2
    ;;
  *)
    warn "nothing was saved: jodie exited with status $rc"
    exit "$rc"
    ;;
esac
