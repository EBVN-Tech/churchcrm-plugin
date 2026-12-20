#!/usr/bin/env bash
# Server side of the automatic deployment of a plugin (GitHub Actions, workflow "deploy").
#
# Not run from a clone: copy it by hand to the server (it is the trust anchor, a change
# to it is a deliberate act) and bind the deployment SSH key to it in ~/.ssh/authorized_keys:
#
#   command="~/bin/deploy-plugin.sh",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ssh-ed25519 AAAA… github-deploy-plugins
#
# The only command accepted is "<id>-vX.Y.Z <sha256 of the zip>", with the plugin's release
# zip on standard input: the key gives no shell and no other command. The zip is checked
# against the SHA-256, the manifest against the tag, every PHP file is linted, the current
# plugin folder is saved, then replaced. Plugin settings live in ChurchCRM's database, not
# in the folder: they are untouched.
#
# Environment (defaults suit the Ex2 server): CRM_DIR, BACKUP_DIR, PHP_BIN, KEEP.
set -euo pipefail

CRM_DIR="${CRM_DIR:-$HOME/crm.ebvn.fr}"
PLUGINS_DIR="$CRM_DIR/plugins/community"
BACKUP_DIR="${BACKUP_DIR:-$HOME/sauvegardes/plugins}"
PHP_BIN="${PHP_BIN:-php}"
KEEP="${KEEP:-10}"
MAX_ZIP_BYTES=5000000
# Plugins this key may deploy.
ALLOWED_IDS=(custom-routes)

fail() {
    echo "Refus : $*" >&2
    exit 1
}

sha256_of() {
    if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d ' ' -f 1; else shasum -a 256 "$1" | cut -d ' ' -f 1; fi
}

unzip_to() {
    if command -v unzip >/dev/null; then
        unzip -q "$1" -d "$2"
    else
        "$PHP_BIN" -r '$z = new ZipArchive; if ($z->open($argv[1]) !== true || !$z->extractTo($argv[2])) { exit(1); }' "$1" "$2"
    fi
}

json_version() {
    sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$1" | head -n 1
}

main() {
    local command="${SSH_ORIGINAL_COMMAND:-}"
    [[ "$command" =~ ^([a-z0-9-]+)-v([0-9]+\.[0-9]+\.[0-9]+)\ ([0-9a-f]{64})$ ]] \
        || fail "commande attendue : « <id>-vX.Y.Z <sha256> », le zip sur l'entrée standard."
    local id="${BASH_REMATCH[1]}" version="${BASH_REMATCH[2]}" sum="${BASH_REMATCH[3]}"
    local allowed=0 candidate
    for candidate in "${ALLOWED_IDS[@]}"; do [ "$candidate" = "$id" ] && allowed=1; done
    [ "$allowed" = 1 ] || fail "plugin « $id » non autorisé."
    [ -d "$PLUGINS_DIR" ] || fail "$PLUGINS_DIR introuvable."

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    # One deployment at a time: the second one is refused, it does not wait.
    exec 9>"$BACKUP_DIR/.deploy.lock"
    flock -n 9 || fail "un autre déploiement est en cours."

    # Next to the backups, so that the final rename stays on one file system. Global, not
    # local: the EXIT trap runs after main() has returned.
    work="$(mktemp -d "$BACKUP_DIR/work.XXXXXX")"
    trap 'rm -rf "$work"' EXIT

    # Standard input is capped: a key that leaks cannot fill the disk.
    head -c "$((MAX_ZIP_BYTES + 1))" > "$work/plugin.zip"
    [ "$(wc -c < "$work/plugin.zip")" -le "$MAX_ZIP_BYTES" ] || fail "zip trop gros (plus de $MAX_ZIP_BYTES octets)."
    [ "$(sha256_of "$work/plugin.zip")" = "$sum" ] || fail "SHA-256 du zip différent de celui annoncé."

    mkdir "$work/new"
    unzip_to "$work/plugin.zip" "$work/new"
    local manifest="$work/new/$id/plugin.json"
    [ -f "$manifest" ] || fail "le zip ne contient pas $id/plugin.json."
    [ "$(json_version "$manifest")" = "$version" ] || fail "la version du zip n'est pas $version."
    [ "$(sed -n 's/^ *"id": *"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)" = "$id" ] || fail "l'id du zip n'est pas $id."

    # A syntax error would take ChurchCRM's routes down: lint before touching anything.
    local file
    while IFS= read -r -d '' file; do
        "$PHP_BIN" -l "$file" >/dev/null || fail "erreur de syntaxe PHP dans ${file#"$work/new/"}."
    done < <(find "$work/new/$id" -name '*.php' -print0)

    local current="$PLUGINS_DIR/$id" before="aucune"
    if [ -d "$current" ]; then
        before="$(json_version "$current/plugin.json" 2>/dev/null || true)"
        before="${before:-inconnue}"
        local archive="$BACKUP_DIR/$id-$before-avant-$version-$(date +%Y%m%d-%H%M%S).tar.gz"
        tar -czf "$archive" -C "$PLUGINS_DIR" "$id"
        echo "Sauvegarde : $archive"
    fi
    echo "Déploiement de $id $version (en place : $before)."

    # Two renames in a row: the window where the folder is missing is a few milliseconds.
    if [ -d "$current" ]; then mv "$current" "$PLUGINS_DIR/.$id.old"; fi
    if ! mv "$work/new/$id" "$current"; then
        [ -d "$PLUGINS_DIR/.$id.old" ] && mv "$PLUGINS_DIR/.$id.old" "$current"
        fail "remplacement impossible, ancienne version remise."
    fi
    rm -rf "${PLUGINS_DIR:?}/.$id.old"

    # Keep the last $KEEP backups of this plugin.
    # shellcheck disable=SC2012
    ls -1t "$BACKUP_DIR/$id"-*.tar.gz 2>/dev/null | tail -n "+$((KEEP + 1))" | while IFS= read -r old; do rm -f "$old"; done
    echo "Déployé : $id $version."
}

main
