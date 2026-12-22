#!/bin/bash
# Sets up a sandbox for a drive kept in OSS with no control plane, then starts its agent. A device
# runs this through the sandbox's own API, right after creating it, from the relay core it unpacked
# into /tmp/relay-core. Everything comes in the environment:
#
#   RELAY_RUNTIME_URL RELAY_DEBS_URL RELAY_PYLIBS_URL   signed GETs: Node+dsh, sshd+bubblewrap, Office libraries
#   RELAY_FAILED_URL                                     signed PUT for <gen>/failed.json, sent if this fails
#   RELAY_SOLO_CONFIG                                    the SoloControl config, without credentials
#   RELAY_OSS_CREDENTIALS                                { accessKeyId, accessKeySecret, securityToken? }
#   RELAY_AUTHORIZED_KEYS                                the devices' SSH keys, one per line
#   RELAY_DRIVE_PATH                                     where the drive is checked out
#   RELAY_MODEL_ID RELAY_MODEL_BASE_URL DEEPSEEK_API_KEY  the model; a base URL "mock:" runs the fake one
set -euo pipefail

RELAY=/home/user/.relay
SSH_PORT=2222
WEB_PORT=28801
BRIDGE_PORT=8080
MOCK_PORT=18081
T0=$(date +%s%N)
t() { echo "@$1 $(( ($(date +%s%N) - T0) / 1000000 ))ms"; }

# Whatever stops this, the device hears why instead of waiting for a sandbox that never comes.
fail() {
  local message
  message=$(tail -c 600 "$RELAY/boot.err" 2>/dev/null | tr -d '\000' | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n' ' ')
  curl -fsS -X PUT -H 'Content-Type:' --data-binary "{\"message\":\"sandbox setup failed at line $1: ${message}\",\"at\":$(date +%s)000}" "$RELAY_FAILED_URL" >/dev/null || true
}
mkdir -p "$RELAY"
exec 2> >(tee -a "$RELAY/boot.err" >&2)
trap 'fail $LINENO' ERR

umask 077
printf '%s\n' "$RELAY_AUTHORIZED_KEYS" > "$RELAY/authorized_keys"
printf '%s' "$RELAY_OSS_CREDENTIALS" > "$RELAY/oss.json"
printf '%s' "$DEEPSEEK_API_KEY" > "$RELAY/model.key"
umask 022
cat > "$RELAY/sshd_config" <<EOF
ListenAddress 127.0.0.1
Port $SSH_PORT
HostKey $RELAY/host_key
AuthorizedKeysFile $RELAY/authorized_keys
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PidFile $RELAY/sshd.pid
PermitOpen 127.0.0.1:$WEB_PORT
GatewayPorts no
X11Forwarding no
PermitTunnel no
Subsystem sftp internal-sftp
EOF

BASE_URL="$RELAY_MODEL_BASE_URL"
case "$BASE_URL" in mock:*) BASE_URL="http://127.0.0.1:$MOCK_PORT" ;; esac
cat > "$RELAY/model.patch.yml" <<EOF
- insert:
    - id: relay-plugin
      name: /opt/relay/relay-core/plugin/index.mjs
- id: agent-default-model
  config:
    provider: deepseek-official
    model: $RELAY_MODEL_ID
    reasoningEffort: low
- id: llm-deepseek
  config:
    apiKeyEnv: DEEPSEEK_API_KEY
    baseURL: $BASE_URL
    maxTokens: 8000
    models:
      - id: $RELAY_MODEL_ID
- id: sandbox
  config:
    runnerCommand: ['$RELAY/bwrap-fc']
    runnerFailureSignatures: ['bwrap: ']
# The App sets a preset before every turn, as it does on a host; "locked" reads and refuses the rest
# without asking. The default stays dsh's own, for Apps that set none.
- id: permission
  config:
    presets:
      locked:
        sandbox: read-only
        approval: never
      read-only:
        sandbox: read-only
        approval: ask
      workspace-write:
        sandbox: workspace-write
        approval: ask
      danger-full-access:
        sandbox: danger-full-access
        approval: never
EOF

# dsh's bubblewrap profile mounts a fresh /proc, which an FC sandbox doesn't permit; the same
# profile with /proc bound read-only runs. Writes stay limited to the workspace and a private /tmp.
cat > "$RELAY/bwrap-fc" <<'EOF'
#!/bin/bash
args=()
while [ $# -gt 0 ]; do
  if [ "$1" = "--" ]; then args+=("$@"); break; fi
  if [ "$1" = "--proc" ]; then args+=(--ro-bind /proc "$2"); shift 2; continue; fi
  args+=("$1"); shift
done
exec bwrap "${args[@]}"
EOF
chmod 755 "$RELAY/bwrap-fc"

# The runtime streams straight into place while the packages install: neither waits on the other.
( sudo mkdir -p /opt/relay && curl -fsS "$RELAY_RUNTIME_URL" | sudo tar -xzf - -C /opt/relay && t runtime ) & RUNTIME=$!
( ( mkdir -p /tmp/relay-debs && curl -fsS "$RELAY_DEBS_URL" | tar -xzf - -C /tmp/relay-debs \
    && sudo env PATH=/usr/local/sbin:/usr/sbin:/sbin:/usr/local/bin:/usr/bin:/bin DEBIAN_FRONTEND=noninteractive dpkg -i /tmp/relay-debs/*.deb >/dev/null 2>&1 && t debs ) \
  || ( sudo apt-get update -qq >/dev/null 2>&1 && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends openssh-server bubblewrap >/dev/null 2>&1 && t apt ) ) & PACKAGES=$!
( sudo mkdir -p /opt/relay/pylibs && curl -fsS "$RELAY_PYLIBS_URL" | sudo tar -xzf - -C /opt/relay/pylibs && t pylibs || true ) & PYLIBS=$!
wait $RUNTIME
wait $PACKAGES
wait $PYLIBS

# This relay core, not the runtime's older one.
sudo rm -rf /opt/relay/relay-core
sudo cp -a /tmp/relay-core /opt/relay/relay-core
sudo chown -R user:user /opt/relay
t core

printf '%s' "$RELAY_SOLO_CONFIG" | /opt/relay/node/bin/node -e '
  const config = JSON.parse(require("fs").readFileSync(0, "utf8"))
  config.credentialsFile = process.argv[1]
  config.authorizedKeysFile = process.argv[2]
  config.internal = true
  require("fs").writeFileSync(process.argv[3], JSON.stringify(config))
' "$RELAY/oss.json" "$RELAY/authorized_keys" "$RELAY/solo.json"

# Without PAM, sshd turns away an account whose password field is locked.
sudo sed -i -E "s/^user:[^:]*:/user:*:/" /etc/shadow
TOP="/$(echo "$RELAY_DRIVE_PATH" | cut -d/ -f2)"
sudo mkdir -p "$RELAY_DRIVE_PATH"
sudo chown -R user:user "$TOP"
ssh-keygen -q -t ed25519 -N "" -f "$RELAY/host_key"
sudo mkdir -p /run/sshd
sudo /usr/sbin/sshd -f "$RELAY/sshd_config"
nohup python3 /opt/relay/bridge.py "$BRIDGE_PORT" "$SSH_PORT" > "$RELAY/bridge.log" 2>&1 &
case "$RELAY_MODEL_BASE_URL" in
  mock:*) nohup /opt/relay/node/bin/node /opt/relay/mock-llm.mjs "$MOCK_PORT" "$RELAY/mock.jsonl" CLOUD > /dev/null 2>&1 & ;;
esac
t sshd

cd "$RELAY_DRIVE_PATH"
unset RELAY_OSS_CREDENTIALS RELAY_SOLO_CONFIG RELAY_RUNTIME_URL RELAY_DEBS_URL RELAY_PYLIBS_URL
# The Agent's own pip installs: from the mirror, into scratch space rather than a read-only home.
DEEPSEEK_API_KEY="$(cat "$RELAY/model.key")" \
PYTHONPATH=/opt/relay/pylibs PIP_INDEX_URL=https://mirrors.aliyun.com/pypi/simple/ PIP_TRUSTED_HOST=mirrors.aliyun.com PIP_BREAK_SYSTEM_PACKAGES=1 \
PYTHONUSERBASE=/tmp/relay-python PIP_CACHE_DIR=/tmp/relay-pip-cache PATH=/opt/relay/node/bin:$PATH \
  nohup node /opt/relay/relay-core/bin/agent.mjs --side cloud --solo "$RELAY/solo.json" --path "$RELAY_DRIVE_PATH" \
    --dsh-home "$RELAY/dsh-home" --dsh-bin /opt/relay/app/node_modules/.bin/dsh --patch "$RELAY/model.patch.yml" \
    --web-port "$WEB_PORT" --ssh-port "$SSH_PORT" --host-key-file "$RELAY/host_key.pub" > "$RELAY/agent.log" 2>&1 &
t agent
