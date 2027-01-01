# Sourced by the end-to-end scripts that run sign-ins while a release is switched: which sign-ins fell before, inside and after the switch.
# Every time is a full UTC date and time, in the log (realm-flow.py loop) and here. A time of day alone is wrong for a switch that crosses midnight:
# 23:59 compares as later than 00:01. A log line without a full stamp is therefore counted as a failure, never sorted in silently.
# A log line: STAMP client who OK|FAIL|ERROR trace. A and B are the first and the last second of the switch, both inside. Tested offline by test-signin-window.sh.
stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }
SW_FULL='function full(s) { return s ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/ } function inside(s) { return full(s) && s>=a && s<=b }'
sw_count() { # sw_count A B LOG : how many sign-ins, inside and outside, ok and not ok; the failed ones are listed when LIST=1
  awk -v a="$1" -v b="$2" -v list="${LIST:-0}" "$SW_FULL"' {w=inside($1)?"in-window":"outside"; r=($4=="OK")?"ok":"fail"; n[w" "r]++; if(list==1 && r=="fail") print w, $0} END{for(k in n) print "count", k, n[k]+0}' "$3"; }
sw_bad_outside() { # sw_bad_outside A B LOG : failures outside the switch, sign-ins that died in the script (anywhere) and lines without a full stamp
  awk -v a="$1" -v b="$2" "$SW_FULL"' !full(a) || !full(b) || !full($1) || $4=="ERROR" || (!inside($1) && $4!="OK") {n++} END{print n+0}' "$3"; }
sw_refused() { # sw_refused A B LOG : refused sign-ins inside the switch
  awk -v a="$1" -v b="$2" "$SW_FULL"' inside($1) && $4=="FAIL" {n++} END{print n+0}' "$3"; }
sw_refused_list() { # sw_refused_list A B LOG : the same, with the first and the last second and what the person saw
  awk -v a="$1" -v b="$2" "$SW_FULL"' inside($1) && $4=="FAIL" {n++; if(!f)f=$1; l=$1; $1=""; $4=""; k[substr($0,1,90)]++} END{if(n){printf "INFO  in the window (%s to %s): %d refused sign-ins, no token, from %s to %s\n", a, b, n, f, l; for(x in k) printf "INFO    %d x %s\n", k[x], x} else printf "INFO  in the window (%s to %s): no refused sign-in\n", a, b}' "$3"; }
sw_member_no_code() { # sw_member_no_code A B PREV NOW LOG : members who got a token without the code although it was due: before A by the state PREV, after B by the state NOW
  awk -v a="$1" -v b="$2" -v prev="$3" -v now="$4" "$SW_FULL"' $3=="member" && $4=="OK" && index($0,"CODE")==0 { if (!full($1)) v++; else if ($1<a && prev=="true") v++; else if ($1>b && now=="true") v++ } END{print v+0}' "$5"; }
sw_member_no_code_inside() { # sw_member_no_code_inside A B LOG : the same inside the switch, where it is only reported
  awk -v a="$1" -v b="$2" "$SW_FULL"' inside($1) && $3=="member" && $4=="OK" && index($0,"CODE")==0 {n++} END{print n+0}' "$3"; }
