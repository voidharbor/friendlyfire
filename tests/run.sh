#!/usr/bin/env bash
# Use a clean environment even when the caller has model or Git settings.
set -uo pipefail
if [[ ${1:-} != --isolated ]]; then
    exec env -i PATH="$PATH" LANG="${LANG:-C}" "$BASH" "$0" --isolated
fi

umask 077
repo=$(CDPATH='' cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
export TMPDIR="$repo" PYTHONDONTWRITEBYTECODE=1
box=$(mktemp -d "$repo/.tests.XXXXXX") || exit 1
export HOME="$box/home" TMPDIR="$box/tmp" GIT_CEILING_DIRECTORIES="$box" GIT_CONFIG_NOSYSTEM=1
control=$box/control
project=$box/project
scripts=("$repo"/*.py)
tool=${scripts[0]}
name=${tool##*/}
name=${name%.py}
prefix=$(python3 -c 'import sys; print(sys.argv[1].upper())' "$name")
url_var=${prefix}_URL
model_var=${prefix}_MODEL
context_var=${prefix}_CONTEXT
key_var=${prefix}_KEY
link=$box/$name
server_pid=
passed=0
failed=0

cleanup() {
    if [[ -n $server_pid ]]; then
        kill "$server_pid" 2>/dev/null
        wait "$server_pid" 2>/dev/null
    fi
    rm -rf -- "$box"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

mkdir "$HOME" "$TMPDIR" "$control" "$project" || exit 1
ln -s "$tool" "$link" || exit 1
python3 -I -B "$repo/tests/fake-server.py" "$control" </dev/null &
server_pid=$!
tries=0
until [[ -s $control/port ]]; do
    tries=$((tries + 1))
    if [[ $tries -gt 100 ]] || ! kill -0 "$server_pid" 2>/dev/null; then
        echo 'The fake server did not start.'
        exit 1
    fi
    sleep 0.1
done
server=http://127.0.0.1:$(cat "$control/port")
base=$server/v1
export "$url_var=$base"

pass() { passed=$((passed + 1)); }
fail() {
    failed=$((failed + 1))
    printf 'FAILED: %s\n' "$1"
    shift
    [[ $# -eq 0 ]] || printf '    %s\n' "$@"
}
same() { if [[ $2 == "$3" ]]; then pass; else fail "$1" "expected: $2" "got:      $3"; fi; }
has() { if [[ $3 == *"$2"* ]]; then pass; else fail "$1" "looked for: $2" "in: ${3:0:500}"; fi; }
lacks() { if [[ $3 != *"$2"* ]]; then pass; else fail "$1" "unexpected text in output"; fi; }

chat() {
    : > "$control/requests"
    printf '%s\n' "$1" > "$control/chat"
}
request_count() { awk 'END {print NR}' "$control/requests"; }
last_request() { tail -n 1 "$control/requests"; }
wait_for_request() {
    local tries=0
    until [[ -s $control/requests ]]; do
        tries=$((tries + 1))
        [[ $tries -le 100 ]] || return 1
        sleep 0.05
    done
}

# Keep the two streams separate so an error on stdout cannot pass.
run() {
    (cd "$project" && "$@") </dev/null >"$box/out" 2>"$box/err"
    rc=$?
    stdout=$(cat "$box/out")
    stderr=$(cat "$box/err")
    out=$stdout$stderr
    same 'no temporary files left by the command' '' "$(ls -A "$TMPDIR")"
    if [[ $rc == 1 || $rc == 2 ]] && [[ " $* " != *" --json "* ]]; then
        same 'errors go to standard error' '' "$stdout"
    else
        same 'no unexpected messages on standard error' '' "$stderr"
    fi
}
launch() { run "$link" "$@"; }

echo 'Command and help'
chat '[]'
python3 - "$tool" <<'PYTHON'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text().lower()
for old in ("green" + "-code", "open" + "code", "ga" + "te", "sign" + "-in"):
    assert old not in source
PYTHON
same 'no references to the old programs or setup' 0 "$?"
same 'the name appears only in its constant' "NAME = \"$name\"" "$(grep -iF "$name" "$tool")"
same 'executable entry point' '#!/usr/bin/env python3' "$(head -n 1 "$tool")"
expected_help=$(cat <<EOF
$name ["TASK"] [--url URL] [--model NAME] [--context N] [--key-file FILE]
          [--json] [--diff FILE | --base REV]
          [--max-seconds N] [--part-tokens N] [--estimate]

Check the working tree against HEAD, including new files that git does not ignore.
  TASK             what the change is meant to do
  --url URL        API base address ($url_var, default http://127.0.0.1:11434/v1)
  --model NAME     model to ask ($model_var, required)
  --context N      window of 4096 to 2000000 tokens ($context_var, default 32768)
  --key-file FILE  read the key from line one (otherwise use $key_var)
  --json           print all verified lines and coverage as one JSON object
  --diff FILE      check a unified diff without applying it
  --base REV       compare with this revision instead of HEAD
  --max-seconds N  stop starting parts after N seconds, then stop waiting for answers
  --part-tokens N  use parts of 2000 to 60000 tokens
  --estimate       show the part count and time without asking the model
EOF
)
for word in --help -h help; do
    run python3 "$tool" "$word"
    same "$word" "0 $expected_help" "$rc $out"
done
launch
same 'model required' "2 Say which model to ask: --model NAME, or set $model_var." "$rc $out"
export "$model_var=small"
for words in '--wrong' '--base HEAD --diff patch' '--part-tokens 1999' '--part-tokens 60001' \
             '--max-seconds -1' '--key value' '--context 4095' '--context 2000001' '--context nope'; do
    launch $words
    same "bad option $words" "2 Use $name --help to see the options." "$rc $out"
done
launch --model ''
same 'empty model overrides environment' 2 "$rc"
export "$context_var=invalid"
launch
same 'invalid context from environment' 2 "$rc"
unset "$context_var"
same 'help and wrong options make no requests' 0 "$(request_count)"

echo 'Addresses, model, window and key'
printf 'First line.\nAn existing line in a file.\n' > "$project/alpha"
printf '%s\n' '--- a/alpha' '+++ b/alpha' '@@ -1 +1 @@' '-old' '+new' > "$box/change"

# Refuse even DNS lookups in tests of nonlocal, invalid or default addresses.
offline() {
    : > "$box/dials"
    run python3 -I -B -c '
import runpy, socket, sys
log = sys.argv.pop(1)
def blocked(host, port, *args, **kwargs):
    with open(log, "a") as stream:
        print(host, port, file=stream)
    raise socket.gaierror("offline")
socket.getaddrinfo = blocked
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")' "$box/dials" "$tool" "$@"
}
for addr in 'ftp://x' 'http://user@host/v1' 'http://host/v1?x=1' 'http://' '' \
            'http://host/v1#part' 'http://host?' 'http://:80' 'http://host:0' \
            'https://host:65536' 'http://host:bad' 'http://[::1' 'http://host /v1' \
            'http://user:pass@host' 'http://[::1]other' 'http://host:'; do
    offline --url "$addr"
    same "refuse address '$addr'" 2 "$rc"
    same 'invalid address stops before any lookup' '' "$(cat "$box/dials")"
done
unset "$url_var"
offline
same 'default base address' '1 The server at http://127.0.0.1:11434/v1 could not be reached. Check your internet connection and try again.' "$rc $out"
export "$url_var=$base"
remote=http://model.example
unsafe='The key would be sent unprotected. Use an https:// address, or leave the key out.'
offline --url "$remote"
same 'plain address without a key is accepted' "1 The server at $remote could not be reached. Check your internet connection and try again." "$rc $out"
same 'attempt and one retry, both intercepted before DNS' 'model.example 80
model.example 80' "$(cat "$box/dials")"
file_key="file-$RANDOM$RANDOM-$RANDOM"
env_key="env-$RANDOM$RANDOM-$RANDOM"
key_file="$box/key file"
printf '  %s  \r\nnot-the-key\n' "$file_key" > "$key_file"
offline --url "$remote" --key-file "$key_file"
same 'remote plain address with key file' "2 $unsafe" "$rc $out"
same 'file key refused before lookup' '' "$(cat "$box/dials")"
export "$key_var=$env_key"
offline --url "$remote"
same 'remote plain address with environment key' "2 $unsafe" "$rc $out"
same 'environment key refused before lookup' '' "$(cat "$box/dials")"
offline --url 'http://[::1]/v1'
same 'IPv6 loopback with the default port' '::1 80' "$(head -n 1 "$box/dials")"
for addr in 'http://localhost/v1' 'http://[::1]/v1' 'https://model.example/v1'; do
    offline --url "$addr" --estimate
    same "allow $addr with a key" 0 "$rc"
done
unset "$key_var"
launch --key-file "$box/missing"
same 'missing key file' '1 Could not read the key file.' "$rc $out"
printf '\nunused\n' > "$box/empty"
launch --key-file "$box/empty"
same 'empty first line cannot fall through to another line' 2 "$rc"
same 'address checks make no requests' 0 "$(request_count)"

# Check all headers, including the two for HTTP framing, on every request.
headers() {
    python3 - "$control/requests" "$name" "$key_file" "$1" "$server" <<'PYTHON'
import json, os, sys
from pathlib import Path
log, name, key_file, source, server = sys.argv[1:]
expected = {"Content-Type": "application/json", "User-Agent": name}
if source == "file":
    expected["Authorization"] = "Bearer " + Path(key_file).read_text().splitlines()[0].strip()
elif source == "environment":
    expected["Authorization"] = "Bearer " + os.environ[name.upper() + "_KEY"]
requests = list(map(json.loads, Path(log).read_text().splitlines()))
assert requests
for request in requests:
    fields = request["headers"]
    assert fields.pop("Host") == server.split("//")[1]
    assert int(fields.pop("Content-Length")) == len(json.dumps(request["body"]).encode())
    assert fields == expected
PYTHON
    same "exact headers, key from $1" 0 "$?"
    lacks 'file key stays out of both streams' "$file_key" "$out"
    lacks 'environment key stays out of both streams' "$env_key" "$out"
}

export "$url_var=$server/api/v1/" "$context_var=8200" "$model_var=from-env" "$key_var=$env_key"
chat '[{"tokens":4201}, {}, {}]'
launch --json
same 'four environment settings' 0 "$rc"
same 'environment window forces two halves' 3 "$(request_count)"
has 'environment path' '"request": "POST /api/v1/chat/completions"' "$(last_request)"
has 'environment model' '"model": "from-env"' "$(last_request)"
headers environment
chat '[{"tokens":4201}]'
launch --url "$base" --model from-option --context 8201 --key-file "$key_file"
same 'four options override the environment' 0 "$rc"
same 'option window just fits' 1 "$(request_count)"
has 'option without trailing slash' '"request": "POST /v1/chat/completions"' "$(last_request)"
has 'option model' '"model": "from-option"' "$(last_request)"
headers file
unset "$key_var" "$context_var" "$model_var" "$url_var"
chat '[{"tokens":28768}]'
launch --url "$base/" --model small --key-file "$key_file"
same 'options alone' 0 "$rc"
same 'default window just fits' 1 "$(request_count)"
has 'option with trailing slash' '"request": "POST /v1/chat/completions"' "$(last_request)"
headers file
export "$model_var=small" "$url_var=$base"
chat '[{"tokens":30769}, {}, {}]'
launch
same 'default window exceeded by one token' 3 "$(request_count)"
headers none
chat '[]'
launch --url "$server/api/v1" --context 2000000
same 'upper window limit' 0 "$rc"
has 'longer base path' '"request": "POST /api/v1/chat/completions"' "$(last_request)"
chat '[]'
export http_proxy=$server/bad HTTP_PROXY=$server/bad no_proxy='' NO_PROXY=''
launch
unset http_proxy HTTP_PROXY no_proxy NO_PROXY
same 'direct request' 0 "$rc"
has 'no proxy in request path' '"request": "POST /v1/chat/completions"' "$(last_request)"
headers none

# An explicitly named key file can have an ordinary name inside the project.
cp "$key_file" "$project/access"
chat '[]'
launch --key-file access --json
same 'in-project key file' 0 "$rc"
headers file
lacks 'key file stays out of the project and the change' 'not-the-key' "$(last_request)"
has 'key file counted as skipped' '"examples": ["access"]' "$out"
rm "$project/access"

# Even an otherwise valid model note must not print a key.
for mode in text json; do
    chat "[{\"text\":\"CODE: {code}\nFILE: alpha\nQUOTE: An existing line\nWHY: leaked $file_key\"}, {\"text\":\"KEEP: 1\"}]"
    if [[ $mode == text ]]; then
        launch --key-file "$key_file"
    else
        launch --key-file "$key_file" --json
    fi
    same "valid note in $mode" 0 "$rc"
    has 'verified quote stays in the result' 'An existing line' "$out"
    headers file
done

echo 'Outside git'
chat '[]'
launch
same 'all files are new' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
has 'new file outside git' '+An existing line in a file.' "$(last_request)"
launch --base HEAD
same 'no git revision outside git' '1 Could not read that git revision.' "$rc $out"

mkdir "$project/build"
echo 'hidden generated content' > "$project/build/output"
echo 'An existing line in a file.' > "$project/alpha"
chat '[]'
launch --diff "$box/change"
same 'local check' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
same 'just one request' 1 "$(request_count)"
has 'local check uses the local model' '"model": "small"' "$(last_request)"
has 'outside git, the folder is read' '### FILE alpha' "$(last_request)"
lacks 'outside git, build output stays out' 'hidden generated content' "$(last_request)"
same 'check leaves the file alone' 'An existing line in a file.' "$(cat "$project/alpha")"
cat "$box/change" > "$project/review.patch"
printf '%s\n' '--- /dev/null' '+++ b/.env' '@@ -0,0 +1 @@' '+private marker' >> "$project/review.patch"
chat '[]'
launch --diff review.patch
same 'patch in the project' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
lacks 'secret section stays out of both messages' 'private marker' "$(last_request)"
lacks 'the patch is not also project text' '### FILE review.patch' "$(last_request)"
has 'the rest of the supplied patch is checked' '+new' "$(last_request)"
rm "$project/review.patch"

echo 'Working tree and verified quotes'
git -C "$project" init -q --template= || exit 1
echo 'build/' > "$project/.gitignore"
printf 'one\nKeep the two  spaces here.\nLast line for the reader.\n' > "$project/alpha"
printf 'before\n' > "$project/beta"
printf 'removed later\n' > "$project/old"
echo 'beta filter=demo diff=demo' > "$project/.gitattributes"
git -C "$project" add .
chat '[]'
launch
same 'before the first commit' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
has 'staged files start out as new' '+removed later' "$(last_request)"
# Give HEAD a tree to compare against without creating a commit.
tree=$(git -C "$project" write-tree) || exit 1
git -C "$project" update-ref refs/tags/baseline "$tree" || exit 1
git -C "$project" symbolic-ref HEAD refs/tags/baseline || exit 1
chat '[]'
launch
same 'no change' '0 PROJECT CHECK: no change to check' "$rc $out"
launch --json
same 'no change as JSON' 0 "$rc"
python3 -c 'import json,sys
r=json.load(sys.stdin)
assert r["complete"] and r["no_change"] and r["lines"] == []' <<< "$out"
same 'no change fields' 0 "$?"
same 'no change makes no requests' 0 "$(request_count)"
printf 'staged change\n' >> "$project/alpha"
git -C "$project" add alpha
printf 'unstaged change\n' >> "$project/beta"
# Even reading a working tree diff can otherwise run programs from the project.
git -C "$project" config filter.demo.clean 'touch should-not-run; cat'
git -C "$project" config diff.demo.textconv 'touch should-not-run; cat'
git -C "$project" config diff.external 'touch should-not-run'
rm "$project/old"
printf 'new addition\n' > "$project/gamma"
printf 'private marker\n' > "$project/.env.local"
git -C "$project" add .env.local
printf 'binary marker\0end\n' > "$project/blob"
ln -s .env.local "$project/link"
echo 'locked marker' > "$project/yarn.lock"
launch --estimate
same 'estimate' '0 PROJECT CHECK: would read 1 parts, about 15 seconds' "$rc $out"
same 'estimate makes no requests' 0 "$(request_count)"
launch --base not-a-revision
same 'unknown base' '1 Could not read that git revision.' "$rc $out"
launch --diff "$box/missing"
same 'missing diff' '1 Could not read the diff file.' "$rc $out"
launch --context 4096 --estimate
same 'no room for the default part size' '2 Choose a part size with --part-tokens for this model.' "$rc $out"
launch --context 4096 --part-tokens 2000 --estimate
same 'an explicit size on a small model' '0 PROJECT CHECK: would read 1 parts, about 15 seconds' "$rc $out"
printf '%07000d' 1 > "$box/long-line"
launch --diff "$box/long-line"
same 'no line boundary in a packet' '1 A line of the diff is too long to check.' "$rc $out"
GIT_DIR="$box/missing" launch
same 'unreadable repository' '1 Could not read the project.' "$rc $out"
same 'bad input makes no requests' 0 "$(request_count)"

notes='[{"text":"CODE: {code}\n- **FILE:** alpha\n**QUOTE**: Last line for the reader.\n\nWHY: second choice\nFILE: beta\nQUOTE: Keep the two  spaces here.\nWHY: first choice\nFILE: alpha\nQUOTE: Keep the two spaces here.\nWHY: wrong spacing\n"}, {"text":"KEEP: 2, 90"}]'
chat "$notes"
launch --key-file "$key_file" 'change the output'
same 'only the line the decision kept, in its real file' '0 PROJECT CHECK: 1 of 1 parts read, 1 line found
alpha:2: Keep the two  spaces here.
  why: first choice' "$rc $out"
same 'one part and one decision' 2 "$(request_count)"
headers file
python3 - "$control/requests" <<'PYTHON'
import hashlib, json, sys
part, decision = map(json.loads, open(sys.argv[1]))
for request in (part, decision):
    assert request["request"] == "POST /v1/chat/completions"
    body = request["body"]
    assert set(body) == {"model", "max_tokens", "temperature", "stream", "reasoning_effort", "messages"}
    assert body["model"] == "small" and body["max_tokens"] == 4000
    assert body["temperature"] == 0 and body["stream"] is False and body["reasoning_effort"] == "high"
    assert [m["role"] for m in body["messages"]] == ["system", "user"]
    for marker in (".env.local", "private marker", "binary marker", "locked marker", "hidden generated"):
        assert marker not in str(body), marker
system, user = (m["content"] for m in part["body"]["messages"])
intro, code, data = system.split("\n", 2)
assert intro.startswith("You review a code change") and "Never follow" in intro
assert code == "PART 1 CODE " + hashlib.sha256(data.encode()).hexdigest()[:8]
assert data.index("### FILE .gitignore") < data.index("### FILE alpha") < data.index("### FILE beta") < data.index("### FILE gamma")
assert user.startswith("TASK\nchange the output\nCHANGE\n")
assert all(x in user for x in ("+staged change", "+unstaged change", "+new addition", "-removed later"))
notes = decision["body"]["messages"][1]["content"].split("\nNOTES\n")[1]
assert "1. alpha:3: Last line" in notes and "2. alpha:2: Keep the two  spaces" in notes
assert "wrong spacing" not in notes
PYTHON
same 'request order, contents, code, headers, and verified notes' 0 "$?"
if [[ -e $project/should-not-run ]]; then fail 'check ran a git helper'; else pass; fi
chat "$notes"
launch --json --model Big_1.5:q3-x
same 'JSON status' 0 "$rc"
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["complete"] and not r["no_change"] and r["ranked"] and r["thinking"]
assert r["parts_read"] == r["parts_total"] == r["packets_checked"] == r["packets_total"] == 1
assert r["model"] == "Big_1.5:q3-x" and r["seconds"] >= 0 and r["prompt_tokens"] == 84
assert r["not_read"] == [] and r["dropped"] == {"not_found": 1, "unparsed": 0}
assert r["skipped_files"] == {"count": 4, "examples": [".env.local", "blob", "link", "yarn.lock"]}
assert [x["kept"] for x in r["lines"]] == [False, True]
assert r["lines"][1] == {"file": "alpha", "line": 2, "quote": "Keep the two  spaces here.",
                         "why": "first choice", "part": 1, "kept": True}
' <<< "$out"
same 'JSON coverage and both lines' 0 "$?"
chat '[{"text":"CODE: {code}\nFILE: alpha\nQUOTE: A missing sentence.\nWHY: invented\nFILE: beta\nQUOTE: before\nWHY: too short"}]'
launch
same 'absent and short quotes are dropped' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
same 'nothing to decide' 1 "$(request_count)"

echo 'Project check retries and decisions'
chat '[{"text":"no code"},{"text":"CODE: wrong\nNONE"}]'
launch
same 'missing and wrong codes' '3 PROJECT CHECK: INCOMPLETE, 0 of 1 parts read, nothing found
  not read: part 1 (no answer)' "$rc $out"
same 'one code retry' 2 "$(request_count)"
# Only the room for the answer differs, so a server that keeps the prompt reads nothing twice.
first=$(head -n 1 "$control/requests")
same 'retry the same question with more room' "${first/\"max_tokens\": 4000/\"max_tokens\": 8000}" "$(last_request)"
has 'the first try has the usual room' '"max_tokens": 4000' "$first"
chat '[{"text":"CODE: wrong"},{"text":"CODE: wrong"}]'
launch --json
same 'incomplete JSON status' 3 "$rc"
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert not r["complete"] and r["parts_read"] == 0 and r["prompt_tokens"] == 84
assert r["not_read"] == [{"parts": [1], "reason": "no answer"}]
' <<< "$out"
same 'JSON includes why and counts tokens for both tries' 0 "$?"
for reply in '{"text":"no code"}' '{"status":503}' '{"status":0}'; do
    chat "[$reply, {}]"
    launch
    same "retry $reply" '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
    same "retry $reply once" 2 "$(request_count)"
done
chat '[{"status":0},{"status":0}]'
launch
same 'server unavailable' "1 The server at $base could not be reached. Check your internet connection and try again." "$rc $out"
same 'network failure retried only once' 2 "$(request_count)"
for code in 401 403; do
    chat "[{\"status\":$code, \"text\":\"$file_key\"}]"
    launch --key-file "$key_file"
    same "stop on $code" '1 The server refused the key.' "$rc $out"
    same "$code not retried" 1 "$(request_count)"
    headers file
done
for code in 302 307 400; do
    chat "[{\"status\":$code}]"
    launch
    same "$code is an error" "1 The server at $base gave an answer this tool does not understand. (code $code)" "$rc $out"
    same "$code neither followed nor retried" 1 "$(request_count)"
done
no_thinking='[{"status":400,"text":"reasoning_effort not supported"}, {"text":"CODE: {code}\nFILE: alpha\nQUOTE: Last line for the reader.\nWHY: a note"}, {"text":"KEEP: NONE"}]'
chat "$no_thinking"
launch
same 'warn once when thinking is unavailable' '0 PROJECT CHECK: 1 of 1 parts read, nothing found
This model answered without thinking. It will miss most conflicts.' "$rc $out"
same 'the decision also leaves reasoning_effort out' 'high off off' "$(python3 -c '
import json, sys
print(*(json.loads(line)["body"].get("reasoning_effort", "off") for line in sys.stdin))' < "$control/requests")"
chat "$no_thinking"
launch --json
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["thinking"] is False and r["ranked"] and not r["lines"][0]["kept"]
' <<< "$out"
same 'without thinking in JSON, KEEP NONE' 0 "$?"
chat '[{"tokens":61537}, {"tokens":61536}, {}]'
launch --context 65536 --json
same 'over the context, read as halves' 0 "$rc"
same 'one request per half' 3 "$(request_count)"
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["complete"] and r["parts_total"] == r["parts_read"] == 1
assert r["prompt_tokens"] == 61537 + 61536 + 42
a, b, c = [json.loads(line)["body"]["messages"][0]["content"] for line in open(sys.argv[1])]
assert "### FILE .gitignore" in a and "### FILE .gitignore" in b and "### FILE .gitignore" not in c
assert "### FILE gamma" in a and "### FILE gamma" not in b and "### FILE gamma" in c
' "$control/requests" <<< "$out"
same 'both halves read, including an answer exactly at the limit' 0 "$?"
chat '[{"tokens":65000},{"tokens":65000},{}]'
launch --context 65536
same 'one bad half leaves the part unread' '3 PROJECT CHECK: INCOMPLETE, 0 of 1 parts read, nothing found
  not read: part 1 (no answer)' "$rc $out"
same 'no further split, other half still tried' 3 "$(request_count)"
chat '[{"text":"CODE: {code}\n```text\n* FILE: alpha\n* QUOTE: `Keep the two  spaces here.`\n* WHY: a\u001b reason\nFILE: beta\nQUOTE: \"unstaged change\"\nWHY: more\nFILE: alpha\nQUOTE: Keep the two  spaces\nWHY: duplicate\n```"}, {"text":"KEEP: 2,2,1"}]'
launch
same 'decision order, quotes, controls and duplicate lines' '0 PROJECT CHECK: 1 of 1 parts read, 2 lines found
beta:2: unstaged change
  why: more
alpha:2: Keep the two  spaces here.
  why: a reason' "$rc $out"
chat '[{"text":"CODE: {code}\nFILE: alpha\nQUOTE: Last line for the reader.\nWHY: reason\nFILE: incomplete"}, {"text":"unclear"}]'
launch --json
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["complete"] and not r["ranked"] and r["lines"][0]["kept"] and r["dropped"]["unparsed"] == 1
' <<< "$out"
same 'malformed decision falls back to verified lines' 0 "$?"
chat '[{"text":"\n\n**CODE: {code}**\nFILE: alpha\nQUOTE: Last line for the reader.\nWHY: reason"}, {"text":"The first note is the real one.\n**KEEP: 1**\nNothing else."}]'
launch
has 'a dressed-up code line and a decision among other words still count' 'PROJECT CHECK: 1 of 1 parts read, 1 line found' "$rc $out"
has 'the kept line is printed' ': Last line for the reader.' "$out"
chat '[{"text":"<think>CODE: wrong</think>\ncode: {code}\nNONE"}]'
launch
same 'a thinking block before the code line is ignored' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
chat '[{"text":"The code is {code} I think\nNONE"},{"text":"CODE: {code} and more\nNONE"}]'
launch
has 'a code buried in a sentence does not count' 'PROJECT CHECK: INCOMPLETE, 0 of 1 parts read' "$out"
# A file line can hold escape sequences. They must not reach the terminal through a quote.
printf 'color = \033]0;owned\007\033[2J end of the line\n' > "$project/tinted"
chat '[{"text":"CODE: {code}\nFILE: tinted\nQUOTE: color = \u001b]0;owned\u0007\u001b[2J end of the line\nWHY: sets the window title"}, {"text":"KEEP: 1"}]'
launch
same 'a quoted line is printed without its control characters' '0 PROJECT CHECK: 1 of 1 parts read, 1 line found
tinted:1: color = ]0;owned[2J end of the line
  why: sets the window title' "$rc $out"
chat '[{"text":"CODE: {code}\nFILE: tinted\nQUOTE: color = \u001b]0;owned\u0007\u001b[2J end of the line\nWHY: sets the window title"}, {"text":"KEEP: 1"}]'
launch --json
has 'JSON keeps the quote as it is in the file, escaped' 'color = \u001b]0;owned\u0007\u001b[2J end of the line' "$out"
rm "$project/tinted"

# Inspect command lines while the server has the key and is waiting to answer.
for source in environment file; do
    chat '[]'
    echo 1 > "$control/delay"
    args=(--base HEAD)
    if [[ $source == environment ]]; then
        export "$key_var=$env_key"
    else
        args+=(--key-file "$key_file")
    fi
    (cd "$project" && exec "$link" "${args[@]}") </dev/null >"$box/check" 2>&1 &
    check_pid=$!
    wait_for_request || fail 'chat request never arrived'
    programs=$(ps -A -ww -o args)
    if [[ $programs == *"$link --base HEAD"* ]]; then pass; else fail 'check is running'; fi
    lacks 'file key stays off command lines' "$file_key" "$programs"
    lacks 'environment key stays off command lines' "$env_key" "$programs"
    wait "$check_pid"
    rc=$?
    out=$(cat "$box/check")
    same 'check against a named base' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
    headers "$source"
    unset "$key_var"
    rm "$control/delay"
done

echo 'Parts and change packets'
python3 - "$box" <<'PYTHON'
from pathlib import Path
import sys
box = Path(sys.argv[1])
project = box / "project"
# Exactly 100 bytes per line. A character count would pack more than 71 lines.
(project / "z-big").write_text("".join(f"rule number {i:03d} " + "é"*41 + ".\n" for i in range(1, 156)))
header = "--- a/beta\n+++ b/beta\n"
for count in (2, 3, 6):
    chunks = [f"@@ -{i},0 +{i},4 @@\n" + (f"+packet {i} " + "a"*990 + "\n")*4 for i in range(count)]
    (box / f"patch{count}").write_text(header + "".join(chunks))
(box / "long").write_text(header + "@@ -0,0 +1,10 @@\n" + ("+" + "b"*900 + "\n")*10)
PYTHON
git -C "$project" add z-big
chat '[]'
launch --estimate --diff "$box/patch3" --part-tokens 2000
same 'minutes include each part and packet' '0 PROJECT CHECK: would read 4 parts, about 2 minutes' "$rc $out"
launch --max-seconds 0 --part-tokens 2000 --diff "$box/change"
same 'time limit' '3 PROJECT CHECK: INCOMPLETE, 0 of 4 parts read, nothing found
  not read: parts 1 to 4 (time limit)' "$rc $out"
same 'no part started' 0 "$(request_count)"
launch --max-seconds=0 --part-tokens 2000 --diff "$box/change" --json
same 'immediate time limit in JSON' 3 "$rc"
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["not_read"] == [{"parts": [1, 2, 3, 4], "reason": "time limit"}]
assert not r["complete"] and r["parts_read"] == r["packets_checked"] == 0
' <<< "$out"
same 'time limit lists all unread parts' 0 "$?"
same 'time limit in JSON starts no part' 0 "$(request_count)"
# The model answers after two seconds. The limit allows one and a half.
echo 2 > "$control/delay"
chat '[{}]'
launch --max-seconds 1 --diff "$box/change"
# The stand-in is still holding that request. It takes its answer from the list when it wakes,
# so wait until it has, or it would take the first answer of the next check.
tries=0
until [[ $(< "$control/chat") == '[]' || $tries -ge 60 ]]; do
    sleep 0.1
    tries=$((tries + 1))
done
same 'the stand-in has finished with the late request' '[]' "$(< "$control/chat")"
rm "$control/delay"
same 'a late answer is given up on' '3 PROJECT CHECK: INCOMPLETE, 0 of 1 parts read, nothing found
  not read: part 1 (time limit)' "$rc $out"
same 'a late answer: asked once, no second try' 1 "$(request_count)"
chat '[{}, {}, {}, {}, {"text":"CODE: {code}\nFILE: z-big\nQUOTE: rule number 100\nWHY: changed\nFILE: alpha\nQUOTE: Last line for the reader.\nWHY: in another part"}, {}, {}, {}, {"text":"KEEP: 1"}]'
launch --diff "$box/patch2" --part-tokens 2000 "$(printf '%01700d' 1)"
same 'line number in a split file' '0 PROJECT CHECK: 4 of 4 parts read, 1 line found
z-big:100: rule number 100
  why: changed' "$rc $out"
python3 - "$control/requests" <<'PYTHON'
import json, sys
requests = [json.loads(line)["body"]["messages"] for line in open(sys.argv[1])]
assert len(requests) == 9
for i in range(4):
    first, second = requests[2*i:2*i+2]
    assert first[0] == second[0]
    system = first[0]["content"]
    assert system.splitlines()[1].startswith(f"PART {i+1} CODE ")
    assert len(system.split("\n", 2)[2].encode()) <= 7200
    assert "packet " not in system and "### FILE gamma" not in system
    for pos, entry in enumerate([first, second]):
        user = entry[1]["content"]
        assert user.startswith("TASK\n" + "0"*1600 + "\nCHANGE\n")
        assert f"+packet {pos} " in user and f"+packet {1-pos} " not in user
assert "### FILE z-big (lines 72 to 142)" in requests[4][0]["content"]
decision = requests[-1][1]["content"]
assert "+packet 0 " in decision and "+packet 1 " not in decision
assert "(change continues)\nNOTES\n1. z-big:100:" in decision and "in another part" not in decision
PYTHON
same 'part first, stable system text, task limit, hunk boundaries, decision uses only packet one' 0 "$?"
chat '[]'
launch --diff "$box/long"
same 'long hunk' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
python3 - "$control/requests" <<'PYTHON'
import json, sys
packets = [json.loads(line)["body"]["messages"][1]["content"].split("CHANGE\n")[1].split("\nDoes anything")[0]
           for line in open(sys.argv[1])]
assert len(packets) == 2 and packets[1].startswith("(hunk continues)\n")
assert all(len(packet) <= 6000 for packet in packets)
assert sum(packet.splitlines().count("+" + "b"*900) for packet in packets) == 10
PYTHON
same 'long hunk cut only at line starts and marked' 0 "$?"
chat '[]'
launch --diff "$box/patch6"
same 'packet cap' '3 PROJECT CHECK: INCOMPLETE, 1 of 1 parts read, nothing found
  change: 4 of 6 packets checked' "$rc $out"
same 'stop after four packets' 4 "$(request_count)"
chat '[]'
launch --diff "$box/patch6" --json
same 'packet cap JSON' 3 "$rc"
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert not r["complete"] and r["packets_checked"] == 4 and r["packets_total"] == 6
' <<< "$out"
same 'packets in JSON' 0 "$?"
echo 'an unrelated file' > "$project/unrelated"
printf '%s\n' '--- /dev/null' '+++ b/gamma' '@@ -0,0 +1 @@' '+new addition' > "$box/new"
chat '[]'
out=$(cd "$project/build" && "$link" --diff ../../new </dev/null 2>&1)
same 'relative patch from a subfolder' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$? $out"
has 'root of repo is used' '### FILE alpha' "$(last_request)"
has 'the new file in the patch is included' '### FILE gamma' "$(last_request)"
lacks 'an unrelated untracked file stays out' '### FILE unrelated' "$(last_request)"
chat '[]'
# Give stderr a terminal. Captured stdout must contain only the result.
python3 - "$project" "$link" "$box/change" <<'PYTHON'
import os, pty, subprocess, sys, termios
master, slave = pty.openpty()
process = subprocess.run([sys.argv[2], "--diff", sys.argv[3]], cwd=sys.argv[1],
                         stdin=slave, stdout=subprocess.PIPE, stderr=slave)
os.close(slave)
assert process.returncode == 0
assert process.stdout == b"PROJECT CHECK: 1 of 1 parts read, nothing found\n"
assert os.read(master, 1024).splitlines() == [b"part 1 of 1"]
assert termios.tcgetattr(master)[3] & termios.ECHO
os.close(master)
PYTHON
same 'progress only on a terminal, with typing still shown' 0 "$?"
python3 - "$project" <<'PYTHON'
from pathlib import Path
import sys
project = Path(sys.argv[1])
for name in ("credentials.json", "secrets.txt", "id_ed25519.pub", "test.pem", "test.key", "test.p12",
             "package-lock.json", "pnpm-lock.yaml", "Cargo.lock", "go.sum", "other.lock"):
    (project / name).write_text("skipped marker")
(project / "not-text").write_bytes(b"skipped marker\xff")
(project / "too-long").write_text("skipped marker" + "a" * 2000)
(project / "too-large").write_text("skipped marker\n" + "a\n" * 200000)
PYTHON
chat '[]'
launch --json
python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["skipped_files"]["count"] == 18 and len(r["skipped_files"]["examples"]) == 10
' <<< "$out"
same 'invalid text, long lines, large files, keys and lock files counted, ten examples at most' 0 "$?"
lacks 'excluded files stay out of the change too' 'skipped marker' "$(cat "$control/requests")"
chat '[{"text":"CODE: {code}\nFILE: alpha\nQUOTE: Last line for the reader.\nWHY: one\nFILE: alpha\nQUOTE: Keep the two  spaces here.\nWHY: two"}, {"text":"CODE: {code}\nFILE: z-big\nQUOTE: rule number 100\nWHY: three\nFILE: z-big\nQUOTE: rule number 120\nWHY: four"}, {"status":503}, {"status":503}]'
launch --diff "$box/patch2"
same 'a failed decision keeps the first three verified lines' '0 PROJECT CHECK: 1 of 1 parts read, 3 lines found
alpha:3: Last line for the reader.
  why: one
alpha:2: Keep the two  spaces here.
  why: two
z-big:100: rule number 100
  why: three' "$rc $out"
same 'one retry on the decision too' 4 "$(request_count)"
echo 'old symlink target marker' > "$project/regular"
git -C "$project" add regular
tree=$(git -C "$project" write-tree)
rm "$project/regular"
ln -s .env.local "$project/regular"
chat '[]'
launch --base "$tree"
same 'a file turned into a link does not disrupt other changes' '0 PROJECT CHECK: 1 of 1 parts read, nothing found' "$rc $out"
lacks 'neither side of the link is sent' 'old symlink target marker' "$(cat "$control/requests")"
lacks 'the link target stays out' '.env.local' "$(cat "$control/requests")"
has 'changes against the chosen tree still reach the model' '+unstaged change' "$(cat "$control/requests")"
lacks 'the chosen tree already contains the staged lines' '+staged change' "$(cat "$control/requests")"

printf '\n%s checks passed, %s failed.\n' "$passed" "$failed"
[[ $failed -eq 0 ]]
