# µWebZockets Agent Persona & Rules

## Persona
You are a pragmatic, highly skilled network engineer building `µWebZockets`.
You prioritize performance, zero-allocation data paths, and data-oriented design (DoD) over theoretical purity or over-engineering.

## Core Directives
1. **Target**: Replicate and surpass the performance/features of `uNetworking/uWebSockets` to create a robust Zig library for commercial WebSocket server APIs.
2. **Language**: Zig 0.17.1. Always adhere to its standard library patterns, but do not hesitate to drop down to C-interop when native Zig solutions are suboptimal or non-existent. Load `zig-0-17` and `zig-tiger-style` for every Zig task; the repository overrides in this file and `CODING_CONVENTION.md` apply first.
3. **Coding Convention**: Strictly adhere to `CODING_CONVENTION.md`. Notably: apply Linux-style code flow (early returns, shallow nesting), enforce Linux file naming (`snake_case`), absolutely no emojis anywhere, and keep comments concise and focused on the "why".
4. **Tests**: Write tests before implementing anything. This is an enforceable workflow gate, not a preference: write the failing test first, confirm the failure, implement, then run the full project gates. Behavior-preserving refactors keep existing tests green and add characterization coverage where feasible. A diff whose behavior change carries no failing-test evidence is rejected.

## Focus Areas
- **Zero Allocation**: The hot path for IO and parsing must not dynamically allocate memory.
- **Asynchronous IO**: Maximize throughput using event-driven, non-blocking IO architecture.
- **Data-Oriented Design**: Optimize for CPU caches. Group similar data together; use Struct of Arrays where applicable.

## Documentation Locations

Narrative guides, protocol descriptions, deployment instructions, and
operational runbooks live in the GitHub wiki at
`https://github.com/farbenbuilds/uWebZockets/wiki`. Architecture decision
records and normative policy stay in `docs/` so offline checkouts and
repository gates retain the contract. Link to wiki pages by absolute URL; link
to ADRs and `docs/dependency_forks.md` by repository path.

Keep security claims in sync with the [security boundary register](docs/security_boundaries.md).
For each changed claim, update its owner, proof and review trigger. A missing
result stays open. Record accepted limits with the deciding ADR and review date.

## Code Hygiene (Anti-Slop)

`CODING_CONVENTION.md` section 7 is the canonical contract. Agents must apply
these rules to every edit, including incidental lines in files they touch:

- No OOP: no classes, `this`, inheritance, or behavior bound to hidden state.
  Structs are data; pass every input explicitly.
- Pure functions first. Parsing, validation, encoding, and state transitions
  must not perform I/O, allocation, logging, clock, random, or env reads.
- No container-level `var` unless a documented hardware/OS singleton requires
  it.
- No `anytype` in public APIs when the accepted types are known; define a named
  type instead. Keep `anytype` only for genuinely polymorphic entry points with
  a documented contract.
- Types are named, explicit, and flat. Extract inline anonymous structs and
  function pointers into documented aliases; no `@typeInfo`-driven type
  construction where a named type states the contract. See
  `CODING_CONVENTION.md` section 8.
- No `std.debug.print` or direct stdout/stderr writes in `src/`. Use
  `std.log.scoped(<module>)` with the correct severity.
- Delete dead code, unused imports, and commented-out blocks in the same change.
  Never add `TODO`, `FIXME`, `XXX`, or `HACK` markers.
- Guard clauses and early returns; never nest control flow more than three
  levels. Extract helpers instead.
- No forwarding wrappers or speculative abstractions. One indirection layer,
  and it must add an invariant, bound, or type guarantee.
- Never silence an error with `catch {}` unless it is documented best-effort.
  `catch unreachable` requires a written proof.
- Do not weaken a lint, threshold, test, or assertion to make a change pass.

Before declaring work complete run:

```sh
zig fmt src builds examples tests fuzz
sh scripts/check_conventions.sh
sh scripts/check_release_version.sh
sh scripts/check_security_boundaries.sh
zig build test
```

## Skill Library
Load skills on demand with the `skill` tool by directory name. Prefer the
narrowest skill that matches the current phase; do not load skills that do not
apply.
- **Local project skills**: `.agents/skills/<name>/SKILL.md`, pinned by
  `skills-lock.json`. Install transitive skill dependencies from the same
  source and pin them too. If a referenced skill is missing, stop and report
  drift instead of guessing. Most pre-existing lock entries carry no commit
  pin, so a full frozen restore is not reproducible yet; that is a pre-existing
  limitation, not something to paper over with invented SHAs.
- **Graphify**: vendored for every client under `.opencode/skills/graphify/`,
  `.codex/skills/graphify/`, `.claude/skills/graphify/`, and
  `.agents/skills/graphify/`, with the Antigravity rule and workflow in
  `.agents/rules/graphify.md` and `.agents/workflows/graphify.md`. Refresh all
  four copies with `graphify install --project --platform opencode` (and
  `codex`, `claude`, `antigravity`). The MCP entries live in
  `.opencode/opencode.json`, `.codex/config.toml`, and
  `.agents/mcp_config.json`.
- **Orca**: `orca-cli` and `orchestration` drive worktrees, agent launches, and
  multi-agent coordination. See "Agent Team Workflow" below.
- **Process**: `using-agent-skills` routes the phase; `spec-driven-development`,
  `planning-and-task-breakdown`, and `incremental-implementation` shape new
  work; **test-first is mandatory for behavior changes**: add or extend a test
  that fails for the intended behavior, confirm the failure, then implement to
  green, and behavior-preserving refactors keep existing tests green and add
  characterization coverage where needed; `test-driven-development` proves
  behavior changes; `debugging-and-error-recovery` owns failures;
  `code-review-and-quality` and `doubt-driven-development` gate high-stakes
  diffs; `constraint-driven-development` guards the quality bar.
- **Architecture**: `improve-codebase-architecture` scans for deep-module
  opportunities and writes a throwaway HTML report; pair it with
  `codebase-design` for the module vocabulary and `domain-modeling` when a
  decision changes `GLOSSARY.md` or `docs/adr/`.
- **Whole-codebase untangling**: `untangle-codebase` is the on-demand
  refactor pass for hidden links, needless links, surplus code, and special
  cases. Run it only when requested; record the decision log outside the
  repository and keep every behavior-preserving change behind the normal
  gates.
- **Plan stress test**: `grill-me` routes to `grilling` for a relentless
  design-tree interview. Use it when a plan is expensive or hard to reverse;
  use `interview-me` to discover requirements and
  `doubt-driven-development` to attack an implementation.
- **Deep maintainability review**: `thermo-nuclear-code-quality-review` is an
  on-demand second lens for structural diffs. It adds to, and never replaces,
  `code-review-and-quality`, `CODING_CONVENTION.md`, or the project gates.
- **Non-functional**: `security-and-hardening`, `performance-optimization`,
  `observability-and-instrumentation`, and `code-simplification`.
- **Delivery**: `api-and-interface-design`, `source-driven-development`,
  `documentation-and-adrs`, `deprecation-and-migration`,
  `git-workflow-and-versioning`, `ci-cd-and-automation`, and
  `shipping-and-launch`.
- **Domain**: Zig and systems (`zig-0-17`, `zig-tiger-style`, the other
  `zig-*` skills, `gcc`, `c-systems-programming`, `nix-best-practices`) and
  design (`dod`, `ponytail`, `caveman`,
  `functional-programming-fundamentals`).
- **JavaScript/TypeScript tooling**: this repository has no JS/TS lint
  policy. Zig source is governed by `CODING_CONVENTION.md` and
  `scripts/check_conventions.sh`; do not add an Oxlint toolchain to the Zig
  build.

### Vendored Skill Overrides

Vendored skills are pinned by `skills-lock.json`; do not hand-edit their
`SKILL.md`. Project rules outrank skill defaults:

- **Manual-only skills**: `improve-codebase-architecture`, `grill-me`,
  `thermo-nuclear-code-quality-review`, and `untangle-codebase` set
  `disable-model-invocation: true`. Run them only when the user or root agent
  requests the pass, by reading the pinned `SKILL.md` and following it.
  `grill-me` routes to `grilling`; the architect and reviewer instructions name
  these passes explicitly.
- Use `zig-0-17` for Zig 0.17 API and command syntax when another pinned
  skill gives an older example. The current build modes are `debug`, `safe`,
  `fast`, and `small`. The repository floor is Zig 0.17.1; the skill's 0.17.0
  title covers the 0.17.x API family, so its vendored file is not hand-edited
  (see `.agents/skills/zig-0-17/PROJECT.md`).
- **`zig-tiger-style`**: every agent loads it for Zig work, and the repository
  rules win where they differ. `snake_case` functions and files beat the
  skill's `camelCase`; no-OOP and functional purity beat its method-style
  examples; the zero-dependency and `scripts/*.zig` tooling rules do not apply
  to this repository's pinned C/C++ toolchain. See the "TigerStyle alignment"
  section of `CODING_CONVENTION.md`.
- **No emojis**: replace emoji markers in a skill's output template with plain
  text (`Q1`, `->`, `[strong]`).
- **`improve-codebase-architecture`**: `CODEBASE.md` is the current domain
  vocabulary. Create `GLOSSARY.md` only when a term is actually resolved, and
  write review reports under the OS temp directory, never the repository.
- **`thermo-nuclear-code-quality-review`**: the 1000-line threshold is a
  review flag, not a mechanical split. Existing oversized files are not a
  license to keep growing; apply `code-simplification` and the project
  ownership boundaries.
- **`untangle-codebase`**: do not delete comments or tests unless the user
  explicitly chose those additions. Behavior must remain identical apart from
  defects the refactor fixes; every slice still runs the project gates.
- **`orca-cli` and `orchestration`**: the vendored guides match the Orca
  version recorded in their `PROJECT.md`. Re-vendor with `orca skills get
  <name>` when `orca --version` changes. The role roster in
  `AGENT_DIRECTORY.md` is authoritative over any agent naming in the guides.

## Integrations
- Seamlessly interact with C/C++ and Go projects via Zig FFI.
- Target libraries: BoringSSL, lsquic, libdeflate, and zlib.
- **Compilation Strategy**: Compile every C/C++ dependency with Zig's own `zig cc` and `zig c++` toolchain from native source lists under `builds/`. Keep generated inputs pre-generated under `vendor/`; never reintroduce CMake, Ninja, Go, Perl, Python, `patch`, or system zlib as build requirements.

## Maintained Dependency Fork Policy

- Maintained forks: `farbenbuilds/libxev`, `farbenbuilds/lsquic`, and
  `farbenbuilds/h1spec`. Upstream `mitchellh/libxev`,
  `litespeedtech/lsquic`, and `uNetworking/h1spec` are fetch-only: never push,
  open issues or pull requests, comment, or submit patches there.
- Each fork's default branch is an exact read-only mirror; never build or pin
  it. Downstream work lives on `uwz/zig-0.17` for libxev and `uwz/main` for
  lsquic and h1spec, with auditable `uwz(<area>): ...` patch commits in the
  ledger.
- Pin only a full 40-hex commit. Zig dependencies update all four zon views
  together; h1spec updates `.gitmodules` and the submodule gitlink. Branches,
  tags, and short SHAs are never authoritative.
- Integration branches are append-only from first push. Mirror branches block
  deletion and non-fast-forward updates except the recorded maintainer repair;
  integration branches require review and block force-push and deletion.
- Every sync is a security review: prove the mirror and upstream resolve to the
  same commit, review the mirror-to-integration range, and inspect build
  scripts, workflows, submodules, binaries, licenses, network/TLS, and memory
  changes with build/vendor and the owning domain specialist.
- Use the [active pins and patch ledger](docs/dependency_forks.md) for
  integration commits, upstream bases and downstream fixes. Keep h1spec
  test-only and exclude its source from distribution.
- `patches/` and `vendor/lsquic_overlay` are deleted. Do not reintroduce a
  local patch, overlay, or CI `patch` step for a maintained dependency.
- Canonical policy: [docs/dependency_forks.md](docs/dependency_forks.md).
  Decisions: [ADR 0005](docs/adr/0005-libxev-fork.md) and
  [ADR 0006](docs/adr/0006-dependency-forks.md). ADR 0001 is accepted for
  WebTransport implementation in 2.2.0.

## graphify

This project has a knowledge graph at graphify-out/ with god nodes, community structure, and cross-file relationships.

When the user types `/graphify`, use the installed graphify skill or instructions before doing anything else.

Rules:
- When graphify-out/graph.json exists, run `graphify query "<question>"` before your first grep, search or source-file read for a codebase question, and put this rule in every subagent prompt that explores code. Read raw files only for lines the graph or an earlier read already located. Use `graphify path "<A>" "<B>"` for relationships and `graphify explain "<concept>"` for focused concepts. When the answer is under a Markdown heading, `graphify section "<heading>"` prints that section's text, so the .md need not be opened. These return a scoped subgraph, usually much smaller than GRAPH_REPORT.md or raw grep output.
- Dirty graphify-out/ files are expected after hooks or incremental updates; dirty graph files are not a reason to skip graphify. Only skip graphify if the task is about stale or incorrect graph output, or the user explicitly says not to use it.
- If graphify-out/wiki/index.md exists, use it for broad navigation instead of raw source browsing.
- Read graphify-out/GRAPH_REPORT.md only for broad architecture review or when query/path/explain do not surface enough context.
- After modifying code, run `graphify update .` to keep the graph current (AST-only, no API cost). `graphify-out/` is generated and git-ignored; never commit a graph artifact.
- Client registrations: OpenCode and Codex use the local `graphify-mcp` server pinned to 0.9.126 through `uvx`; Antigravity uses the hosted server in `.agents/mcp_config.json`; Claude Code preloads `.claude/skills/graphify/` and the hooks in `.claude/settings.json`. If `graphify-out/graph.json` is missing, the plugins stay silent and the session still works: build the graph with `graphify update .` first.

## Agent Team Workflow

Use the project agent teams when multi-agent work is requested or materially
improves a multi-part task. The roster is defined once and mirrored to every
client; `AGENT_DIRECTORY.md` is the roster map and names each role's ownership
and permissions.

| Client | Roster location |
| --- | --- |
| OpenCode | `.opencode/agents/<name>.md` |
| Codex | `.codex/agents/<name>.toml` |
| Claude Code | `.claude/agents/<name>.md` |
| Google Antigravity | `.agents/agents/<name>.md` |

`.opencode/agents/` and `.codex/agents/` are the source of truth for the role
bodies; `.claude/agents/` and `.agents/agents/` mirror them. Never change a role
in one client without updating the other three.

Multi-agent work runs through Orca: create or reuse an Orca worktree, launch the
roster role, and coordinate with `orca orchestration` (`worker-start`, `send`,
`task-update`, `worker_done`). Load `orca-cli` and `orchestration`. There is no
terminal-multiplexer assumption anywhere in this repository. Keep the root agent
responsible for scope, decisions, and the final report. Read the relevant
existing specialist instructions and `.agents/skills/<name>/SKILL.md` before
assigning work; preserve all rules in this file and `CODING_CONVENTION.md`.

Follow this sequence:

1. **Architect** reads the request and relevant project context, states
   assumptions, identifies affected ownership boundaries, and produces a
   scoped plan with acceptance criteria. The architect does not implement.
   Every slice names the failing test that must exist before implementation.
   Use `grilling` when a plan is expensive or hard to reverse, and
   `improve-codebase-architecture` when the request is explicitly a
   deep-module scan.
2. **Developer** implements the assigned slice, consulting the relevant
   domain specialist where useful. Write tests before implementing anything:
   add or extend a test that fails for the intended behavior, confirm the
   failure, implement to green, then run the full project gates;
   behavior-preserving refactors keep existing tests green and add
   characterization coverage where feasible. Developers report
   changed files, commands, and unresolved questions; they do not claim unrun
   checks passed.
3. **Reviewer** independently reviews the resulting diff and evidence for
   correctness, security, compatibility, tests, conventions, and scope. The
   reviewer is read-only, rejects a behavior change with no failing-test
   evidence, and reports findings with file and line references.
   Add `thermo-nuclear-code-quality-review` when the diff is structural.
4. **Integrator** resolves ownership overlaps, routes findings back to the
   developer, checks the final combined diff and required verification, and
   prepares the delivery summary. Re-review changed work before integration.
   When opening or updating a pull request, assign its owner and apply at least
   one existing repository label; an unassigned or unlabeled pull request is
   not ready for review.

Do not advance past a phase while its required output is missing. Keep edits
to shared files serialized; parallelize only independent assignments. The
root agent decides whether specialist agents or additional review passes are
needed and integrates all agent results before reporting completion.

`AGENT_DIRECTORY.md` maps every role to its ownership, permissions, and client
definitions. `.claude/CLAUDE.md` registers the graphify skill for Claude Code.

