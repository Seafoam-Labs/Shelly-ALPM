# Shelly TUI translation guide

Shelly TUI uses gettext for its interface text. English source strings are the
`msgid` values in the catalog. A translation supplies the matching `msgstr`
values. Empty or fuzzy entries fall back to English at runtime.

All commands in this guide run from the `Shelly.Tui` directory. Examples use
`ll` for a language-only locale code. Use `ll_CC` when the language needs a
country or region, and substitute that full code wherever `ll` appears. See the
gettext [Locale Names](https://www.gnu.org/software/gettext/manual/html_node/Locale-Names.html)
documentation for details.

## Catalog layout

| Path | Purpose |
| --- | --- |
| `po/shelly-tui.pot` | Source template generated from the Zig sources |
| `po/ll.po` | Additional language catalogs |
| `update-translations.sh` | Template and catalog maintenance |

The runtime catalog is installed as:

```text
/usr/share/locale/ll/LC_MESSAGES/shelly-tui.mo
```

`SHELLY_LOCALE_DIR` can point at a different absolute locale root for local
testing. The TUI scans one locale root at a time.

## Instructions for writing translations

You need:

- A text editor or a dedicated PO editor.
- GNU gettext (`msginit`, `msgfmt`, `msgmerge`, `msgattrib`, and `xgettext`).
- Zig 0.17.1 or newer if you want to build and run the TUI locally.

Install GNU gettext with your system package manager.

Useful gettext commands:

```bash
msgfmt --statistics --check --output-file=/dev/null po/ll.po
msgattrib --untranslated po/ll.po
msgcat --width=79 --no-location po/ll.po -o /tmp/ll.po
```

## Filling in the catalog

Every entry pairs an English source string (`msgid`) with a translation
(`msgstr`). Only `msgstr` is compiled into the catalog. Leave `msgid`
unchanged.

```po
msgid "Retry"
msgstr "…"
```

The ellipsis in these examples stands for translated text.

- If an entry is not translated yet, leave `msgstr ""`. The TUI falls back to
  the English msgid.
- Entries marked `#, fuzzy` are ignored by `msgfmt`. Review them and remove the
  marker only when the translation is correct.
- `msgctxt` and translator/source comments are developer metadata. Leave them
  unchanged. Translate `msgstr` values, and edit only the language metadata
  fields in the catalog header.
- Values such as package names, paths, URLs, key names, and backend
  diagnostics are inserted through placeholders when the TUI renders the
  string. Translate the surrounding sentence, not the values that will be
  substituted.

### Placeholders

TUI templates use curly-brace placeholders:

| Placeholder | Meaning |
| --- | --- |
| `{s}` or `{s0}`, `{s1}`, … | String argument |
| `{d}` or `{d0}`, `{d1}`, … | Integer argument |

A single placeholder may be unindexed. A string with multiple placeholders
must use explicit indices so the arguments can be reordered safely. This entry
translates only the surrounding text and keeps both placeholders:

```po
msgid "Install {s0} — {s1}"
msgstr "Translation {s0} — {s1}"
```

The indices identify which argument is rendered. You may reorder placeholders
to fit the grammar of your language, but do not add, remove, duplicate, or
change their kind:

```po
msgid "{s0} installed from {s1}"
msgstr "… {s1} … {s0}"
```

Use `{{` and `}}` to render literal braces. Do not use `%s`, `%d`, or other
printf-style placeholders as the TUI does not interpret them.

### Plural entries

Count strings use gettext plural entries:

```po
msgid "{d} package"
msgid_plural "{d} packages"
msgstr[0] "{d} …"
msgstr[1] "{d} …"
```

Translate every `msgstr[N]` form required by the catalog's `Plural-Forms`
header. Languages with more than two forms must provide every form presented
in the catalog. Do not add or remove `msgstr[N]` entries.

### Style and layout

- Translate complete sentences or paragraphs, not isolated fragments that the
  program joins together later.
- Translate the sentence around a placeholder. Do not reword or translate the
  substituted value.
- Do not add padding spaces or alignment separators to a translation. The TUI
  measures translated labels and adds layout spacing itself.
- Keep the existing tone direct and concise. Match terminology already used in
  the catalog.
- For error entries such as `Error: [{s0}] {s1}`, translate words such as
  `Error`, `Cause`, and `Shelly reported`. The component, problem, and backend
  detail are runtime values.

## Update an existing catalog

Open the catalog and fill in or correct the `msgstr` entries:

```bash
$EDITOR po/ll.po
```

`msgfmt` skips fuzzy entries. If a merge produced a fuzzy guess, review it and
remove the `#, fuzzy` marker only when the translation is correct.

Update the catalog header when appropriate:

```po
"PO-Revision-Date: 2026-12-01 12:00-0300\n"
"Last-Translator: Your Name <you@example.com>\n"
"Language-Team: Your Language <you@example.com>\n"
"Language: ll\n"
"X-Language-Name: Your Language\n"
```

`X-Language-Name` is the language's own name (autonym). It is shown in
Settings → Language. If it is missing, Shelly displays the locale code instead.
The header must keep a UTF-8 `Content-Type` and a valid `Plural-Forms` value.

## Add a new language

Create the catalog from the template:

```bash
./update-translations.sh --new ll
```

The script extracts the current template, creates `po/ll.po` if needed, and
merges the template into it. `msginit` may shorten the `Language` header to the
base language, dropping a region suffix. Change it to match the catalog code
before submitting.

Then:

1. Fill in the header fields shown above.
2. Translate as many entries as you can. A partial catalog is still useful.
   Untranslated entries fall back to English.
3. Run the catalog checks described below.
4. Add `po/ll.po` to your pull request.

The locale directory name, the catalog's language part (`ll.po`), and the
`Language` header should use the same code. The TUI accepts codes made of
letters, numbers, `_`, `-`, and `@`, up to 31 bytes, for example `ll`,
`ll_CC`, or `ll_CC@variant`.

Packaging compiles every `po/*.po` into
`/usr/share/locale/ll/LC_MESSAGES/shelly-tui.mo`. A new catalog is therefore
packaged automatically. No PKGBUILD change is needed. Do not commit compiled
`.mo` files.

## Test the TUI locally

You can test a translation without installing it system-wide:

```bash
code=ll
tmp="$(mktemp -d)"
mkdir -p "$tmp/locale/$code/LC_MESSAGES" "$tmp/config"
msgfmt --check "po/$code.po" -o "$tmp/locale/$code/LC_MESSAGES/shelly-tui.mo"

XDG_CONFIG_HOME="$tmp/config" \
SHELLY_LOCALE_DIR="$tmp/locale" \
LANGUAGE="$code" \
zig build run
```

`SHELLY_LOCALE_DIR` must be an absolute path. A relative path is ignored and
Shelly falls back to `/usr/share/locale`.

To test language discovery as a user would see it, run with the same locale
root but without `LANGUAGE`, open Settings → Language, select the new
language, save, and restart the TUI.

## Install a catalog manually

To install a catalog system-wide:

```bash
msgfmt --check po/ll.po -o /tmp/shelly-tui.mo
sudo install -Dm644 /tmp/shelly-tui.mo \
  /usr/share/locale/ll/LC_MESSAGES/shelly-tui.mo
```

Then select it in Settings → Language. The interface does not change until the
TUI is restarted. A saved language choice overrides `LANGUAGE` for the next
startup.

## Validate the catalog

Run these from `Shelly.Tui`:

```bash
msgfmt --check --statistics --output-file=/dev/null po/ll.po
zig run tools/check-translation-placeholders.zig -- po/*.po po/*.pot
zig build test
```

The placeholder check compares every `msgid` with its translation. It rejects
missing, added, or changed placeholders, and rejects multi-placeholder strings
without explicit indices.

## Maintaining the template and catalogs

`update-translations.sh` extracts the source strings into
`po/shelly-tui.pot`, rebases the template while preserving its header, and
merges the template into the catalogs you select.

Run it from `Shelly.Tui`:

```bash
./update-translations.sh                    # update the template only
./update-translations.sh ll                 # update po/ll.po
./update-translations.sh ll ll_CC           # update selected catalogs
./update-translations.sh --all              # update every po/*.po
./update-translations.sh --new ll           # create and update po/ll.po
```

Running the script without language arguments updates only the template. A
catalog is merged only when you name it. Use `--all` to update every existing
catalog, or `--new` to create a catalog before merging it.

By default, fuzzy entries are kept so work in progress is not discarded. Use
`--accept-fuzzy` to keep the guessed text and remove the fuzzy marker, or
`--clear-fuzzy` to remove the marker and blank the guessed text. Only use these
when you intend to change every fuzzy entry in the selected catalogs.

`msgmerge` records previous source text and may mark changed entries as fuzzy.
Leave those entries fuzzy until a translator reviews them. Do not silently
blank a translator's work or accept a guessed translation without review.

Run `./update-translations.sh --help` for all options.

## Pull request checklist

- [ ] The change edits `.po` files, not generated `.mo` files.
- [ ] The catalog header has the correct `Language`, `Plural-Forms`, and
      optional `X-Language-Name`.
- [ ] Placeholders keep the same kind and index, including reordered ones.
- [ ] Every required plural form is translated.
- [ ] `msgfmt --check` passes.
- [ ] The placeholder validator passes.
- [ ] The TUI was tested at a normal terminal size and no translated label is
      clipped.
- [ ] The template is regenerated when source strings changed. It is not edited
      by hand.

## Troubleshooting

**The language is not listed in Settings → Language.**

Check that the catalog is at
`<locale-root>/ll/LC_MESSAGES/shelly-tui.mo`, that the code matches the
directory name and `Language` header, and that `SHELLY_LOCALE_DIR` is an
absolute path. The TUI only scans one locale root at a time.

**The interface is still in English.**

The catalog may be missing, the Language setting may still be on System
default, or the TUI may not have been restarted. Check for empty entries with
`msgattrib --untranslated`, and inspect any `#, fuzzy` entries in the file. A
saved language choice overrides the `LANGUAGE` environment variable.

**`msgfmt` reports an error.**

Check the catalog syntax around the reported entry, then verify that every
plural form required by `Plural-Forms` is present. Run `msgfmt --check` again
after fixing the entry.

**The placeholder validator fails.**

Compare the `msgid` and `msgstr` placeholder lists. Multi-placeholder strings
must use indexed forms, and translations cannot add or remove arguments.

**Translated text is clipped.**

Note the terminal width and the affected screen when reporting the issue.
Translations can expand substantially, and the TUI should reflow or truncate
them using terminal-cell widths rather than byte lengths.