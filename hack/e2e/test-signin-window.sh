#!/usr/bin/env bash
# Offline test of signin-window.sh: a switch across midnight (and across the year), made-up sign-ins. No cluster, no Keycloak.
set -uo pipefail
cd "$(dirname "$0")"; . ./signin-window.sh
L=$(mktemp); trap 'rm -f "$L"' EXIT; F=0
is() { [ "$2" = "$3" ] && echo "PASS  $1" || { echo "FAIL  $1: $2, expected $3"; F=$((F+1)); }; }
A=2026-12-31T23:59:03Z B=2027-01-01T00:00:57Z
log() { cat > "$L" <<X
2026-12-31T23:58:39Z portal member OK password,CALLBACK
2026-12-31T23:59:03Z portal member OK password,CALLBACK
2026-12-31T23:59:34Z portal member OK password,CALLBACK
2027-01-01T00:00:05Z portal member OK password,CALLBACK
2027-01-01T00:00:57Z portal none OK password,CALLBACK
2027-01-01T00:01:04Z portal member OK password,CODE,CALLBACK
X
}
log
is "across midnight, switched on: members without the code before and inside the switch are no violation" "$(sw_member_no_code $A $B false true "$L")" 0
is "three of them are inside the switch" "$(sw_member_no_code_inside $A $B "$L")" 3
is "four sign-ins are inside, two outside" "$(sw_count $A $B "$L" | sort | paste -sd' ' -)" "count in-window ok 4 count outside ok 2"
is "no failure" "$(sw_bad_outside $A $B "$L") $(sw_refused $A $B "$L")" "0 0"
echo "2027-01-01T00:01:09Z portal member OK password,CALLBACK" >> "$L"
is "a member without the code AFTER the switch is found" "$(sw_member_no_code $A $B false true "$L")" 1
is "and is no violation when the switch turned the factor off" "$(sw_member_no_code $A $B false false "$L")" 0
is "a member without the code BEFORE the switch is found when the factor was on" "$(sw_member_no_code $A $B true false "$L")" 1
log; echo "2026-12-31T23:59:40Z portal app FAIL PAGE:x" >> "$L"
is "a refused sign-in before midnight is inside the switch" "$(sw_refused $A $B "$L") $(sw_bad_outside $A $B "$L")" "1 0"
echo "2027-01-01T00:01:10Z portal app FAIL PAGE:x" >> "$L"; echo "2026-12-31T23:58:50Z portal app FAIL PAGE:x" >> "$L"
is "refused sign-ins after and before the switch are outside" "$(sw_refused $A $B "$L") $(sw_bad_outside $A $B "$L")" "1 2"
is "the list names the first and the last second" "$(sw_refused_list $A $B "$L" | head -1)" "INFO  in the window ($A to $B): 1 refused sign-ins, no token, from 2026-12-31T23:59:40Z to 2026-12-31T23:59:40Z"
is "the failed ones are listed on request" "$(LIST=1 sw_count $A $B "$L" | grep -c ' FAIL ')" 3
log; echo "2027-01-01T00:00:10Z portal app ERROR x" >> "$L"
is "a sign-in that died in the script counts inside the switch too" "$(sw_bad_outside $A $B "$L")" 1
log; echo "23:59:34 portal member OK password,CALLBACK" >> "$L"
is "a line with a time of day only is a failure" "$(sw_bad_outside $A $B "$L") $(sw_member_no_code $A $B false true "$L")" "1 1"
log; is "a switch given as times of day is a failure" "$([ "$(sw_bad_outside 23:59:03 00:00:57 "$L")" -gt 0 ] && echo found)" found
is "stamp gives a full date and time" "$(stamp | grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$')" 1
is "the sign-in loop writes the same form" "$(grep -c 'strftime("%Y-%m-%dT%H:%M:%SZ"' realm-flow.py) $(grep -c 'strftime("%H:%M:%S"' realm-flow.py)" "2 0"
echo "SUMMARY $F failed"; [ $F = 0 ]
