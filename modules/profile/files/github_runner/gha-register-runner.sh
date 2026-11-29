#!/usr/bin/env bash
# Registers this instance as a GitHub Actions runner with the registration token
# that the pool's registration Lambda delivered over SSM (SEC-46, slice 3).
#
# The Lambda never sends the token in the clear. Its first SSM command mounts a
# ramfs at /run/gha-registration (root only, never swapped), makes an RSA key
# there and prints the public key with the signed instance identity document;
# its second writes the token, encrypted to that key with RSA-OAEP (SHA-256), to
# token.enc. This script decrypts it in memory, passes it to config.sh in the
# environment (ACTIONS_RUNNER_INPUT_TOKEN, which the runner reads and clears)
# rather than in argv, which every local user can read, and then deletes the key
# and the ciphertext. The plaintext token is never written to disk or printed.
#
# The marker file tells the Lambda's commands, which take the same lock, that
# registration is done: after it exists they refuse to make a key or write a
# ciphertext, so a late or repeated Lambda invocation can't leave a usable pair
# on a runner that takes jobs.
#
# Usage: gha-register-runner --runner-dir DIR --user USER --url URL --labels CSV [--wait SECONDS]

set -euo pipefail
umask 077

delivery_dir=/run/gha-registration
lock_file=/run/gha-registration.lock
key="${delivery_dir}/key.pem"
ciphertext="${delivery_dir}/token.enc"
marker="${delivery_dir}/registered"
poll_seconds=5

runner_dir=""
runner_user=""
url=""
labels=""
wait_seconds=300

usage() {
  echo "Usage: $0 --runner-dir DIR --user USER --url URL --labels CSV [--wait SECONDS]" >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --runner-dir) runner_dir="${2:-}"; shift 2 ;;
    --user) runner_user="${2:-}"; shift 2 ;;
    --url) url="${2:-}"; shift 2 ;;
    --labels) labels="${2:-}"; shift 2 ;;
    --wait) wait_seconds="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -n "$runner_dir" && -n "$runner_user" && -n "$url" ]] || usage
[[ "$wait_seconds" =~ ^[0-9]+$ ]] || usage

if [[ $EUID -ne 0 ]]; then
  echo "$0 must run as root: the delivered key and ciphertext are readable by root only." >&2
  exit 1
fi

# Wait without the lock: the Lambda's commands need it to deliver. token.enc
# appears whole, because the Lambda writes a temporary file and renames it.
deadline=$((SECONDS + wait_seconds))
until [[ -s "$ciphertext" ]]; do
  if (( SECONDS >= deadline )); then
    echo "No registration token was delivered to ${ciphertext} in ${wait_seconds} seconds." >&2
    exit 1
  fi
  sleep "$poll_seconds"
done

exec 9>"$lock_file"
flock 9

# The key must never have been on a filesystem that can be swapped out.
fs_type=$(stat -f -c %T "$delivery_dir")
if [[ "$fs_type" != "ramfs" ]]; then
  echo "${delivery_dir} is ${fs_type}, not ramfs: refusing to use the key there." >&2
  rm -f "$key" "$ciphertext"
  exit 1
fi

# Whatever happens next, the key and the ciphertext don't outlive this script.
# A failed registration fails Puppet, and the bootstrap lifecycle hook abandons
# the instance.
trap 'rm -f "$key" "$ciphertext"' EXIT

token=$(
  openssl pkeyutl -decrypt \
    -inkey "$key" \
    -in "$ciphertext" \
    -pkeyopt rsa_padding_mode:oaep \
    -pkeyopt rsa_oaep_md:sha256 \
    -pkeyopt rsa_mgf1_md:sha256
)
if [[ -z "$token" ]]; then
  echo "The delivered registration token is empty." >&2
  exit 1
fi

# config.sh writes the runner's own files: give them the modes they get when
# Puppet runs it directly, not this script's umask 077.
umask 022
cd "$runner_dir"
config_args=(--url "$url" --unattended --disableupdate)
if [[ -n "$labels" ]]; then
  config_args+=(--labels "$labels")
fi
ACTIONS_RUNNER_INPUT_TOKEN="$token" runuser -u "$runner_user" -- "${runner_dir}/config.sh" "${config_args[@]}"
unset token

touch "$marker"
echo "Registered the runner with the token delivered over SSM."
