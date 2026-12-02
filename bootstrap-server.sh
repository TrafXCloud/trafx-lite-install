#!/usr/bin/env bash
# Take a bare server to a running panel, asking for what only a person knows.
#
# This is the one script that cannot live only in the repository, because it is
# what fetches everything else. Copy it to the new server by hand - scp, or
# paste it into an editor - and run it as root. The rest is done by
# scripts/install.sh, which this only feeds and then checks.
#
# A customer server never gets the source. It pulls what CI published and takes
# the few files the stack runs from - docker-compose.yml, scripts/ and the
# FreeRADIUS configuration - out of the app image: no git, no checkout, no
# token that can read the repository. Only a development server clones.
#
# What it asks for, in order, and why each one has to be asked:
#
#   images or build     a customer server should pull what CI built; a server
#                       meant for development builds in place
#   (no registry token) the lite images on ghcr.io are public: what a server
#                       may do is decided by its hub license, not by who can
#                       pull. The images hold no full-product code.
#   the deploy key      only when building: the repository is private, so
#                       there is no anonymous clone
#   the server name     a provider's image names the host after a template or
#                       another server, and cloud-init renames it on boot
#   the panel port      80 collides with anything already serving http
#   the three limits    what this customer bought
#
# It refuses rather than guesses. An existing install is left alone, an
# unsupported distribution stops the run, and every answer is checked before it
# is used for anything.
set -euo pipefail

REPO_SSH="git@github.com:TrafXCloud/trafx-lite.git"
REPO_HTTPS="https://github.com/TrafXCloud/trafx-lite.git"
# ghcr wants the owner in lower case.
GHCR_BASE="ghcr.io/trafxcloud"
GHCR_APP="$GHCR_BASE/trafx-lite-app"
GHCR_ADMIN="$GHCR_BASE/trafx-lite-admin"
KEY_PATH="/root/.ssh/id_trafx_lite"
# Which published release to install. stable is what customers get; a
# prerelease tag (RC_TAG=2.23.0-rc.1 ./bootstrap-server.sh) is for trying a
# release on a fresh server before it moves the stable marker. .env then names
# that tag, so the nightly update stays on it until .env is changed to stable.
RC_TAG="${RC_TAG:-stable}"

say()  { printf "\n== %s\n" "$1"; }
note() { printf "   %s\n" "$1"; }
die()  { printf "\nerror: %s\n" "$1" >&2; exit 1; }

printf '%s' "$RC_TAG" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$' \
  || die "RC_TAG is not an image tag: $RC_TAG"

# ── preflight ───────────────────────────────────────────────────────────────

[ "$(id -u)" = "0" ] || die "run this as root - it installs packages and writes to /root"
[ -t 0 ] || die "this script asks questions, so it needs a terminal"

# Only apt is supported, and saying so is better than a half-installed server.
# The rest of the script would run on any distribution; it is the package names
# and the docker repository that are Debian-shaped.
command -v apt-get >/dev/null || die "this expects a Debian or Ubuntu server (no apt-get here)"

# ── questions ───────────────────────────────────────────────────────────────

# The locals here are prefixed rather than named plainly, and that is not
# decoration. printf -v writes to whatever name the caller passed, so a local
# of that same name inside this function captures the value instead: the
# caller's variable stays empty, and a validating loop around it never ends.
# ask_number below passes a variable to ask, so the two must not share a name.
ask() {
  # ask <variable> <prompt> <default>
  local __ask_var=$1 __ask_prompt=$2 __ask_default=${3:-} __ask_reply=""
  if [ -n "$__ask_default" ]; then
    read -r -p "   $__ask_prompt [$__ask_default]: " __ask_reply || true
    __ask_reply=${__ask_reply:-$__ask_default}
  else
    # A closed stdin returns empty for ever, so the read failing is the exit,
    # not the empty answer. Without this the script spins instead of stopping.
    while [ -z "$__ask_reply" ]; do
      read -r -p "   $__ask_prompt: " __ask_reply || die "no answer given (input ended)"
    done
  fi
  printf -v "$__ask_var" '%s' "$__ask_reply"
}

ask_number() {
  # ask_number <variable> <prompt> <default> - accepts 0 and positive integers
  local __num_var=$1 __num_prompt=$2 __num_default=$3 __num_reply=""
  while true; do
    ask __num_reply "$__num_prompt" "$__num_default"
    case "$__num_reply" in
      ''|*[!0-9]*) note "a whole number, please" ;;
      *) printf -v "$__num_var" '%s' "$__num_reply"; return 0 ;;
    esac
  done
}

ask_yes_no() {
  # ask_yes_no <prompt> <default y|n> - returns 0 for yes
  local __prompt=$1 __default=$2 __reply=""
  while true; do
    read -r -p "   $__prompt [$( [ "$__default" = y ] && echo "Y/n" || echo "y/N" )]: " __reply || true
    __reply=${__reply:-$__default}
    case "$__reply" in
      [yY]|[yY][eE][sS]) return 0 ;;
      [nN]|[nN][oO])     return 1 ;;
      *) note "answer y or n" ;;
    esac
  done
}

# ── 1. where it goes ────────────────────────────────────────────────────────

say "where to install"
ask TARGET "directory" "/opt/trafx-lite"

# An existing install is never overwritten. .env holds the database password and
# the JWT secret; writing over it loses the data volume and logs out every
# operator, and neither is recoverable from here.
if [ -f "$TARGET/.env" ]; then
  die "$TARGET/.env already exists - this server is already installed.
       To upgrade it instead: cd $TARGET && ./scripts/update.sh"
fi
if [ -e "$TARGET" ] && [ -n "$(ls -A "$TARGET" 2>/dev/null)" ]; then
  die "$TARGET exists and is not empty - move it aside or choose another directory"
fi

# The shell prompt is how an operator with two terminals open tells the panel
# from the access server it talks to. A provider's image often comes named
# after a template or another machine, and cloud-init puts that name back on
# every boot (one came up under another server's name after a renewal), so the
# name is asked here and pinned below.
say "server name"
while :; do
  ask HOST_NAME "host name for this server" "$(hostname -s 2>/dev/null || hostname)"
  HOST_NAME=$(printf '%s' "$HOST_NAME" | tr '[:upper:]' '[:lower:]')
  if [ "${#HOST_NAME}" -le 63 ] \
    && printf '%s' "$HOST_NAME" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'; then
    break
  fi
  note "letters, digits and dashes only, no dots, like radius-1 or panel-1"
done

# ── 2. images or build ──────────────────────────────────────────────────────

say "where the images come from"
cat <<'EOF'
   published  pull what CI built. No source code lands on this server, and the
              nightly updater keeps it current. This is what a customer wants.
   build      clone the repository and build here. Needs repository access;
              for development servers only.
EOF

USE_PUBLISHED=no
if ask_yes_no "use published images?" y; then
  USE_PUBLISHED=yes
fi

# ── 3. prerequisites ────────────────────────────────────────────────────────

say "prerequisites"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq openssl curl ca-certificates gnupg >/dev/null
note "openssl, curl: present"
if [ "$USE_PUBLISHED" = no ]; then
  apt-get install -y -qq git >/dev/null
  note "git: present"
fi

if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
  note "docker with compose v2: already present, left alone"
else
  note "installing docker from its own repository"
  install -m 0755 -d /etc/apt/keyrings
  # Overwrite rather than append: a half-written keyring from an interrupted
  # run would fail verification for every apt call afterwards.
  curl -fsSL https://download.docker.com/linux/"$(. /etc/os-release && echo "$ID")"/gpg \
    -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/$(. /etc/os-release && echo "$ID") \
$(. /etc/os-release && echo "${VERSION_CODENAME}") stable
EOF
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin >/dev/null
  systemctl enable --now docker >/dev/null 2>&1 || true
fi

docker compose version >/dev/null 2>&1 || die "docker compose v2 still is not working - fix that first"

# ── 4. how this server reaches the registry, or github ─────────────────────

if [ "$USE_PUBLISHED" = yes ]; then
  say "access to the registry"
  note "the lite images are public: no login needed"
else

say "access to the repository"
cat <<'EOF'
   token  a GitHub personal access token (classic), with the repo scope.
   key    an ssh deploy key. Generate it on this server and register the
          public half on the repository, so nothing private ever moves
          between machines.
EOF

AUTH=token
if ! ask_yes_no "use a token?" y; then
  AUTH=ssh
fi

GH_USER=""
GH_TOKEN=""
REPO_URL="$REPO_SSH"

if [ "$AUTH" = token ]; then
  ask GH_USER "github username"
  read -r -s -p "   token (not shown): " GH_TOKEN; echo
  [ -n "$GH_TOKEN" ] || die "no token given"

  REPO_URL="$REPO_HTTPS"

  # The token goes in the credential store rather than into the remote url.
  # A url like https://user:token@github.com/... is written into .git/config,
  # which is world readable by default and gets copied by anything that copies
  # the checkout. The store is one file, owned by root and readable only by
  # root, and git finds it without the url carrying the secret.
  ( umask 077; printf 'https://%s:%s@github.com\n' "$GH_USER" "$GH_TOKEN" > /root/.git-credentials )
  git config --global credential.helper store
  note "token stored in /root/.git-credentials (root only)"

  # Cheaper than a clone and it fails the same way, so a wrong token or a
  # missing scope is caught before anything is written to disk.
  if git ls-remote "$REPO_URL" >/dev/null 2>&1; then
    note "the token can read the repository"
  else
    die "github refused that token for this repository.
       A classic token needs the 'repo' scope to read a private one."
  fi
else
  if [ -f "$KEY_PATH" ]; then
    note "$KEY_PATH already exists, keeping it"
  else
    die "no key at $KEY_PATH.
       Make one and register its public half as a deploy key, then run this again:
         ssh-keygen -t ed25519 -N \"\" -f $KEY_PATH -C trafx-lite-\$(hostname)
         cat $KEY_PATH.pub"
  fi

  # IdentitiesOnly, or ssh offers every key it can find and github refuses the
  # connection after too many failures - with a message about permissions that
  # sends people looking in the wrong place.
  if ! grep -q "^Host github.com$" /root/.ssh/config 2>/dev/null; then
    cat >> /root/.ssh/config <<EOF

Host github.com
    HostName github.com
    User git
    IdentityFile $KEY_PATH
    IdentitiesOnly yes
EOF
    chmod 600 /root/.ssh/config
  fi

  install -d -m 700 /root/.ssh
  ssh-keyscan -t rsa,ed25519 github.com >> /root/.ssh/known_hosts 2>/dev/null
  sort -u -o /root/.ssh/known_hosts /root/.ssh/known_hosts

  # github answers a shell request with a refusal and exit 1 even when the key
  # is good, so the greeting is the test, not the exit status.
  if ssh -o BatchMode=yes -T git@github.com 2>&1 | grep -q "successfully authenticated"; then
    note "the key works"
  else
    die "github did not accept that key.
       Check it is a deploy key on this repository, with read access."
  fi
fi

unset GH_TOKEN
fi

# ── 5. the panel port ───────────────────────────────────────────────────────

say "panel"
cat <<'EOF'
   caddy      a trafx-lite-caddy container takes ports 80 and 443 and puts
              https in front of the panel, for every domain listed in the
              panel (settings -> domains). The bare IP keeps answering on
              plain http. This is what a new server wants.
   no caddy   the panel answers on one plain http port and nothing else.
EOF

USE_CADDY=no
PANEL_DOMAIN=
if ask_yes_no "put caddy in front of the panel?" y; then
  USE_CADDY=yes
  # Port 80 belongs to caddy, so the panel moves to a port only caddy reaches.
  PANEL_PORT=127.0.0.1:8080
  CHECK_PORTS="80 443"
  note "the panel's own port moves to $PANEL_PORT, reachable only from here"
  # Optional: an IP-only server is fine, and a domain can be added in the panel
  # at any time. The same rule as the panel's own check: a bare host name with
  # a dot, no scheme, port, path or IP.
  while :; do
    PANEL_DOMAIN=""
    read -r -p "   panel domain, empty for none (e.g. panel.example.com): " PANEL_DOMAIN || true
    PANEL_DOMAIN=$(printf '%s' "$PANEL_DOMAIN" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    PANEL_DOMAIN=${PANEL_DOMAIN%.}
    [ -z "$PANEL_DOMAIN" ] && break
    if [ "${#PANEL_DOMAIN}" -le 253 ] \
      && printf '%s' "$PANEL_DOMAIN" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' \
      && ! printf '%s' "$PANEL_DOMAIN" | grep -Eq '\.[0-9]+$'; then
      break
    fi
    note "not a domain name - just the name, like panel.example.com, without http or a path"
  done
else
  ask_number PANEL_PORT "http port for the panel" 80
  CHECK_PORTS=$PANEL_PORT
fi

# Better to find the collision now than after install.sh has built everything
# and the admin or caddy container cannot bind.
for port in $CHECK_PORTS; do
  if command -v ss >/dev/null && ss -ltn "sport = :$port" 2>/dev/null | grep -q LISTEN; then
    note "warning: something is already listening on port $port"
    ask_yes_no "carry on anyway?" n || die "stopped so you can free the port or pick another"
  fi
done

# ── 6. the limits ───────────────────────────────────────────────────────────

say "what this customer bought"
note "zero means no ceiling"
ask_number MAX_USERS  "maximum subscriber accounts" 0
ask_number MAX_ONLINE "maximum sessions online at once" 0
ask_number MAX_NAS    "maximum RADIUS access servers (NAS)" 0

# ── 7. confirm, then do it ──────────────────────────────────────────────────

say "about to install"
cat <<EOF
   directory   $TARGET
   host name   $HOST_NAME
   images      $( [ "$USE_PUBLISHED" = yes ] && echo "published ($RC_TAG)" || echo "built here" )
   panel port  $PANEL_PORT
   caddy       $( [ "$USE_CADDY" = yes ] && echo "on, ports 80 and 443" || echo "off" )
   domain      ${PANEL_DOMAIN:-none}
   limits      users $MAX_USERS, online $MAX_ONLINE, nas $MAX_NAS
EOF
ask_yes_no "go ahead?" y || die "stopped, nothing was changed"

say "server name"
if [ "$(hostname)" != "$HOST_NAME" ]; then
  hostnamectl set-hostname "$HOST_NAME" 2>/dev/null || {
    printf '%s\n' "$HOST_NAME" > /etc/hostname
    hostname "$HOST_NAME"
  }
fi
# sudo and some daemons resolve their own name; without the line every call
# waits on DNS first.
if grep -q '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
  sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $HOST_NAME/" /etc/hosts
else
  printf '127.0.1.1 %s\n' "$HOST_NAME" >> /etc/hosts
fi
# Pinned even when the name was already right: it is the next boot that renames.
if [ -d /etc/cloud/cloud.cfg.d ]; then
  printf 'preserve_hostname: true\n' > /etc/cloud/cloud.cfg.d/99-trafx-lite-hostname.cfg
  note "cloud-init told to keep it"
fi
note "$HOST_NAME - the prompt shows it from the next login"

mkdir -p "$TARGET"
if [ "$USE_PUBLISHED" = yes ]; then
  say "fetching the release"
  docker pull -q "$GHCR_APP:$RC_TAG" >/dev/null \
    || die "could not pull $GHCR_APP:$RC_TAG - check this server's route to ghcr.io (behind a proxy, docker needs it too)"
  # The image carries the files the stack runs from. Only those are copied, so
  # the source it was built from never reaches this disk.
  cid="$(docker create "$GHCR_APP:$RC_TAG")"
  mkdir -p "$TARGET/docker/freeradius"
  docker cp "$cid:/app/docker-compose.yml" "$TARGET/docker-compose.yml" >/dev/null \
    && docker cp "$cid:/app/scripts" "$TARGET/scripts" >/dev/null \
    && docker cp "$cid:/app/docker/freeradius/config" "$TARGET/docker/freeradius/config" >/dev/null \
    || { docker rm "$cid" >/dev/null; die "the image does not carry the deployment files"; }
  docker rm "$cid" >/dev/null
  rm -f "$TARGET/scripts/bootstrap-server.sh"
  # The release's own docker-compose.yml, recorded, so update.sh keeps it
  # current from here on; one it has no record of it never touches.
  mkdir -p "$TARGET/.update"
  chmod 700 "$TARGET/.update"
  sha256sum "$TARGET/docker-compose.yml" | cut -d" " -f1 > "$TARGET/.update/compose.sha"
  cd "$TARGET"
  note "from $GHCR_APP:$RC_TAG"
else
  say "cloning"
  git clone --quiet "$REPO_URL" "$TARGET"
  cd "$TARGET"
  note "at $(git log --oneline -1)"
fi

# install.sh generates .env when it is absent, and keeps it when it is not. So
# the values that must differ from its defaults are written first, and it fills
# in the secrets around them.
say "settings install.sh will pick up"
# install.sh adds whatever is missing from .env and keeps what is there, so the
# answers go in first and it fills the secrets in around them.
#
# umask before the redirect, not chmod after: the mode is decided when the file
# is created, and this file is about to hold the database password.
( umask 077
  {
    echo "# Written by bootstrap-server.sh, completed by install.sh"
    echo "PANEL_PORT=$PANEL_PORT"
    # docker compose reads this from .env on every call, so install.sh,
    # update.sh and the nightly updater all bring caddy up without knowing.
    if [ "$USE_CADDY" = yes ]; then echo "COMPOSE_PROFILES=caddy"; fi
    if [ "$USE_PUBLISHED" = yes ]; then
      if [ "$USE_CADDY" = yes ]; then echo "RC_CADDY_IMAGE=$GHCR_BASE/trafx-lite-caddy:$RC_TAG"; fi
      echo "RC_APP_IMAGE=$GHCR_APP:$RC_TAG"
      echo "RC_ADMIN_IMAGE=$GHCR_ADMIN:$RC_TAG"
      echo "RC_POSTGRES_IMAGE=$GHCR_BASE/trafx-lite-postgres:$RC_TAG"
      echo "RC_REDIS_IMAGE=$GHCR_BASE/trafx-lite-redis:$RC_TAG"
      echo "RC_FREERADIUS_IMAGE=$GHCR_BASE/trafx-lite-freeradius:$RC_TAG"
    fi
  } > .env )
note "wrote .env with the answers above"

say "running the installer"
bash scripts/install.sh

# ── 8. the limits, after the database exists ────────────────────────────────

say "limits"
if [ "$MAX_USERS" = 0 ] && [ "$MAX_ONLINE" = 0 ] && [ "$MAX_NAS" = 0 ]; then
  note "all three are zero, so nothing is capped - skipping"
else
  ./scripts/set-limits.sh --users "$MAX_USERS" --online "$MAX_ONLINE" --nas "$MAX_NAS"
fi

# ── 9. the panel domain ─────────────────────────────────────────────────────

# The same row the Domains tab in the panel writes, so caddy's ask is answered
# for it and the panel shows it there. Appended only if not already listed.
if [ -n "$PANEL_DOMAIN" ]; then
  say "panel domain"
  DB_PASSWORD=$(grep '^DB_PASSWORD=' .env | cut -d= -f2-)
  # From stdin, because psql expands :variables from stdin or a file, never -c.
  if printf '%s' "INSERT INTO settings (key, value, category, description)
      VALUES ('panel.domains', jsonb_build_array(jsonb_build_object('domain', :'d'::text, 'target', 'admin', 'addedAt', to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"'))), 'infrastructure', 'دامنه‌های این سرور و صفحهٔ اول هر کدام')
      ON CONFLICT (key) DO UPDATE SET value = settings.value || EXCLUDED.value
      WHERE NOT settings.value @> jsonb_build_array(jsonb_build_object('domain', :'d'::text))" \
    | docker compose exec -T -e PGPASSWORD="$DB_PASSWORD" postgres psql -qtAX -U trafx_lite -d trafx_lite -v ON_ERROR_STOP=1 -v d="$PANEL_DOMAIN" -f - >/dev/null; then
    note "$PANEL_DOMAIN listed for the admin panel"
  else
    note "could not write $PANEL_DOMAIN - add it in the panel under settings -> domains"
  fi
  unset DB_PASSWORD
fi

# ── 10. what is left for a person ───────────────────────────────────────────

say "done"
ip=$(hostname -I 2>/dev/null | awk '{print $1}')
if [ "$USE_CADDY" = yes ]; then
  panel_url="http://${ip:-this-server}"
  if [ -n "$PANEL_DOMAIN" ]; then panel_url="https://$PANEL_DOMAIN  (and $panel_url)"; fi
else
  panel_url="http://${ip:-this-server}:$PANEL_PORT"
fi
cat <<EOF
   panel        $panel_url
   password     $TARGET/.superadmin-password  (first login only)
   secrets      $TARGET/.env  - keep it; losing it loses the database volume

   Still to do, by hand:

   1. Register the access servers in the panel. Nothing authenticates until
      the nas table has them.

   2. The RADIUS port firewall is installed but switched off. Turn it on in
      Settings under RADIUS only after the access servers are registered -
      it allows what the nas table holds and drops the rest, so enabling it
      on an empty table would refuse every router. Check the list first:
          ./scripts/radius-firewall.sh preview

   3. Requiring Message-Authenticator from access servers is already in the
      configuration this release ships. Every device must send one or it
      stops working, so confirm before relying on it:
          docker logs trafx-lite-freeradius 2>&1 \\
            | grep 'require_message_authenticator' \\
            | sed -n 's/.*for client //p' | sort -u
EOF
if [ -n "$PANEL_DOMAIN" ]; then
  cat <<EOF

   4. Point $PANEL_DOMAIN at ${ip:-this server} (an A record; behind
      Cloudflare, grey cloud until the certificate is issued). Caddy gets the
      certificate on the first https visit. If the certificate authority is
      blocked from this network, plain http keeps working; check with:
          docker logs trafx-lite-caddy 2>&1 | grep -i error | tail
EOF
fi
