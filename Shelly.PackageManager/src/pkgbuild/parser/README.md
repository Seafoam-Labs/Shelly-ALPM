# PKGBUILD Parser

Shelly's **static** PKGBUILD parser. It reads a PKGBUILD and resolves its
metadata, fields, and makepkg execution plan **without ever executing the
PKGBUILD**: everything is derived by parsing and by a bash-aware expansion
engine. Anything only a real shell could evaluate (command substitution,
runtime variables) is either rejected at parse time or retained as inert,
reviewable text for the builder's post-review shell evaluation.

## Parse flow at a glance

```
PkgbuildParser.parser_content (parser.zig)
  1. build_var_hashmap          ordered top-level assignments → variable map
                                (variables.zig + word.zig; defers command substitution)
  2. defer source-integrity control flow and arbitrary dynamic indexed arrays to reviewed sandbox evaluation
     (execution.zig)
  3. validate_selected_package / arch directives             (validation.zig)
  4. inspect_package_functions  split-package shape          (validation.zig)
  5. install/changelog file resolution                       (fields.zig)
  6. source=() + local source capture for review             (sources.zig)
  7. depends/arch arrays with ${arr[@]} and $var resolution  (fields.zig →
                                arrays.zig + dependencies.zig)
  8. parsed_depends             name/operator/version split  (dependencies.zig)
  9. execution plan             step bodies + preludes       (execution.zig)
                                → Pkgbuild struct            (types.zig)
```

`PkgbuildParser` (in `parser.zig`) is a small context value —
`{ allocator, io, selected_package_name, package_carch, dynamic_overrides,
dynamic_unsets, dynamic_array_overrides, dynamic_functions }` — passed into every module function;
split-package builds set `selected_package_name` to evaluate one
`package_<name>()` at a time. The dynamic maps contain state captured while
sourcing the reviewed PKGBUILD in the build sandbox.
`dynamic_functions` is an optional authoritative map of Bash function definitions:
null keeps static analysis, while an empty map means no functions survived
evaluation. Metadata lookup uses these definitions without executing them;
execution plans copy them and invoke the selected function in Bash.

## Files

| File | Role |
|---|---|
| `parser.zig` | **Orchestrator.** `PkgbuildParser` with the four entry points: `parser` (from disk), `parser_content`, `package_names`, `package_names_content`. Sequences the stages above into the `Pkgbuild` result. Also carries the 56 end-to-end fixture tests (real-world PKGBUILDs incl. split packages, scx, flutter-bin) and the `test {}` block that aggregates every module's unit tests. |
| `types.zig` | **Result types.** `Pkgbuild`, `PackageNames`, dynamic scalar/source assignment records, dependency and execution-plan types, their `deinit`s, and shared helpers. |
| `word.zig` | **Shared shell-word scanner.** Retains literal/parameter/unquoted segments, joins adjacent quotes, handles escapes and continuations, and walks ordered assignments while excluding function and heredoc bodies. Arrays retain syntax through brace expansion and use the same word evaluator; top-level `declare -A`/`typeset -A` declarations can also be enumerated. |
| `diagnostic.zig` | **Owned preparation diagnostic.** Keeps package, PKGBUILD path/line, field expression and selected filename; control characters are escaped in the human-readable message. |
| `shell_scan.zig` | **Shell text primitives.** Quote-aware comment stripping, `if/fi` conditional tracking, heredoc declaration parsing, `$(…)` detection, and `split_shell_segments` — tags every slice of a snippet as expandable or literal (single-quoted/escaped) exactly like bash. Foundation of the expansion engine. |
| `function_body.zig` | **Function extraction.** `extract_function_body` pulls a named function's body out of the PKGBUILD, supporting brace (`name() { … }`) and subshell (`name() ( … )`) compound commands plus the optional `function` keyword. Subshell scanning accounts for nesting, quotes, comments, arithmetic, `case` patterns, and heredocs; `selected_package_body` picks `package_<name>()` with fallback to `package()`. Public entry kept on `PkgbuildParser` via alias for the install-script validators. |
| `arithmetic.zig` | **`$((…))` evaluator.** Recursive-descent arithmetic with correct precedence, parentheses, and `$var` substitution of integer variables. |
| `expansion.zig` | **The expansion engine.** Resolves bash parameter expansions against the variable map: plain `$var`/`${var}`, case conversion `${v,}`/`${v,,}`/`${v^}`/`${v^^}`, trim `${v#p}`/`${v##p}`/`${v%p}`/`${v%%p}`, replacement `${v/a/b}` (+ `//`, `/#`, `/%`), substring `${v:o:l}`, arithmetic, and command substitution (stripped for metadata, preserved for step bodies). Top-level associative element lookups resolve from the reviewed `assoc_arrays` snapshot and stay unresolved without one. Two modes: `.metadata` (destructive — unknowns fail later validation) and `.execution` (lossless — the shell resolves the rest at runtime). Honors quoting and heredoc semantics via `shell_scan`. |
| `arrays.zig` | **Array parsing.** `parse_array` with quoted words, escapes, per-line comments, `+=` appends, brace expansion (`pkg-{a,b}.tar` cartesian product, bounded), conditional-block skipping, and scoped `package_<name>` arrays. |
| `variables.zig` | **Variable map.** `build_var_hashmap` evaluates supported scalar assignments in declaration order, including empty replacements and appends, preserves unresolved-state flags, and seeds sandbox-captured values without re-expanding them; `inject_array_pkgname` overlays the first split-package name; `parse_variable`, `resolve_or_parse`, and the string-freeing helpers. |
| `dependencies.zig` | **Dependency handling.** `parse_dependencies` splits `name>=version` into `parsed_dep`; `resolve_variable_references` expands `$var`/`${arr[@]}` items and strips dangling constraints on unresolvable variables (with a warning). |
| `sources.zig` | **Local source handling.** Classifies resolved `source=()` entries (remote vs local, `name::url` renames), ignores deferred command-substitution entries until the sandboxed reparse, reads local files for review (32 MB cap), and labels binary content. |
| `fields.zig` | **Field resolution.** Resolves each metadata field with makepkg semantics, merges `${CARCH}`-suffixed arrays, preserves deferred source commands during analysis, and consumes sandbox-produced array overrides during the final reparse. |
| `validation.zig` | **makepkg rules.** Package-name uniqueness, reserved `xdata` keys, arch directive legality (incl. per-package overrides), package-function shape (split vs single, `build()` without `package()`), and forbidden assignments inside package bodies. |
| `execution.zig` | **Execution plan.** Extracts `verify/prepare/pkgver/build/check/package[_name]` bodies in makepkg order, reconstructs the pre-execution environment as safely quoted bash declarations and explicit unsets (`shared_prelude`/`package_prelude` with the selected split name overlaid), captures helper functions, identifies source/checksum arrays that require Bash control flow, and expands step bodies through the `.execution` mode with makepkg builtins (`pkgbase`, `startdir`, `srcdir`, `pkgdir`, `CARCH`). |

## Module dependencies

```
parser.zig ──> variables, validation, fields, sources, dependencies,
               execution, function_body, types
execution ──> function_body, expansion, arrays, variables, fields,
              shell_scan, types
fields    ──> function_body, variables, expansion, arrays, dependencies
validation──> types, shell_scan, function_body, fields, package_metadata
dependencies ──> shell_scan, expansion, fields, variables, word
variables ──> shell_scan, expansion, arrays
sources   ──> types, file_inspector
expansion ──> shell_scan, arithmetic, fields, word
arrays    ──> shell_scan
types, shell_scan, function_body, arithmetic ──> (leaves)
```

Modules import `PkgbuildParser` from `parser.zig` for the shared context;
the resulting circular imports are intentional and legal in Zig.

## Reviewing tips

- **Start with `parser.zig`'s `parser_content`** — it reads as the stage
  index above.
- **Correctness heart:** `expansion.zig` + `shell_scan.zig` encode bash
  expansion/quoting semantics. The in-file unit tests (127 across the two)
  are the spec; heredoc bodies, single-quote runs, and backslash escapes must
  pass through untouched.
- **Security model:** no PKGBUILD code ever runs here. Source-integrity arrays
  that require command substitution or shell control flow are retained for
  atomic post-review sandboxed evaluation; other dynamic arrays remain
  rejected with `UnsupportedDynamicAssignment`. Unresolved file fields fail
  closed, newly discovered local files require supplemental review, and
  expansion/output depth and counts are bounded.
- **makepkg fidelity:** `execution.zig` prelude ordering, `${CARCH}` array
  merging in `fields.zig`, and arch/split rules in `validation.zig` mirror
  makepkg behavior — compare against makepkg sources when in doubt.
- Every module carries `//!` header docs; all but `fields`, `validation`,
  and `execution` also carry colocated unit tests (those three are exercised
  by the real-world regression fixtures in `parser.zig`'s E2E tests).

## Running the tests

```sh
cd Shelly.PackageManager
zig build pkgbuild-parser-test  # parser fixtures + trusted Bash differential cases
zig build pkgbuild-review-test  # input integrity, review, and diagnostic regressions
zig build test    # full suite incl. all parser module + E2E tests
zig fmt --check src/pkgbuild/parser/
```

External consumers compile against the facade
(`src/pkgbuild/pkgbuild_parser.zig`), so `zig build` + the CLI tests also
exercise the public surface.

## Scalar evaluation and compatibility boundary

Scalar values and array syntax are distinct. `parse_variable` returns borrowed
source syntax (including quotes); `resolve_word` expands each original parameter
once and returns an owned value plus an unresolved flag. Never feed the returned
value back into shell expansion. Literal dollars, quotes and backslashes in a
value are data. Scalar assignment does not perform array brace expansion, word
splitting or globbing. Static global arrays expand against scalar state at each
assignment, so later reassignments do not change earlier elements.

Unknown, conditional and command-produced scalar selections remain unresolved.
Auxiliary file selection fails closed with a contextual diagnostic when static
evaluation cannot determine the file. This change does not introduce host-shell
evaluation or make every Bash construct statically supported. Existing sandbox
snapshots and supplemental review remain authoritative for dynamic metadata.
Malformed words produce `UnsupportedShellWord`; original command substitutions
are retained intact for reviewed evaluation, including their inner quoting.

## Indexed-array elements and trimming

Single element references such as `${arch[0]}` and `${_barch[1]}` resolve inside
scalar assignments and double-quoted array words, including compound source
URLs like `"${name}-${arch[0]}.tgz::${url}/${_barch[0]}.tar.gz"`. Indices must be
canonical nonnegative decimal integers (`0`, `1`, etc., without leading zeros).
Elements are selected from dense arrays at the referencing assignment; appends,
self-references, and scalar aliases preserve declaration order. Empty and
out-of-range elements of known arrays produce an empty string. Unknown or
conditional values remain unresolved, and command-dependent values remain
deferred for reviewed evaluation. Substituted dollars, quotes, and backslashes
are literal data, never new expansion syntax.

Single elements also support prefix and suffix removal with `#`, `##`, `%`, and
`%%`, for example `noextract=("${source[0]%%::*}")`, as well as the replacement
forms documented for whole arrays below. These expressions work in scalar
assignments and double-quoted array words, including surrounding text. The
selected element is resolved before the transformation, using the same pattern
subset and restrictions as whole-array transformations below. Unknown or
command-dependent elements remain deferred; substituted bytes are never expanded
again.

Arithmetic or variable subscripts, negative indices, explicit
subscript assignments (including sparse initializers), and scalar/array mutation
forms outside the dense resolver are unsupported. Unquoted element references
inside arrays are rejected because they would require word splitting and globbing.

## Associative-array elements

Quoted element lookups such as `${_modules[NeuralAudio]}` resolve against
top-level associative arrays declared with `declare -A` or `typeset -A`. During
static analysis the lookup stays unresolved; reviewed sandbox evaluation
captures the final associative arrays as `assoc_arrays` and the evaluated
reparse resolves element values from that snapshot. Keys support scalar and
variable expansions, and the same `#`, `##`, `%`, `%%` and
`/pattern/replacement` transforms as indexed elements. Missing keys produce an
empty string. Static-only callers keep the original expression unresolved.

Function-local or `local -A` maps remain unsupported, as do unquoted element
references and whole-array `${name[@]}`/`${!name[@]}` references on associative
arrays.

Standalone double-quoted indexed-array references support elementwise prefix
and suffix removal: `"${items[@]#pattern}"`, `"${items[@]##pattern}"`,
`"${items[@]%pattern}"`, and `"${items[@]%%pattern}"`. This includes Heroic's
`noextract=("${source[@]##*/}")`. Patterns use the scalar engine's ASCII literal,
`*`, and `?` subset; `?` requires ASCII input elements because the matcher is
byte-oriented. Bracket expressions, nested expansions, quoted or escaped
patterns, `[*]`, and compound or unquoted trimming expressions fail explicitly
with `UnsupportedArrayExpansion` and an assignment diagnostic.

Whole-array references also support elementwise substitution:
`"${items[@]/pattern/replacement}"`, `"${items[@]//pattern/replacement}"`,
`"${items[@]/#pattern/replacement}"`, and
`"${items[@]/%pattern/replacement}"`. The anchored forms include the
empty-pattern idioms `"${depends[@]/#/lib32-}"` and
`"${items[@]/%/.suffix}"`, which prepend or append the replacement to every
element; as in Bash, unanchored and global empty patterns are no-ops. Patterns
use the same ASCII literal, `*`, and `?` subset. Replacements are literal data
and reject active shell syntax (`\`, quotes, `$`, backticks, braces, brackets,
parentheses, `&` for `patsub_replacement`, and `~` for tilde expansion).
Unquoted or compound replacement expressions fail explicitly with
`UnsupportedArrayExpansion` and an assignment diagnostic.

Metadata and execution preludes share array resolution in assignment order,
including appends and self-references to earlier values. Resolved elements are
data: literal dollar signs are never expanded again, and empty elements are
preserved. Reviewed sandbox snapshots and explicit unsets remain authoritative;
command-dependent source values remain deferred until that evaluation. Static
array references are limited to 32 nested references and 4,096 output elements
per array. Resolving these expressions does not execute PKGBUILD code.
