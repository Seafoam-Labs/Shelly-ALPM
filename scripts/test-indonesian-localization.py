#!/usr/bin/env python3
"""Check Indonesian catalogs without installing anything.

Use --complete for a translation milestone; ordinary CI permits untranslated
new messages while checking the safety of all compiled translations.
"""
import argparse
import ast
import gettext
import hashlib
import re
import shutil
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


def check_message(source, target):
    # GNU gettext does not recognize the application's Zig/named placeholders.
    # Preserve repeated tokens and exact markup, including href attributes.
    if Counter(PLACEHOLDER.findall(source)) != Counter(PLACEHOLDER.findall(target)):
        raise ValueError(f"placeholder mismatch: {source!r} -> {target!r}")
    if MARKUP.findall(source) != MARKUP.findall(target):
        raise ValueError(f"markup mismatch: {source!r} -> {target!r}")
    if source.count("\n") != target.count("\n"):
        raise ValueError(f"newline mismatch: {source!r} -> {target!r}")


def extract_msgids(path):
    messages = set()
    for block in re.split(r"\n\s*\n", Path(path).read_text()):
        match = re.search(r'^msgid (".*")\n((?:"[^\n]*"\n)*)', block, re.MULTILINE)
        if not match:
            continue
        message = ast.literal_eval(match.group(1))
        message += "".join(ast.literal_eval(line) for line in match.group(2).splitlines())
        if message:
            messages.add(message)
    return messages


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
        ["msgcat", "--use-first", "--no-location", f"--output-file={merged_pot}", str(ui_pot), str(zig_pot)],
        check=True,
    )

    gtk_template = gtk / "po/shelly-ui.pot"
    expected = extract_msgids(gtk_template)
    actual = extract_msgids(merged_pot)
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
    notification_template = notifications / "po/shelly-notifications.pot"
    expected = extract_msgids(notification_template)
    actual = extract_msgids(notification_pot)
    if expected != actual:
        raise ValueError(
            f"Notification source/template mismatch: missing={sorted(actual - expected)!r}, "
            f"stale={sorted(expected - actual)!r}"
        )
    print(f"Notification source/template parity: {len(actual)} messages")

def validate_packaging():
    raw_base = "https://raw.githubusercontent.com/Seafoam-Labs/Shelly-ALPM/development/"
    raw_sources = {
        "shelly-ui-id.po": f'"shelly-ui-id.po::{raw_base}Shelly.Ui.Gtk/po/id.po"',
        "shelly-notifications-id.po": f'"shelly-notifications-id.po::{raw_base}Shelly.Notifications.Zig/po/id.po"',
        "com.shellyorg.shelly.desktop": f'"com.shellyorg.shelly.desktop::{raw_base}com.shellyorg.shelly.desktop"',
        "com.shellyorg.shelly-notifications.desktop": f'"com.shellyorg.shelly-notifications.desktop::{raw_base}com.shellyorg.shelly-notifications.desktop"',
        "shelly-flatpak-integrate": f'"shelly-flatpak-integrate::{raw_base}shelly-flatpak-integrate"',
    }
    po_sources = (raw_sources["shelly-ui-id.po"], raw_sources["shelly-notifications-id.po"])
    desktop_sources = (
        raw_sources["com.shellyorg.shelly.desktop"],
        raw_sources["com.shellyorg.shelly-notifications.desktop"],
        raw_sources["shelly-flatpak-integrate"],
    )

    for recipe_name in ("PKGBUILD", "PKGBUILD-git", "cachy/PKGBUILD"):
        recipe = (ROOT / recipe_name).read_text()
        for required in (
            'for po_file in Shelly.Ui.Gtk/po/*.po; do',
            'for po_file in Shelly.Notifications.Zig/po/*.po; do',
            'install -Dm644 "$mo_file" "$pkgdir/usr/share/locale/$lang/LC_MESSAGES/shelly-ui.mo"',
            'install -Dm644 "$mo_file" "$pkgdir/usr/share/locale/$lang/LC_MESSAGES/shelly-notifications.mo"',
        ):
            if required not in recipe:
                raise ValueError(f"{recipe_name}: missing translation packaging step: {required}")

    split_recipes = (
        "PKGBUILD-split",
        "PKGBUILD-split-git",
        "packaging/arch/PKGBUILD",
        "packaging/devario/PKGBUILD",
        "packaging/arch/shelly-git/PKGBUILD",
        "packaging/devario/shelly-git/PKGBUILD",
    )
    for recipe_name in split_recipes:
        recipe = (ROOT / recipe_name).read_text()
        for required in (
            'for po in "${component}"/po/*.po; do',
            'msgfmt "${po}"',
            "shelly-ui.mo",
            "shelly-notifications.mo",
            "/usr/share/locale/",
        ):
            if required not in recipe:
                raise ValueError(f"{recipe_name}: missing locale packaging step: {required}")

    git_recipes = (
        "PKGBUILD-git",
        "PKGBUILD-split-git",
        "packaging/arch/shelly-git/PKGBUILD",
        "packaging/devario/shelly-git/PKGBUILD",
    )
    for recipe_name in git_recipes:
        if "#branch=development" not in (ROOT / recipe_name).read_text():
            raise ValueError(f"{recipe_name}: expected the development branch containing the new catalogs")

    # Release archives/tags predate id.po. Fetch the catalogs from the upstream
    # development branch with SHA-256 pins, then inject them before compilation.
    release_inputs = {
        "PKGBUILD": (
            po_sources,
            (
                'install -Dm644 "$srcdir/shelly-ui-id.po" "Shelly.Ui.Gtk/po/id.po"',
                'install -Dm644 "$srcdir/shelly-notifications-id.po" "Shelly.Notifications.Zig/po/id.po"',
            ),
        ),
        "cachy/PKGBUILD": (
            po_sources,
            (
                'install -Dm644 "$srcdir/shelly-ui-id.po" "Shelly.Ui.Gtk/po/id.po"',
                'install -Dm644 "$srcdir/shelly-notifications-id.po" "Shelly.Notifications.Zig/po/id.po"',
            ),
        ),
        "PKGBUILD-split": (
            (*po_sources, "'com.shellyorg.shelly.desktop'", "'com.shellyorg.shelly-notifications.desktop'", "'shelly-flatpak-integrate'"),
            (
                'install -Dm644 "${srcdir}/shelly-ui-id.po" "Shelly.Ui.Gtk/po/id.po"',
                'install -Dm644 "${srcdir}/shelly-notifications-id.po" "Shelly.Notifications.Zig/po/id.po"',
                'install -Dm644 "${srcdir}/com.shellyorg.shelly.desktop" "com.shellyorg.shelly.desktop"',
                'install -Dm644 "${srcdir}/com.shellyorg.shelly-notifications.desktop" "com.shellyorg.shelly-notifications.desktop"',
                'install -Dm755 "${srcdir}/shelly-flatpak-integrate" "shelly-flatpak-integrate"',
            ),
        ),
        "packaging/arch/PKGBUILD": (
            (*po_sources, *desktop_sources),
            (
                'install -Dm644 "${srcdir}/shelly-ui-id.po" "Shelly.Ui.Gtk/po/id.po"',
                'install -Dm644 "${srcdir}/shelly-notifications-id.po" "Shelly.Notifications.Zig/po/id.po"',
                'install -Dm644 "${srcdir}/com.shellyorg.shelly.desktop" "com.shellyorg.shelly.desktop"',
                'install -Dm644 "${srcdir}/com.shellyorg.shelly-notifications.desktop" "com.shellyorg.shelly-notifications.desktop"',
                'install -Dm755 "${srcdir}/shelly-flatpak-integrate" "shelly-flatpak-integrate"',
            ),
        ),
        "packaging/devario/PKGBUILD": (
            (*po_sources, *desktop_sources),
            (
                'install -Dm644 "${srcdir}/shelly-ui-id.po" "Shelly.Ui.Gtk/po/id.po"',
                'install -Dm644 "${srcdir}/shelly-notifications-id.po" "Shelly.Notifications.Zig/po/id.po"',
                'install -Dm644 "${srcdir}/com.shellyorg.shelly.desktop" "com.shellyorg.shelly.desktop"',
                'install -Dm644 "${srcdir}/com.shellyorg.shelly-notifications.desktop" "com.shellyorg.shelly-notifications.desktop"',
                'install -Dm755 "${srcdir}/shelly-flatpak-integrate" "shelly-flatpak-integrate"',
            ),
        ),
    }
    for recipe_name, (sources, copies) in release_inputs.items():
        recipe = (ROOT / recipe_name).read_text()
        if "gettext" not in recipe:
            raise ValueError(f"{recipe_name}: gettext build dependency is missing")
        for required in (*sources, *copies):
            if required not in recipe:
                raise ValueError(f"{recipe_name}: missing release source integration: {required}")

    binary_recipe = (ROOT / "PKGBUILD-bin").read_text()
    ui_hash = hashlib.sha256((ROOT / "Shelly.Ui.Gtk/po/id.po").read_bytes()).hexdigest()
    notification_hash = hashlib.sha256((ROOT / "Shelly.Notifications.Zig/po/id.po").read_bytes()).hexdigest()
    for required in (
        "'gettext'",
        *po_sources,
        'msgfmt --check --check-format "$srcdir/shelly-ui-id.po"',
        'msgfmt --check --check-format "$srcdir/shelly-notifications-id.po"',
        'cp -r -- "$srcdir/locale/." "$pkgdir/usr/share/locale/"',
        ui_hash,
        notification_hash,
    ):
        if required not in binary_recipe:
            raise ValueError(f"PKGBUILD-bin: missing Indonesian translation packaging step: {required}")

    config_hash = hashlib.sha256((ROOT / "shellybuild.conf").read_bytes()).hexdigest()
    for recipe_name in ("PKGBUILD", "PKGBUILD-bin", "PKGBUILD-git", "cachy/PKGBUILD"):
        if config_hash not in (ROOT / recipe_name).read_text():
            raise ValueError(f"{recipe_name}: shellybuild.conf checksum is stale")
    for srcinfo_name in (".SRCINFO", "cachy/.SRCINFO"):
        if config_hash not in (ROOT / srcinfo_name).read_text():
            raise ValueError(f"{srcinfo_name}: shellybuild.conf checksum is stale")

    root_assets = (
        "com.shellyorg.shelly.desktop",
        "com.shellyorg.shelly-notifications.desktop",
        "shelly-flatpak-integrate",
    )
    for asset_name in root_assets:
        digest = hashlib.sha256((ROOT / asset_name).read_bytes()).hexdigest()
        for recipe_name in ("PKGBUILD", "PKGBUILD-bin", "PKGBUILD-git"):
            if digest not in (ROOT / recipe_name).read_text():
                raise ValueError(f"{recipe_name}: checksum for {asset_name} is stale")
        if digest not in (ROOT / ".SRCINFO").read_text():
            raise ValueError(f".SRCINFO: checksum for {asset_name} is stale")

    desktop_markers = (
        ("com.shellyorg.shelly.desktop", (
            "Name[id]=Shelly",
            "Comment[id]=Pengelola paket modern untuk Arch Linux",
            "Keywords[id]=",
            "Name[id]=Pasang Flatpak",
            "Name[id]=Perbarui Flatpak",
            "Name[id]=Hapus Flatpak",
        )),
        ("com.shellyorg.shelly-notifications.desktop", (
            "Name[id]=Notifikasi Shelly",
            "Comment[id]=Layanan notifikasi untuk pengelola paket Shelly",
            "Keywords[id]=",
        )),
        ("shelly-flatpak-integrate", ("Name[id]=Kelola di Shelly",)),
    )
    for asset_name, markers in desktop_markers:
        asset = (ROOT / asset_name).read_text()
        for marker in markers:
            if marker not in asset:
                raise ValueError(f"{asset_name}: missing Indonesian desktop translation: {marker}")

    cachy_assets = tuple((f"cachy/{asset_name}", markers) for asset_name, markers in desktop_markers)
    cachy_recipe = (ROOT / "cachy/PKGBUILD").read_text()
    cachy_srcinfo = (ROOT / "cachy/.SRCINFO").read_text()
    for asset_name, markers in cachy_assets:
        asset = (ROOT / asset_name).read_text()
        canonical_name = asset_name.removeprefix("cachy/")
        if (ROOT / asset_name).read_bytes() != (ROOT / canonical_name).read_bytes():
            raise ValueError(f"{asset_name}: CachyOS asset differs from the canonical root asset")
        for marker in markers:
            if marker not in asset:
                raise ValueError(f"{asset_name}: missing Indonesian desktop integration: {marker}")
        digest = hashlib.sha256((ROOT / asset_name).read_bytes()).hexdigest()
        if digest not in cachy_recipe or digest not in cachy_srcinfo:
            raise ValueError(f"{asset_name}: CachyOS package checksum or .SRCINFO is stale")

    release_hashes = {
        "PKGBUILD": (ui_hash, notification_hash),
        "cachy/PKGBUILD": (ui_hash, notification_hash),
        "PKGBUILD-split": (
            ui_hash, notification_hash,
            hashlib.sha256((ROOT / "com.shellyorg.shelly.desktop").read_bytes()).hexdigest(),
            hashlib.sha256((ROOT / "com.shellyorg.shelly-notifications.desktop").read_bytes()).hexdigest(),
            hashlib.sha256((ROOT / "shelly-flatpak-integrate").read_bytes()).hexdigest(),
        ),
        "packaging/arch/PKGBUILD": (
            ui_hash, notification_hash,
            hashlib.sha256((ROOT / "com.shellyorg.shelly.desktop").read_bytes()).hexdigest(),
            hashlib.sha256((ROOT / "com.shellyorg.shelly-notifications.desktop").read_bytes()).hexdigest(),
            hashlib.sha256((ROOT / "shelly-flatpak-integrate").read_bytes()).hexdigest(),
        ),
        "packaging/devario/PKGBUILD": (
            ui_hash, notification_hash,
            hashlib.sha256((ROOT / "com.shellyorg.shelly.desktop").read_bytes()).hexdigest(),
            hashlib.sha256((ROOT / "com.shellyorg.shelly-notifications.desktop").read_bytes()).hexdigest(),
            hashlib.sha256((ROOT / "shelly-flatpak-integrate").read_bytes()).hexdigest(),
        ),
    }
    for recipe_name, hashes in release_hashes.items():
        recipe = (ROOT / recipe_name).read_text()
        for digest in hashes:
            if digest not in recipe:
                raise ValueError(f"{recipe_name}: source checksum {digest} is missing")

    srcinfo_sources = {
        ".SRCINFO": po_sources,
        "cachy/.SRCINFO": po_sources,
        "packaging/arch/.SRCINFO": (*po_sources, *desktop_sources),
        "packaging/devario/.SRCINFO": (*po_sources, *desktop_sources),
    }
    for srcinfo_name, hashes in (
        (".SRCINFO", (ui_hash, notification_hash)),
        ("cachy/.SRCINFO", (ui_hash, notification_hash)),
        ("packaging/arch/.SRCINFO", release_hashes["packaging/arch/PKGBUILD"]),
        ("packaging/devario/.SRCINFO", release_hashes["packaging/devario/PKGBUILD"]),
    ):
        srcinfo = (ROOT / srcinfo_name).read_text()
        for digest in hashes:
            if digest not in srcinfo:
                raise ValueError(f"{srcinfo_name}: source checksum {digest} is missing")
        for source in srcinfo_sources[srcinfo_name]:
            if f"source = {source[1:-1]}" not in srcinfo:
                raise ValueError(f"{srcinfo_name}: source URL is missing: {source}")


class ValidatorTests(unittest.TestCase):
    def test_valid(self):
        check_message("{package} conflicts with {other}", "{package} berkonflik dengan {other}")
        check_message('<a href="https://example.org">Guide</a>', '<a href="https://example.org">Panduan</a>')

    def test_reject_missing_or_changed_placeholders(self):
        for bad in ("Hapus?", "Hapus {name}?", "Hapus {s} {s}?"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                check_message("Remove {s}?", bad)

    def test_reject_changed_link(self):
        with self.assertRaises(ValueError):
            check_message('<a href="https://example.org">Guide</a>', '<a href="https://invalid.example">Panduan</a>')

    def test_reject_lost_line_break(self):
        with self.assertRaises(ValueError):
            check_message("Warning\n\nRetry", "Peringatan. Coba lagi")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--complete", action="store_true", help="Require exact, fully translated template coverage")
    args = parser.parse_args()
    result = unittest.TextTestRunner(verbosity=1).run(
        unittest.defaultTestLoader.loadTestsFromTestCase(ValidatorTests)
    )
    if not result.wasSuccessful():
        return 1
    validate_packaging()
    print("Package recipe contract: PASS")

    with tempfile.TemporaryDirectory(prefix="shelly-id-test-") as tmp:
        validate_source_templates(Path(tmp) / "extracted")
        locale_source = Path(tmp) / "src" / "locale"
        messages = locale_source / "id" / "LC_MESSAGES"
        messages.mkdir(parents=True)
        for domain, po_dir in DOMAINS.items():
            po = po_dir / "id.po"
            pot = po_dir / f"{domain}.pot"
            mo = messages / f"{domain}.mo"
            subprocess.run(
                ["msgfmt", "--check", "--check-format", "--statistics", "-o", str(mo), str(po)],
                check=True,
            )
            if args.complete:
                subprocess.run(["msgcmp", str(po), str(pot)], check=True)
                subprocess.run(["msgcmp", "--use-untranslated", "--use-fuzzy", str(pot), str(po)], check=True)
                # The forward comparison alone can accept additional fuzzy messages;
                # check both flags/empty entries explicitly.
                for flag in ("--only-fuzzy", "--untranslated"):
                    output = subprocess.run(
                        ["msgattrib", flag, "--no-obsolete", str(po)],
                        check=True, text=True, stdout=subprocess.PIPE,
                    ).stdout
                    if re.search(r'^msgid (?!""$)', output, re.MULTILINE) or re.search(
                        r'^msgid ""\n"', output.partition('\n\n')[2], re.MULTILINE
                    ):
                        raise ValueError(f"{po}: {flag} entries remain")
            # gettext's compiled representation includes only non-fuzzy translated entries.
            catalog = gettext.translation(domain, localedir=locale_source, languages=["id"])
            count = 0
            for source, target in catalog._catalog.items():
                if not source:
                    continue  # header
                # GNUTranslations stores plural variants as (singular, index).
                # Indonesian has a single plural form; compare against singular.
                source = source[0] if isinstance(source, tuple) else source
                check_message(source, target)
                count += 1
            if not count:
                raise ValueError(f"{po}: no compiled translations")
            print(f"{domain}: validated {count} compiled messages")

        package_locale = Path(tmp) / "pkg" / "usr" / "share" / "locale"
        package_locale.parent.mkdir(parents=True)
        shutil.copytree(locale_source, package_locale)
        for domain in DOMAINS:
            installed = package_locale / "id" / "LC_MESSAGES" / f"{domain}.mo"
            if not installed.is_file() or installed.stat().st_size == 0:
                raise ValueError(f"package staging omitted {installed}")
        print("Package staging: both Indonesian catalogs installed under usr/share/locale/id/LC_MESSAGES")

        for domain, source, expected in (
            ("shelly-ui", "Cancel", "Batal"),
            ("shelly-notifications", "Check for updates", "Periksa pembaruan"),
        ):
            for language in ("id", "id_ID"):
                actual = gettext.translation(domain, localedir=package_locale, languages=[language]).gettext(source)
                if actual != expected:
                    raise ValueError(f"{domain}/{language}: expected {expected!r}, got {actual!r}")
            english = gettext.translation(domain, localedir=package_locale, languages=["en"], fallback=True)
            if english.gettext(source) != source:
                raise ValueError(f"{domain}: English fallback failed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
