# Sourced by build-app.sh; no build, install or user-path side effects on its own.
rename_exact() { "$rename_helper" "$1" "$2"; }

publish_built_app() {
    if test -e "$output" || test -L "$output"; then
        owned_app "$output"
        previous="$stage/previous.app"
        rename_exact "$output" "$previous" || fail 'to retain the previous app'
    fi
    rename_exact "$app" "$output" || fail 'to publish the completed app'
    published=true
}

cleanup() {
    local result=$? keep_stage=false
    if ! "$published" && test -n "$previous" && { test -e "$previous" || test -L "$previous"; }; then
        if rename_exact "$previous" "$output"; then
            previous=
        else
            keep_stage=true
            printf 'Recovery required: previous app retained at %s; destination %s was not replaced\n' "$previous" "$output" >&2
        fi
    fi
    if test -n "$stage" && ! "$keep_stage"; then rm -rf "$stage"; fi
    if test -n "$install_stage"; then rm -rf "$install_stage"; fi
    rmdir "$lock" || true
    return "$result"
}
