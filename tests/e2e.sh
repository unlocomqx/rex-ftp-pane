#!/bin/sh
# End-to-end test on a scratch Rex server, against the README's Docker server.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
name=${FTP_PANE_CONTAINER:-ftp-pane-demo}
port=${FTP_PANE_PORT:-2222}
E=$(mktemp -d /tmp/rex-ftp-e2e.XXXXXX)
service="rex-ftp-e2e-$$"
remote="/upload/e2e-$$"
pid=
cleanup() {
	code=$?
	[ -z "$pid" ] || kill "$pid" 2>/dev/null || true
	security delete-generic-password -s "$service" -a t1 >/dev/null 2>&1 || true
	docker exec "$name" rm -rf "/home/demo$remote" || true
	if [ "$code" -eq 0 ]; then rm -rf "$E"; else echo "kept $E" >&2; fi
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

unset REX_SESSION REX_BLOCK REX_CLIENT
export REX_SERVER="unix://$E/s.sock"
r() { rex --autostart=false "$@"; }
box() { docker exec "$name" sh -c "cd /home/demo$remote && $1"; }
status() { r block call -b "$B" status; }
keys() { for x in "$@"; do r block send-key -b "$B" "$x"; done; }
text() { r block send -b "$B" "$1"; }
fail() {
	echo "FAIL: $1" >&2
	status >&2
	r capture -b "$B" >&2
	exit 1
}
# until_ok LABEL COMMAND: retries for ten seconds.
until_ok() {
	i=0
	until sh -c "$2" >/dev/null 2>&1; do
		i=$((i + 1))
		[ $i -lt 50 ] || fail "$1"
		sleep 0.2
	done
	echo "ok   $1"
}
is() { until_ok "$1" "rex --autostart=false block call -b $B status | jq -e '$2'"; }
idle='.busy == false and .loading == false'

mkdir -p "$E/cfg" "$E/data" "$E/local"
docker exec "$name" sh -c "mkdir -p /home/demo$remote/sub && cd /home/demo$remote && echo one > a.txt && echo two > 'b c.txt' && echo deep > sub/d.txt && chown -R 1000:100 ."
ln -s "$root/lua/rex_ftp_pane" "$E/cfg/rex_ftp_pane"
echo "require('rex_ftp_pane').setup({ data_dir = '$E/data', service = '$service', open = { '/usr/bin/touch', '$E/opened' } })" >"$E/cfg/init.lua"
echo "{\"hosts\":[{\"id\":\"t1\",\"name\":\"Test\",\"proto\":\"sftp\",\"host\":\"localhost\",\"port\":$port,\"user\":\"demo\",\"remote\":\"$remote\",\"local\":\"$E/local\",\"auto\":true}]}" >"$E/data/data.json"
ssh-keyscan -4 -p "$port" localhost 2>/dev/null >"$E/data/known_hosts"
printf 'add-generic-password -U -s "%s" -a "t1" -w "demo"\n' "$service" | security -i

rex server run --listen "$REX_SERVER" --state-dir "$E/state" --config "$E/cfg/init.lua" >"$E/server.log" 2>&1 &
pid=$!
i=0
until r new e2e >/dev/null 2>&1; do
	i=$((i + 1))
	[ $i -lt 50 ] || { cat "$E/server.log" >&2; exit 1; }
	sleep 0.2
done
i=0
until B=$(r block new com.unlocomqx.ftp.panel -s e2e --json 2>/dev/null | jq -er '.block_ids[0]'); do
	i=$((i + 1))
	[ $i -lt 50 ] || { cat "$E/server.log" >&2; exit 1; }
	sleep 0.2
done
r block call -b "$B" resize '{"columns":100,"rows":34}' >/dev/null
is "starts on the host list" '.screen == "hosts"'

keys j enter
is "connects and lists" "$idle and (.entries | length) == 3"
keys g j enter
until_ok "opens a file" "[ -f '$E/opened' ] && grep -q one '$E/local/a.txt'"
is "opened" "$idle"
echo edited >"$E/local/a.txt"
until_ok "uploads on save" "docker exec $name grep -q edited /home/demo$remote/a.txt"
is "upload finished" "$idle and (.message | startswith(\"Uploaded\"))"

box "echo changed-on-server > a.txt"
echo mine >"$E/local/a.txt"
is "asks before overwriting a changed file" '.question == "Overwrite a.txt?"'
keys n
is "keeps the server's copy" '.question == null and .tone == "warning"'
box "grep -q changed-on-server a.txt" || fail "server copy was replaced"

text N
text 'new "dir" é'
keys enter
until_ok "makes a folder with an odd name" "docker exec $name test -d '/home/demo$remote/new \"dir\" é'"
is "listed" "$idle and (.entries | length) == 4"
text /new
keys enter
is "filters" '(.selected | length) == 1'
text x
is "asks before deleting" '.question != null'
keys y
until_ok "deletes" "! docker exec $name test -d '/home/demo$remote/new \"dir\" é'"
is "delete finished" "$idle and (.entries | length) == 3"

r block call -b "$B" go_to '{"path":"sub"}' >/dev/null
is "opens a folder" "$idle and .cwd == \"$remote/sub\""
keys backspace
is "going up selects the folder you left" "$idle and .cwd == \"$remote\" and .selected == [\"sub\"]"

text D
until_ok "downloads all" "[ -f '$E/local/sub/d.txt' ] && [ -f '$E/local/b c.txt' ]"
is "download finished" "$idle"
text ,
is "opens settings" '.screen == "settings"'
keys enter
text a
keys ctrl+u
text "/usr/bin/touch '$E/chosen here'"
keys enter
is "saves what opens files" '.tone == "success" and (.message | startswith("Files open with"))'
keys down enter
until_ok "saves a default for new hosts" "jq -e '.new_auto == true' '$E/data/data.json'"
keys esc
is "leaves settings" '.screen == "browse"'
keys g j enter
until_ok "opens files with it" "[ -f '$E/chosen here' ]"
is "opened again" "$idle"
r config reload >/dev/null
is "comes back after a reload" "$idle and .cwd == \"$remote\" and (.entries | length) == 3"
until_ok "cleans up its job folders" "[ -z \"\$(ls '$E/data/jobs')\" ]"
if grep -E 'level=(WARN|ERROR)' "$E/server.log"; then fail "plugin warnings in the server log"; fi
echo "all passed"
