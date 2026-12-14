#!/usr/bin/env bash
# RF-9 vhost-user-blk wiring verification test: launches a firecracker_microvm
# configured with `vhost_user_socket = "$FC_DRIVE_SOCK_fault0"` against a local
# Unix-domain socket listener and verifies that Firecracker v1.17.0 connects
# and transmits the vhost-user handshake (VHOST_USER_SET_OWNER + GET_FEATURES).
set -uo pipefail

skip() {
  if [[ "${FC_NO_SKIP:-}" == 1 ]]; then echo "vhost-user-test: $* — FAIL (FC_NO_SKIP=1)" >&2; exit 1; fi
  echo "vhost-user-test: $* — SKIP" >&2; exit 0
}

if [[ -z "${RUNFILES_DIR:-}" ]]; then
  if [[ -d "${BASH_SOURCE[0]}.runfiles" ]]; then RUNFILES_DIR="${BASH_SOURCE[0]}.runfiles"; fi
fi
if [[ -z "${RUNFILES_DIR:-}" && -n "${TEST_SRCDIR:-}" ]]; then RUNFILES_DIR="$TEST_SRCDIR"; fi
export RUNFILES_DIR
# shellcheck disable=SC1091
source "$RUNFILES_DIR/bazel_tools/tools/bash/runfiles/runfiles.bash" \
  || { echo "vhost-user-test: cannot source runfiles.bash" >&2; exit 1; }

if [[ ! -w /dev/kvm ]]; then skip "/dev/kvm absent or not writable"; fi

RUNNER="$(rlocation _main/tests/drives/vhost_probe_vm)"
[[ -x "$RUNNER" ]] || { echo "vhost-user-test: runner not found" >&2; exit 1; }

python3 - "$RUNNER" <<'PY'
import os, socket, struct, subprocess, sys, tempfile, threading

runner = sys.argv[1]
with tempfile.TemporaryDirectory(prefix="fc-vu-") as d:
    sock_path = os.path.join(d, "fault0.sock")
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    srv.listen(1)
    srv.settimeout(10)

    received = bytearray()
    err_box = []
    def listen():
        try:
            conn, _ = srv.accept()
            conn.settimeout(3)
            # Firecracker sends VHOST_USER_SET_OWNER (req=3) and
            # VHOST_USER_GET_FEATURES (req=1), each 12-byte header.
            while len(received) < 24:
                chunk = conn.recv(64)
                if not chunk:
                    break
                received.extend(chunk)
            conn.close()
        except Exception as e:
            err_box.append(str(e))
        finally:
            srv.close()

    t = threading.Thread(target=listen)
    t.start()

    env = dict(os.environ)
    env["FC_DRIVE_SOCK_fault0"] = sock_path
    env["FC_TIMEOUT"] = "10"
    p = subprocess.run([runner], env=env, capture_output=True, text=True, timeout=15)
    t.join()

    if err_box:
        sys.stderr.write(f"vhost-user listener error: {err_box[0]}\nstderr: {p.stderr}\n")
        sys.exit(1)
    if len(received) < 24:
        sys.stderr.write(f"expected >=24 bytes of vhost-user handshake, got {len(received)}: {received.hex()}\nstderr: {p.stderr}\n")
        sys.exit(1)

    req1, flags1, size1 = struct.unpack_from("<III", received, 0)
    req2, flags2, size2 = struct.unpack_from("<III", received, 12)
    print(f"VHOST_USER_HANDSHAKE_OK msg1=(req={req1},flags={flags1},size={size1}) msg2=(req={req2},flags={flags2},size={size2})")
    assert req1 == 3 and flags1 == 1 and size1 == 0, f"unexpected msg1: {(req1, flags1, size1)}"
    assert req2 == 1 and flags2 == 1 and size2 == 0, f"unexpected msg2: {(req2, flags2, size2)}"
PY
