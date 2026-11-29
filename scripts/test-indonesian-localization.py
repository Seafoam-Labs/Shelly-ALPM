#!/usr/bin/env python3
"""Validate Indonesian catalogs, source parity, and desktop-entry metadata.

Use --complete for a translation milestone. Ordinary CI permits new untranslated
messages to fall back to English while validating every compiled translation.
"""

import argparse
import ast
import gettext
import re
import subprocess
import tempfile
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DOMAINS = {
    "shelly-ui": ROOT / "Shelly.Ui.Gtk" / "po",
    "shelly-notifications": ROOT / "Shelly.Notifications.Zig" / "po",
}
PLACEHOLDER = re.compile(r"\{[^{}\n]*\}")
MARKUP = re.compile(r"<[^>\n]+>")
PO_MSGID = re.compile(r'^msgid ("[^\n]*")\n((?:"[^\n]*"\n)*)', re.MULTILINE)


def check_message(source, target):
    # GNU gettext does not recognize the application's Zig/named placeholders.
    # Preserve repeated tokens and exact markup, including href attributes.
    if Counter(PLACEHOLDER.findall(source)) != Counter(PLACEHOLDER.findall(target)):
        raise ValueError(f"placeholder mismatch: {source!r} -> {target!r}")
    if MARKUP.findall(source) != MARKUP.findall(target):
        raise ValueError(f"markup mismatch: {source!r} -> {target!r}")
    if source.count("\n") != target.count("\n"):
        raise ValueError(f"newline mismatch: {source!r} -> {target!r}")


def extract_msgids(text):
    messages = set()
    for block in re.split(r"\n\s*\n", text):
        match = PO_MSGID.search(block)
        if not match:
            continue
        message = ast.literal_eval(match.group(1))
        message += "".join(ast.literal_eval(line) for line in match.group(2).splitlines())
        if message:
            messages.add(message)
    return messages


def parse_desktop_sections(text):
    sections = {}
    current = None
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line[1:-1]
            sections.setdefault(current, {})
        elif current and "=" in line:
            key, value = line.split("=", 1)
            sections[current][key] = value
    return sections


def validate_desktop_metadata():
    requirements = {
        "com.shellyorg.shelly.desktop": {
            "Desktop Entry": ("Name[id]", "Comment[id]", "Keywords[id]"),
            "Desktop Action FlatpakInstall": ("Name[id]",),
            "Desktop Action FlatpakUpdate": ("Name[id]",),
            "Desktop Action FlatpakRemove": ("Name[id]",),
        },
        "com.shellyorg.shelly-notifications.desktop": {
            "Desktop Entry": ("Name[id]", "Comment[id]", "Keywords[id]"),
        },
    }

    for filename, sections_required in requirements.items():
        sections = parse_desktop_sections((ROOT / filename).read_text(encoding="utf-8"))
        for section_name, keys in sections_required.items():
            section = sections.get(section_name)
            if section is None:
                raise ValueError(f"{filename}: missing [{section_name}]")
            for key in keys:
                if not section.get(key):
                    raise ValueError(f"{filename}: missing {key} in [{section_name}]")

        entry = sections["Desktop Entry"]
        english = {word for word in entry["Keywords"].split(";") if word}
        localized = {word for word in entry["Keywords[id]"].split(";") if word}
        missing = sorted(english - localized)
        if missing:
            raise ValueError(f"{filename}: Keywords[id] omits English search terms: {missing!r}")

    print("Desktop translations and English keyword retention: PASS")


def validate_source_templates(temp_dir):
    temp_dir.mkdir(parents=True, exist_ok=True)
    common = [
        "--from-code=UTF-8",
        "--force-po",
        "--no-location",
        "--no-check=url",
        "--add-comments=TRANSLATORS",
    ]

    gtk = ROOT / "Shelly.Ui.Gtk"
    ui_files = sorted((gtk / "src/ui").rglob("*.ui"))
    ui_files += sorted((gtk / "src/dialog/ui").rglob("*.ui"))
    zig_files = sorted((gtk / "src").rglob("*.zig"))
    ui_pot = temp_dir / "ui.pot"
    zig_pot = temp_dir / "zig.pot"
    merged_pot = temp_dir / "shelly-ui.pot"

    subprocess.run(
        [
            "xgettext", "--language=Glade", *common,
            "--package-name=shelly-ui",
            "--msgid-bugs-address=csnyder@seafoam-labs.org",
            f"--output={ui_pot}", *map(str, ui_files),
        ],
        check=True,
    )
    subprocess.run(
        [
            "xgettext", "--language=C", "--keyword=_", *common,
            "--package-name=shelly-ui",
            "--msgid-bugs-address=csnyder@seafoam-labs.org",
            f"--output={zig_pot}", *map(str, zig_files),
        ],
        check=True,
    )
    subprocess.run(
        [
            "msgcat", "--use-first", "--no-location",
            f"--output-file={merged_pot}", str(ui_pot), str(zig_pot),
        ],
        check=True,
    )

    expected = extract_msgids((gtk / "po/shelly-ui.pot").read_text(encoding="utf-8"))
    actual = extract_msgids(merged_pot.read_text(encoding="utf-8"))
    if expected != actual:
        raise ValueError(
            f"GTK source/template mismatch: missing={sorted(actual - expected)!r}, "
            f"stale={sorted(expected - actual)!r}"
        )
    print(f"GTK source/template parity: {len(actual)} messages")

    notifications = ROOT / "Shelly.Notifications.Zig"
    notification_files = sorted((notifications / "src").rglob("*.zig"))
    notification_pot = temp_dir / "shelly-notifications.pot"
    subprocess.run(
        [
            "xgettext", "--language=C", "--keyword=_", "--keyword=trans", *common,
            "--package-name=Shelly Notifications",
            "--package-version=0.0.1",
            "--msgid-bugs-address=https://github.com/Seafoam-Labs/conch/issues",
            f"--output={notification_pot}", *map(str, notification_files),
        ],
        check=True,
    )
    expected = extract_msgids(
        (notifications / "po/shelly-notifications.pot").read_text(encoding="utf-8")
    )
    actual = extract_msgids(notification_pot.read_text(encoding="utf-8"))
    if expected != actual:
        raise ValueError(
            f"Notification source/template mismatch: missing={sorted(actual - expected)!r}, "
            f"stale={sorted(expected - actual)!r}"
        )
    print(f"Notification source/template parity: {len(actual)} messages")


def validate_catalogs(complete, temp_dir):
    locale_root = temp_dir / "locale"
    messages_dir = locale_root / "id" / "LC_MESSAGES"
    messages_dir.mkdir(parents=True)

    samples = {
        "shelly-ui": ("Cancel", "Batal"),
        "shelly-notifications": ("Check for updates", "Periksa pembaruan"),
    }

    for domain, po_dir in DOMAINS.items():
        po = po_dir / "id.po"
        pot = po_dir / f"{domain}.pot"
        mo = messages_dir / f"{domain}.mo"
        subprocess.run(
            [
                "msgfmt", "--check", "--check-format", "--statistics",
                "-o", str(mo), str(po),
            ],
            check=True,
        )

        if complete:
            expected = extract_msgids(pot.read_text(encoding="utf-8"))
            actual = extract_msgids(po.read_text(encoding="utf-8"))
            if actual != expected:
                raise ValueError(
                    f"{po}: catalog/template mismatch: missing={sorted(expected - actual)!r}, "
                    f"extra={sorted(actual - expected)!r}"
                )
            for flag in ("--only-fuzzy", "--untranslated"):
                result = subprocess.run(
                    ["msgattrib", flag, "--no-obsolete", str(po)],
                    check=True,
                    capture_output=True,
                    text=True,
                )
                remaining = extract_msgids(result.stdout)
                if remaining:
                    raise ValueError(f"{po}: {flag} entries remain: {sorted(remaining)!r}")

        catalog = gettext.translation(domain, localedir=locale_root, languages=["id"])
        count = 0
        for source, target in catalog._catalog.items():
            if not source:
                continue  # catalog header
            source = source[0] if isinstance(source, tuple) else source
            check_message(source, target)
            count += 1
        if not count:
            raise ValueError(f"{po}: no compiled translations")
        print(f"{domain}: validated {count} compiled messages")

        source, expected_translation = samples[domain]
        for language in ("id", "id_ID"):
            translated = gettext.translation(
                domain, localedir=locale_root, languages=[language]
            ).gettext(source)
            if translated != expected_translation:
                raise ValueError(
                    f"{domain}/{language}: expected {expected_translation!r}, got {translated!r}"
                )
        english = gettext.translation(
            domain, localedir=locale_root, languages=["en"], fallback=True
        )
        if english.gettext(source) != source:
            raise ValueError(f"{domain}: English fallback failed")


class ValidatorTests(unittest.TestCase):
    def test_valid_message_preserves_placeholders_markup_and_newlines(self):
        check_message("{package} conflicts with {other}", "{package} berkonflik dengan {other}")
        check_message(
            '<a href="https://example.org">Guide</a>',
            '<a href="https://example.org">Panduan</a>',
        )
        check_message("Warning\n\nRetry", "Peringatan\n\nCoba lagi")

    def test_reject_missing_or_changed_placeholders(self):
        for bad in ("Hapus?", "Hapus {name}?", "Hapus {s} {s}?"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                check_message("Remove {s}?", bad)

    def test_reject_changed_link(self):
        with self.assertRaises(ValueError):
            check_message(
                '<a href="https://example.org">Guide</a>',
                '<a href="https://invalid.example">Panduan</a>',
            )

    def test_reject_lost_line_break(self):
        with self.assertRaises(ValueError):
            check_message("Warning\n\nRetry", "Peringatan. Coba lagi")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--complete",
        action="store_true",
        help="Require exact, fully translated template coverage",
    )
    args = parser.parse_args()

    result = unittest.TextTestRunner(verbosity=1).run(
        unittest.defaultTestLoader.loadTestsFromTestCase(ValidatorTests)
    )
    if not result.wasSuccessful():
        return 1

    validate_desktop_metadata()
    with tempfile.TemporaryDirectory(prefix="shelly-id-test-") as tmp:
        temp_dir = Path(tmp)
        validate_source_templates(temp_dir / "extracted")
        validate_catalogs(args.complete, temp_dir)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
