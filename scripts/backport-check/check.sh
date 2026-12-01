#!/usr/bin/env bash
set -euo pipefail

dir=${DIR:-.}
patches=portadesign/pimcore-security-patches
packages=(pimcore/pimcore pimcore/admin-ui-classic-bundle)
lock=$dir/composer.lock
failed=0

fail() { echo "FAIL: $*"; failed=1; }
warn() { echo "WARN: $*"; }

[ -f "$lock" ] || { echo "FAIL: $lock not found"; exit 1; }

if [ -n "${COMPOSER_AUTH:-}" ]; then
    token=$(jq -r '.["github-oauth"]["github.com"] // empty' <<< "$COMPOSER_AUTH")
    [ -z "$token" ] || export GH_TOKEN=$token
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

requires=()
for package in "${packages[@]}"; do
    version=$(jq -r --arg p "$package" '[.packages[] | select(.name == $p)][0].version // empty' "$lock")
    [ -n "$version" ] || continue
    case "$version" in
        dev-*) ;;
        *) echo "$package $version is a release, covered by composer audit"; continue ;;
    esac
    effective=$(jq -r --arg p "$package" --arg v "$version" \
        '[.aliases[]? | select(.package == $p and .version == $v)][0].alias // empty' "$lock")
    if [ -z "$effective" ]; then
        fail "$package $version has no version alias in composer.lock, upstream version unknown"
        continue
    fi
    echo "$package $version is upstream $effective"
    requires+=("$package=$effective")
done

if [ ${#requires[@]} -gt 0 ]; then
    scratch=$work/upstream
    mkdir -p "$scratch"
    jq -n '$ARGS.positional | map(split("=") | {(.[0]): .[1]}) | add | {require: ., config: {"allow-plugins": false}}' \
        --args "${requires[@]}" > "$scratch/composer.json"
    (
        cd "$scratch"
        composer update --no-install --no-scripts --no-plugins --ignore-platform-reqs --no-security-blocking \
            --no-interaction --quiet
        composer audit --locked --format=json --abandoned=ignore > audit.json || true
    )
    jq -e '.advisories' "$scratch/audit.json" > /dev/null || { echo "FAIL: composer audit returned no JSON"; exit 1; }
    jq -r '[.advisories[][] | .advisoryId] | unique | .[]' "$scratch/audit.json" > "$work/found"
    jq -r '[.advisories[][] | {id: .advisoryId, cve: (.cve // "")}] | .[] | "\(.id)\t\(.cve)"' "$scratch/audit.json" > "$work/found-cve"
    echo "Upstream advisories: $(wc -l < "$work/found" | tr -d ' ')"
fi

patch_version=$(jq -r --arg p "$patches" '[.packages[] | select(.name == $p)][0].version // empty' "$lock")
patch_ref=$(jq -r --arg p "$patches" '[.packages[] | select(.name == $p)][0].source.reference // empty' "$lock")

if [ ! -f "$dir/patches.lock.json" ]; then
    fail "patches.lock.json is missing, the backports are not locked"
fi

if [ -z "$patch_version" ]; then
    fail "$patches is not in composer.lock"
elif [ "${#requires[@]}" -gt 0 ]; then
    if [ -n "${IGNORE_FILE:-}" ]; then
        ignore_json=$(cat "$IGNORE_FILE")
    elif ! ignore_json=$(gh api -H 'Accept: application/vnd.github.raw+json' \
        "repos/$patches/contents/audit-ignore.json?ref=${patch_ref:-$patch_version}"); then
        fail "cannot fetch audit-ignore.json of $patches $patch_version"
        ignore_json='{}'
    fi
    jq -r '(.config.audit.ignore // {}) | if type == "array" then .[] else keys[] end' <<< "$ignore_json" | sort -u > "$work/covered"

    : > "$work/covered-found"
    : > "$work/missing"
    while IFS=$'\t' read -r id cve; do
        if grep -qxF -e "$id" "$work/covered" || { [ -n "$cve" ] && grep -qxF -e "$cve" "$work/covered"; }; then
            echo "$id" >> "$work/covered-found"
        else
            echo "$id" >> "$work/missing"
        fi
    done < "$work/found-cve"

    echo "Covered by $patches $patch_version: $(wc -l < "$work/covered-found" | tr -d ' ')"
    sed 's/^/  /' "$work/covered-found"
    if [ -s "$work/missing" ]; then
        fail "$(wc -l < "$work/missing" | tr -d ' ') advisory without a backport in $patches $patch_version:"
        sed 's/^/  /' "$work/missing"
    fi

    major=${patch_version#v}
    major=${major%%.*}
    if tags=$(gh api "repos/$patches/tags" --paginate --jq '.[].name' 2> /dev/null); then
        newest=$(grep -E "^v?$major\.[0-9.]+$" <<< "$tags" | sort -V | tail -1 || true)
        if [ -n "$newest" ] && [ "$newest" != "$patch_version" ] \
            && [ "$(printf '%s\n%s\n' "$patch_version" "$newest" | sort -V | tail -1)" = "$newest" ]; then
            fail "$patches $patch_version is not the newest of its line, update to $newest"
        else
            echo "$patches $patch_version is the newest of its line"
        fi
    else
        warn "cannot fetch tags of $patches, newest version not checked"
    fi
fi

if [ "$failed" -ne 0 ]; then
    exit 1
fi
echo "OK"
