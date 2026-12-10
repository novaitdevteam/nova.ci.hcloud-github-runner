#!/usr/bin/env bash
# Offline scenarios for action.sh's create loop: which Hetzner errors move to the next
# location, which retry in place, and which fail at once. curl is stubbed on PATH.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FAILED=0

# Writes a curl stub into $1/bin. The stub answers POST /v1/servers from $1/queue
# (one of 412u, 412l, 422, 201 per line, consumed in order) and appends the posted
# location to $1/locations. Every other call succeeds.
make_stub() {
	local dir="$1"
	mkdir -p "$dir/bin"
	cat > "$dir/bin/curl" <<'STUB'
#!/usr/bin/env bash
out="" data="" method="GET" url=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		-o) out="$2"; shift 2 ;;
		-d) data="${2#@}"; shift 2 ;;
		-X) method="$2"; shift 2 ;;
		-H|--retry|--retry-delay) shift 2 ;;
		-*) shift ;;
		*) url="$1"; shift ;;
	esac
done
write() { if [[ -n "$out" ]]; then printf '%s' "$1" > "$out"; else printf '%s' "$1"; fi; }
case "$method $url" in
	*registration-token) write '{"token":"stub"}' ;;
	"POST https://api.hetzner.cloud/v1/servers")
		jq -r '.location' < "$data" >> "$STUB_DIR/locations"
		next=$(head -n 1 "$STUB_DIR/queue"); tail -n +2 "$STUB_DIR/queue" > "$STUB_DIR/queue.tmp"; mv "$STUB_DIR/queue.tmp" "$STUB_DIR/queue"
		case "$next" in
			201)  write '{"server":{"id":42}}' ;;
			412u) write '{"error":{"code":"resource_unavailable","message":"out of capacity"}}'; exit 22 ;;
			412l) write '{"error":{"code":"resource_limit_exceeded","message":"limit"}}'; exit 22 ;;
			*)    write '{"error":{"code":"invalid_input","message":"bad"}}'; exit 22 ;;
		esac ;;
	*api.hetzner.cloud/v1/servers/*) write '{"server":{"status":"running"}}' ;;
	*/actions/runners) write "{\"runners\":[{\"name\":\"$INPUT_NAME\",\"id\":7}]}" ;;
	*) write '{}' ;;
esac
STUB
	chmod +x "$dir/bin/curl"
}

# run_case <name> <queue: space-separated> <expected locations> <expected exit: 0|nonzero> [VAR=value...]
run_case() {
	local name="$1" queue="$2" want_locs="$3" want_exit="$4"; shift 4
	local dir; dir="$(mktemp -d)"
	make_stub "$dir"
	cp "$REPO_DIR"/action.sh "$REPO_DIR"/cloud-init.template.yml "$REPO_DIR"/create-server.template.json "$REPO_DIR"/install.sh "$dir/"
	tr ' ' '\n' <<< "$queue" > "$dir/queue"
	: > "$dir/locations"
	local status
	(
		cd "$dir" || exit 99
		env PATH="$dir/bin:$PATH" STUB_DIR="$dir" WAIT_SEC=0 \
			GITHUB_REPOSITORY=org/repo GITHUB_OUTPUT="$dir/out" GITHUB_STEP_SUMMARY="$dir/summary" \
			INPUT_GITHUB_TOKEN=gh-stub INPUT_HCLOUD_TOKEN=hz-stub INPUT_NAME=runner-test \
			INPUT_LOCATION=fsn1 INPUT_SSH_KEY=null "$@" \
			bash action.sh > "$dir/log" 2>&1
	)
	status=$?
	local got_locs; got_locs="$(tr '\n' ' ' < "$dir/locations" | sed 's/ $//')"
	local ok=yes
	[[ "$got_locs" == "$want_locs" ]] || ok=no
	if [[ "$want_exit" == 0 ]]; then [[ $status -eq 0 ]] || ok=no; else [[ $status -ne 0 ]] || ok=no; fi
	if [[ "$name" == other_error_fails_fast ]]; then grep -q '"message":"bad"' "$dir/log" || ok=no; fi
	if [[ "$ok" == yes ]]; then
		echo "PASS $name"
	else
		echo "FAIL $name: locations [$got_locs] want [$want_locs], exit $status want $want_exit"
		sed 's/^/    | /' "$dir/log" | tail -15
		FAILED=1
	fi
	rm -rf "$dir"
}

run_case unavailable_rotates                     "412u 412u 201"     "fsn1 nbg1 hel1"      0
run_case limit_exceeded_stays_put                "412l 412l 201"     "fsn1 fsn1 fsn1"      0
run_case network_pins_location                   "412u 201"          "fsn1 fsn1"           0 INPUT_NETWORK=123
run_case volume_pins_location                    "412u 201"          "fsn1 fsn1"           0 INPUT_VOLUME=456
run_case rotation_wraps_and_respects_create_wait "412u 412u 412u 412u 412u" "fsn1 nbg1 hel1 fsn1" nonzero INPUT_CREATE_WAIT=4
run_case other_error_fails_fast                  "422 201"           "fsn1"                nonzero
run_case fallback_disabled                       "412u 201"          "fsn1 fsn1"           0 INPUT_LOCATION_FALLBACK=

exit "$FAILED"
