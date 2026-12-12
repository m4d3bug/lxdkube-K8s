# Shared helpers for lxdkube. Sourced by every script; never executed.
# shellcheck shell=bash
# Scripts that source this file must already run under `set -euo pipefail`.

if [ -t 2 ]; then
    C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YLW=$'\e[33m'; C_DIM=$'\e[2m'; C_OFF=$'\e[0m'
else
    C_RED=''; C_GRN=''; C_YLW=''; C_DIM=''; C_OFF=''
fi

info() { printf '%s[..]%s %s\n' "$C_DIM" "$C_OFF" "$*" >&2; }
ok()   { printf '%s[ok]%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
warn() { printf '%s[!!]%s %s\n' "$C_YLW" "$C_OFF" "$*" >&2; }
die()  { printf '%s[xx]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "must run as root (use sudo)"
}

# retry ATTEMPTS DELAY COMMAND... -> retry COMMAND until it succeeds or ATTEMPTS is exhausted.
retry() {
    local attempts=$1 delay=$2 n=0
    shift 2
    until "$@"; do
        n=$((n + 1))
        [ "$n" -lt "$attempts" ] || return 1
        sleep "$delay"
    done
}

# wait_for SECONDS DESCRIPTION COMMAND... -> poll COMMAND every 2s; die with DESCRIPTION on timeout.
wait_for() {
    local timeout=$1 desc=$2 deadline attempts=0
    shift 2
    deadline=$((SECONDS + timeout))
    until "$@" >/dev/null 2>&1; do
        attempts=$((attempts + 1))
        [ "$SECONDS" -lt "$deadline" ] || die "timed out after ${timeout}s: $desc"
        sleep 2
    done
    ok "$desc"
}

# elapsed START -> seconds (one decimal) since START (a $EPOCHREALTIME value).
elapsed() {
    awk -v a="$1" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.1f", b - a }'
}

# yaml_string_list "a,b" -> ["a", "b"] as a YAML flow sequence; empty input -> []
yaml_string_list() {
    local IFS=',' out='' x
    for x in $1; do out+="${out:+, }\"$x\""; done
    echo "[$out]"
}

# --- check framework (used by the preflight and validation stages) ------------------------
#   check_init                      reset the counters
#   check "name" -- command...      run command; PASS when exit status is 0
#   check_out "name" "expected-re" -- command...
#                                  PASS when command's combined output matches the regex
#   check_done                      return 1 if any check failed
# Results go to stderr like everything else that is meant for the operator: stderr is not
# buffered, so group headings and their checks keep their order in a pipe or a log file.
CHECKS_PASS=0
CHECKS_FAIL=0

check_init() { CHECKS_PASS=0; CHECKS_FAIL=0; }

_check_report() {  # _check_report STATUS NAME [DETAIL...]
    local status=$1 name=$2
    shift 2
    if [ "$status" = pass ]; then
        CHECKS_PASS=$((CHECKS_PASS + 1))
        printf '  %sPASS%s  %s\n' "$C_GRN" "$C_OFF" "$name" >&2
    else
        CHECKS_FAIL=$((CHECKS_FAIL + 1))
        printf '  %sFAIL%s  %s\n' "$C_RED" "$C_OFF" "$name" >&2
        [ $# -eq 0 ] || printf '        %s\n' "$*" >&2
    fi
}

check() {
    local name=$1 out
    [ "${2:-}" = "--" ] || die "usage: check NAME -- command..."
    shift 2
    if out=$("$@" 2>&1); then
        _check_report pass "$name"
    else
        _check_report fail "$name" "exit=$? output: $(printf '%s' "$out" | tail -c 300)"
    fi
}

check_out() {
    local name=$1 re=$2 out
    [ "${3:-}" = "--" ] || die 'usage: check_out NAME "regex" -- command...'
    shift 3
    out=$("$@" 2>&1) || true
    if printf '%s' "$out" | grep -Eq -- "$re"; then
        _check_report pass "$name"
    else
        _check_report fail "$name" "expected /$re/, got: $(printf '%s' "$out" | tail -c 300)"
    fi
}

check_done() {
    printf '  %s%d passed, %d failed%s\n' "$C_DIM" "$CHECKS_PASS" "$CHECKS_FAIL" "$C_OFF" >&2
    [ "$CHECKS_FAIL" -eq 0 ] || return 1
}
