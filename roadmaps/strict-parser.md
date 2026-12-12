# Roadmap: migrating `main.nf` to the Nextflow strict parser

## Background

Starting with Nextflow 25.10, scripts and configs are parsed with the strict
syntax parser (`NXF_SYNTAX_PARSER=v2`) by default. MCMICRO's main pipeline does
not compile under it:

```
$ nextflow run labsyspharm/mcmicro --in exemplar-001
Error main.nf:11:16: Unexpected input: '*'
│  11 | import mcmicro.*
```

Users on current Nextflow can work around this with `NXF_SYNTAX_PARSER=v1`,
but the legacy parser is expected to be removed eventually. CI is affected
too: `.github/workflows/ci.yml` installs the latest Nextflow via
`curl -fsSL get.nextflow.io | bash`.

`exemplar.nf` and `nextflow.config` (the `$HOME` reference in the `O2ext`
profile, issue #59) were already migrated. This roadmap covers the main
pipeline: `main.nf` and everything it pulls in (`lib/worker.nf`,
`modules/*.nf`, `roadie.nf`).

### Goal and constraints

- `nextflow lint .` reports no errors for the main pipeline.
- **Minimum supported version: Nextflow 25.04.7.** This is the oldest release
  the testing strategy covers. It is enforced with `manifest.nextflowVersion`
  (Phase 2).
- **The legacy parser stays supported until Nextflow officially removes it.**
  Until then, the same code must run under both parsers, so syntax that only
  the strict parser accepts (`onComplete:` workflow sections, typed
  `params {}` blocks, workflow `output {}` blocks) is not allowed. Each
  recommendation below has been checked against this constraint (see
  *Verified findings*).
- **Parameter source priority stays exactly as documented** in
  [`docs/parameters/index.md`](../docs/parameters/index.md#parameter-value-prioritization)
  (*Parameter value prioritization*), from lowest to highest:
  1. defaults in `config/defaults.yml`
  2. the project's `params.yml`
  3. a YAML file passed with `--params`
  4. individual `--` arguments on the command line

  In particular, values in `params.yml` are never overridden by defaults.
  The code also has one undocumented layer: the `workflow:` / `options:` /
  `modules:` sections of a Nextflow `-params-file`, applied between levels 3
  and 4 (`Opts.parseParams`). It stays where it is. Any change that would
  alter this order, even for that layer, is out of scope for this migration.
- No change in pipeline behavior: same outputs, same parameters, same
  `qc/params.yml` provenance.

## How this roadmap was built

`nextflow lint` stops at the first fatal error in each file, so the initial
lint (16 files with errors) hides most of the problems. To surface the full
list, the fixes below were applied incrementally to a scratch copy of the repo
and the linter was rerun until it came back clean. Line numbers refer to the
files as of commit `07ccae6`, except where a phase names a later commit.

## Verified findings

These were tested directly against Nextflow 26.10.2 (both parsers) and 25.04.7.

1. **Classes in `lib/` work with fully qualified names.** `import mcmicro.*`
   is not allowed, but `mcmicro.Util.cleanFilename(...)` lints cleanly and runs
   under both parsers. Unqualified `Util.cleanFilename(...)` fails
   (`Util is not defined`).
2. **`lib/` classes cannot be referenced inside `when:` sections.**
   `when: mcmicro.Flow.doirun(...)` is a hard compile error under the strict
   parser (`mcmicro is not defined`), even though the same expression works in
   `script:`. Since every module gates execution with
   `when: Flow.doirun(...)`, removing `when:` is **required** for this
   migration, not just a deprecation cleanup.
3. **Use `workflow.onComplete { }` inside the workflow body, not an
   `onComplete:` section.** The new `onComplete:` workflow section only
   compiles under the strict parser. Both the legacy parser and Nextflow
   25.04.7 reject it with `Unknown execution scope 'onComplete:'`. An inline
   `workflow.onComplete { ... }` handler inside the entry workflow body works on
   all three and can see local variables such as `mcp`. However, `params`,
   `workflow` and `projectDir` are `null` inside such a handler (checked on all
   three), so values taken from them must first be stored in local variables.
   A failing handler is only logged; the run still exits with code 0.
4. **Under the strict parser, undeclared CLI parameters are always Strings.**

   | `nextflow run types.nf --a 2 --b false --c --d 1.5` | `a` | `b` | `c` | `d` |
   |---|---|---|---|---|
   | 26.10.2, legacy parser / 25.04.7 | Integer `2` | Boolean `false` | Boolean `true` | Double `1.5` |
   | 26.10.2, strict parser | String `"2"` | String `"false"` | String `"true"` | String `"1.5"` |

   MCMICRO accepts arbitrary workflow parameters on the command line through
   `Opts.cleanParams`, so they cannot all be declared up front. Without a fix,
   `--tma false` or `--background false` becomes the truthy string `"false"`
   and silently **enables** the step. This is the highest-risk behavior change
   in the migration, and the linter cannot detect it.
5. **A typed `params {}` block does not solve finding 4**, even once the
   legacy parser is gone (tested on 26.10.2 with the strict parser):
   - An unset `Boolean` parameter is `false`, even when declared
     `tma: Boolean? = null`. So "not given" cannot be told apart from
     "`false`", and the default would override `params.yml`.
   - Every parameter must be declared. An undeclared one is a hard error
     (`Parameter ashlarOpts was specified on the command line or params file
     but is not declared in the script or config`), which rules out the
     open-ended `--<module>-opts` and `--<module>-model` parameters unless
     each one is declared.
   - The legacy parser and 25.04.7 cannot parse the block at all
     (`Unexpected input: '{'`).
6. **Under the strict parser, `publishDir` cannot refer to process inputs
   outside a closure.** Found during Phase 2 (`roadie.nf`), then narrowed down
   with probe scripts on 26.10.2 (both parsers) and 25.04.7:
   - Any input variable in the path, `mode:`, `enabled:` or `pattern:`
     argument of `publishDir` (as a GString or a bare expression) fails under
     the strict parser with `No such variable: <input>`. The stack trace
     (`MissingPropertyException ... ProcessDslV1`, from
     `BaseScript.process`) shows that it fails while the process is being
     *defined*. So a single affected process breaks **every** script that
     includes it, even if the process is never called. This is why
     `roadie.nf --list-tasks` fails although it exits before calling
     `runTask`.
   - Under the legacy parser and 25.04.7 the same directives work, because
     they are evaluated per task.
   - Inputs in other directives (`container`, `tag`), in `saveAs` closures,
     and in output declarations (`path("${specs.output}")`) work on all three.
   - What works on all three runtimes, with identical results:
     `publishDir path: { <expr with inputs> }, ...`, and a `saveAs` closure
     that returns `null` to skip a file.
   - The path closure is evaluated even when `saveAs` returns `null` for
     every file, so it must never return an empty path (`Path string cannot
     be empty` when the task finishes, on all three runtimes; found in
     Phase 3).
   - What does **not** work: a closure for `mode:` fails on all three runtimes
     (`No signature of method: PublishDir.setMode()`). A closure for
     `enabled:`, or as the positional path argument (`publishDir { ... }`),
     fails silently: the run succeeds but **nothing is published**.
   - Replacements checked on all three runtimes: a dynamic `pattern:` →
     a `saveAs` glob filter
     (`java.nio.file.FileSystems.getDefault().getPathMatcher("glob:...")`);
     a dynamic `enabled:` → `saveAs` returning `null`; a dynamic `mode:` →
     one `publishDir` per possible mode, each with a `saveAs` that returns
     `null` unless its mode was selected (checked with `copy` and `symlink`).
   - With every affected directive taken out (and `when:` removed), `main.nf`
     gets past process definition under the strict parser. There are no
     other errors of this kind.
7. **`workflow.onComplete` works under the strict parser.** With the Phase 2
   handler (finding 3), a strict run of `main.nf` (with `when:` and the
   finding 6 directives removed in a scratch copy) writes `qc/params.yml` and
   `qc/metadata.yml`, identical to the same run under the legacy parser.
   Command-line values are still Strings there (finding 4), as expected.

## Testing strategy

Every phase goes through the same three-step cycle:

1. **Capture a baseline.** Before changing anything, run the code as it stands
   at the start of the phase under the legacy parser, and capture its outputs.
   Only run the test cases that exercise code the phase touches (each phase
   lists them under **Testing**). Do not capture outputs for parts of the
   pipeline the phase does not affect.
2. **Implement** the changes for the phase.
3. **Compare.** Run the same test cases on each candidate runtime and compare
   the captures against the baseline.

### Runtimes

| Role | Nextflow | Parser | Environment |
|---|---|---|---|
| Baseline (step 1) | 26.10.2 | legacy | `NXF_VER=26.10.2 NXF_SYNTAX_PARSER=v1` |
| Candidate | 25.04.7 | legacy | `NXF_VER=25.04.7 NXF_SYNTAX_PARSER=v1` |
| Candidate | 26.10.2 | legacy | `NXF_VER=26.10.2 NXF_SYNTAX_PARSER=v1` |
| Candidate | 26.10.2 | strict | `NXF_VER=26.10.2 NXF_SYNTAX_PARSER=v2` |

Set `NXF_SYNTAX_PARSER` explicitly on every run, so the parser doesn't depend
on a version's default or on the shell environment.

Run the candidate runtimes one after the other, not in parallel: two
concurrent pipeline runs can exhaust the memory of a 16 GB machine (seen in
Phase 2).

**Before the code compiles under the strict parser:** `main.nf` will not
compile under the strict parser until Phases 1–3 are all in. For Phases 1 and
2, the strict candidate is therefore a lint check instead of a pipeline run:

```bash
NXF_VER=26.10.2 nextflow lint main.nf lib modules roadie.nf -o concise > lint.txt
```

Run it at the baseline and after the changes. The lint errors the phase
targets must be gone, and no new errors may appear. Pipeline runs under the
strict parser start with Phase 3.

### Test data

- `~/exemplar-002` is used **only** for dearray (coreograph) cases. Its
  `params.yml` sets `tma: true`, so every run on it is a TMA run.
- `~/exemplar-001-af` is used **only** for background subtraction cases. It
  holds cycles 1–3 of exemplar-001, which contain the autofluorescence
  channels (`AF488`, `AF555`, `AF647`) referenced in the `background` column
  of its `markers.csv`. CI uses the same data (`ex001-af` cache).
- `~/exemplar-001` (the default cycles 6–8) is used for everything else.

If a directory is missing, download it (from the repository root):

```bash
nextflow run exemplar.nf --name exemplar-001 --path ~
nextflow run exemplar.nf --name exemplar-002 --path ~

# exemplar.nf always creates <path>/exemplar-001, so download the AF cycles
# to a temporary location and rename
nextflow run exemplar.nf --name exemplar-001 --from-cycle 1 --to-cycle 3 --path ~/af-tmp
mv ~/af-tmp/exemplar-001 ~/exemplar-001-af && rmdir ~/af-tmp
```

**Never run the pipeline directly on `~/exemplar-*`.** MCMICRO publishes its
results into the `--in` directory, and on later runs it treats results found
there as precomputed inputs, which would contaminate other test cases. Each
run gets its own project directory, built with hard links so it costs no
extra disk space (the inputs are only read, never written):

```bash
# $RUN = <test root>/<phase>/<case>/<runtime>
mkdir -p $RUN/project
cp -al ~/exemplar-001/raw ~/exemplar-001/markers.csv ~/exemplar-001/illumination $RUN/project/
```

Keep the test root outside the repository (e.g. `~/mcmicro-tests`). Run
Nextflow from `$RUN` with `-w $RUN/work`, so each run has its own `.nextflow/`
cache and work directory. Never use `-resume`.

**Seeded intermediates.** Partial runs (`--start-at` later than
`registration`) need upstream results in the project directory:

- *exemplar-001:* copy (`cp -al`) the `registration/`, `probability-maps/`,
  `segmentation/` and `quantification/` directories from the **baseline** run
  of E1-default of the same phase. Use the same seed for the baseline and all
  candidates.
- *exemplar-001-af:* copy the `background/` directory from the **baseline**
  run of AF-backsub of the same phase.
- *exemplar-002:* registering 10 cycles is expensive and is not what the E2
  case tests. Produce `registration/` once, at the start of Phase 1, with
  `--start-at registration --stop-at registration` on the baseline runtime,
  store it under `<test root>/seeds/e2-registration/`, and reuse it in every
  phase. Changes to registration itself are covered by the exemplar-001 cases.

### What to capture

Run each case with `-with-trace trace.txt` and collect the following into
`$RUN/capture/`:

| Capture | How | Catches |
|---|---|---|
| `tasks.txt` | process names from `trace.txt` (column 4, with the ` (tag)` suffix removed) and their status, counted with `sort \| uniq -c` | steps that run or are skipped when they shouldn't be (gating, Phases 3–4) |
| `commands/` | the contents of `project/qc/provenance/*.sh`, stored as a sorted set of files named by content hash | any change in the command line a tool receives (options, file names, `--crop`, `--nucleiRegion bypass`, …) |
| `params.yml` | `project/qc/params.yml` | changes in parameter parsing and types (Phases 2 and 4) |
| `manifest.tsv` | relative path, size and SHA-256 of every published file, excluding `raw/`, `qc/provenance/` and `qc/metadata.yml` | missing or extra outputs, changes in content |
| `exit.txt` | exit code, plus the first `ERROR ~` line of `.nextflow.log` | negative test cases |

Store the provenance scripts by content, not by name. Their names include
`task.index`, which depends on task ordering and can change from run to run.

### Comparing

```bash
diff -r <phase>/<case>/baseline/capture <phase>/<case>/<runtime>/capture
```

Every difference must be either fixed or explained in the PR for the phase.
Expected differences:

- **Nondeterministic files.** Some tools may not produce byte-identical
  images run to run (e.g. timestamps in TIFF metadata). At the start of Phase
  1, run the E1-default baseline **twice** and list the files whose checksums
  differ in `<test root>/nondeterministic.txt`. For those files, compare paths
  and sizes only. If a checksum differs anywhere else while `commands/` is
  identical, rerun the baseline before treating it as a regression.
- **`params.yml` under the strict parser in Phase 3.** Values passed on the
  command line are Strings until Phase 4 (finding 4). Compare them after
  converting values to strings, and leave explicit `false` values off the
  command line in Phase 3 strict runs. Phase 4 removes this exception.
- **`qc/metadata.yml`.** `githubTag` / `githubCommit` are empty for local
  runs. Check that the file exists and that `roadie:` matches.

### Test case catalog

Each phase picks its cases from this list. `P` is the project directory of
the run.

**Segmentation uses ilastik, not UnMicst.** Every case that runs
segmentation or watershed, or starts after them, passes
`--segmentation ilastik` (or a list that contains `ilastik` in place of
`unmicst`), overriding the default `segmentation: unmicst`. Keep the flag on
every run of a multi-run case: `main.nf` only picks up precomputed
probability maps for the methods listed in `--segmentation` (`main.nf:110`),
so a later `--start-at watershed` run without it would find no maps. New
cases follow the same rule. Cases that stop at or before registration, or fail
before any task runs, don't need it. E1-recyze is the exception: it uses
`cellpose`, which has no probability-map step (see its row).

| ID | Data | Command | Exercises |
|---|---|---|---|
| **E1-default** | E1 | `--in P --segmentation ilastik` | default flow with ilastik: ashlar → ilastik (`worker`) → s3seg → mcquant; background, dearray and viz are skipped |
| **E1-illum** | E1, without `illumination/` | `--in P --start-at illumination --stop-at registration` | `illumination.nf`, profile channels in `main.nf`, joins in `registration.nf` |
| **E1-steps** | E1 + seed `registration/` | in one project dir, in order: `--start-at segmentation --stop-at segmentation`, `--start-at watershed --stop-at watershed`, `--start-at quantification --stop-at quantification`, each with `--segmentation ilastik` (the `ci.yml` step-by-step runs, plus the flag) | discovering precomputed intermediates (`findFiles*`, `pre_*` channels) and `--start-at` / `--stop-at` gating |
| **E1-seg-multi** | E1 + seed `registration/` | `--in P --start-at segmentation --segmentation ilastik,cellpose` | both segmentation branches: probability maps → s3seg and instance segmentation (`watershed: no`) |
| **E1-recyze** | E1 + seed `registration/` | `--in P --start-at segmentation --stop-at segmentation --segmentation cellpose --segmentation-recyze --segmentation-channel 1` | `include` of `roadie`, `roadie.nf` `runTask`. Uses cellpose (`watershed: no`), not ilastik: with `--segmentation-recyze` the channel passed to s3seg is always `--probMapChan 1`, which fails on the single-page ilastik probability map (`IndexError`) |
| **E1-downstream** | E1 + seed `quantification/` | `--in P --start-at downstream --stop-at downstream --segmentation ilastik --downstream scimap` | `downstream.nf`, `worker` from downstream |
| **E1-viz** | E1 | `--in P --stop-at registration --viz` | `viz.nf` (autominerva) |
| **E2-dearray** | E2 + seed `e2-registration/` + `markers.csv`, `params.yml` | `--in P --start-at dearray --stop-at watershed --segmentation ilastik` | coreograph, `pre_img` for TMA, TMA mask joins in `segmentation.nf`, s3seg `--crop dearray` |
| **AF-backsub** | AF | `--in P --background --segmentation ilastik` (the `ci.yml` `--background` run, plus the flag) | `background.nf` (backsub, `GStringTemplateEngine` command), the background branches of `img` and `chMrk` in `main.nf`, and `markers_bs.csv` reaching quantification |
| **AF-rollingball** | AF | `--in P --background --background-method imagej-rolling-ball --stop-at background` (the `ci.yml` rolling-ball run, stopped after background) | the second background module, and module selection by `--background-method` in `Opts.parseParams` |
| **AF-bs-pre** | AF + seed `registration/`, `background/` | `--in P --background --start-at segmentation --segmentation ilastik` | precomputed `pre_bsub` / `pre_bsubm` |
| **R-cli** | none | `nextflow run roadie.nf --list-tasks` (the output must contain `Available tasks:` and every task in `roadie/tasks.yml`; do not rely on the baseline, which printed the general help), then `nextflow run roadie.nf --help recyze` | roadie CLI workflow, `showHelp` |
| **N-noin** | none | `nextflow run main.nf` (no `--in`) | must fail with `Please specify the project directory with --in` and run no tasks |
| **N-deprecated** | E1 + empty `illumination_profiles/x` | `--in P` | must fail with `illumination_profiles/ is deprecated` |
| **N-noreg** | E1, without `registration/` | `--in P --start-at segmentation --segmentation ilastik` | must fail with `No pre-stitched image in P/registration` and run no tasks (added in Phase 2) |
| **N-version** | none | `nextflow run main.nf`, `exemplar.nf` and `roadie.nf` with `NXF_VER` set to a release below 25.04.7 (e.g. the latest 24.10.x) | the `manifest.nextflowVersion` check refuses all three (Phase 2) |
| **T-types** | E1 | `--in P --start-at registration --stop-at dearray --tma false --background false --viz false`; and `--in P --start-at illumination --stop-at registration --illumination false` | CLI type conversion: tasks must be ashlar only, and `params.yml` must contain Booleans (Phase 4) |
| **T-precedence** | E2 + seed `e2-registration/` | `--in P --start-at dearray --stop-at dearray --tma false` | a command-line value still overrides the project's `params.yml` (`tma: true`): coreograph must not run (Phase 4) |
| **T-badbool** | E1 | `--in P --stop-at registration --tma yes` | a `boolean` parameter rejects values other than true/false (Phase 4); the expected result differs from the baseline |
| **T-priority** | E1 | six runs, P0–P5; see *T-priority* below | the full parameter source priority order, including the undocumented `-params-file` layers (Phases 2, 4, 6) |
| **N-unknown** | E1 | `--in P --stop-at registration --not-a-param 1`; and `--in P --stop-at registration --illum` | unknown and deprecated parameters fail with the same messages as before (Phase 4) |
| **T-paramsfile** | E1 | `--in P --stop-at registration -params-file f.yml`, where `f.yml` sets `workflow: {viz: false}` | typed values from YAML are not changed (Phase 4) |

#### T-priority

Checks the parameter source priority order (see *Goal and constraints*) end
to end. Each run adds one source to the previous run. Every source gives the
same keys a different value, so the winner can be read directly from
`qc/params.yml`. Each run uses one key per schema type from Phase 4. Each run
gets a fresh project directory from `~/exemplar-001`, and every run uses
`--in P --start-at registration --stop-at registration`, so only ashlar runs
(`tma: true` has no effect at that stop point).

Files (MCMICRO parameter files use the `workflow:` namespace):

```yaml
# P/params.yml — the project's own file (P1–P5)
workflow:
  tma: true
  segmentation-channel: 2
  qc-files: symlink
```

```yaml
# f3.yml — passed with --params (P2–P5)
workflow:
  tma: false
  segmentation-channel: 3
```

```yaml
# f35.yml — passed with -params-file (P3–P4)
workflow:
  tma: true
  segmentation-channel: 4
```

```yaml
# f5.yml — passed with -params-file (P5): f35.yml plus top-level keys
workflow:
  tma: true
  segmentation-channel: 4
tma: true
segmentation-channel: 6
```

The project's `qc-files` value must differ from `publish_dir_mode` (`copy`),
which is what the default `inherit` resolves to. Otherwise, a value that is
wrongly reset to the default would go unnoticed.

| Run | Sources | `tma` | `segmentation-channel` | `qc-files` | Checks |
|---|---|---|---|---|---|
| P0 | defaults | `false` | (absent) | `copy` | defaults apply (`inherit` resolves to `publish_dir_mode`) |
| P1 | + project `params.yml` | `true` | `2` | `symlink` | level 2 > level 1 |
| P2 | + `--params f3.yml` | `false` | `3` | `symlink` | level 3 > level 2; a key that level 3 doesn't set (`qc-files`) keeps its lower-level value |
| P3 | + `-params-file f35.yml` | `true` | `4` | `symlink` | the `-params-file` `workflow:` section > level 3 |
| P4 | + `--tma false --segmentation-channel 5` | `false` | `5` | `symlink` | command line (level 4) > everything |
| P5 | project `params.yml` + `--params f3.yml` + `-params-file f5.yml` + `--tma false` | `false` | `6` | `symlink` | top-level `-params-file` keys > its `workflow:` section; the command line > top-level `-params-file` keys |

Checked on 25.04.7 and on 26.10.2 under both parsers: when the same key is
both a top-level `-params-file` key and a command-line argument, Nextflow
itself gives the command line priority, which P5 relies on. Values from
`-params-file` keep their YAML types under both parsers; only command-line
values become Strings under the strict parser (finding 4).

Unlike the other cases, T-priority is checked against the expected values in
the table, **not only** against the baseline:

- **The baseline must match the table.** If it doesn't, the current code
  already disagrees with the documentation. Record that as a pre-existing
  problem in the PR for the phase and stop. Changing the order is out of
  scope (see *Goal and constraints*), so it needs a separate decision.
- **Types.** `segmentation-channel` must be an Integer and `tma` a Boolean in
  every run. Before Phase 4, a strict-parser run records the command-line
  values in P4 and P5 as Strings (see *Comparing*). From Phase 4 on, it must
  record the same types as the legacy parser.

**Not covered locally:**

- Staging (`phenoimager2mc`): no exemplar contains staging data.
- `modules/template.nf` is never executed: lint only.
- Cluster profiles (`O2*`, `AWS`, `tower`): see Phase 5.

## Phases

The phases are ordered so that each one can be merged on its own and keeps the
pipeline working under the legacy parser. Phases 1–2 are mechanical; phases 3–5
need design decisions and careful testing. Each phase follows the cycle in
*Testing strategy*, using the cases listed under its **Testing** heading.

### Phase 0 — Guardrails [Done]

- [x] Add a CI job that runs `nextflow lint .` and fails on errors. Until the
      migration is done, it can be informational only.
- [x] Pin the Nextflow version in `ci.yml`, and add a matrix over the
      candidate runtimes from *Testing strategy*: 25.04.7 (the minimum
      supported version), 26.10.2 legacy and 26.10.2 strict. Strict runs can
      be marked as allowed to fail until Phase 3.
- [x] In the meantime, document the `NXF_SYNTAX_PARSER=v1` workaround in the
      README quick start.

**Testing.** This phase does not change the pipeline, so there is no baseline
capture. Check that the new lint job runs and reports the current errors, and
that the pinned legacy-parser CI jobs pass as they did before.

### Phase 1 — Mechanical, behavior-preserving fixes [Done]

Each item is a direct lint error (or deprecation warning) with a known fix.

**Imports → fully qualified names** (finding 1)

| File | Line(s) | Change |
|---|---|---|
| `main.nf` | 11, 13, 14 | drop `import mcmicro.*` and the snakeyaml imports; use `mcmicro.Opts`, `mcmicro.Flow`, `mcmicro.Util`, `org.yaml.snakeyaml.Yaml`, `org.yaml.snakeyaml.DumperOptions` |
| `lib/worker.nf` | 1 | `mcmicro.Flow`, `mcmicro.Opts` |
| `modules/background.nf` | 2, 5 | `mcmicro.*`, `groovy.text.GStringTemplateEngine` |
| `modules/staging.nf` | 1, 3 | same as above |
| `modules/illumination.nf` | 1, 2 | `mcmicro.*`, `java.nio.file.Paths` |
| `modules/{dearray,quantification,registration,segmentation,viz}.nf` | 1 | `mcmicro.*` |
| `modules/template.nf` | 49 | `mcmicro.*`; also update the instructions in the header comment |
| `roadie.nf` | 3 | `org.yaml.snakeyaml.Yaml` |

**Include paths must be string literals.** `"$projectDir/..."` is rejected
(`Unexpected input: '"'`). Use paths relative to the including file:

- `main.nf:118–126`: `from "$projectDir/modules/x"` → `from './modules/x'`
- `modules/downstream.nf:1`, `modules/segmentation.nf:48`:
  `from "$projectDir/lib/worker"` → `from '../lib/worker'`
- `modules/segmentation.nf:49`: `from "$projectDir/roadie"` → `from '../roadie'`

**Process body structure**

- Add the `script:` label where other sections are present:
  `modules/dearray.nf:33`, `modules/quantification.nf:26`,
  `modules/viz.nf:28`, `modules/template.nf:101`, `roadie.nf:42`,
  `roadie.nf:55`.
- `roadie.nf:38–40` (`showHelp`): sections must be in order
  `input` → `output` → `when` → `script`.
- `roadie.nf:52` (`runTask`): split the semicolon-separated inputs into one
  per line.

**Expressions**

- `roadie.nf:74`, `roadie.nf:117`: `(error "Unknown task.")` →
  `error("Unknown task.")`.
- `modules/quantification.nf:46`: `x = id.split('-',2)` inside a closure →
  `def x = ...`.
- `modules/illumination.nf:35`: `def relPath = Paths.get(relPath)` shadows the
  `relPath` input (`relPath is already declared`); rename the local, e.g.
  `relP`.
- `main.nf:150`, `main.nf:155`: a line ending in a trailing dot
  (`img = img.` / `chMrk = chMrk.`) is an *Incomplete expression*; move the dot
  to the start of the next line (`.branch{`).

**Deprecation warnings** (not errors, but cheap to fix now)

- `Channel.` → `channel.`: `main.nf:36,42,46,49,52`,
  `modules/downstream.nf:11`, `modules/segmentation.nf:60`,
  `roadie.nf:82,120,145`.
- Implicit `it` closure parameters → explicit parameters: `main.nf` (13
  places), `modules/registration.nf:31,59–61`,
  `modules/segmentation.nf:78,82,86`.
- Unused closure parameters → prefix with `_`
  (`main.nf`, `modules/quantification.nf:50`, `modules/template.nf`).
- Optional: the `file(...)` input qualifier → `path(...)`
  (`lib/worker.nf:46` `file(model)`, `modules/segmentation.nf:23`
  `file('mask.tif')`). Check how `worker` handles the `'built-in'` placeholder
  string before changing `file(model)`.

**Testing.** First, at the very start of this phase, produce the E2
registration seed and the `nondeterministic.txt` list (see *Testing strategy*).
Strict candidate: lint only.

| Case | Why |
|---|---|
| E1-default | imports and `Channel` in `main.nf`; the trailing-dot `branch` fixes (`main.nf:150,155`); `registration.nf`, `segmentation.nf`, `lib/worker.nf`; `def x` in `quantification.nf` |
| E1-illum | `java.nio.file.Paths` and the `relPath` rename in `illumination.nf` |
| E1-recyze, R-cli | `include` path of `roadie`, `runTask` inputs split, `error(...)`, `showHelp` section order |
| E1-downstream | `include` path of `worker` in `downstream.nf`, `Channel` |
| E1-viz | `script:` label in `viz.nf` |
| E2-dearray | `script:` label in `dearray.nf` |
| E1-seg-multi | only if `file(model)` is changed to `path(model)` (the `'built-in'` placeholder) |
| AF-backsub, AF-rollingball | fully qualified `GStringTemplateEngine` in `background.nf` |

`staging.nf` (same `GStringTemplateEngine` change) cannot be run locally.
Check it with lint and code review.

### Phase 2 — Restructure `main.nf` top level [Done]

Under the strict parser, a script may contain only declarations (`include`,
`params`, `def` functions, `process`, `workflow`) at the top level. `main.nf`
has roughly 100 lines of statements before `workflow {` (lines 3–115) and the
`workflow.onComplete` handler after it (lines 202–221).

- [x] **Version check (lines 3–7):** replace the top-level `if/exit` with
      `manifest { nextflowVersion = '!>=25.04.7' }` in `nextflow.config` (the
      `!` prefix makes it a hard error instead of a warning). This raises the
      minimum from 22.04.3. The manifest applies to every script in the repo,
      so `exemplar.nf` and `roadie.nf` will also refuse older releases.
      `exemplar.nf` currently still runs on 22.10.8, so this is a
      user-visible change. Note it in `CHANGES.md` and update the minimum
      version in the installation docs.
- [x] **`--in` check (lines 17–18):** declare `params.in = null` at the top
      level and move the check into the workflow. Note that `Opts.cleanParams`
      already treats `in` as a protected keyword, so declaring it does not
      change `mcp`.
- [x] **Helper closures (lines 45–53):** `findFiles0`, `findFiles`, and
      `findDirs` are closures assigned to variables. Calling them like
      functions is rejected (`findFiles is not defined`). Convert them to
      top-level `def` functions and pass `pre` in explicitly, e.g.
      `def findFiles(pre, key, pattern, ife) { ... }`.
- [x] **Remaining statements (lines 21–115):** move parameter parsing (`mcp`,
      `wfp`, `pre`), the deprecated `illumination_profiles/` check, and all
      channel construction into the entry `workflow`, declaring each variable
      with `def`. The multiple assignment `(formatType, formatPattern) = ...`
      (line 61) becomes `def (formatType, formatPattern) = ...`; it lints
      cleanly inside the workflow.
- [x] **Includes (lines 118–126):** move them to the top of the file, before
      any function or workflow.
- [x] **`workflow.onComplete` (lines 202–221):** move it *inside* the entry
      workflow body as `workflow.onComplete { ... }` (finding 3), so it can
      still reference `mcp`. Store `params.roadie`, `workflow` and the QC path
      in local variables first.

In the scratch copy, Phases 1–2 plus the `when:` removal from Phase 3 were
enough for `nextflow lint .` to report no errors in any file the main pipeline
uses. The scratch copy has only been linted, not run. Phases 3–4 are needed
for correct behavior. Running a clean-linting `main.nf` under the strict
parser later showed that lint is not enough: see finding 6.

**Testing.** Strict candidate: lint only. The only lint errors left should be
the `when:` errors that Phase 3 removes.

| Case | Why |
|---|---|
| E1-default | moving parsing and channel construction into the workflow; `params.in`; `workflow.onComplete` writing `qc/params.yml` and `qc/metadata.yml` (captured in every case) |
| E1-steps | the `findFiles*` functions and precomputed `pre_*` channels |
| E1-illum | `pre_dfp` / `pre_ffp` and the `illumination` call from `main.nf` |
| E2-dearray | `pre_img` and the TMA branch of `img` |
| AF-backsub | the background branches of `img` and `chMrk` |
| AF-bs-pre | `pre_bsub` / `pre_bsubm` |
| T-priority | `Opts.parseParams` is now called from inside the workflow; the priority order must not change |
| N-noin, N-deprecated | the moved `--in` and `illumination_profiles/` checks must still fail with the same message |
| N-version | `manifest.nextflowVersion` replaces the version check. The minimum changes, so there is no baseline to compare against: check that a release below 25.04.7 is refused for all three scripts, and that 25.04.7 itself is accepted (covered by every other case). |

### Phase 3 — Replace `when:` with workflow-level gating [Done]

Required (finding 2). Every gated process has at least one channel input, so
the equivalent behavior is to pass an empty channel when the step should not
run. A process with empty inputs never runs and emits empty channels, which is
what a false `when:` does today. Because `mcp` is an ordinary map (not a
channel) inside the workflows, the decision can be made with plain Groovy:

```groovy
// e.g. modules/dearray.nf
def doRun = mcmicro.Flow.doirun('dearray', mcp.workflow)
coreograph(mcp, mcp.modules['dearray'], doRun ? tma : channel.empty())
```

A small helper in `lib/mcmicro/Flow.groovy` (e.g.
`Flow.gate(step, wfp, ch)`) would keep the call sites short.

Line numbers in this table are as of commit `392d9fe` (end of Phase 2), not
`07ccae6`. The strict lint at the end of Phase 2 reports exactly 8 `when:`
errors: the rows marked **error**. The other three conditions do not use a
`lib/` class and compile today, but are converted too, so that no `when:` is
left (it is deprecated under the strict parser) and all gating lives in one
place.

| Process | File:line | Current condition | Lint |
|---|---|---|---|
| `worker` | `lib/worker.nf:62` | `Flow.doirun(step, mcp.workflow)`; `step` is an input value, so gate at the callers in `modules/segmentation.nf` (`'segmentation'`) and `modules/downstream.nf` (`'downstream'`) | **error** |
| `coreograph` | `modules/dearray.nf:29` | `Flow.doirun('dearray', ...)` | **error** |
| `illumination` | `modules/illumination.nf:29` | `Flow.doirun('illumination', wfp)`; this process is called directly from `main.nf:167`, so gate there | **error** |
| `mcquant` | `modules/quantification.nf:22` | `Flow.doirun('quantification', ...)` | **error** |
| `ashlar` | `modules/registration.nf:20` | `Flow.doirun('registration', ...)` | **error** |
| `s3seg` | `modules/segmentation.nf:33` | `Flow.doirun('watershed', ...)` | **error** |
| `phenoimager2mc` | `modules/staging.nf:21` | `Flow.doirun('staging', ...)` | **error** |
| `autominerva` | `modules/viz.nf:24` | `Flow.doirun('viz', wfp)` | **error** |
| `backsub` | `modules/background.nf:43` | `mcp.workflow["background"]`; `main.nf` already sends it only the `bs` branch | compiles |
| `snr` (template) | `modules/template.nf:96` | `mcp.workflow["report"]`; update the template's guidance too | compiles |
| `showHelp` | `roadie.nf:38` | `params.containsKey('help')`; gate in the roadie CLI workflow | compiles |

**`publishDir` directives that refer to inputs** (finding 6). Lint does not
report these, but under the strict parser each one breaks every script that
includes the process. This is the complete list (lines as of `392d9fe`):

| Process | File:line | Input used | Fix |
|---|---|---|---|
| `illumination` | `modules/illumination.nf:12` | `sname` in the path | `path: { "${params.in}/illumination/${sname}" }` |
| `coreograph` | `modules/dearray.nf:9–10` | `module` in the path, `mcp` in `mode:` (QC) | path closure; per-mode `publishDir` (below) |
| `worker` | `lib/worker.nf:29–31` | `pubDir` in the path, `outfmt` in `pattern:` | path closure; `saveAs` glob filter for `outfmt`, combined with the existing `fnOut` rename |
| `worker` | `lib/worker.nf:34–35` | `module` in the path, `mcp` in `mode:` (QC) | path closure; per-mode `publishDir` |
| `s3seg` | `modules/segmentation.nf:5–6` | `pubDir`, `tag` in the path | path closure |
| `s3seg` | `modules/segmentation.nf:9–11` | `tag` in the path, `mcp` in `mode:` (QC) | path closure; per-mode `publishDir` |
| `autominerva` | `modules/viz.nf:5` | `tag` in `pattern:` | `saveAs` glob filter |
| `runTask` | `roadie.nf:49` | `specs` in the path, `mode:` and `enabled:` | see below |

- [x] **Path:** use the `path:` named argument with a closure. Do not use a
      closure as the positional argument: it publishes nothing.
- [x] **QC `mode:`** (`mcp.workflow['qc-files']`, which is one of `copy`,
      `move`, `link` and `symlink` once `inherit` has been resolved in
      `Opts.parseParams`): one `publishDir` per mode, each with a `saveAs` that
      returns `null` unless `mcp.workflow['qc-files']` is that mode, and keeps
      the existing rename otherwise. This applies to `worker`, `s3seg` and
      `coreograph`. A small helper in `lib/mcmicro/Flow.groovy` for the
      `saveAs` logic would keep the four copies short. (Done with
      `Flow.qcSaveAs`. Because `inherit` resolves to `publish_dir_mode`, the
      two other Nextflow modes, `rellink` and `copyNoFollow`, got a directive
      too, and `Opts.parseParams` now rejects any other value, which would
      otherwise publish nothing.)
- [x] **Dynamic `pattern:`:** drop `pattern:` and filter in `saveAs` with
      `java.nio.file.FileSystems.getDefault().getPathMatcher("glob:" + ...)`
      on the relative file name. Check against the `manifest.tsv` captures that
      exactly the same files are published (the `outfmt` values include brace
      globs such as `*.{tif,tiff}` and `*.{csv,h5ad}`).
- [x] **`runTask`:** there are only two callers. The roadie CLI passes
      `pub = true`, `pubMode = 'move'`, and `segmentation.nf` passes
      `pub = false`, `pubDir = ''`, `pubMode = ''`. Under the legacy parser,
      `enabled: "false"` disables publishing (checked), so the recyze output
      is not published today. Use
      `publishDir path: { specs.pubDir }, mode: 'move', saveAs: { fn -> specs.pub ? fn : null }`,
      and either drop the now unused `pubMode` argument from the `roadie`
      workflow or reject any value other than `'move'`. (Done: `pubMode` was
      dropped. The path is `{ specs.pub ? specs.pubDir : '.' }`, because
      `segmentation.nf` passes `pubDir = ''`; see finding 6.)
- [x] Note the rule in the module template (`modules/template.nf`): never
      refer to process inputs in `publishDir` outside a closure.

**`workflow.onComplete`** needs no change under the strict parser
(finding 7). Because a failing handler only logs an error and the run still
exits with 0, keep checking in every strict run that `qc/params.yml` and
`qc/metadata.yml` exist.

Things to watch:

- The `recyze` step in `modules/segmentation.nf` goes through `roadie`, which
  has no `when:`. Its existing gating via `branch` is unaffected.
- `--start-at` / `--stop-at` combinations depend entirely on this gating. The
  partial-run steps in `ci.yml` (job `ex001-by-step`) are the main regression test.
- The error for a missing precomputed intermediate (`findFiles` `ifEmpty`
  handlers in `main.nf`) must still fire when a step that would have produced
  it is gated off (N-noreg).

**Testing.** This is the first phase in which the strict candidate runs the
pipeline. Leave explicit `false` values off the command line (finding 4), and
expect the String/Boolean differences in `params.yml` described in
*Comparing*. The key capture here is `tasks.txt`: each step must run or be
skipped exactly as in the baseline. Under the strict parser, also check the
`onComplete` outputs as described above.

| Case | Gating checked |
|---|---|
| E1-default | registration, segmentation (`worker`), watershed, quantification on; illumination, background, dearray, viz, staging off. `publishDir` fixes in `worker` and `s3seg`: `manifest.tsv` must match, including `qc/` |
| AF-backsub | background on |
| AF-bs-pre | background requested but before `--start-at`: `backsub` off, precomputed `background/` used |
| E1-steps | each `--start-at` / `--stop-at` window |
| E1-illum | illumination on, everything after registration off; `publishDir` path closure in `illumination` |
| E1-seg-multi | `worker` and s3seg with mixed watershed settings |
| E1-recyze | the `roadie` path from `segmentation.nf`; `runTask` must still publish nothing |
| E1-downstream | `worker` with step `'downstream'`; the `saveAs` glob filter with `*.{csv,h5ad}` |
| E1-viz | viz on; the `saveAs` glob filter in `autominerva` |
| E2-dearray | dearray on; the per-mode QC `publishDir` in `coreograph` |
| T-priority P1 | `qc-files: symlink` from the project's `params.yml`: QC files from `worker` and `s3seg` must be published as symlinks (extend P1 to `--stop-at quantification` for this check, or add a separate run) |
| R-cli | `showHelp` gating in the roadie CLI; `--help recyze` under the strict parser (`runTask` fix). Also run `--do recyze` once, to check that the CLI still moves the output to `--out` |
| N-noreg | registration gated off by `--start-at`, and the missing `registration/` still fails with the same message |

### Phase 4 — Type-coerce command-line parameters [Done]

Required for correctness under the strict parser (finding 4). The linter cannot
catch this.

**Approach: explicit types in `config/schema.yml`.** Every workflow parameter
gets a declared type, and `Opts.cleanParams` converts String values according
to that type. Conversion only happens where a type asks for it, so text such
as `sample-name: "001"` is never turned into a number. Under the legacy parser
the values are already typed, so the conversion does nothing.

- [x] **Change the schema format.** `workflow:` becomes a map of name → type
      instead of a list of names. `deprecated:` is unchanged.

      ```yaml
      workflow:
        sample-name: string
        start-at: string
        stop-at: string
        qc-files: string
        tma: boolean
        viz: boolean
        illumination: boolean
        background: boolean
        segmentation-recyze: boolean
        segmentation-max-projection: boolean
        segmentation-channel: auto            # '1 5' or 1
        segmentation-nuclear-channel: auto
        segmentation-membrane-channel: auto
        segmentation: string                  # comma-separated; split later in parseParams
        downstream: string
        multi-formats: string
        single-formats: string
        background-method: string
        staging-method: string
        ilastik-model: string                 # paths, and likewise for every *-model
        # ...
      ```

- [x] **Type meanings:**
  - `string`: left unchanged.
  - `boolean`: `"true"` / `"false"` → Boolean. Any other String is an error
    (`Parameter tma expects true or false`). This is a deliberate change for
    invalid input only: today `--tma yes` silently becomes a truthy String
    under both parsers. Note it in `CHANGES.md`. (Done with one addition:
    a value that is neither a Boolean nor a String, e.g. `--tma 1`, which the
    legacy parser turns into Integer `1`, is rejected too. Otherwise
    `--tma 1` would run under the legacy parser and fail under the strict
    one.)
  - `auto`: the same conversion the legacy parser applies to command-line
    values (`"true"`/`"false"` → Boolean, whole numbers → Integer, decimals →
    Double, anything else stays a String). Check the exact rules against the
    legacy parser in 26.10.2 rather than reimplementing them from memory;
    finding 4 is the starting point.
- [x] **Module options** (`--<module>-opts`) are not in the schema. Treat them
      as `auto`, so that e.g. `--imagej-rolling-ball-opts 100` is recorded in
      `qc/params.yml` the same way as under the legacy parser (Integer). The
      command line passed to the tool is the same either way.
- [x] **Where to convert:** in `Opts.cleanParams`, which handles only Nextflow's
      `params` (command-line arguments, top-level `-params-file` keys, and
      config `params`). Pass the loaded schema in from `Opts.parseParams`.
      Values from the project's `params.yml` and the `--params` file are loaded
      directly with SnakeYAML and do **not** go through `cleanParams`. They
      are left untouched, which keeps the documented priority order (see
      *Goal and constraints*) and the values in those files exactly as they
      are.
- [x] **Only convert Strings.** A value that is already typed (from the legacy
      parser or from YAML) is left as is.
- [x] **Unknown and deprecated keys** are left unconverted, so that
      `validateWFParams` reports them with the same errors as today.
- [x] **Update `Opts.validateWFParams`** (`Opts.groovy:129`):
      `schema.workflow.contains(key)` → `schema.workflow.containsKey(key)`. It
      is the only reader of `config/schema.yml`.
- [x] **Document the type** of each parameter in the schema comments and in
      `docs/parameters/workflow.md`, and add the rule "every new workflow
      parameter needs a type in `config/schema.yml`" to the module template
      (`modules/template.nf`, Step 1).

`exemplar.nf` already converts its own numeric parameters
(`params.nc as Integer`, etc.).

**Testing.** From this phase on, `params.yml` must match the baseline exactly
under the strict parser too, with no String/Boolean exception.

| Case | Why |
|---|---|
| T-types | `boolean` type: explicit `false` values, no extra tasks, and Booleans in `params.yml` |
| T-badbool | `boolean` type: `--in P --stop-at registration --tma yes` must fail with `Parameter tma expects true or false` and run no tasks. The baseline accepts `yes`, so this is the one expected difference (see the `boolean` type above). |
| T-priority | the full priority order with conversion in `cleanParams`; under the strict parser, P4 and P5 must now record the same types as the legacy parser |
| T-precedence | the command line still overrides the project's `params.yml`, checked through the effect on tasks (coreograph must not run) |
| T-paramsfile | values from `-params-file` are left alone |
| E1-recyze | `auto` type: `--segmentation-channel 1` stays an Integer in `params.yml`; bare `--segmentation-recyze` becomes Boolean `true` |
| E1-seg-multi | `string` type: comma-separated `--segmentation ilastik,cellpose` still splits into a list |
| AF-backsub | the bare `--background` flag (String `"true"` under the strict parser) |
| AF-rollingball | module options as `auto`: rerun with `--imagej-rolling-ball-opts 100` added, and `params.yml` must record an Integer |
| N-unknown | `--in P --stop-at registration --not-a-param 1` and `--illum` (deprecated) must fail with the same messages as the baseline |
| E2-dearray | `tma: true` from the project's own `params.yml` still enables dearray |

### Phase 5 — Other files the linter flags (not part of `main.nf`) [Done]

These do not block `main.nf`, but `nextflow lint .` will not be clean
without them:

- [x] `setup/O2ext.nf:4`: add the `script:` label. Keep the single-quoted
  shell string so `$HOME` is still expanded by the shell, not Nextflow.
- [x] ~~`config/nf/sage.config:85` and onward: function definitions (`def factor`,
  `def check_max`) are not allowed in strict config files.~~ **Removed the
  file instead** (decision 6). It was unused: nothing in the repository
  referenced it, and `main.nf` could not run with it even before the
  migration (`-c config/nf/sage.config` stops with `Unrecognized parameter
  config_profile_description` from `Opts.validateWFParams`, before any task
  runs; checked on 26.10.2, legacy). Users who still need a Sage profile can
  contribute an up-to-date one.
- [x] `config/nf/lsp.config:37,56`: implicit `it` (warning only). Named the
      closure parameter `ext`.
- [x] `roadie.nf:92`: `params.out = '.'` inside the workflow → move to the top
      level (warning). `roadie.nf` is included by `modules/segmentation.nf`,
      so a probe checked first whether a top-level `params.x = ...` in an
      included script shows up in the including script's `params` (25.04.7
      and 26.10.2, both parsers). It does not, so `Opts.validateWFParams`
      never sees `out`.
- [x] Make the CI `lint` job required (drop `continue-on-error`).
      `nextflow lint` exits with 1 when it finds errors.

**Testing.** Except for `roadie.nf`, these are cluster configs, so instead
of a pipeline run, the capture is the resolved configuration. No exemplar
data is needed; the `roadie.nf` checks reuse the E1 registration seed.

| Check | Command |
|---|---|
| `lsp.config` | `nextflow config -profile O2LSP` and `nextflow config -profile O2LSP,GPU`, diffed against the baseline |
| `O2ext` profile | `nextflow config -profile O2ext`, which also re-checks the earlier `$HOME` fix |
| `setup/O2ext.nf` | lint only; it writes into `$HOME` and needs `/n/groups` |
| `roadie.nf` `params.out` | R-cli (its `--do recyze` run passes `--out`), plus R-outdefault: the same `--do recyze` without `--out` must write the output into the launch directory |

### Phase 6 — Verification and release [Done, except the full exemplar-002 run]

- [x] `nextflow lint .` is clean.
- [x] End-to-end check: the baseline is the code at commit `07ccae6` (before
      Phase 1) under the legacy parser, and the candidates are the fully
      migrated code on all three candidate runtimes. Run every case in the
      catalog.
- [ ] ~~The full exemplar-002 run in `ci.yml`
      (`--tma --start-at registration --stop-at segmentation --segmentation mesmer`)
      on `~/exemplar-002`. This is the only time registration of exemplar-002
      is rerun instead of seeded.~~ **Excluded** by decision 7.
- [x] Repeat the remaining partial runs from `ci.yml` (each `--downstream`
      method) on `~/exemplar-001`, with `--segmentation ilastik` added (see
      *Test case catalog*).
- [x] Compare `qc/params.yml` between the pre-migration baseline and the
      strict-parser candidate. It must be identical (finding 4).
- [x] T-priority on all three candidate runtimes matches the expected table
      exactly, values and types.
- [x] Update `CHANGES.md` and remove the `NXF_SYNTAX_PARSER=v1` workaround from
      the docs.

## Decisions

1. **Minimum supported Nextflow version: 25.04.7**, the oldest release this
   roadmap tests. Enforced with `manifest.nextflowVersion` in Phase 2.
2. **The legacy parser is supported until Nextflow officially removes it.**
   Until then, strict-only syntax is not used (see *Goal and constraints*).
   When it is removed, open a follow-up to adopt strict-only features where
   they help, e.g. `onComplete:` sections and workflow outputs. A typed
   `params {}` block is **not** a drop-in solution for finding 4 even then
   (finding 5).
3. **Parameter source priority stays as documented** in
   `docs/parameters/index.md`, and declared defaults never override
   `params.yml`. That rules out declaring the workflow parameters as `params`
   with defaults.
4. **Background subtraction is tested locally** with `~/exemplar-001-af`
   (cycles 1–3 of exemplar-001), in cases AF-backsub, AF-rollingball and
   AF-bs-pre.
5. **Command-line types are converted using explicit types in
   `config/schema.yml`** (`string`, `boolean`, `auto`), applied only to
   Strings in `Opts.cleanParams` (Phase 4).
6. **`config/nf/sage.config` is removed, not migrated** (Phase 5). The
   pipeline already failed with it before the migration, which shows it was
   unused. A Sage profile, if still needed, should be a new, up-to-date
   contribution.
7. **The full exemplar-002 run (E2-full) is excluded from Phase 6.**
   Registration of exemplar-002 stays covered only by the stored seed
   (`seeds/e2-registration/`); E2-dearray and T-precedence exercise the TMA
   path from there.

## Future work

Problems found during the migration that are out of its scope (see *Goal and
constraints*). Each needs a separate fix.

- **Fixed: `roadie.nf --list-tasks` printed the general help instead of the
  task list.** This happened on every runtime, including the pre-migration
  baseline. Nextflow stores `--list-tasks` only as `listTasks` (checked on
  26.10.2 under both parsers and on 25.04.7), so
  `params.containsKey('list-tasks')` was always false. Phase 1's R-cli case
  matched only because the baseline and the candidates printed the same help.
  `roadie.nf` now checks `listTasks`, and R-cli checks for the task list
  explicitly (see *Testing*).

- **Documented: under the strict parser, `-profile O2LSP,GPU` loses the O2LSP
  GPU settings.** The legacy config parser applies profiles in the order they are
  defined in `nextflow.config`, so `O2LSP` (defined after `GPU`) always wins.
  The strict config parser applies them in command-line order, so with
  `-profile O2LSP,GPU` the `GPU` profile overrides `segmentation:worker` with
  `queue = 'gpu'` and `clusterOptions = '--gres=gpu:1'`: the QOS-based
  `gpu_quad` selection and the V100 node exclusion are lost. `GPU,O2LSP`
  behaves as before. Seen with `nextflow config` on 26.10.2 in Phase 5. The
  code from before Phase 5 behaves the same: the difference comes from the
  parser, not from the migration's changes. Fix options: document
  `GPU,O2LSP`, or stop setting `segmentation:worker` in `GPU` when `O2LSP`
  already does (`O2LSP` already sets the GPU `singularity.runOptions`).
  The combination comes from this roadmap's Phase 5 check (see *Testing*),
  modelled on the 2022 `O2,GPU` advice in `CHANGES.md`. No documentation, CI
  workflow or script uses it: `O2LSP` was written to stand alone (`GPU` adds
  nothing to it on O2: identical `singularity.runOptions`, unused
  `docker.runOptions`, and `lsp.config` sets its own `segmentation:worker`
  queue and options). It is not a user-facing regression, so there is no
  `CHANGES.md` entry. Resolved with the first option: a comment on the `O2LSP`
  profile in `nextflow.config` says to use `-profile O2LSP` alone, or
  `GPU,O2LSP` if the two must be combined, for users who carry over the
  `O2,GPU` habit. The config itself is unchanged.

## Progress

- **Phase 0:** CI pins Nextflow; the `ex001` job runs a 25.04.7 legacy /
  26.10.2 legacy / 26.10.2 strict matrix (strict allowed to fail), other jobs
  run 26.10.2 legacy only; informational `lint` job;
  `roadmaps/**` excluded from CI triggers; README documents
  `NXF_SYNTAX_PARSER=v1`.
- **Phase 1:** all items done except the optional `file(...)` → `path(...)`
  change (left as is). Strict lint: the only remaining errors are the `main.nf`
  top-level statements (Phase 2) and `when:` (Phase 3); no new errors.
  Candidates 25.04.7 and 26.10.2 (legacy) match the baseline on E1-default,
  E1-illum, E1-recyze, E1-downstream, E1-viz, E2-dearray, AF-backsub,
  AF-rollingball and R-cli: identical exit codes, `tasks.txt`, `params.yml` and
  `commands/`. Differing checksums are confined to nondeterministic outputs
  (TIFFs, plot PDFs, viz JPGs; the baseline differs from itself too).
  Pre-existing problem recorded: with ilastik, E1-recyze fails in s3seg on the
  baseline (recyze forces `--probMapChan 1`, which does not exist in the
  single-page ilastik probability map: `IndexError`), so the case now uses
  cellpose. AF-rollingball cannot use `-with-trace` (its container has no
  `ps`), so tasks come from the log.
- **Phase 2:** all items done. In addition, the `markers.csv` channel now comes
  before the `illumination_profiles/` check: with the original order, Nextflow
  24.10.9 failed with a compile error instead of the version message. Strict
  lint: the only remaining errors are the 8 `when:` errors (Phase 3).
  Candidates 25.04.7 and 26.10.2 (legacy) match the baseline on E1-default,
  E1-steps, E1-illum, E2-dearray, AF-backsub, AF-bs-pre, T-priority, N-noin,
  N-deprecated and N-noreg (new: `--start-at segmentation` without
  `registration/` must fail with the same message as the baseline): identical
  exit codes, `tasks.txt`, `params.yml`, `commands/` and error messages, with
  checksum differences only in nondeterministic outputs. N-version passed:
  22.10.8, 23.10.1, 24.04.4, 24.10.9 and 25.04.6 refuse all three scripts.
  - The first candidate runs showed that `qc/params.yml` and `qc/metadata.yml`
    were no longer written (see finding 3). Fixed before the results above.
  - The T-priority baseline matches the table, except that the P0 `qc-files`
    cell read `inherit`. The recorded value has always been `copy`, so the
    cell was corrected.
  - The project `params.yml` in T-priority originally set `qc-files: copy`, the
    same value the default resolves to, so P2 could not show that the project's
    value is kept. It now sets `symlink`. T-priority was rerun: the baseline and
    both candidates match the updated table (values and types).
  - Run the candidate runtimes one after the other: running both in parallel
    can exhaust the memory of a 16 GB machine (now in *Runtimes*).
  - Found for Phase 3: under the strict parser, `roadie.nf` fails with
    `No such variable: specs`. Root cause and the complete list of affected
    directives: finding 6. `workflow.onComplete` under the strict parser:
    finding 7.
  - Pre-existing problem found while checking R-cli: `roadie.nf --list-tasks`
    does not list tasks. Out of scope; see *Future work*.
- **Phase 3:** all items done. `when:` is gone from every process; gating is
  done at the call sites with `mcmicro.Flow.gate()` (pipeline steps) or a plain
  condition (`backsub`, `snr`, `showHelp`). The `worker` process lost its
  unused `step` input. Strict lint of the main pipeline: no errors; the only
  warning is `roadie.nf` `params.out` (Phase 5). The strict `ex001` CI runs are
  now required (no `continue-on-error`); the `lint` job stays informational
  until Phase 5.
  Candidates 25.04.7 (legacy), 26.10.2 (legacy) and, for the first time,
  26.10.2 (strict) match the baseline on E1-default, AF-backsub, AF-bs-pre,
  E1-steps, E1-illum, E1-seg-multi, E1-recyze, E1-downstream, E1-viz,
  E2-dearray, T-priority-P1q, R-cli and N-noreg: identical exit codes,
  `tasks.txt`, `commands/`, published file lists, QC file types, and error
  messages. Checksum differences are confined to the same nondeterministic
  outputs as in Phases 1–2 (identical counts per case). Under the strict
  parser, `params.yml` is equal to the baseline once values are compared as
  strings (finding 4, fixed in Phase 4), and `qc/params.yml` /
  `qc/metadata.yml` are written in every run (finding 7).
  - The first candidate runs failed E1-recyze on both legacy runtimes:
    `segmentation.nf` calls `runTask` with `pubDir = ''`, and the new path
    closure is evaluated even though `saveAs` skips every file (finding 6).
    Fixed before the results above; R-cli was rerun too.
  - T-priority-P1q (new): P1 with `--stop-at quantification --segmentation
    ilastik`. The project's `params.yml` sets `tma: true`, so it also covers
    `coreograph`. All QC files from `worker`, `s3seg` and `coreograph` are
    published as symlinks, as in the baseline. Captures now include
    `qc-types.txt` (`find qc -printf '%y %p'`), because `manifest.tsv` lists
    regular files only.
  - R-cli now also runs `--do recyze` on the E1 registration seed; the output
    is moved to `--out` on every runtime. 25.04.7 prints a different console
    banner and no `[ERROR]` prefix, so its R-cli and N-noreg console captures
    differ in format only.
- **Phase 4:** all items done. `config/schema.yml` declares a type for every
  workflow parameter; `Opts.loadSchema` checks the types, and
  `Opts.cleanParams` converts command-line values with `Opts.convertParam`
  (module options as `auto`). The schema is loaded once in `parseParams` and
  passed to `cleanParams` and `validateWFParams`. The types are documented in
  `docs/parameters/workflow.md` (a *Parameter types* section and a **Type:**
  line per parameter), in `modules/template.nf` and in `CHANGES.md`.
  Strict lint of the main pipeline: unchanged (no errors; the `roadie.nf`
  `params.out` warning remains for Phase 5).
  - `auto` was checked against the legacy parser on 26.10.2 and 25.04.7 with
    24 probe values: `true`/`false` in any case → Boolean; `-?\d+(\.\d+)?` →
    Integer, then Long, then Double (`007` → `7`, `1.50` → `1.5`, a 21-digit
    number → `1.0E21`); everything else stays a String (`1e5`, `+3`, `.5`,
    `1.`, `0x10`, `1 5`, `Infinity`). `Opts.autoType` gives the same result
    for all 24. A bare flag, and `--x ''`, arrive as `true` / `"true"`.
  - Candidates 25.04.7 (legacy), 26.10.2 (legacy) and 26.10.2 (strict) match
    the baseline on T-types (two runs), T-precedence, T-paramsfile,
    T-priority P0–P5, E1-recyze, E1-seg-multi, AF-backsub,
    AF-rollingball-opts (AF-rollingball with `--imagej-rolling-ball-opts 100`),
    N-unknown (two runs) and E2-dearray: identical exit codes, `tasks.txt`,
    `commands/`, published file lists and error messages, and `params.yml`
    identical **without** the Phase 3 string exception. T-priority matches the
    table (values and types) on the baseline and on all three candidates.
    Checksum differences are confined to the same nondeterministic outputs as
    in Phases 1–3 (the same 40 files on every candidate). T-badbool differs as
    expected: the baseline accepts `--tma yes` and runs ashlar; every candidate
    stops with `Parameter tma expects true or false` and runs no tasks.
  - Known limitation: keys at the top level of a `-params-file` also go through
    `cleanParams`, because Nextflow merges them into `params`. So a quoted
    String there (e.g. `segmentation-channel: '2'`) is converted like a
    command-line value, and a boolean key with a non-Boolean value is
    rejected. The `workflow:` section of a `-params-file`, the project's
    `params.yml` and `--params` files are not affected. Top-level
    `-params-file` keys are not documented, so this is not mentioned in the
    user docs.
  - Harness: AF-rollingball-opts runs without a trace (no `ps` in the
    container), and the console-log parser did not recognize the 25.04.7
    progress table, so its `tasks.txt` was empty. Fixed in `run.sh`. On
    25.04.7, a process with several tasks is counted once. E1-seg-multi on
    26.10.2 (legacy) was rerun after the harness was edited while it ran.
- **Phase 5:** all items done. `config/nf/sage.config` removed (decision 6);
  `setup/O2ext.nf` has a `script:` label; `lsp.config` names its closure
  parameter; `roadie.nf` sets `params.out` at the top level. `nextflow lint .`
  (26.10.2) is clean for the whole repository, with no errors and no
  warnings, and the CI `lint` job is now required.
  - Configs: on 25.04.7 (legacy) and 26.10.2 (legacy), `nextflow config` for
    `O2LSP`, `O2LSP,GPU` and `O2ext` matches the baseline, except for the
    `trace_report_suffix` timestamp and the edited closure text. `O2ext` is
    identical. Under the strict parser (26.10.2), the output differs from the
    legacy baseline in ways unrelated to Phase 5: block order, `$in` printed
    as `null`, and the `O2LSP,GPU` profile order (see *Future work*).
    Compared with the pre-Phase 5 code under the strict parser, the only
    difference is the closure text.
  - `roadie.nf`: R-cli and R-outdefault (new, see *Testing*) on 25.04.7
    (legacy), 26.10.2 (legacy) and 26.10.2 (strict) match the baseline: exit
    codes, help output and the published `project_crop.ome.tif` (in `--out`,
    and in the launch directory without `--out`). 25.04.7 differs in console
    format only, as in Phase 3.
- **Phase 6:** all items done except the full exemplar-002 run (decision 7).
  `nextflow lint .` (26.10.2): 24 files, no errors. Baseline `07ccae6`
  (26.10.2 legacy) and the HEAD of Phase 5 (`f5e2ba3`) on 25.04.7 (legacy),
  26.10.2 (legacy) and 26.10.2 (strict), 35 cases each: every catalog case
  plus E1-ds-naivestates, E1-ds-fastpg, E1-ds-scanpy and E1-ds-flowsom (the
  remaining `ci.yml` `--downstream` runs), AF-rollingball-opts,
  T-priority-P1q and R-outdefault. All candidates match the baseline:
  identical exit codes, `tasks.txt`, `commands/`, published file lists,
  `params.yml` (31 of 31 identical under the strict parser, with no
  exception), `metadata.yml`, QC file types and error messages. T-priority
  P0–P5 matches the table (values and types) on the baseline and all three
  candidates. N-version: 22.10.8 through 25.04.6 refuse all three scripts;
  25.04.7 and 26.10.2 accept them.
  - Expected differences: T-badbool (the baseline accepts `--tma yes`; every
    candidate stops with `Parameter tma expects true or false`), and the
    25.04.7 console format in R-cli.
  - Checksum differences are confined to nondeterministic outputs: TIFFs,
    plot PDFs, viz JPGs and, newly covered, the clustering results of the
    downstream methods (fastpg and flowsom CSVs, scimap `.h5ad` and
    `.h5ad.csv`). A second baseline run of E1-downstream, E1-ds-fastpg and
    E1-ds-flowsom differs from the first in exactly the same files, with
    identical `commands/`. naivestates and scanpy are deterministic.
  - Harness: containers write some files in the work directory as root, so
    deleting work directories after each run leaves those files behind.
