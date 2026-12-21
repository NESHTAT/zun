# Sourced by the Studio build and offline checks from the workspace root.
# Keep a completed object if a later link or packaging step is interrupted.
studio_key() {
    "$bin/swift-frontend" -version || return 1
    xcrun --sdk macosx --show-sdk-build-version || return 1
    printf '%s\n' "$bin" "$sdk" "$target" "$module" "${MACOSX_DEPLOYMENT_TARGET:-}"
    /usr/bin/shasum -a 256 scripts/studio-object.sh "$recipe" "$@"
}

# Compile a single primary file while making the rest of the module visible.
# Keep the original argument order, including for files with spaces in the path.
studio_primary() {
    primary=$1
    shift
    for source do
        shift
        if [ "$source" = "$primary" ]; then
            set -- "$@" -primary-file "$source"
        else
            set -- "$@" "$source"
        fi
    done
    build "$bin/swift-frontend" -frontend -c "$@" -parse-as-library \
        -module-name "$module" -target "$target" -sdk "$sdk" -enable-objc-interop \
        -Onone -o "$part"
}

studio_parts() {
    mkdir "$stage/objects"
    dir="target/.studio-$module-parts"
    [ ! -L "$dir" ] || return 1
    mkdir -p "$dir"
    index=0
    for input do
        index=$((index + 1))
        part="$stage/objects/$index.o"
        entry="$dir/$index"
        # All files in the module participate in the key: a declaration
        # changed elsewhere can invalidate an otherwise unchanged primary.
        if [ -f "$entry.o" ] && [ ! -L "$entry.o" ] &&
           [ -f "$entry.stamp" ] && [ ! -L "$entry.stamp" ]; then
            cp "$entry.o" "$part"
            cp "$stage/key" "$stage/check-key"
            printf '%s\n' "$input" >> "$stage/check-key"
            /usr/bin/shasum -a 256 < "$part" >> "$stage/check-key"
            if cmp -s "$stage/check-key" "$entry.stamp"; then
                echo "Reusing $module: ${input##*/}"
                continue
            fi
            rm "$part"
        fi
        studio_primary "$input" "$@"
        studio_key "$@" > "$stage/after"
        cmp -s "$stage/key" "$stage/after" || return 1
        printf '%s\n' "$input" >> "$stage/after"
        /usr/bin/shasum -a 256 < "$part" >> "$stage/after"
        cp "$part" "$stage/cache.o"
        mv -f "$stage/cache.o" "$entry.o"
        mv -f "$stage/after" "$entry.stamp"
        echo "Compiled $module $index/$#: ${input##*/}"
    done
    studio_key "$@" > "$stage/after"
    cmp -s "$stage/key" "$stage/after"
}

studio_object() {
    module=$1
    shift
    case "$module" in
        ZunStudio) recipe=apps/zun-mac/build.sh ;;
        CheckStudio) recipe=scripts/check-studio.sh ;;
        *) return 1 ;;
    esac
    cache="target/.studio-$module"
    studio_key "$@" > "$stage/key"
    if [ "${ZUN_SWIFT_PARTS:-0}" = 1 ]; then
        studio_parts "$@"
        return
    fi
    mkdir "$stage/objects"
    object="$stage/objects/$module.o"
    if [ -f "$cache.o" ] && [ ! -L "$cache.o" ] &&
       [ -f "$cache.stamp" ] && [ ! -L "$cache.stamp" ]; then
        cp "$cache.o" "$object"
        cp "$stage/key" "$stage/check-key"
        /usr/bin/shasum -a 256 < "$object" >> "$stage/check-key"
        if cmp -s "$stage/check-key" "$cache.stamp"; then
            echo "Reusing verified $module object"
            return
        fi
        rm "$object"
    fi
    build "$bin/swift-frontend" -frontend -c "$@" -parse-as-library \
        -module-name "$module" -target "$target" -sdk "$sdk" -enable-objc-interop \
        -whole-module-optimization -Onone -o "$object"
    studio_key "$@" > "$stage/after"
    cmp -s "$stage/key" "$stage/after" || {
        echo "Studio inputs changed during compilation" >&2
        return 1
    }
    /usr/bin/shasum -a 256 < "$object" >> "$stage/key"
    cp "$object" "$stage/cache.o"
    mv -f "$stage/cache.o" "$cache.o"
    mv -f "$stage/key" "$cache.stamp"
}
