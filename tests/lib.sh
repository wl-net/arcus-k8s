# shellcheck shell=bash
# Shared by the tests in this directory: check <name> <expected> <actual>
# compares two strings, and finish prints the totals and fails if any check did.
_pass=0
_fail=0
function check() {
  if [[ "$2" == "$3" ]]; then
    _pass=$((_pass + 1))
    echo "ok   $1"
  else
    _fail=$((_fail + 1))
    echo "FAIL $1"
    diff <(printf '%s\n' "$2") <(printf '%s\n' "$3") | sed 's/^/     /' || true
  fi
}

function finish() {
  echo ""
  echo "${_pass} passed, ${_fail} failed"
  ((_fail == 0))
}
