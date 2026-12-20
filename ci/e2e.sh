#!/usr/bin/env bash
# End-to-end UI tests on the Simulator, against a real flextunnel server running
# on this Mac.
#
#   ci/e2e.sh                                   # every test
#   ci/e2e.sh -only-testing:FlextunnelUITests/BrowserE2ETests/testDisconnectFromTunnelStatusReturnsToSetup
#
# Extra arguments go to `xcodebuild test` as they are; without any, only the
# UI tests run (the unit tests are `ci/ci.sh unit`).
#
# What it stands up, all on loopback and all torn down on exit:
#   - the flextunnel servers, the release binary of the tag the app's pinned
#     libflextunnel comes from (Packages/Flextunnel/Package.swift), since
#     client and server speak one protocol version and keep no backward
#     compatibility. With FLEXTUNNEL_LOCAL_XCFRAMEWORK=1 the app links the
#     sibling's local build, so the servers are built from the sibling working
#     tree instead;
#   - a fixture site (ci/e2e/fixtures) behind the routed server's host alias
#     `e2e.flextunnel.test`. Only that server resolves the name, so a page that
#     loads came through it.
#     The same server also routes `localhost`, a name the simulator reaches
#     directly too, so a tunneled load that fell back to a direct connection
#     would show;
#   - a second, plain server with no routed set. A client reaches a server's
#     own loopback by the destination's <name>.localhost.flextunnel.internal, whatever it routes,
#     so the fixture site loads through it too;
#   - a third server whose set is a CIDR (TEST-NET-3). A destination routing a
#     network turns off the browser's hostname scoping (every page goes
#     through the in-app proxy). It turns its implicit loopback off, so its
#     destination's loopback name is refused and the app marks it;
#   - a control endpoint on loopback (ci/e2e/control.py) that owns the routed
#     and CIDR servers, so a test can stop and restart one to make it
#     unreachable, and read a server's log.
#
# Routing is the client's own configuration: the tests (Sources/FlextunnelUITests)
# get the server ids and key fingerprints, a fresh client secret, the site URL and the control
# endpoint through TEST_RUNNER_FLEXTUNNEL_E2E_*, pick the destinations a test
# runs with — each a name for one of the servers, with the domains and
# networks sent through it — and hand them to the app, whose Debug-only launch
# hook (E2ELaunchConfig.swift) fills the setup screen from them. Needs uv and
# internet access (the first run of a tag downloads the CLIs into build/e2e;
# a local server build needs a Rust toolchain too): the simulator finds the server through iroh's n0
# discovery and default relays, as a real client would.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

SIM_NAME=${FLEXTUNNEL_CI_SIM:-iPhone 17}
BUNDLE_ID=dev.flexaccess.flextunnel
SIBLING=../flextunnel
WORK=build/e2e
RUN=$WORK/run
DERIVED=build/ci/DerivedData-e2e
TOOLS_ROOT=$PWD/$WORK/tools
# Release binaries, apart from local builds: only a checked download lands here.
RELEASES_ROOT=$PWD/$WORK/releases

info() { echo "[e2e] $*"; }
die() { echo "[e2e] error: $*" >&2; exit 1; }

for tool in xcodebuild xcodegen uv curl shasum; do
    command -v "$tool" >/dev/null || die "$tool not found"
done

# --- tools -------------------------------------------------------------------

# At the pinned tag the flextunnel and flexaccess-keys CLIs are the releases'
# own macOS binaries, downloaded once per tag into build/e2e/releases and
# checked against the sha256 digest GitHub reports for each asset. With
# FLEXTUNNEL_LOCAL_XCFRAMEWORK=1 the server is built from the sibling working
# tree into build/e2e/tools instead, which needs cargo; the keys tool is still
# downloaded.

# Downloads release asset $3 of GitHub repo $1 at tag $2, a gzipped binary,
# and unpacks it to $4, once.
download_release_binary() {
    local repo=$1 tag=$2 asset=$3 dest=$4 digest tmp actual
    [ -x "$dest" ] && return
    info "downloading $repo $tag $asset"
    digest=$(curl -fsSL "https://api.github.com/repos/$repo/releases/tags/$tag" \
        | uv run --no-project python -c '
import json, sys
assets = [a for a in json.load(sys.stdin)["assets"] if a["name"] == sys.argv[1]]
print(assets[0].get("digest") or "" if assets else "")' "$asset") \
        || die "could not read the $repo $tag release"
    [[ $digest == sha256:* ]] || die "$repo $tag has no sha256 digest for $asset"
    mkdir -p "$RELEASES_ROOT" "$(dirname "$dest")"
    tmp=$(mktemp "$RELEASES_ROOT/.download.XXXXXX")
    curl -fsSL -o "$tmp" "https://github.com/$repo/releases/download/$tag/$asset" \
        || { rm -f "$tmp"; die "could not download $asset from $repo $tag"; }
    actual=$(shasum -a 256 "$tmp" | cut -d' ' -f1)
    [ "$actual" = "${digest#sha256:}" ] \
        || { rm -f "$tmp"; die "$asset from $repo $tag: sha256 $actual, release says ${digest#sha256:}"; }
    gunzip -c "$tmp" > "$tmp.bin" \
        || { rm -f "$tmp" "$tmp.bin"; die "could not decompress $asset from $repo $tag"; }
    rm -f "$tmp"
    chmod +x "$tmp.bin"
    mv "$tmp.bin" "$dest"
}

# The flexaccess-keys tag a flextunnel Cargo.lock (on stdin) resolves: the key
# format comes in through flexaccess-iroh, so only the lock file names it.
keys_tag_of() { sed -n 's|^source = "git+https://github.com/flexaccessdev/flexaccess-keys?tag=\([^"#]*\)#.*|\1|p' | head -n 1; }

if [ -n "${FLEXTUNNEL_LOCAL_XCFRAMEWORK:-}" ]; then
    command -v cargo >/dev/null || die 'cargo not found (needed to build the local server)'
    server_src=local
    info "building flextunnel from the $SIBLING working tree"
    CARGO_TARGET_DIR=$PWD/$WORK/cargo-target cargo install --locked --quiet \
        --path "$SIBLING/crates/flextunnel-cli" --root "$TOOLS_ROOT" --force
    flextunnel=$TOOLS_ROOT/bin/flextunnel
    keys_tag=$(keys_tag_of < "$SIBLING/Cargo.lock")
else
    tag=$(sed -n 's#.*/releases/download/\(v[^/]*\)/.*#\1#p' Packages/Flextunnel/Package.swift)
    [ -n "$tag" ] || die 'no pinned release tag in Packages/Flextunnel/Package.swift'
    server_src=$tag
    flextunnel=$RELEASES_ROOT/flextunnel-$tag/flextunnel
    download_release_binary flexaccessdev/flextunnel "$tag" "flextunnel-macos-arm64.gz" "$flextunnel"
    keys_tag=$(curl -fsSL "https://raw.githubusercontent.com/flexaccessdev/flextunnel/$tag/Cargo.lock" \
        | keys_tag_of) || die "could not read Cargo.lock at flextunnel $tag"
fi
[ -n "$keys_tag" ] || die 'could not find the flexaccess-keys tag in the flextunnel Cargo.lock'
keys=$RELEASES_ROOT/flexaccess-keys-$keys_tag/flexaccess-keys
download_release_binary flexaccessdev/flexaccess-keys "$keys_tag" "flexaccess-keys-macos-arm64.gz" "$keys"

# --- server and site ---------------------------------------------------------

rm -rf "$RUN"
mkdir -p "$RUN/www" "$RUN/home" "$RUN/plain-home" "$RUN/cidr-home"
cp ci/e2e/fixtures/* "$RUN/www/"
uv run --no-project python -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("hello.txt", "flextunnel e2e\n" * 200)
' "$RUN/www/sample.zip"

json_field() { uv run --no-project python -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }

"$flextunnel" generate-iroh-key -o "$RUN/server.key" >/dev/null
node_id=$("$flextunnel" show-iroh-id -s "$RUN/server.key" --json | json_field endpoint_id)
"$flextunnel" generate-iroh-key -o "$RUN/plain-server.key" >/dev/null
plain_node_id=$("$flextunnel" show-iroh-id -s "$RUN/plain-server.key" --json | json_field endpoint_id)
"$flextunnel" generate-iroh-key -o "$RUN/cidr-server.key" >/dev/null
cidr_node_id=$("$flextunnel" show-iroh-id -s "$RUN/cidr-server.key" --json | json_field endpoint_id)
# Each server proves an authentication key of its own, which the client pins
# by its fingerprint.
for server in server plain-server cidr-server; do
    "$keys" generate-server-key -o "$RUN/$server-auth.key" >/dev/null
done
fingerprint_of() { "$keys" show-server-key --json --private-key-file "$RUN/$1-auth.key" | json_field fingerprint; }
fingerprint=$(fingerprint_of server)
plain_fingerprint=$(fingerprint_of plain-server)
cidr_fingerprint=$(fingerprint_of cidr-server)
client=$("$keys" generate-client-key --json)
secret=$(json_field private_key <<<"$client")
json_field public_key_id <<<"$client" >"$RUN/authorized_clients"

# Four free ports: one for the site, one left closed for the tests' direct
# connection that has to fail, one for the control endpoint, one for the app to
# forward (the simulator shares this Mac's loopback).
read -r port closed_port control_port forward_port < <(uv run --no-project python -c '
import socket
socks = [socket.socket() for _ in range(4)]
for s in socks: s.bind(("127.0.0.1", 0))
print(*(s.getsockname()[1] for s in socks))')

cat >"$RUN/server.toml" <<EOF
secret_file = "$PWD/$RUN/server.key"
auth_key_file = "$PWD/$RUN/server-auth.key"
authorized_clients_file = "$PWD/$RUN/authorized_clients"
routed_domains = ["e2e.flextunnel.test", "*.e2e.flextunnel.test", "localhost"]

[host_aliases]
"e2e.flextunnel.test" = "127.0.0.1"
EOF

cat >"$RUN/plain-server.toml" <<EOF
secret_file = "$PWD/$RUN/plain-server.key"
auth_key_file = "$PWD/$RUN/plain-server-auth.key"
authorized_clients_file = "$PWD/$RUN/authorized_clients"
EOF

cat >"$RUN/cidr-server.toml" <<EOF
secret_file = "$PWD/$RUN/cidr-server.key"
auth_key_file = "$PWD/$RUN/cidr-server-auth.key"
authorized_clients_file = "$PWD/$RUN/authorized_clients"
routed_cidrs = ["203.0.113.0/24"]
allow_implicit_loopback = false
EOF

# The servers a test may stop, for the control endpoint to own. The CIDR server
# logs each stream's target, so a test can read off its log that an IP-address
# URL came through it.
uv run --no-project python -c '
import json, sys
flextunnel, run = sys.argv[1:]
print(json.dumps({
    name: {
        "argv": [flextunnel, "server", "start", "-c", f"{run}/{config}"],
        "home": f"{run}/{home}",
        "log": f"{run}/{log}",
        "env": env,
    }
    for name, config, home, log, env in [
        ("routed", "server.toml", "home", "server.log", {}),
        ("cidr", "cidr-server.toml", "cidr-home", "cidr-server.log",
         {"RUST_LOG": "info,flextunnel_core::proxy::server=debug"}),
    ]
}))' "$flextunnel" "$PWD/$RUN" >"$RUN/servers.json"

pids=()
cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
}
trap cleanup EXIT

uv run --no-project python -m http.server "$port" --bind 127.0.0.1 --directory "$RUN/www" \
    >"$RUN/site.log" 2>&1 &
pids+=($!)
# Each server gets its own HOME, so its lock and duplicate-id blocklist under
# ~/.config/flextunnel are scratch files, not the ones a real server here uses.
# The control endpoint does that for the servers it owns.
uv run --no-project python ci/e2e/control.py "$control_port" "$RUN/servers.json" \
    >"$RUN/control.log" 2>&1 &
pids+=($!)
HOME=$PWD/$RUN/plain-home "$flextunnel" server start -c "$RUN/plain-server.toml" >"$RUN/plain-server.log" 2>&1 &
pids+=($!)

sleep 3
logs=("$RUN/server.log" "$RUN/plain-server.log" "$RUN/cidr-server.log" "$RUN/control.log" "$RUN/site.log")
for pid in "${pids[@]}"; do
    kill -0 "$pid" 2>/dev/null || { tail -20 "${logs[@]}" >&2; die 'a server or the site exited at startup'; }
done
curl -fsS "http://127.0.0.1:$control_port/health" >/dev/null \
    || { tail -20 "${logs[@]}" >&2; die 'a controlled server exited at startup'; }
info "routed server $node_id ($server_src), site http://e2e.flextunnel.test:$port"
info "plain server $plain_node_id"
info "CIDR server $cidr_node_id, control http://127.0.0.1:$control_port"

# --- tests -------------------------------------------------------------------

if [ -n "${FLEXTUNNEL_LOCAL_XCFRAMEWORK:-}" ]; then
    FLEXTUNNEL_LOCAL_XCFRAMEWORK=1 xcodegen generate --quiet
else
    env -u FLEXTUNNEL_LOCAL_XCFRAMEWORK xcodegen generate --quiet
fi

xcrun simctl boot "$SIM_NAME" 2>/dev/null || true
xcrun simctl bootstatus "$SIM_NAME" -b >/dev/null
# A clean install: no destinations, history or bookmarks from an earlier run.
xcrun simctl uninstall "$SIM_NAME" "$BUNDLE_ID" 2>/dev/null || true

rm -rf "$RUN/results.xcresult"
[ $# -gt 0 ] || set -- -only-testing:FlextunnelUITests
TEST_RUNNER_FLEXTUNNEL_E2E_SERVER_NODE_ID=$node_id \
TEST_RUNNER_FLEXTUNNEL_E2E_PLAIN_SERVER_NODE_ID=$plain_node_id \
TEST_RUNNER_FLEXTUNNEL_E2E_CIDR_SERVER_NODE_ID=$cidr_node_id \
TEST_RUNNER_FLEXTUNNEL_E2E_SERVER_FINGERPRINT=$fingerprint \
TEST_RUNNER_FLEXTUNNEL_E2E_PLAIN_SERVER_FINGERPRINT=$plain_fingerprint \
TEST_RUNNER_FLEXTUNNEL_E2E_CIDR_SERVER_FINGERPRINT=$cidr_fingerprint \
TEST_RUNNER_FLEXTUNNEL_E2E_CONTROL=http://127.0.0.1:$control_port \
TEST_RUNNER_FLEXTUNNEL_E2E_AUTH_SECRET=$secret \
TEST_RUNNER_FLEXTUNNEL_E2E_SITE=http://e2e.flextunnel.test:$port \
TEST_RUNNER_FLEXTUNNEL_E2E_CLOSED_PORT=$closed_port \
TEST_RUNNER_FLEXTUNNEL_E2E_FORWARD_PORT=$forward_port \
xcodebuild test \
    -project Flextunnel.xcodeproj \
    -scheme FlextunnelApp \
    -configuration Debug \
    -destination "platform=iOS Simulator,name=$SIM_NAME" \
    -derivedDataPath "$DERIVED" \
    -resultBundlePath "$RUN/results.xcresult" \
    ARCHS=arm64 \
    "$@"
