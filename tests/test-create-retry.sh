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
		jq -r '.server_type' < "$data" >> "$STUB_DIR/types"
		next=$(head -n 1 "$STUB_DIR/queue"); tail -n +2 "$STUB_DIR/queue" > "$STUB_DIR/queue.tmp"; mv "$STUB_DIR/queue.tmp" "$STUB_DIR/queue"
		case "$next" in
			# 201 answers carry the create_server action; $STUB_DIR/action holds what each
			# GET of it returns, one status per line, the last one repeating.
			201)  write '{"server":{"id":42},"action":{"id":9}}'; echo success > "$STUB_DIR/action" ;;
			201u) write '{"server":{"id":42},"action":{"id":9}}'; echo "error resource_unavailable" > "$STUB_DIR/action" ;;
			201x) write '{"server":{"id":42},"action":{"id":9}}'; echo "error server_error" > "$STUB_DIR/action" ;;
			201r) write '{"server":{"id":42},"action":{"id":9}}'; echo running > "$STUB_DIR/action" ;;
			201s) write '{"server":{"id":42},"action":{"id":9}}'; printf 'running\nsuccess\n' > "$STUB_DIR/action" ;;
			412u) write '{"error":{"code":"resource_unavailable","message":"out of capacity"}}'; exit 22 ;;
			412l) write '{"error":{"code":"resource_limit_exceeded","message":"limit"}}'; exit 22 ;;
			412e) write ''; exit 22 ;;
			*)    write '{"error":{"code":"invalid_input","message":"bad"}}'; exit 22 ;;
		esac ;;
	"DELETE https://api.hetzner.cloud/v1/servers/42") echo deleted >> "$STUB_DIR/deletes"; write '' ;;
	*api.hetzner.cloud/v1/actions/9)
		echo get >> "$STUB_DIR/action_gets"
		read -r st code < "$STUB_DIR/action"
		[[ $(wc -l < "$STUB_DIR/action") -gt 1 ]] && { tail -n +2 "$STUB_DIR/action" > "$STUB_DIR/a.tmp"; mv "$STUB_DIR/a.tmp" "$STUB_DIR/action"; }
		if [[ "$st" == error ]]; then write "{\"action\":{\"status\":\"error\",\"error\":{\"code\":\"$code\",\"message\":\"m\"}}}"
		else write "{\"action\":{\"status\":\"$st\",\"error\":null}}"; fi ;;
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
	: > "$dir/locations"; : > "$dir/types"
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
	local got_types; got_types="$(tr '\n' ' ' < "$dir/types" | sed 's/ $//')"
	# WANT_TYPES (set on the call) asserts the posted server types too.
	[[ -z "${WANT_TYPES:-}" || "$got_types" == "$WANT_TYPES" ]] || ok=no
	if [[ "$want_exit" == 0 ]]; then [[ $status -eq 0 ]] || ok=no; else [[ $status -ne 0 ]] || ok=no; fi
	if [[ "$name" == empty_body_fails_fast_and_says_so ]]; then grep -q 'Attempt 1/360: (empty response) for' "$dir/log" || ok=no; fi
	# A failed create_server is deleted before the next pair reuses the name.
	if [[ "$name" == create_action_unavailable_rotates ]]; then [[ $(wc -l < "$dir/deletes" 2>/dev/null) -eq 1 ]] || ok=no; fi
	if [[ "$name" == create_action_running_is_waited_for ]]; then [[ -s "$dir/deletes" ]] && ok=no; fi
	# An action still running after server_wait polls fails then: no second 5-min server wait.
	if [[ "$name" == create_action_stuck_fails_after_one_wait ]]; then
		[[ $(wc -l < "$dir/action_gets" 2>/dev/null) -eq 3 ]] || ok=no
		grep -q 'Server is not running yet' "$dir/log" && ok=no
		[[ $(wc -l < "$dir/deletes" 2>/dev/null) -eq 1 ]] || ok=no
	fi
	# running, then success: the action is polled twice, and nothing is posted again.
	if [[ "$name" == create_action_running_is_waited_for ]]; then [[ $(wc -l < "$dir/action_gets" 2>/dev/null) -eq 2 ]] || ok=no; fi
	if [[ "$name" == create_action_other_error_fails_fast ]]; then grep -q 'server_error' "$dir/log" || ok=no; fi
	if [[ "$name" == create_action_other_error_fails_fast ]]; then grep -q 'Server is running' "$dir/log" && ok=no; fi
	if [[ "$name" == other_error_fails_fast ]]; then grep -q '"message":"bad"' "$dir/log" || ok=no; fi
	if [[ "$ok" == yes ]]; then
		echo "PASS $name"
	else
		echo "FAIL $name: locations [$got_locs] want [$want_locs], types [$got_types] want [${WANT_TYPES:-any}], exit $status want $want_exit"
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

# The cx line can run out in every location at once (2026-12-10): then the cpx twin.
WANT_TYPES="cx33 cx33 cx33 cpx32" \
run_case type_falls_back_after_every_location    "412u 412u 412u 201" "fsn1 nbg1 hel1 fsn1" 0 INPUT_SERVER_TYPE=cx33
WANT_TYPES="cx33 cx33 cx33 cpx32 cpx32 cpx32 cx33" \
run_case type_rotation_wraps                     "412u 412u 412u 412u 412u 412u 201" "fsn1 nbg1 hel1 fsn1 nbg1 hel1 fsn1" 0 INPUT_SERVER_TYPE=cx33
WANT_TYPES="cx53 cpx62" \
run_case pinned_location_still_changes_type      "412u 201"          "fsn1 fsn1"           0 INPUT_SERVER_TYPE=cx53 INPUT_NETWORK=123
WANT_TYPES="cx43 cx43" \
run_case limit_exceeded_keeps_type               "412l 201"          "fsn1 fsn1"           0 INPUT_SERVER_TYPE=cx43
WANT_TYPES="cx33 cx33 cx33 cx33" \
run_case type_fallback_disabled                  "412u 412u 412u 201" "fsn1 nbg1 hel1 fsn1" 0 INPUT_SERVER_TYPE=cx33 INPUT_SERVER_TYPE_FALLBACK=
WANT_TYPES="cx33 cx33 cx33 ccx23" \
run_case explicit_type_fallback                  "412u 412u 412u 201" "fsn1 nbg1 hel1 fsn1" 0 INPUT_SERVER_TYPE=cx33 INPUT_SERVER_TYPE_FALLBACK=ccx23
WANT_TYPES="cx23 cx23 cx23 cx23" \
run_case unmapped_type_has_no_fallback           "412u 412u 412u 201" "fsn1 nbg1 hel1 fsn1" 0

# server_type goes into the type@location pairs; anything but [a-z0-9] must fail before any POST.
run_case bad_server_type_fails_before_create      "201"               ""                    nonzero INPUT_SERVER_TYPE=cx33@x

# A natural list with spaces must work, not fail the whole action.
run_case spaces_in_location_fallback_are_ignored "412u 412u 201"     "fsn1 nbg1 hel1"      0 "INPUT_LOCATION_FALLBACK=fsn1, nbg1, hel1"
run_case empty_body_fails_fast_and_says_so       "412e 201"          "fsn1"                nonzero

# Hetzner can accept the POST and fail the create_server action ~20 s later (2026-12-11:
# cx33 in nbg1). The server vanishes, so that pair counts as unavailable: next pair.
WANT_TYPES="cx33 cx33" \
run_case create_action_unavailable_rotates       "201u 201"          "fsn1 nbg1"           0 INPUT_SERVER_TYPE=cx33
WANT_TYPES="cx33 cx33 cx33 cpx32" \
run_case create_action_failures_reach_type_fallback "412u 201u 201u 201" "fsn1 nbg1 hel1 fsn1" 0 INPUT_SERVER_TYPE=cx33
run_case create_action_running_is_waited_for     "201s"              "fsn1"                0
run_case create_action_other_error_fails_fast    "201x 201"          "fsn1"                nonzero
run_case create_action_stuck_fails_after_one_wait "201r 201"       "fsn1"                nonzero INPUT_SERVER_WAIT=3

exit "$FAILED"
