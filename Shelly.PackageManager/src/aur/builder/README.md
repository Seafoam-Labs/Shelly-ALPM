# AUR Package Builder

Shelly's standalone AUR build engine. It builds packages directly from
PKGBUILDs **without makepkg**: PKGBUILD lifecycle functions run as ordinary
bash child processes of a **non-root** builder, and package archives are
written by Shelly's own archive writer. The engine is split into focused
modules so each stage of the pipeline can be reviewed and tested on its own.

## Build lifecycle at a glance

```
                preparePkgbuildReview (pkgbuild_review.zig)
                  digest PKGBUILD + reviewed files
                              │
PackageBuilder.runWithOperation (builder.zig)
  1. re-check the reviewed digest            (runWithOperation)
  2. validate build directories              (steps.zig)
  3. open the build log                      (steps.zig)
  4. buildPackage:
     a. sandbox-evaluate deferred metadata   (steps.zig)
        select the final split members,
        and re-review discovered local files (pkgbuild_review.zig)
     b. validate package-function shape      (builder.zig)
     c. acquire + verify + extract sources   (sources.zig)
     d. run prepare/pkgver/build/check steps (steps.zig)
     e. per package: run package() if present,
        assemble + sign the archive          (package_file.zig)
```

`PackageBuilder` (in `builder.zig`) is the orchestrator. It owns package-set
selection, review sequencing, and evaluated-build lifetime; focused pipeline
stages are delegated to sibling modules and passed the builder as
`self: *PackageBuilder` for access to configuration, IO, and the active
operation/log. `writeSrcinfoWithOperation` shares the reviewed sandboxed
metadata-evaluation stage. If the evaluated PKGBUILD defines `pkgver()`, it
shares the source acquisition, integrity verification, `verify()` (unless
disabled), `prepare()`, and version-update pipeline with normal builds. It then
serializes refreshed SRCINFO through `aur/srcinfo.zig`, including split-package
fields that depend on the new version. It never runs `build()`, `check()`, or
package functions. Without `pkgver()`, sources and lifecycle functions are
skipped.

AUR dependency planning uses `writeDependencySrcinfoWithOperation`, transported
as `build --makesrcinfo --metadata-only` by the CLI. It performs the same reviewed,
sandboxed top-level evaluation and split-package metadata serialization, but
never acquires sources, invokes lifecycle functions, or updates the PKGBUILD.
This lets the coordinator discover and install build dependencies before
`prepare()` needs them, including for recursive AUR dependencies. Metadata-only
planning rejects any change to reviewed inputs; it cannot reconcile a version
edit into the approval. Normal builds prepare sources and update `pkgver()`
after dependency installation, refreshing the metadata used for the artifacts.

Unlike `makepkg --printsrcinfo`, `shelly build --makesrcinfo` can download sources
and update the selected PKGBUILD's version and release. Preparation tools must
already be available. The CLI uses a temporary work directory and the configured
source cache, preserving existing build trees and removing temporary work on
success or failure. Progress goes to stderr; stdout contains only complete
SRCINFO after successful preparation. Invalid versions or failed writeback
produce no SRCINFO; an unwritable PKGBUILD is an error in this mode.

`shelly build --updpkgsums` stages a copy of the PKGBUILD, updates checksums,
and invokes the same native metadata path used by `--makesrcinfo`. It retains
architecture-specific source arrays, existing algorithms, and explicit `SKIP`
entries, with SHA-256 as the default. Checksum acquisition skips old integrity
checks and extraction. Git sources whose every selected digest is `SKIP` (or
moving) are not acquired: a `git ls-remote` probe validates branch/tag existence
without object transfer, while skipped commit pins are not existence-checked
(`ls-remote` cannot see raw commits). If `pkgver()` exists, normal source
verification and preparation run against the updated sums, followed by a second
checksum update for the final version's sources; that pass prepares every
source, including skipped ones. `build()`, `check()`, and package functions do
not run. Newly selected local sources can be hashed after a version change;
automation using `--review-digest` still rejects changes to the reviewed file set.

`checksum_update.zig` edits standalone top-level checksum arrays, including
multiline and appended declarations. It preserves unrelated shell text and
rejects conditional or otherwise ambiguous assignments. Supported algorithms
are MD5, SHA-1, SHA-224/256/384/512, and BLAKE2b-512; `cksums` is rejected.
Sources with different locations must use distinct cache filenames, including
across architecture groups, to avoid hashing another architecture's payload.
`metadata_update.zig` snapshots both destinations, verifies them before
publication, and preserves file modes and symlink targets. Each replacement
uses a same-directory temporary file and rename. Failure to publish SRCINFO
rolls back PKGBUILD; a rollback failure retains and reports a recovery file.
Two renames are not a single filesystem transaction: abrupt process termination
between them can leave a mismatched pair. Rerunning the command repairs it.

Single-package PKGBUILDs without lifecycle functions are valid metapackages.
They still undergo reviewed, sandboxed metadata evaluation and produce an
archive containing package metadata and dependencies with an empty payload.
As with makepkg, a `build()` function requires a package function, and split
packages require a package function for every member.

Bare `*.so` entries in `provides` and `depends` are versioned from the packaged
payload when `.PKGINFO` is written (`soname.zig`), reproducing makepkg's
libprovides/libdepends step so versioned soname dependencies such as
`libfprint-2.so=2-64` can be satisfied by the libraries a package ships.
Provides gain `=<soname version>-<32|64>` from the `DT_SONAME` of matching
regular files (symlinks are not scanned); depends gain the versions packaged
user-executable files require through `DT_NEEDED`. Already-versioned entries,
`prefix:name` entries, and unresolvable bare entries pass through unchanged;
unresolvable entries emit makepkg's warnings without failing the build.

Each metadata evaluation sources the base PKGBUILD in a fresh Bash environment
with the configured build flags and makepkg directory/architecture context.
`SRCDEST` is exported from the resolved source destination for both metadata
evaluation and lifecycle subprocesses; the sandbox grants that cache read/write
access even when it is separate from the build tree.
Previously evaluated declarations are never used as input. Names recognized by
the static parser are tracked without assigning them, so the snapshot preserves
unchanged values and explicit unsets as well as shell-created state. This keeps
final review and the subsequent build consistent across repeated evaluations.

The same evaluation captures Bash function definitions with `declare -f`,
including functions generated by `eval`, redefinitions, and generated helpers.
This authoritative snapshot supplies package-function validation, split SRCINFO
fields, and lifecycle execution; functions removed with `unset -f` remain
absent. Capture excludes unchanged inherited functions and Shelly instrumentation
and is limited to 4,096 declarations and 4 MiB. Definitions are checked as single
complete declarations before use. Lifecycle steps replay the captured definitions
and call the selected function, preserving runtime expansion and function scope.
The runner sources a private temporary script so large snapshots do not exceed
Linux's per-argument size limit; the script is removed after the step.
SRCINFO only inspects their metadata assignments; it does not call package
functions. Newly discovered auxiliary files still pass the existing review
checks, and `pkgver()` writeback refreshes functions together with variables.

After `prepare()`, a changed, valid `pkgver()` result updates the selected
PKGBUILD's `pkgver` assignment and resets `pkgrel` to `1`. The builder then
evaluates the updated file again, refreshing version-dependent scalars, arrays,
and every split package before `build()` runs. `.BUILDINFO` hashes the updated
PKGBUILD. Unchanged versions leave the file and release alone; invalid output
fails without editing it. An unwritable PKGBUILD produces a warning and retains
the original version and release, as makepkg does. Successful version edits
remain on disk even if a later native build step fails.

Version edits verify the reviewed inputs before writing and preserve the file's
ownership and permissions. Only the version and release edit is automatically
accepted; changed or newly discovered related inputs require another review.

## Source archive overlays

Source archives are extracted in `source=()` order. A later regular archive
entry replaces an earlier regular archive entry at the same normalized path,
including entries from another archive. The replacement gets the later entry's
contents, permissions, and modification time. Files are unlinked and recreated,
so existing hard links keep their original inode and contents. Hard-link targets
must still belong to the same archive; link destinations and conflicting entry
types cannot be replaced. Directories continue to merge.

All source aliases are reserved before extraction, including later sources,
`noextract` inputs, and Git checkout subtrees. Archive entries cannot overwrite
these inputs or standalone decompression outputs. An archive may still extract
its own matching root directory (for example, an extensionless renamed tarball);
in that case its raw payload does not overwrite the extracted directory. Failed
or cancelled extraction discards staging and preserves the previous source tree.

## Files

| File | Role |
|---|---|
| `pkgver_update.zig` | Controlled version/release edits, checked file writeback, and validation of version changes returned by isolated builds. |
| `builder.zig` | **Orchestrator + public API.** `PackageBuilder` (init/run/runWithOperation/writeSrcinfoWithOperation/BuildPackage), review re-check, sandbox-evaluated scalar/array reparse, final all-members or explicit split-member selection, cardinality-safe ownership of evaluated builds, SRCINFO metadata preparation, and lifecycle sequencing, plus the public types `BuildArtifact`, `BuildOptions`, `BuilderErrors`, `FailureLocation`. Re-exports the security entry points and the review/validation modules so external callers (`aur/manager.zig`, `root.zig`, the CLI) only import this file. |
| `source_spec.zig` | **Pure source-entry parsing.** `ParsedSource.parse` classifies `source=()` entries (local/http/git), handles `name::url` renames, `#branch=/tag=/commit=` fragments and `?signed` queries; detached-signature pairing (`findDetachedPayload`); archive-name and symlink-target safety checks. No IO, no builder state — fully unit-tested in-file. |
| `checksums.zig` | **Checksum tables.** Maps the seven PKGBUILD sum arrays (`sha512sums` … `b2sums`) into `checksumSets`, enforces count/SKIP rules, and verifies file hashes (`verifyFileHash`). Pinned Git tags and commits are verified against deterministic archives, matching makepkg. |
| `virtual_ownership.zig` | **Virtual package ownership.** Parses the bounded package-step ownership journal, resolves numeric and named UID/GID specifications, tracks ownership by inode across renames and hard links, and converts surviving objects into the shared archive/MTREE metadata view without changing host ownership. |
| `package_permissions.zig` | **Restricted staging paths.** Temporarily grants owner access to directories and unreadable files before package assembly, records original modes for archive/MTREE generation, and restores modes through pinned descriptors on success, failure, or cancellation. Recovers restricted package trees during retry and cleanup without following symlinks or changing directories owned by another user. |
| `metadata.zig` | **Metadata + option helpers.** makepkg option merging (`effectivePackageOptions`, `!option` semantics), `pkgver` validation, ownership-safe replacement of optional strings/arrays, and application of runtime-captured package metadata onto the parsed PKGBUILD (`applyPackageMetadata`). |
| `security.zig` | **Privilege guards.** Non-root effective-UID policy, `prctl(NO_NEW_PRIVS)` process lockdown (`setNoNewPrivs` is shared with the sandbox wrapper), randomized unique work directories, and `narrowBuilderError` (anyerror → `BuilderErrors`). |
| `sandbox.zig` | **Landlock step confinement.** Raw Landlock syscalls (ruleset create/add-rule/restrict-self), the ABI probe, the base and per-build allow-list, the `__sandbox-exec` wrapper protocol (`parseWrapperArguments`/`buildWrappedCommand`), and their unit tests. Steps re-execute through the CLI wrapper so only the untrusted bash children are confined. |
| `sources.zig` | **Source pipeline.** Copies local files, downloads HTTP sources into the cache, acquires git sources as full mirrors or shallow pinned-ref caches (`[build] shallow_git`, history-mention gate, advisory cache locking, full-mirror fallback), probes all-SKIP git refs with `ls-remote`, verifies checksums and PGP signatures (including compressed `.sig` payloads), runs the optional `verify()` step, and safely extracts archives into the staging tree (path traversal, symlink, and size limits). |
| `steps.zig` | **Step execution.** Build-directory validation, build logging, lifecycle Bash execution, a user namespace that lets `package()` write into paths it made read-only, and atomic sandboxed capture of the base PKGBUILD's scalar and indexed-array state. Scalar and array set/unset records are NUL-delimited, validated, and bounded before becoming parser overrides. Also owns messaging/virtual-metadata preludes, stream forwarding, `pkgver()` capture, and package-metadata capture. |
| `package_file.zig` | **Package assembly.** `tidy`/strip handling, `.PKGINFO` and `.BUILDINFO` writers (including soname expansion of bare `*.so` provides/depends), install-script/changelog placement from reviewed contents, `.MTREE` generation, archive creation via the Shelly archive writer, detached OpenPGP signing, and rollback cleanup. |
| `soname.zig` | **Soname expansion.** Native ELF dynamic-section reader (class, `ET_DYN`, `DT_SONAME`, `DT_NEEDED`) and makepkg-compatible versioning of bare `*.so` provides/depends from the packaged payload, reproducing makepkg's libprovides/libdepends step. Unresolvable entries stay bare with makepkg's warnings; identical versioned entries are deduplicated. |
| `pkgbuild_review.zig` | **Review snapshot.** `preparePkgbuildReview` hashes the PKGBUILD plus its local/install/auxiliary files into a `Digest` and keeps byte-exact copies (`ReviewedFile`); the builder re-checks this digest immediately before executing anything, so a PKGBUILD changed after approval is rejected. |
| `pkgbuild_validation.zig` | **Validation facade.** Runs the pkgbuild validator suite (shared validator, homograph, post-install/install-script scanners, local-source checks) over parsed PKGBUILDs and reports findings. |
| `builder_test.zig` | **Black-box test suite (~2,900 lines).** Exercises `PackageBuilder` strictly through its public API: full builds, split packages, review-integrity rejection, PGP verification, signing, strip behavior, non-root guard. Wired in via the test block in `src/root.zig` and the aur-test filter in `build.zig`. |
| `chroot-builder/models.zig` | Work-in-progress stub (8 lines) for a future chroot-based builder: `Role` and `BuildNode` only. Not referenced by the pipeline yet. |

## Module dependencies

```
builder.zig ──> security, sandbox, steps, sources, package_file, metadata,
                pkgbuild_review, pkgbuild_validation
sources.zig ──> steps, checksums, source_spec, metadata
steps.zig   ──> metadata, sandbox
package_file.zig ──> steps, metadata, soname
soname.zig  ──> steps
security.zig, sandbox.zig, checksums.zig, source_spec.zig, metadata.zig ──> (leaves)
```

All modules import `PackageBuilder` from `builder.zig` for the shared build
context (allocator, IO, options, active operation/log); struct fields are
accessible across files, so no getters are needed.

## Reviewing tips

- **Start with `builder.zig`** (~340 lines) — it reads as the pipeline index.
- **Security-critical paths:** `sources.zig` extraction guards
  (`ensureSafeArchivePath`, `rejectSymlinkDestination`, size caps),
  `security.zig` privilege handling, `sandbox.zig` Landlock confinement
  (allow-list construction and the `__sandbox-exec` wrapper protocol), and
  the virtual-metadata prelude in `steps.zig` (fakeroot simulation that
  records ownership requests without host `chown`, writes the requested
  UID/GID into package metadata, and rejects unsupported operations with exit
  code 97 → `PrivilegedPackageOperationUnsupported`).
- **Integrity model:** nothing executes until the reviewed digest matches
  (`builder.zig` `runWithOperation`). Deferred source commands execute only
  after that check and inside the configured build sandbox. A resolved local
  source changes the review digest and requires a supplemental structured
  review before source acquisition; the final snapshot is checked again to
  close review/build races.
- Every module carries `//!` header docs, and leaf modules carry their unit
  tests in-file.

## Running the tests

```sh
cd Shelly.PackageManager
zig build test          # full suite incl. builder_test.zig and module unit tests
zig build flatpak-test  # CI gate
```

Note: `builder-test` output includes a `failed command: .../test --listen=-`
line even on a fully green run — judge results by the exit code and the
`Build Summary` line, not by grepping for "failed".
