#!/bin/bash
# Portable stand-ins. Do not invoke Launch Services or open an actual app.
set -euo pipefail
lab=$(mktemp -d "${TMPDIR:-/tmp}/multplx-discovery.XXXXXXXX")
trap 'rm -rf "$lab"' EXIT
lab=$(cd "$lab" && pwd -P)
export HOME="$lab/Test User" XDG_DATA_HOME="$lab/data" XDG_CONFIG_HOME="$lab/config"
bin="$XDG_DATA_HOME/multplx/brew-bin"
prefix="$lab/Test Prefix"
mkdir -p "$bin" "$XDG_CONFIG_HOME/multplx" "$prefix/opt" "$prefix/bin" "$HOME/Applications/Multplx.app"
echo retained > "$HOME/Applications/Multplx.app/mine"
touch "$bin/.multplx-config" "$XDG_CONFIG_HOME/multplx/package-SHA256SUMS"
for tool in mx multplx; do
  printf '#!/bin/bash\necho "${0##*/} $*"\n' > "$bin/$tool"
  chmod +x "$bin/$tool"
  ln -s "$prefix/opt/multplx/libexec/Multplx.app/Contents/Resources/$tool" "$prefix/bin/$tool"
done
export trace="$lab/trace"
for version in 1 2; do
  keg="$prefix/Cellar/multplx/$version"
  app="$keg/libexec/Multplx.app"
  resources="$app/Contents/Resources"
  mkdir -p "$resources"
  if [[ $version == 2 ]]; then unlink "$prefix/opt/multplx"; fi
  ln -s "$keg" "$prefix/opt/multplx"
  touch "$resources/SHA256SUMS"
  # Fail loudly in the stub to exercise quiet, headless fallback.
  cat > "$keg/libexec/multplx-register" <<'REGISTER'
#!/bin/bash
echo "register $1" >> "$trace"
echo noisy
echo warning >&2
exit 1
REGISTER
  chmod +x "$keg/libexec/multplx-register"
  sed 's|exec /usr/bin/open "$app"|echo "open $app" >> "$trace"; exit 0|' macos/Homebrew.sh > "$resources/multplx"
  grep -F 'echo "open $app"' "$resources/multplx" >/dev/null
  cp "$resources/multplx" "$resources/mx"
  chmod +x "$resources/"{mx,multplx}
  : > "$trace"
  [[ $("$prefix/bin/mx" spawn --help 2>&1) == 'mx spawn --help' && ! -s "$trace" ]]
  [[ $("$prefix/bin/multplx" paths 2>&1) == 'multplx paths' ]]
  [[ $("$prefix/bin/multplx" --app 2>&1) == '' ]]
  printf 'register %s\nregister %s\nopen %s\n' "$app" "$app" "$app" | cmp - "$trace"
  grep -Fx retained "$HOME/Applications/Multplx.app/mine"
done
