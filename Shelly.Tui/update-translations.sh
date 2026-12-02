#!/usr/bin/env bash
#
# update-translations.sh — extract and merge gettext translations for Shelly TUI.
#
# What it does:
#   1. Extracts translatable strings from src/ into po/shelly-tui.pot,
#      rebasing the template on the sources while keeping the existing header.
#   2. Merges the template into the catalogs named on the command line,
#      keeping existing translations and dropping obsolete entries.
#
# By default no catalogs are updated. Name the catalogs to update, use --new
# to create one, or use --all to update every existing catalog.
#
# Usage:
#   ./update-translations.sh                    # update the template only
#   ./update-translations.sh ll                 # update po/ll.po
#   ./update-translations.sh ll ll_CC           # update selected catalogs
#   ./update-translations.sh --new ll           # create and update po/ll.po
#   ./update-translations.sh --all              # update every po/*.po
#   ./update-translations.sh --accept-fuzzy ll
#   ./update-translations.sh --clear-fuzzy ll
#
set -euo pipefail

script_path="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
cd -- "$(dirname -- "$script_path")"

# Config 
DOMAIN="shelly-tui"
SRC_DIR="src"
PO_DIR="po"
POT="${PO_DIR}/${DOMAIN}.pot"
PKG_NAME="Shelly-ALPM / Shelly: TUI"
BUGS_ADDRESS="csnyder@seafoam-labs.org"


SELECTED_LANGS=()
NEW_LANGS=()
UPDATE_ALL=0
FUZZY_MODE="keep"   
usage() {
    sed -n '2,/^set -euo/p' "$script_path" | sed '$d'
}

add_language() {
    local lang="$1"
    local existing
    if [[ -z $lang || ${#lang} -gt 31 || ! $lang =~ ^[A-Za-z0-9][A-Za-z0-9_@-]*$ ]]; then
        echo "error: invalid locale code: ${lang:-<empty>}" >&2
        exit 1
    fi
    if ((${#SELECTED_LANGS[@]} > 0)); then
        for existing in "${SELECTED_LANGS[@]}"; do
            [[ $existing == "$lang" ]] && return 0
        done
    fi
    SELECTED_LANGS+=("$lang")
}

while (($# > 0)); do
    case "$1" in
        --all)          UPDATE_ALL=1; shift ;;
        --new)
            if (($# < 2)); then
                echo "error: --new requires a locale code" >&2
                exit 1
            fi
            NEW_LANGS+=("$2")
            add_language "$2"
            shift 2
            ;;
        --keep-fuzzy)   FUZZY_MODE="keep"; shift ;;
        --accept-fuzzy) FUZZY_MODE="accept"; shift ;;
        --clear-fuzzy)  FUZZY_MODE="clear"; shift ;;
        -h|--help)      usage; exit 0 ;;
        --)
            shift
            while (($# > 0)); do
                add_language "$1"
                shift
            done
            ;;
        -*)
            echo "error: unknown option: $1" >&2
            exit 1
            ;;
        *)
            add_language "$1"
            shift
            ;;
    esac
done

if ((UPDATE_ALL && ${#SELECTED_LANGS[@]} > 0)); then
    echo "error: --all cannot be combined with language arguments" >&2
    exit 1
fi

for tool in find xgettext msginit msgmerge msgattrib msgfmt; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "error: '$tool' not found. Install the 'gettext' package." >&2
        exit 1
    }
done

mapfile -d '' -t ZIG_FILES < <(
    find "$SRC_DIR" -type f -name '*.zig' -print0 | sort -z
)

if ((${#ZIG_FILES[@]} == 0)); then
    echo "error: no Zig source files were found under ${SRC_DIR}" >&2
    exit 1
fi

mkdir -p "$PO_DIR"
temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/shelly-tui-gettext.XXXXXX")"
trap 'rm -rf -- "$temp_dir"' EXIT

echo ">> Extracting translatable strings from ${SRC_DIR}/ ..."
extracted_pot="$temp_dir/extracted.pot"

xgettext \
    --language=C \
    --keyword=_ \
    --keyword=N_ \
    --keyword=pgettext:1c,2 \
    --keyword=ngettext:1,2 \
    --keyword=ngettextCount:1,2 \
    --keyword=npgettext:1c,2,3 \
    --keyword=countPlural:2,3 \
    --from-code=UTF-8 \
    --force-po \
    --no-location \
    --no-check=url \
    --package-name="$PKG_NAME" \
    --msgid-bugs-address="$BUGS_ADDRESS" \
    --output="$extracted_pot" \
    "${ZIG_FILES[@]}"

if [[ -f "$POT" ]]; then
    merged_pot="$temp_dir/merged.pot"
    msgmerge --no-location "$POT" "$extracted_pot" \
        | msgattrib --no-obsolete --output-file="$merged_pot"
    mv -- "$merged_pot" "$POT"
else
    mv -- "$extracted_pot" "$POT"
fi
echo ">> Updated ${POT}."

for lang in "${NEW_LANGS[@]:-}"; do
    [[ -z $lang ]] && continue
    target="${PO_DIR}/${lang}.po"
    if [[ -f "$target" ]]; then
        echo ">> ${target} already exists, will merge."
    else
        echo ">> Creating ${target} ..."
        msginit \
            --no-translator \
            --input="$POT" \
            --locale="$lang" \
            --output="$target"
        echo ">> Set the Language and X-Language-Name headers in ${target}."
    fi
done

PO_FILES=()

if ((UPDATE_ALL)); then
    shopt -s nullglob
    PO_FILES=("${PO_DIR}"/*.po)
    shopt -u nullglob
elif ((${#SELECTED_LANGS[@]} > 0)); then
    for lang in "${SELECTED_LANGS[@]}"; do
        target="${PO_DIR}/${lang}.po"
        if [[ ! -f "$target" ]]; then
            echo "error: ${target} does not exist. Use --new ${lang} to create it." >&2
            exit 1
        fi
        PO_FILES+=("$target")
    done
fi

if ((${#PO_FILES[@]} == 0)); then
    if ((UPDATE_ALL)); then
        echo ">> No catalogs found in ${PO_DIR}/."
    else
        echo ">> No catalogs selected. Pass locale codes or --all to merge catalogs."
    fi
    exit 0
fi

for po in "${PO_FILES[@]}"; do
    echo ">> Merging into ${po} ..."
    merged="$temp_dir/$(basename -- "$po").merged"

    msgmerge \
        --no-location \
        --previous \
        "$po" "$POT" \
        | msgattrib --no-obsolete --output-file="$merged"

    case "$FUZZY_MODE" in
        keep)
            : # leave #, fuzzy markers untouched
            ;;
        accept)
            echo "   accepting fuzzy guesses ..."
            msgattrib --clear-fuzzy "$merged" --output-file="$merged.tmp"
            mv -- "$merged.tmp" "$merged"
            ;;
        clear)
            echo "   clearing fuzzy entries (-> untranslated) ..."
            msgattrib --clear-fuzzy --empty "$merged" --output-file="$merged.tmp"
            mv -- "$merged.tmp" "$merged"
            ;;
    esac

    mv -- "$merged" "$po"

    stats="$(msgfmt --statistics --output-file=/dev/null "$po" 2>&1 || true)"
    echo "   ${po}: ${stats}"
done

echo ">> Done."