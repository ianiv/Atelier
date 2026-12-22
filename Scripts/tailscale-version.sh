# Sourced by build-tailscale.sh, set-version.sh and release.sh from the project root, so a release
# never goes out with an old Tailscale library. The version is the REVISION in build-tailscale.sh;
# "latest" is the head of libtailscale's main branch, which is where TailscaleKit is developed.
# ALLOW_OLD_TAILSCALE=1 in the environment turns every error here into a warning.

LIBTAILSCALE_URL=https://github.com/tailscale/libtailscale
TAILSCALE_URL=https://github.com/tailscale/tailscale
TAILSCALE_BUILD=build/Tailscale
# The revision TailscaleKit.xcframework was built from, written by build-tailscale.sh.
TAILSCALE_RECORD="$TAILSCALE_BUILD/revision"

# git for the public repositories, without your git settings: no credentials are sent, and none are
# asked for if a repository goes away.
tailscale_git() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
    git -c http.lowSpeedLimit=100 -c http.lowSpeedTime=20 "$@"
}

tailscale_pin() {
  sed -n 's/^REVISION=//p' Scripts/build-tailscale.sh
}

# The head of libtailscale's main; fails when it can't be read.
libtailscale_head() {
  local head
  head="$(tailscale_git ls-remote "$LIBTAILSCALE_URL" refs/heads/main | cut -f1)" || return 1
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
  echo "$head"
}

# The tailscale.com version in go.mod at revision $2 of the clone in $1, e.g. v1.106.3.
tailscale_version_at() {
  tailscale_git -C "$1" show "$2:go.mod" 2>/dev/null | sed -n 's/^[[:space:]]*tailscale\.com \(v[^ ]*\).*/\1/p' | head -1
}

# Prints an error and exits, or a warning when ALLOW_OLD_TAILSCALE=1.
tailscale_problem() {
  if [ "${ALLOW_OLD_TAILSCALE:-}" = 1 ]; then
    echo "warning: $1" >&2
    echo "warning: going on anyway because ALLOW_OLD_TAILSCALE=1 is set" >&2
    return 0
  fi
  echo "error: $1" >&2
  echo "To go on anyway, set ALLOW_OLD_TAILSCALE=1." >&2
  exit 1
}

# Warns when the tailscale.com inside the pinned libtailscale (the clone in $1, revision $2) is older
# than the newest stable release. Only libtailscale can move to a newer one, so it's never an error,
# and says nothing when it can't find out.
warn_old_tailscale_module() {
  local pinned newest
  pinned="$(tailscale_version_at "$1" "$2")" || return 0
  # GitHub redirects this to the newest stable release's page, …/releases/tag/v1.106.7.
  newest="$(curl -q -fsS --max-time 15 -o /dev/null -w '%{redirect_url}' "$TAILSCALE_URL/releases/latest" 2>/dev/null)" || return 0
  newest="${newest##*/}"
  [[ "$pinned" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ && "$newest" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  if [ "${pinned%%-*}" != "$newest" ] &&
    [ "$(printf '%s\n' "${pinned%%-*}" "$newest" | sort -V | tail -1)" = "$newest" ]; then
    echo "warning: libtailscale uses tailscale.com $pinned; the newest stable release is $newest (https://tailscale.com/changelog). It moves when libtailscale does." >&2
  fi
}

# Stops unless REVISION is the head of libtailscale's main. A subshell, so its trap is its own.
check_tailscale_is_latest() (
  pin="$(tailscale_pin)"
  if ! head="$(libtailscale_head)"; then
    tailscale_problem "couldn't check for a newer Tailscale library: no answer from $LIBTAILSCALE_URL. This doesn't mean the pinned one is old; try again when you're online."
    exit 0
  fi
  clone="$(mktemp -d)"
  trap 'rm -rf "$clone"' EXIT
  fetched=true
  tailscale_git clone --quiet --bare --filter=blob:none --single-branch --branch main "$LIBTAILSCALE_URL" "$clone" 2>/dev/null || fetched=false

  if [ "$pin" = "$head" ]; then
    echo "The Tailscale library is the latest ($(echo "$pin" | cut -c1-12))."
  elif ! $fetched; then
    tailscale_problem "the pinned Tailscale library ($pin) isn't the head of libtailscale's main ($head), and the commits between them couldn't be read. Update it with: Scripts/build-tailscale.sh --update --with-test-control"
  elif ! tailscale_git -C "$clone" merge-base --is-ancestor "$pin" "$head" 2>/dev/null; then
    tailscale_problem "the pinned Tailscale library ($pin) isn't on libtailscale's main, now at $head: the REVISION in Scripts/build-tailscale.sh is wrong, or upstream rewrote its history. Move to main with: Scripts/build-tailscale.sh --update --with-test-control"
  else
    echo "New in libtailscale since the pinned revision:"
    tailscale_git -C "$clone" log --format='  %h %cs %s' "$pin..$head"
    tailscale_problem "the pinned Tailscale library is $(tailscale_git -C "$clone" rev-list --count "$pin..$head") commit(s) behind. Update it with: Scripts/build-tailscale.sh --update --with-test-control"
  fi
  if $fetched; then warn_old_tailscale_module "$clone" "$pin"; fi
)

# Stops unless build/Tailscale holds a TailscaleKit built from REVISION.
check_tailscale_is_built() {
  local pin built
  pin="$(tailscale_pin)"
  if [ ! -d "$TAILSCALE_BUILD/TailscaleKit.xcframework" ] || [ ! -f "$TAILSCALE_BUILD/Tailscale.xcconfig" ]; then
    tailscale_problem "there's no TailscaleKit in $TAILSCALE_BUILD, so this release couldn't join a tailnet by itself. Build it with: Scripts/build-tailscale.sh"
  elif [ ! -f "$TAILSCALE_RECORD" ]; then
    tailscale_problem "$TAILSCALE_BUILD doesn't say which revision its TailscaleKit was built from. Build it again with: Scripts/build-tailscale.sh"
  else
    built="$(cat "$TAILSCALE_RECORD")"
    [ "$built" = "$pin" ] ||
      tailscale_problem "the TailscaleKit in $TAILSCALE_BUILD was built from $built, not the pinned $pin. Build it again with: Scripts/build-tailscale.sh"
  fi
}
