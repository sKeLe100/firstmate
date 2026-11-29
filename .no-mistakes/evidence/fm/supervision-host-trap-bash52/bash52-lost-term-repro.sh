trap 'echo EXIT-ran' EXIT
[ "$1" = trap ] && trap 'exit 143' TERM
( ( sleep 0.3; kill -TERM $$ ) & )
x="$(sleep 1)$(echo hi)"
sleep 0.5
echo SURVIVED
