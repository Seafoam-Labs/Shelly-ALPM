# Manual Testing Checklist for Shelly

This document tracks manual testing procedures for Shelly components that require human verification beyond automated
tests.

## Update terminal setting (#1836)

- [ ] In Settings, leave the update terminal on "Default (auto-detect)", trigger "Update now" from the tray, and verify the update shell opens in the auto-detected terminal ($TERMINAL or the candidate list).
- [ ] Select a terminal that is installed from the dropdown and trigger an update; verify it opens in that terminal without restarting the tray.
- [ ] Select "Custom…" and enter the full path to a terminal binary; trigger an update and verify it uses that binary.
- [ ] Enter a command that is not installed and verify the settings page warns with a toast, while the tray log records the fallback and the update still opens in an available terminal.
- [ ] With the tray disabled, or with "Tray update with ui" enabled, verify the update terminal row is hidden in Settings.
- [ ] Hand-edit `shelly/settings.json` to set `TerminalForUpdate` and verify the running tray picks it up on the next update without a restart.

## Tray refresh after CLI updates (#1591)

- [ ] With pending updates visible in the tray, run `shelly upgrade` in a terminal. After completion, verify the tray rechecks and updates its icon and package submenus without restarting it.
- [ ] Repeat for individual `upgrade standard`, `upgrade aur`, `upgrade flatpak`, and `update` commands. Packages still awaiting updates should remain listed.
- [ ] Run an update through `sudo` or the configured privilege elevator; verify the original user's tray refreshes.
- [ ] Complete a CLI update while the tray is already checking. Verify it checks again after the in-progress check finishes.
- [ ] Run a combined upgrade where one backend fails after another succeeds; verify the tray reflects the remaining updates and the command still returns failure.
- [ ] Repeat with the tray stopped or the session bus unavailable; verify no notification errors appear and the CLI retains its normal exit status.

## Terminal PKGBUILD review (#1385)

- [ ] With a configuration missing `CollapsePkgbuildDiff`, verify `shelly config get CollapsePkgbuildDiff` returns `True`.
- [ ] Review an AUR update with a long PKGBUILD: each change has three unchanged context lines on either side, nearby sections merge, and omitted sections show their line counts.
- [ ] Run `shelly config set CollapsePkgbuildDiff false`, then repeat the review and verify the full file appears. Restore `true` and verify the collapsed view returns.
- [ ] Review a package without a previous PKGBUILD and verify the entire new file appears.
- [ ] Confirm security warnings and related source files remain visible, and declining approval still cancels the operation.
- [ ] Repeat with color disabled and redirected output; omission markers and changes remain readable.
- [ ] Verify GUI PKGBUILD reviews still receive the complete diff regardless of this setting.

## AppImage checks during combined upgrades

- [ ] Verify `shelly config get DisableAppImageUpdateCheck` returns `False` for a configuration without the new key.
- [ ] Set `DisableAppImageUpdateCheck` to `true` and run `shelly upgrade all`: the preview omits AppImages, and execution performs no AppImage update check or upgrade.
- [ ] Repeat with bare `shelly`, `shelly -U`, and `shelly upgrade standard --all`, including privilege elevation.
- [ ] Verify `shelly upgrade appimage` and `shelly list-updates appimage` still check AppImages explicitly.
- [ ] Restore `false` and verify combined upgrades include AppImages again; `--no-appimage` still skips them for one run.

## AppImage Upgrade All setting

- [ ] In Settings > Advanced, verify "Always Recheck AppImage Updates on Upgrade All" appears below "Enable Atoll Powered AUR" and is off by default.
- [ ] With the setting off, verify Upgrade All retains the existing behavior: it runs only when the AppImage page already has cached updates.
- [ ] Turn the setting on, load the AppImage page with no cached updates, then click Upgrade All and verify it performs a fresh AppImage update check.
- [ ] Restart Shelly and verify the setting remains enabled; turn it off and verify the cached-update behavior returns.

## GitHub token in the GTK UI

- [ ] In Settings, save a GitHub token with an unlocked desktop Secret Service keyring; confirm the field masks input and the status reports the token is available.
- [ ] Restart Shelly and verify the saved token remains available without appearing in Shelly's settings file.
- [ ] Update multiple GitHub AppImages from the GTK AppImage page and confirm the token is used for GitHub API requests.
- [ ] Set `GITHUB_TOKEN` in the desktop environment and confirm it takes precedence over the saved token.
- [ ] Remove the saved token and verify it is no longer available after restarting Shelly.

## Flatpak checks during combined upgrades

- [ ] Verify `shelly config get DisableFlatpakUpdateCheck` returns `False` for a configuration without the new key.
- [ ] Set `DisableFlatpakUpdateCheck` to `true` and run `shelly upgrade all`: the preview omits Flatpak, and execution performs no Flatpak update check or upgrade.
- [ ] Repeat with bare `shelly`, `shelly -U`, and `shelly upgrade standard --all`, including privilege elevation.
- [ ] Enable both `DisableFlatpakUpdateCheck` and `DisableAppImageUpdateCheck`; verify combined upgrades skip both backends.
- [ ] Verify `shelly upgrade flatpak` and `shelly list-updates flatpak` still check Flatpak explicitly.
- [ ] Restore `false` and verify combined upgrades include Flatpak again when the backend is installed; `--no-flatpak` still skips it for one run.

## UI Testing (Shelly-UI)

### Installation & Startup

- [ ] Application launches successfully on first run
- [ ] Application icon displays correctly in system tray/taskbar
- [ ] Window opens at appropriate size and position
- [ ] Application responds to window resize operations
- [ ] Application can be minimized/maximized/closed properly

### AppImage Environment Variables (#1719)

- [ ] Open an installed AppImage and enter `WEBKIT_DISABLE_DMABUF_RENDERER=1` in Environment Variables, then select Save Environment.
- [ ] Launch from the desktop menu and `shelly run appimage <name>`; confirm the variable reaches the application.
- [ ] Restart Shelly, sync one/all AppImages, update, and replace the AppImage with a newer filename; confirm the setting survives.
- [ ] Add/edit/remove multiple lines, including an empty value (`KEY=`); verify duplicate or invalid keys prevent saving.
- [ ] Navigate away with unsaved changes and return; confirm the draft remains. Back prompts to discard it.
- [ ] Verify a failed save keeps the draft and the previously saved launcher/settings.
- [ ] Remove the variable's line and save; confirm the normal inherited/bundled environment is restored.
- [ ] On an NVIDIA system affected by #1719, verify YARC launches successfully with the workaround.

CLI equivalents (use the exact installed name):

```sh
shelly config appimage YARC --set-env WEBKIT_DISABLE_DMABUF_RENDERER=1
shelly config appimage YARC --unset-env WEBKIT_DISABLE_DMABUF_RENDERER
shelly config appimage YARC --clear-env
```

### AppImage Launch Flags (#2314)

- [ ] Open an installed AppImage, type launch parameters such as `--no-sandbox` into the Launch Flags field (the field accepts keyboard input), and select Save Launch Flags.
- [ ] Launch from the desktop menu and `shelly run appimage <name>`; confirm the arguments reach the application.
- [ ] Restart Shelly, sync one/all AppImages, update, and replace the AppImage with a newer filename; confirm the arguments survive.
- [ ] Edit the flags, navigate away without saving, and return; Back prompts to discard the unsaved draft.
- [ ] While the flags field has unsaved changes, confirm Save, Sync, and Remove are disabled until the flags are saved or discarded.
- [ ] Clear the field and save; confirm the application launches with its original bundled arguments again.

CLI equivalents (use the exact installed name):

```sh
shelly config appimage YARC --set-args=--no-sandbox
shelly config appimage YARC --clear-args
```

### Package Search & Display

- [ ] Search functionality returns relevant results
- [ ] Package list displays correctly with all metadata
- [ ] Package details view shows complete information
- [ ] Package icons/images load properly
- [ ] Scrolling through large package lists is smooth
- [ ] Filtering and sorting options work as expected

### Package Installation

- [ ] Installing a package shows progress correctly
- [ ] Installation completes successfully

### Console output styling (#2051)

- [ ] Install an AUR package whose build output is colored. The transaction
  console shows colors, bold, and underline instead of raw escape sequences
  such as `^[[33m`.
- [ ] A colored warning line (for example a Pacman "warning:" printed in
  yellow) is fully readable, including the text that follows the color codes.
- [ ] Progress lines rewrite in place while colored backend text arrives; no
  escape fragments or doubled lines appear.
- [ ] Package rows and the status label show plain text even when the backend
  message carries color codes.

### Error Messages

- [ ] In a disposable package database, trigger a database lock failure. CLI, GTK, and TUI show the configured `db.lck` path and the matching, quoted removal command. The message says to remove the file only when no package manager is running.
- [ ] Trigger missing dependencies and file conflicts in a disposable environment. The explanation names the affected packages or paths and provides a next step; technical details follow it.
- [ ] Fail an AUR build step. The message includes the package name and failed stage, and build output remains available.
- [ ] Deny a GTK authorization request. The failure explains that permission was not granted.
- [ ] Verify GTK retains the specific failure in its final status and TUI displays the full explanation, including multiline lock instructions.
- [ ] Verify recoverable cleanup failures appear as warnings and cancellation does not claim that an unexpected error occurred.

### Dynamic AUR Sources

- [ ] `shelly install aur gpu-screen-recorder-ui-git` resolves its `$(sed ...)` source URL and reaches normal Git source acquisition
- [ ] The PKGBUILD review warns before a `source=()` command substitution executes
- [ ] Declining the PKGBUILD review executes no source command
- [ ] A command substitution that resolves to a local source shows a supplemental related-file review before the file is copied
- [ ] Declining the supplemental review prevents all package lifecycle functions from running
- [ ] Command substitution in non-source arrays remains a clear unsupported-PKGBUILD failure
- [ ] Success/failure notifications display appropriately
- [ ] Dependencies are shown and handled correctly
- [ ] Disk space warnings appear when needed
- [ ] Installation can be cancelled mid-process

### Package Updates

- [ ] Available updates are detected and listed
- [ ] Update all functionality works correctly
- [ ] Individual package updates work
- [ ] Update progress is displayed accurately
- [ ] Post-update notifications are shown

### Package Removal

- [ ] Package removal shows dependency warnings
- [ ] Removal process completes successfully
- [ ] Orphaned packages are identified
- [ ] Confirmation dialogs appear before removal

### AUR Integration

- [ ] AUR packages can be searched
- [ ] AUR package information displays correctly
- [ ] AUR packages can be installed
- [ ] AUR packages can be updated
- [ ] Build process output is visible
- [ ] AUR package removal works

### Flatpak Integration

- [ ] A base-only installation does not install `flatpak` or
  `shelly-flatpak-backend` as a required dependency
- [ ] `shelly --help`, `shelly --version`, and completion generation work with
  no backend installed
- [ ] A direct Flatpak command explains that `shelly-flatpak-backend` and
  Flatpak must be installed
- [ ] `list-updates all` warns, skips Flatpak, and continues other backends when
  the backend is missing
- [ ] `upgrade all` silently skips Flatpak and continues other selected
  backends when the backend is missing
- [ ] `upgrade all` still warns for an incompatible Flatpak backend and reports
  a broken Flatpak backend as a failed upgrade step
- [ ] Backup warns and exports standard/AUR records without Flatpak records
  when the backend is missing
- [ ] Installing `shelly-flatpak-backend` enables Flatpak without rebuilding
  or reinstalling the base package
- [ ] An ABI-incompatible backend is rejected with an upgrade-together message
- [ ] Flatpak packages are listed separately
- [ ] Flatpak search works correctly
- [ ] Flatpak installation succeeds
- [ ] Flatpak updates work
- [ ] Flatpak removal works
- [ ] Status and percentage events reach both terminal and `--ui-mode`
- [ ] Cancelling an in-progress Flatpak transaction stops its native
  `GCancellable` and reports cancellation once

### Repository Management

- [ ] Repository list displays correctly
- [ ] Repository synchronization works
- [ ] Repository status indicators are accurate
- [ ] Custom repositories can be added (when implemented)

### UI/UX Elements

- [ ] All buttons are clickable and responsive
- [ ] Tooltips display helpful information
- [ ] Keyboard shortcuts work as expected
- [ ] Tab navigation works properly
- [ ] Theme/styling is consistent throughout
- [ ] Text is readable and properly sized
- [ ] Icons are clear and meaningful

### Error Handling

- [ ] Network errors are handled gracefully
- [ ] Permission errors show appropriate messages
- [ ] Invalid input is rejected with clear feedback
- [ ] Application doesn't crash on unexpected errors

### Screen reader navigation (#2001)

Structure can be checked without a reader running: `python3 scripts/check-a11y.py` reads the
AT-SPI tree of a UI instance started in a throwaway `HOME`. It cannot run in CI, where
`GTK_A11Y=none` switches the bridge off. What only a reader can tell you is whether the
structure is presented usefully, so run these with Orca on top of that.

Start Orca logging its own output, and reproduce first-run state the same way the script
does — `XDG_CONFIG_HOME` wins over `HOME`, so all three must point at the sandbox or the
real configuration is read and the wizard never appears:

```sh
rm -rf /tmp/a11yhome && mkdir -p /tmp/a11yhome
orca --replace --debug --debug-file /tmp/orca.log &
env HOME=/tmp/a11yhome XDG_CONFIG_HOME=/tmp/a11yhome/config XDG_DATA_HOME=/tmp/a11yhome/data \
  setsid Shelly.Ui.Gtk/zig-out/bin/Shelly_Ui_Gtk &
grep 'SPEECH OUTPUT:' /tmp/orca.log
```

Keys go to whatever window has focus, so use `wtype -k Tab` (a bare `wtype Tab` types the
literal word). Click the window first: one launched from a terminal keeps the keyboard in the
terminal, and then nothing at all is spoken and every key lands in your shell. This takes over
the session for the duration.

- [ ] **First-run wizard.** Focus starts on the page group, so entering the window speaks the
      lockout (`Shelly`, `Welcome to Shelly v3`, dialog, description) and the `Welcome to
      Shelly v3` group; `Tab` reaches `Next`. After `Next`, focus lands on `Select Your
      Sources`, and `Tab` reaches the first checkbox and speaks it, for example `AUR Arch User
      Repository community packages, check box not checked`. Focus must move on every page: on
      the first page it used to stay on `Next` forever, which is the original bug report.
- [ ] **Modal lockout.** A blocking screen is announced as a dialog, and closing it puts focus
      on the navigation button for the page in view rather than on a widget that has left the tree.
      Check it in both nav modes: only the rail or the top bar is visible at a time, and focus
      cannot land in the hidden one.
- [ ] **Transaction questions.** A plan/yes-no/provider/multi-select question over a
      transaction is announced as a modal dialog; focus lands on a control inside it and
      Tab does not reach the transaction page behind.
- [ ] **Sidebar.** Every entry names its page (`Package`, `AUR`, `Update`), including while the
      rail is collapsed, and the chevron says `Expand sidebar` or `Collapse sidebar` to match
      where it will take you. Repeat with navigation set to the top bar, where the same seven
      entries carry the same names and the chevron is absent.
- [ ] **Settings.** Tab reaches each switch with its row's text, and its state with the
      `INS`/`DEL` prefix (`INS S switch on`). Nine switches are on the General page, two under
      Look and Feel, four under Advanced, and one more in the wizard.
- [ ] **Selection cells.** Tab into the package table and confirm the check box for a row says
      that row's package name, not `check box` — cells are reused, so a stale name is a regression.
- [ ] **Column headers.** Reaching the selection column's header speaks `Select`, not silence.
- [ ] **Searching.** Type a filter that matches nothing: `No matching packages found` is spoken
      while focus stays in the entry. The flatpak list behaves the same way.
- [ ] **A transaction.** Row progress and status changes arrive as speech even though nothing
      takes focus, and a bar's value reads as a percentage rather than a raw number.
- [ ] **Decorative icons** add nothing to the tree, while flagged rows (`Flagged out of date`,
      `Installed`, `Verified`) name the meaning the colour carries.
- [ ] Nothing repeats: entering a page should not announce the same text twice in a row.
- [ ] Keyboard traversal is undamaged; browse mode follows focus.

## CLI Testing (Shelly-CLI)

### Basic Commands

- [ ] `shelly --help` displays help information
- [ ] `shelly --version` shows correct version
- [ ] Command syntax errors show helpful messages
- [ ] Running `shelly` with no arguments still displays and confirms the combined upgrade plan
- [ ] `shelly firefox` searches standard repositories and the AUR, while recognized commands and shortcodes retain their
      normal behavior
- [ ] Bare-value results count down toward `1`, with the closest match displayed last as `1` and selected by Enter
- [ ] Entering `0` cancels SearchInstall without starting a transaction
- [ ] Selecting a standard or AUR result enters the corresponding normal install workflow

### Package Operations

- [ ] `shelly search <package>` returns results
- [ ] `shelly install <package>` installs successfully
- [ ] `shelly remove <package>` removes successfully
- [ ] `shelly update` updates all packages
- [ ] `shelly info <package>` shows package details

### Removal Confirmation (#1845)

Use disposable packages in a VM/container with an unused dependency and an
unused optional dependency; keep another optional dependency required by a
separate installed package.

- [ ] `shelly -Rso <package>` lists the complete removal set, versions, and
  total removed size before `Proceed with package removal? (Y/n)`.
- [ ] The unused dependencies appear; the dependency still required elsewhere
  stays installed and does not appear in the removal plan.
- [ ] `n`, Ctrl-D/EOF, and Ctrl-C cancel without removing packages or associated
  configuration. A subsequent transaction can acquire the database lock.
- [ ] Enter and `y` remove the displayed packages.
- [ ] `shelly remove standard --opt-deps <package>` behaves identically.
- [ ] `-n`/`--no-confirm` displays the plan and removes packages without prompting.
- [ ] AUR removal confirms before removal and cache cleanup; declining preserves
  both. GTK removal shows the plan and honors accept/cancel.
- [ ] `purify` and automatic build-dependency cleanup retain their existing
  approval flow without a second removal prompt.

Automated coverage: `(cd Shelly.PackageManager && zig build alpm-removal-test)`
and `(cd Shelly.Cli.Zig && zig build test)`. Run the focused removal target as
root in the disposable environment to exercise DB-only commits; those cases
are skipped when unprivileged.

### Repository Operations

- [ ] `shelly sync` synchronizes repositories
- [ ] Repository refresh works correctly
- [ ] Database updates complete successfully

### AUR Commands

- [ ] AUR search works from CLI
- [ ] AUR installation works from CLI
- [ ] AUR updates work from CLI

### Custom AUR Base URL (Atoll Compatibility)

- [ ] Configure custom base URL: `shelly config set AurUrl https://atoll.seafoam-labs.org`
- [ ] Verify RPC search and package info queries against the configured base
- [ ] Verify `shelly search aur --pkgbuild <pkg>` retrieves `PKGBUILD` via Git checkout instead of cgit
- [ ] Install normal package and split package from the custom base
- [ ] Verify AUR dependency and provider resolution work against custom base
- [ ] Verify list, list-updates, update, remove, and upgrade operations work with custom base
- [ ] Verify aggregate commands (`upgrade all`, `list-updates all`) use custom base for their AUR branch
- [ ] Verify elevated operations still use the invoking user's `AurUrl` setting
- [ ] Verify `--aur-url` overrides the persistent `AurUrl` setting per command
- [ ] Switch back to official base (`shelly config set AurUrl https://aur.archlinux.org`) and verify checkout origin replacement safeguard

### Sandboxed AUR Builds (Landlock)
Requires a kernel with Landlock enabled (check `cat /sys/kernel/security/lsm`).
- [ ] `shelly build --makesrcinfo --reviewed PKGBUILD > .SRCINFO` matches
  `makepkg --printsrcinfo` for PKGBUILDs without `pkgver()`, including
  split-package and architecture-specific fields
- [ ] `--makesrcinfo` writes progress/review output to stderr and only SRCINFO
  to stdout
- [ ] With `pkgver()`, `--makesrcinfo` acquires and validates sources, runs
  `verify()` (unless `--noverify`), `prepare()`, and `pkgver()`, updates the
  selected PKGBUILD, and emits the refreshed version and split metadata
- [ ] Changed versions reset `pkgrel` to `1`; unchanged versions preserve it;
  invalid versions and unwritable PKGBUILDs fail without emitting SRCINFO
- [ ] Without `pkgver()`, `--makesrcinfo` does not acquire sources or run
  lifecycle functions
- [ ] `--makesrcinfo` never runs `build()`, `check()`, or package functions,
  creates no package artifacts, and preserves existing `src/` and `pkg/` trees
- [ ] `--makesrcinfo` honors configured source/build destinations, cleans up
  temporary work directories on success and failure, and reports missing
  preparation tools or failed source verification on stderr
- [ ] A split PKGBUILD that conditionally appends an enabled member to
  `pkgname` builds that member when no `--package` selection is supplied
- [ ] `shelly build --package <dynamic-member> PKGBUILD` builds only that
  enabled member and rejects it when its condition evaluates false
- [ ] With `[sandbox] enabled = true` in `shellybuild.conf`, a PKGBUILD whose
  `build()` runs `ls "$HOME"` fails that listing with "Permission denied" in
  the step output while the build itself completes
- [ ] The same PKGBUILD lists `$HOME` normally with the sandbox disabled
- [ ] A step reading a file outside the allow-list (for example
  `cat "$HOME/.ssh/id_rsa"`) is denied
- [ ] Steps still have working `/tmp`, `/proc`, `/usr`, and `/etc` access
  (`nproc`, redirects to `/dev/null`, and compiler invocations succeed)
- [ ] Package signing still works with the sandbox enabled
- [ ] On a kernel without Landlock, an enabled sandbox fails the build before
  the first step instead of running unprotected
- [ ] A build that needs extra user paths succeeds after adding them to
  `[sandbox] extra_read` / `extra_write`
- [ ] A failing sandboxed step leaves a `[sandbox]` hint line in its build log

### Build Installation (`shelly build --install`)

These install into the system package database; use a disposable package or
machine.

- [ ] `shelly build -s -l PKGBUILD` (or `shelly -Asl PKGBUILD`) synchronizes
  build dependencies, builds, and then installs the packages, mirroring
  `makepkg -si`
- [ ] A split PKGBUILD whose members depend on each other installs every member
  in one transaction, both through `shelly build --install` and through
  `shelly install standard <archive>...`
- [ ] `shelly build --install PKGBUILD` requests administrator credentials
  before the build, builds unprivileged as the invoking user, and installs
  from the elevated coordinator after the build
- [ ] `shelly build -i --install PKGBUILD` installs the exported artifacts from
  the root coordinator; the guest never attempts a host install
- [ ] `shelly build -si PKGBUILD` is rejected as an unrecognized argument
  (short options do not cluster); `-s -i` means sync plus isolated and `-s -l`
  means sync plus install
- [ ] `--install` with `--json`, `--ui-mode`, `--review-only`, or `--makesrcinfo`
  exits `2` with "Cannot combine --install with ..." before building
- [ ] In `shelly build -s --install`, a runtime dependency of the built package
  that dependency synchronization installed survives the post-build cleanup;
  the cleanup reports "Could not remove build dependencies" instead of
  removing it
- [ ] A forced install failure (for example a deliberate conflict) shows the
  build output plus the install failure, exits non-zero, and does not report
  "Could not build the requested package"

### Keyring Management

- [ ] `shelly keyring init` initializes keyring
- [ ] `shelly keyring populate` populates keys
- [ ] Keyring operations complete without errors

### Output Formatting

- [ ] CLI output is properly formatted
- [ ] Colors/markup display correctly in terminal
- [ ] Progress indicators work
- [ ] Error messages are clear and actionable
- [ ] Verbose mode provides additional details

### UI Mode Integration

- [ ] CLI can be called from UI successfully
- [ ] Output is properly captured and displayed in UI
- [ ] Error codes are correctly propagated

### Shell Completions

- [ ] `shelly utility --completions bash|fish|zsh` writes each script
- [ ] Shortcode tokens expand in a live shell (`shelly -Sa<tab>` offers
  `-Sap` and `-Sad`; `shelly -N<tab>` offers `-N` and `-Na`)
- [ ] Options complete after a shortcode (`shelly -U -<tab>` offers the
  combined-upgrade options; `shelly -B -<tab>` offers the backup options)

**Note:** isolate the generated script from completions installed by an
older package build before live-testing it. Fish lazily loads every
`shelly.fish` found on `fish_complete_path` on the first completion request,
so a stale `/usr/share/fish/vendor_completions.d/shelly.fish` mixes silently
with the script under test and produces confusing candidates. Point
`fish_complete_path` at an empty directory while testing (or reinstall the
package first); for bash and zsh use a clean shell, and regenerate
`~/.zcompdump` if zsh keeps serving stale entries.

## Installation & Deployment

### PKGBUILD Installation

- [ ] `makepkg -si` builds and installs successfully
- [ ] `shelly` and `shelly-flatpak-backend` can be packaged and installed
  independently
- [ ] `/usr/lib/shelly/libshelly-flatpak-backend.so.1` belongs only to the
  backend package
- [ ] `readelf -d /usr/bin/shelly` has no `libflatpak.so.0` or
  `libostree-1.so.1` `NEEDED` entry
- [ ] The backend has SONAME `libshelly-flatpak-backend.so.1` and a
  `libflatpak.so.0` `NEEDED` entry
- [ ] All dependencies are correctly specified
- [ ] Post-install scripts execute properly
- [ ] Files are installed to correct locations

### Web Installer

- [ ] Web install script downloads correctly
- [ ] Installation completes without errors
- [ ] All components are installed
- [ ] Desktop entries are created

### AUR Installation

- [ ] Package builds via yay/paru
- [ ] All dependencies resolve correctly
- [ ] Installation completes successfully

### Uninstallation

- [ ] Uninstall script removes all components
- [ ] Configuration files are handled appropriately
- [ ] No orphaned files remain

## System Integration

### Permissions

- [ ] Root/sudo operations work correctly
- [ ] Permission errors are handled gracefully
- [ ] User is prompted for elevation when needed
- [ ] With only a stale `~/.cache/Shelly/db/db.lck` present, `shelly utility
  --repair-db` runs without an elevation prompt, reports both the configured
  database lock path and the cache lock path, removes the cache lock, and a
  following `shelly -P` succeeds; a present system `db.lck` still elevates
- [ ] `zig build --build-file Shelly.Cli.Zig/build.zig isolated-build-test`
  passes under umasks `0022`, `0007`, `0027`, and `0077`, preserving reviewed
  file modes, guest traversal permissions, readable configuration, and the
  private host operation boundary
- [ ] From an authenticated normal-user sudo session,
  `Shelly.Cli.Zig/scripts/test-isolated-build.sh` passes all four coordinator
  umasks through real nspawn, checks UID/GID 1000 and guest configuration,
  exports artifacts to the invoking user, and removes operation roots;
  exit `77` means skipped, not passed
- [ ] Build the pinned endcord PKGBUILD with `--isolated` using the rebuilt
  CLI under coordinator umasks `0022` and `0077`; validate the exported
  archives without installing them and record the recipe revision/source hash
- [ ] `Shelly.Cli.Zig/scripts/test-elevation-cancellation.sh` passes without
  privileges for both SIGINT and SIGTERM
- [ ] From a normal user session with a working elevator,
  `Shelly.Cli.Zig/scripts/test-isolated-cancellation.sh` exits successfully and
  leaves neither nspawn descendants nor an isolated operation directory

### File System

- [ ] Package cache is managed correctly
- [ ] Temporary files are cleaned up
- [ ] Configuration files are preserved on update

### System State

- [ ] System package database remains consistent
- [ ] No conflicts with pacman operations
- [ ] Lock files are handled correctly

### Desktop Integration

- [ ] Desktop file launches application
- [ ] Application appears in application menu
- [ ] File associations work (if applicable)
- [ ] System notifications display correctly

## Performance Testing

### Responsiveness

- [ ] UI remains responsive during operations
- [ ] Large package lists load quickly
- [ ] Search results appear promptly
- [ ] No UI freezing during background operations

### Resource Usage

- [ ] Memory usage is reasonable
- [ ] CPU usage is acceptable during operations
- [ ] Disk I/O is efficient
- [ ] Network bandwidth usage is appropriate

## Cross-Platform Testing (Arch-based distros)

### Arch Linux

- [ ] All features work on vanilla Arch
- [ ] Integration with pacman is seamless

### Manjaro

- [ ] Compatible with Manjaro repositories
- [ ] Manjaro-specific packages work

### EndeavourOS

- [ ] Works with EndeavourOS setup
- [ ] No conflicts with EndeavourOS tools

### Other Arch-based

- [ ] Test on other Arch derivatives as available

## Regression Testing

### After Updates

- [ ] Previously working features still work
- [ ] No new crashes or errors introduced
- [ ] Performance hasn't degraded
- [ ] UI/UX remains consistent

## Notes

- Date of last full manual test: _____________
- Tester: _____________
- Version tested: _____________
- Issues found: _____________

## Known Issues

Document any known issues that are being tracked:

1.
2.
3.

## Native build PATH (issue #1931)

- [ ] Run a minimal reviewed PKGBUILD that launches an intentionally missing
  executable using Rust `Command::spawn`. With an inaccessible temporary
  directory appended to the invoking shell's PATH, confirm the build sees only
  the configured build PATH and the lookup returns `NotFound`, not
  `PermissionDenied`. Restore the temporary directory's permissions afterward.
- [ ] Repeat through a GUI AUR operation launched with pkexec and through CLI
  dependency synchronization. Capture the non-root build PATH; it must not
  contain the elevated coordinator's private directories.
- [ ] Put a custom tool in an absolute directory named in `[build] extra_path`.
  Confirm metadata review, `--makesrcinfo`, lifecycle functions, and native
  packaging helpers can use it, with configured tools preceding system tools.
- [ ] Check system/user overrides and `extra_path = []`. A configured missing,
  non-directory, or inaccessible entry must report its path before PKGBUILD
  execution. Confirm Perl tools and ccache/distcc precedence remain correct.
- [ ] With Landlock enabled, confirm PATH additions alone do not grant access
  outside the sandbox allow-list; add explicit sandbox grants and retry.
- [ ] In an isolated build, confirm extra directories are interpreted inside
  the guest; host-only directories must produce a clear error, without mounts.
- [ ] Rebuild `scx-scheds-git` through the GUI on the affected system and verify
  the intentionally missing formatter no longer causes errno 13.

## Explicit build environment

- [ ] Configure `[build] env = { JAVA_HOME = "/opt/test-java" }` and use a
  reviewed PKGBUILD that reads it in metadata, prepare/build/check/package.
  Confirm consistent values through direct builds, `--makesrcinfo`, CLI AUR
  installs, and a GUI AUR operation. Confirm the elevated coordinator's
  environment and command line contain no configured assignments.
- [ ] Check `[build.env]` syntax, user replacement of the system table, omitted
  user configuration, and `env = {}`. Empty strings must remain set and empty.
  Values containing spaces, Unicode, `$HOME`, `~`, and `$(...)` must stay literal.
- [ ] Override `LANG` / `LC_ALL` explicitly, then remove those assignments and
  verify inherited locale settings and the elevated UTF-8 fallback still work.
- [ ] Configure a reserved variable such as `PATH`, `CFLAGS`, or `BASH_ENV`, an
  invalid name, or a non-string value. Confirm failure before PKGBUILD execution,
  with the variable name in the diagnostic and its value absent.
- [ ] Repeat with Landlock enabled and with `shelly build --isolated`. Confirm
  configured values reach build steps, paths refer to the guest in isolated
  mode, and assignments grant no filesystem access or host mounts.

## Recommended packages batch installation (#1774)

- [ ] Open Recommended, tick the check boxes of several not-installed packages across different
  categories, and verify the `N Selected` count, the Clear selection button, and the
  Install Selected button update as the selection changes.
- [ ] Start Install Selected and verify a single transaction appears listing every selected
  package as a row with one authorization prompt. After it completes, installed cards show the
  installed state and the selection is emptied.
- [ ] Verify installed cards show no check box and keep their remove button, and that the
  per-card single install button still installs on its own.
- [ ] With a selection active, press refresh and verify checks survive the rebuild and any
  package installed in the meantime is dropped from the selection and the count.
- [ ] Use Clear selection and verify every card unticks, the label returns to `0 Selected`,
  and Install Selected becomes insensitive.
- [ ] Select packages, navigate to another page and back; verify the selection resets with the
  page and the action bar shows `0 Selected`.
- [ ] Cancel the authorization prompt for a batch install and verify the selection is preserved
  for a retry; verify a failed batch keeps unfinished packages selected.

## Post-upgrade service restarts

- [ ] With `RestartPolicy` unset, upgrade a package whose library is mapped by a
  running service (for example `systemd-libs`). Confirm safe active units are
  restarted with `systemctl try-restart`, stopped and oneshot units are not
  started, session-critical units are reported instead of restarted, and the
  update prints `[RESTARTED]service:<unit>` or
  `[RESTART_REQUIRED]service:<unit>|<reason>` accordingly.
- [ ] Repeat with `[options] RestartPolicy = report` or
  `shelly upgrade standard --restart-services=false`. Confirm every affected
  unit is reported and no unit is restarted.
- [ ] From a graphical session, upgrade `systemd-libs` and confirm
  `dbus-broker.service`, `systemd-logind.service`, and the display manager are
  not restarted and the session survives.
- [ ] On Plasma Login Manager (`plasmalogin.service`, aliased
  `display-manager.service`), upgrade a mapped library such as Qt 6 or Mesa and
  confirm `[RESTART_REQUIRED]service:plasmalogin.service|session-critical`, no
  `systemctl try-restart plasmalogin.service`, and the session survives.
- [ ] Confirm a stale user manager or user bus reports
  `[RESTART_REQUIRED]session` rather than a reboot, and that a missing running
  kernel module directory or stale system manager still reports
  `[RESTART_REQUIRED]reboot`.
- [ ] Upgrade unrelated packages after a previous upgrade left a service stale;
  confirm the stale service is not restarted again because its libraries did not
  change in the current transaction.
- [ ] With restarts enabled, run `shelly upgrade all` so the ALPM transaction
  replaces a library mapped by a safe unit and the AUR phase follows; confirm
  no `systemctl try-restart` runs while AUR, Flatpak, or AppImage phases are
  still in progress, and that `[RESTARTED]service:<unit>` and
  `[RESTART_REQUIRED]service:<unit>|<reason>` appear only after the last
  backend finishes, including when a later backend fails.

## Pearl-style default theme (docs/pearl-redesign)

- [ ] With a config lacking `ThemeMode` (or `ThemeMode: shelly`), the window opens with the
  built-in theme: rounded window with outline, brand headerbar with circular window buttons,
  accent-filled selection pill, card toolbars, large page headings.
- [ ] Settings → Look & Feel → Theme = "System colors" keeps the built-in design (brand
  headerbar, page headings, sidebar group labels, spacing) and switches live to the desktop's
  GTK 4 colors. Switching back to "Shelly" restores the Shelly palette without a restart.
- [ ] Color variant Dark/Light applies live in Shelly mode; "Follow system" tracks the
  desktop dark preference (flip the desktop color scheme while Shelly is open and verify the
  sheet swaps without a restart).
- [ ] The Color variant row hides while Theme = "System colors" and returns on switching back
  to "Shelly" with the previous selection intact; the row is already hidden on first open when
  the config has `ThemeMode: system`. System colors take dark or light from the desktop colors
  regardless of the stored variant: Shelly(Dark) → System colors on a light desktop renders
  light, and switching back to Shelly restores Dark.
- [ ] The Shelly color variant persists between reboots: set Shelly + Dark, switch to System colors,
  restart Shelly (it still follows the desktop), then switch back to Shelly and Dark is restored;
  the config's `ThemeVariant` is unchanged by the mode round-trip.
- [ ] Collapse the sidebar with the chevron: group labels hide while collapsed and return when
  expanded; the selection pill tracks the active page in sidebar and topbar modes.
- [ ] Topbar navigation mode renders the themed bar, pills and selected state.
- [ ] Utilities and Settings appear under SYSTEM in the sidebar (and as topbar items in
  topbar mode), navigate like other pages, and track the selected pill; no main-menu
  popover remains in either nav mode.
- [ ] Welcome lockout, polkit warning, confirm/plan dialogs and success/error/warning toasts
  stay legible in both variants; transaction terminal output stays readable.
- [ ] `shelly config set ThemeMode system` is honored at next start; corrupt or missing keys
  fall back to the defaults without crashing.
- [ ] Keyboard-only focus shows the 2px accent outline on buttons, entries and switches in the
  built-in theme; screen reader names for nav buttons and window controls are unchanged.
- [ ] Selected cards/rows in the Package grid and list, AUR, search and Flatpak views use the
  Pearl selection tint and accent focus outline in both variants (no base-theme blue selection
  fill or focus ring); hovering a selected card/row keeps the tint.
- [ ] Otherwise borderless buttons (flat, suggested/destructive, window controls, nav pills,
  chips, checked stack switcher, popover rows) carry a 1px hairline in both variants that
  strengthens on hover/checked; button sizes match the previous build.
- [ ] List-view column headers render as one flat strip with a hairline underneath (not a pill
  per column) in both variants, and each title sits over its column's values.
- [ ] At 200% scale / large text, headings, cards and the settings rows do not clip.
- [ ] On a desktop that installs a fixed dark GTK override at user priority (e.g. Pearl's
  matugen palette), the light variant still shows dark-on-light row labels and surfaces;
  switching to System colors applies that palette's colors to the built-in design.
- [ ] With the desktop set to dark, `Follow system` opens dark without touching gsettings
  (portal-driven `gtk-interface-color-scheme` on GTK >= 4.23).
- [ ] Round-trip Theme Shelly → System colors → Shelly several times (also with dialogs or
  popovers open): no crash, and the brand headerbar with circular window controls returns
  each time (headerbar is kept alive across titlebar swaps).
- [ ] Settings → Look & Feel → Use System Title Bar on, then restart Shelly: the brand
  headerbar is gone. On KDE Plasma or Hyprland the compositor draws the title bar (Hyprland
  without decorations or a bar plugin shows none); on GNOME GTK's default header bar appears
  with the desktop's button layout. Toggling the switch leaves the open window unchanged,
  switching it off and restarting brings the brand headerbar back, and changing Theme or
  Color variant leaves the choice in place. On KDE Plasma or Hyprland the main window with
  the setting on, and the PKGBUILD review and preview windows always, show only the
  compositor's corner rounding, with no second rounding inside it.
- [ ] Settings → Look & Feel → Rounded Window Corners off: with Shelly's own title bar the
  main window turns square at once, without a restart, and PKGBUILD review and preview
  windows opened afterwards are square too. Switching it on rounds the main window again.
  With the setting on, maximizing, going fullscreen or tiling (KDE Plasma quick tile, GNOME
  half-screen) squares the corners, and restoring the window rounds them again.
- [ ] Neither mode loads the desktop GTK theme's widget styles: set any third-party,
  dark-only or high-contrast GTK theme (user or system priority) and the built-in design
  still renders exactly as authored. Shelly mode shows no foreign colors in any widget.
- [ ] With the desktop `gtk-theme` changed externally while Shelly is open, both modes keep
  the pinned built-in design.
- [ ] System colors on Plasma: with Breeze or another Plasma color scheme applied, Shelly
  keeps its design and uses the scheme's window, text, view, header and selection colors
  (read from `~/.config/gtk-4.0/colors.css`). Changing the Plasma color scheme while Shelly
  is open updates Shelly within a second.
- [ ] System colors with a palette generator (matugen, Noctalia, or similar) that writes
  libadwaita names to `~/.config/gtk-4.0/`: Shelly uses those colors, including the accent,
  and follows regenerated palettes live.
- [ ] System colors with an installed GTK 4 theme (adw-gtk3 or similar) and no user GTK 4
  colors: Shelly keeps its design and uses the theme's colors for the desktop's dark or
  light preference, with the portal accent over the theme's. With Plasma colors in
  `~/.config/gtk-4.0/colors.css` as well, the Plasma colors win. Picking another GTK theme
  while Shelly is open updates Shelly within a second, unless `GTK_THEME` is set.
- [ ] System colors with GTK's built-in theme and no user GTK 4 colors: Shelly keeps the
  Shelly palette for the desktop's dark or light preference, using the portal accent color
  when the desktop sets one.
- [ ] System colors with GTK's built-in theme and a user `gtk.css` that sets only
  `accent_bg_color`: Shelly keeps the Shelly palette and uses that accent instead of the
  portal accent.
- [ ] System colors with unreadable desktop colors (text and background too close): Shelly
  keeps the Shelly palette for the desktop's dark or light preference and logs a warning.

## Updates page redesign (docs/updates-redesign)

- [ ] Updates page opens with the Pearl page heading ("Updates") and subtitle; with
  System colors the heading keeps the same layout in the desktop's colors.
- [ ] Source filters render as chips with per-source counts; toggling a chip filters
  the list and recomputes "N of M updates included", the total download size and the
  Upgrade button label ("Upgrade All" vs "Upgrade Selected (n)").
- [ ] Per-row include checkboxes appear only on AUR and Flatpak rows; System rows have
  none and are always included while the System source is enabled (all-or-nothing
  native upgrades). With System disabled and every AUR/Flatpak row unchecked, Upgrade
  starts no transaction.
- [ ] AUR/Flatpak row checkboxes survive scrolling (list recycling): scroll a long update
  list up and down and verify checked state matches the summary count; System rows never
  show a checkbox after recycling.
- [ ] Upgrade with a mix of System/AUR/Flatpak updates: the transaction page shows the
  overall progress card on top (phase title, percent, bar, bytes/speed/ETA meta and
  Download → Install phase chips) with compact per-package rows underneath.
- [ ] During database sync the overall bar pulses (indeterminate); once package
  downloads start it becomes determinate and never moves backwards, even with
  out-of-order or duplicate progress events.
- [ ] Downloading rows show a thin bar plus percent; building (AUR) rows pulse with a
  stage pill; pending rows are dimmed with a Pending pill; finished rows show result
  pills (Upgraded/Installed/Updated) and no bar.
- [ ] Terminal output is collapsed by default; "Toggle output" reveals and re-hides it
  without losing lines, and progress lines still rewrite in place.
- [ ] Plan/provider/pkgbuild/yes-no questions still appear over a dimmed transaction
  and can be answered; the overall card keeps updating behind the question layer.
- [ ] Opening a plan/provider/multi-select/yes-no question moves focus into the question
  (a button, dropdown, or first option). Tab and Shift+Tab cycle only through that
  question's controls; focus never reaches the transaction header, rows or terminal,
  and the page behind does not accept pointer clicks. Answering restores focus to the
  transaction page.
- [ ] Successful transaction: overall card turns success-tinted at 100% with both
  phase chips done, meta reads "N of N packages processed", Done closes the lockout
  and the Updates page reloads to "Your system is up to date".
- [ ] Failed transaction (e.g. an AUR build failure): overall bar freezes below 100%
  in error tint, the failed row keeps a Failed pill, completed rows keep their
  success pills, and the Install phase chip shows the error state.
- [ ] Cancelled transaction: overall card shows the warning tint and Cancelled title;
  unfinished rows read Cancelled/Not processed as before.
- [ ] Flatpak-only and AppImage transactions drive the overall bar through their
  aggregate percentage rows without per-package byte data.
- [ ] System colors: overall card, chips, compact rows and pills keep the Pearl geometry
  in the desktop's colors; dark and light desktop palettes both stay legible.
- [ ] Screen reader: the overall bar announces "Overall progress" with value changes;
  per-row bars keep their package-name accessible names and status descriptions.
- [ ] At 200% scale / large text the overall card meta wraps and compact rows ellipsize
  instead of clipping; long package names do not push the status pills off-row.
- [ ] Immediately after a completed upgrade (while the tray is still refreshing its
  own update check), the Updates page reload recovers via retry instead of showing
  "Could not check for updates."; a genuinely broken check (e.g. missing CLI) still
  shows the error page without retry delays.

## Firmware page (#763)

Requires `fwupd` (installed on demand by the enablement flow; never a hard
dependency). Safe install testing uses the fwupd test plugin; set it up once
via `docs/fwupd-emulation-testing.md` (fake Integrated Webcam, local cabinets,
`[test]` knobs). Never flash real hardware you cannot afford to brick, and
click "Restart later" unless the session is sacrificial.

- [ ] Welcome screen: the Firmware checkbox installs fwupd through the normal
  privileged transaction (no-op when already installed) and reveals the
  Firmware nav entry; Settings "Enable Firmware" toggles the page on/off
  (packages stay installed when toggled off).
- [ ] `shelly-ui --page firmware` navigates on a cold start and on a running
  instance; a disabled or excluded build logs the friendly unavailable-page
  warning instead.
- [ ] Device list shows updatable devices with upgrade badges and
  upgrades-first order; selecting a device shows versions (current/minimum/
  latest), vendor, flags, GUIDs and the release list with Update / Downgrade /
  Reinstall buttons per classification; blocked releases are disabled with a
  reason.
- [ ] Upgrade on the fake webcam: confirm dialog names the device and version,
  warns the device will be unavailable, shows download size and estimated
  install time; progress shows "Downloading… x%" for remote payloads, then the
  daemon flash percentage with status text; a mid-write DeviceRequest appears
  as an OK-only dialog; the reboot prompt offers Restart now / Restart later
  and "later" leaves the system untouched.
- [ ] Downgrade wording and `allow-older` path: downgrades challenge polkit
  even for trusted payloads; cancelling the authentication dialog shows the
  friendly "Failed to get authentication" note and changes nothing. Signed
  upgrades from an active local session install without a polkit prompt.
- [ ] Reinstall wording for the current version; the LVFS release exercises the
  HTTPS download, checksum verification and cache reuse under
  `~/.cache/shelly/fwupd/<host>/`; a cached valid payload is reused without a
  download.
- [ ] Cancelling the confirm dialog aborts before any download; navigating away
  mid-download does not crash or block the page when returning.
- [ ] Check Again refreshes metadata (manual presses bypass the 24 h throttle
  and always re-check devices); with a fresh catalog the refresh is fast
  (signature skip). Backdate `~/.cache/shelly/fwupd/last_refresh` by >24 h and
  reload to see the stale-metadata banner; a successful refresh clears it.
- [ ] Transient daemon: `fwupdmgr quit` (or the daemon's idle exit) shows
  "The firmware service stopped. Use Check Again to reconnect." while the last
  list stays browsable; Check Again re-activates the daemon, reloads and hides
  the banner. The button must remain clickable while the banner is up.
- [ ] Battery banner appears when the daemon reports BatteryLevel below
  BatteryThreshold and tracks property changes live; devices with Problems
  show the reason text and disabled install buttons. (Live low-battery spoof
  needs root; the decision logic is unit-tested.)
- [ ] FDE gate (device with AFFECTS_FDE) and branch warning (alternate branch)
  appear before install; the FDE confirm stays disabled until the recovery-key
  checkbox is ticked. Only exercisable with emulation or real hardware that
  sets those flags.
- [ ] `-Dexclude-fwupd=true` builds without the Firmware page, settings row and
  deep-link target; default builds are unaffected.
