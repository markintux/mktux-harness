# mktux Harness

> 🇧🇷 [Documentação em português](README.pt-BR.md)

A plugin for **Claude Code** and **Codex CLI** that takes a project from idea to
running code in a structured way: formal specification, phased planning, and
autonomous execution with mechanical validation — while keeping a human in control
at every decision point.

One repository, two engines, zero files copied into your projects.

One stack-agnostic core, with stack profiles on top for Laravel (Sail), Node.js
and Python; Go and Rust projects run on the generic path. See
[Stack profiles](#stack-profiles).

It also ships a white-box **security audit** built on the same principles. It
maps every entry point and checks the map against an independent enumeration,
audits it item by item in cold sessions, and reproduces the findings with
proofs of concept run in an isolated Docker sandbox. An independent verifier judges every
verdict, you decide what to fix, and `ralph` applies the fixes, regression test
first. See [Security audit](#security-audit).

---

## Table of contents

- [The problem](#the-problem)
- [How it works](#how-it-works)
- [Installation](#installation)
- [Getting started: a real example, from zero to commit](#getting-started-a-real-example-from-zero-to-commit)
- [The pipeline in detail](#the-pipeline-in-detail)
- [ralph in detail](#ralph-in-detail)
- [Hooks and telemetry](#hooks-and-telemetry)
- [Stack profiles](#stack-profiles)
- [Long-term memory](#long-term-memory)
- [Security audit](#security-audit)
- [What your project needs](#what-your-project-needs)
- [Command reference](#command-reference)
- [Troubleshooting](#troubleshooting)
- [What's in the box](#whats-in-the-box)
- [Credits](#credits)

---

## The problem

You hand a large feature to an agent. It starts well, and halfway through it
rewrites a screen that already worked, invents a migration nobody asked for, or
declares "implemented" something that does not exist. You find out three days
later.

The cause is not the model. It is that **a whole feature does not fit in one
session**, and a long session loses track of what must not be touched.

The mktux Harness attacks that with two ideas:

1. **Specification before code.** Four versioned artifacts that record decisions —
   including the negative ones, what must *not* change. Each stamps which version
   of its input it was born from, so you know when one goes stale.

2. **One cold session per phase, and four mechanical gates.** `ralph` splits the
   plan into phases, runs each in a fresh isolated session, and only considers a
   phase done when it clears four checks — none of which is "the agent said it
   finished".

---

## How it works

```
  /mktux:plan <slug> "<idea>"       router: reports state, advances ONE step
        │
        ├──▶ 0. feature-brief.md          interview → your intent, in your words
        │                                 ← the "must NOT change" field matters most
        ├──▶ 1. feature-description.md    scope, rules, what is reused
        ├──▶ 2. user-stories.md           testable criteria, US-N.N ids
        ├──▶ 3. database-schema.md        DBML, or "this feature has no migration"
        └──▶ 4. project-phases.md         the plan ralph executes
        │
        ▼
  ralph docs/features/<slug>/project-phases.md
        │
        ├── Phase 1 ─▶ cold session ─▶ gate 0 ─ 1 ─ 2 ─ 3 ─▶ commit
        ├── Phase 2 ─▶ cold session ─▶ gate 0 ─ 1 ─ 2 ─ 3 ─▶ commit
        └── Phase N ─▶ ...
        │
        ▼
  /mktux:review-phases N    conventions + security audit of that commit
```

Every downward arrow is your decision. The harness never skips two steps at once,
and never starts writing code without a plan you have read.

### The four gates

A phase becomes a commit only when it clears all of them. **None of them is the
agent's exit code.**

| Gate | What it checks | Fails the phase? |
|---|---|---|
| **0** | the engine actually finished, no protocol error, within `RALPH_SESSION_TIMEOUT` | yes |
| **1** | did the session write code? A **signal**, not a verdict — a phase already correctly implemented writes nothing. The exception: a session that wrote nothing **and** called no tool did not work, so the phase stops at once, without fix cycles | only in the exception |
| **2** | the project's test suite, run **by ralph**, outside the agent's session | yes |
| **3** | an independent read-only verifier that judges **task by task** | yes |

Gate 3 is what catches the lie. It runs in a separate session, on a cheap model.
ralph hands it the phase's tasks already numbered, plus the files the phase
changed as a starting point. On Claude it has `Read`, `Glob` and `Grep` only —
**no Bash, no shell, no git**; on Codex it runs in a read-only sandbox, told not to
run builds or tests. For each task in the plan it emits exactly one line:

```
TASK 1: DONE
TASK 2: INCOMPLETE — CsvFile has no toString() method
TASK 3: NOT-CODE — needs a human to run `sail npm run build`
```

`INCOMPLETE` fails the phase and triggers a fix cycle. `NOT-CODE` does not fail —
it becomes a manual pending item in the report.

The cheap verifier misreads. In a real run it read lines 1-260 of a 397-line
file and failed the methods it never reached; the fix cycle checked the code,
changed nothing, and the phase got stuck with correct code. So when a fix cycle
leaves the failed code untouched, ralph sends the same code once to an
**appeal**: a fresh verifier session on the implementation model and effort.
If it passes, the phase closes; if it fails, both readings agree and the phase
stops.

A verdict with no reads is no verdict. The prompt carries the phase, not the
code, so every `DONE` or `INCOMPLETE` has to come from some file. In a real run,
the verifier revalidating a committed phase ran zero commands and answered
11/11 `DONE` in 8 seconds. ralph counts the reads — `exec` blocks in the Codex
transcript, `num_turns` in Claude's JSON — and treats a verdict with none like a
verifier that never answered: a fresh session on the implementation model, and
if that one reads nothing too, the phase stops without a fix cycle.

A task the plan types as `- [ ] (manual) …` — run the formatter, build assets,
check on a real phone — never reaches the verifier. ralph leaves it out of the
numbered list, drops any verdict on it, and lists it under *Pendencias manuais*
at the end of the run: the checklist for whoever opens the PR.

A phase marked `**Check-only phase**` — the close-out that only asserts state —
gets no session up front. ralph runs gates 2 and 3 against HEAD; green closes the
phase with no session and no commit, red opens cycle 1 as a fix with the verdict
in hand. In a real run, a phase like that opened a session, wrote nothing and
spent 2.4M input tokens to reach the same verdict. A phase already committed on
the branch with ralph's message — `feat(phase-N): <title>`, say after you
committed a stuck phase's work by hand — takes the same path on the next run:
the gates judge HEAD, and only a red gate opens a session.

A phase whose deliverable lives in a path `.gitignore` excludes — local config,
private data — is invisible to git. ralph also hashes the ignored paths the
judged tasks cite in backticks, so writing there counts as a write: a fix cycle
that only touches them is not mistaken for a stuck one, and the phase closes
without a commit, saying why. Only cited paths count: test caches and
dependencies change on every suite run without being the phase's work.

The verifier reads only the phase, so when the plan is wrong it enforces the
error. In a real run a session checked the CSS config, found that the token the
task named did not exist and used the right one; the verifier failed the task,
and the fix cycle obeyed and shipped the broken style. So the session can
**contest** a task it has confirmed is wrong, ending its answer with
`RALPH-CONTEST: TASK 4 — color-accent is not defined (styles/theme.css:26)`.
The verifier gets the phase's contests and checks the cited evidence in the
code: if it holds, it judges the task by its goal rather than its wording; if
not, the task comes back `INCOMPLETE — contestacao recusada`, and the fix cycle
gets the refusal. A red suite is never accepted — a task that would break
something the phase forbids touching is left undone and contested. The
verifier only runs on a green suite, so a contest over a red one goes to a
**judge** instead: same cheap model, read-only, given the contests and the end
of the suite output. If the contest holds, the next fix cycle may make the
smallest change it names, even in something the phase protected; if not, the
fix cycle gets the refusal. In a real run two phases stopped exactly there —
both contests right, both fixed by hand the next morning the way the session
had described. Nothing waits for a person: the run goes on, and accepted
contests and unlocked files are listed in the final report for review in the
morning. When a phase fails for any other
reason, the report shows the end of the session's last message: it usually
says why it got stuck.

---

## Installation

Three steps, all once per machine.

### 1. Claude Code

```bash
# in the Claude Code prompt, not the terminal
/plugin marketplace add markintux/mktux-harness
/plugin install mktux@mktux-harness
```

Confirm:

```
/plugin
```

`mktux` should be listed as *installed, enabled*. Commands live under the
`/mktux:` namespace — `/mktux:plan`, `/mktux:ralph`, `/mktux:review-phases`.

### 2. Codex CLI

```bash
# in the terminal
codex plugin marketplace add markintux/mktux-harness
codex plugin add mktux@mktux-harness
```

Confirm:

```bash
codex plugin list
```

Codex has no plugin slash commands. There the harness surfaces as **skills** — ask
in natural language ("generate the phase plan for feature X") and the matching
skill loads.

### 3. `ralph` on your PATH

Neither Claude Code nor Codex exposes a plugin binary on the PATH. The harness
generates a wrapper that resolves the plugin path at run time — so
`plugin update` updates `ralph` along with it, with nothing to re-run.

```bash
# Claude Code (inside a session, the variable is already set)
bash "$CLAUDE_PLUGIN_ROOT/scripts/mktux-setup.sh"

# Codex
bash "$PLUGIN_ROOT/scripts/mktux-setup.sh"
```

Not sure where the plugin landed? Find it:

```bash
ls -d ~/.claude/plugins/*/mktux*/scripts 2>/dev/null
ls -d ~/.codex/plugins/cache/*/mktux*/*/scripts 2>/dev/null
```

Expected output:

```
mktux-harness — instalando comandos:
  instalado: /home/you/.local/bin/ralph
  instalado: /home/you/.local/bin/ralph-watch

PATH ok. Teste com: ralph --help
```

If it warns that `~/.local/bin` is not on your PATH, add to `~/.bashrc`
(Linux) or `~/.zshrc` (macOS):

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Open a new terminal and confirm:

```bash
ralph --help
```

### Operating system

Linux is the primary environment (tested on Ubuntu 26.04, with GNU coreutils
and `mawk`); macOS is still supported. The harness is bash + Python and needs
`git`, `jq` and `python3` on the PATH:

```bash
sudo apt install -y git jq python3   # Debian/Ubuntu
brew install jq                      # macOS (git and python3 ship with the Xcode CLT)
```

Laravel projects on Sail need Docker with your user in the `docker` group
(`sudo usermod -aG docker "$USER"`, then log in again).

### Engine prerequisites

```bash
# Codex (ralph's default engine)
npm install -g @openai/codex
export OPENAI_API_KEY=...

# Claude
npm install -g @anthropic-ai/claude-code
export ANTHROPIC_API_KEY=...
```

### Developing the harness itself

To point `ralph` at your own clone instead of the installed plugin:

```bash
export MKTUX_HARNESS_ROOT=~/projetos/mktux-harness/plugins/mktux-harness
```

The harness's own suites run offline, with mock engines and no tokens spent:

```bash
cd plugins/mktux-harness
scripts/test-ralph.sh      # ralph: gates, cycles, limits, dashboard, profiles
scripts/test-layout.sh     # manifests, profiles, skill references, hooks, mktux-profile, core guard
scripts/test-check-surface.sh  # security inventory gate, one round per awk (gawk, mawk, busybox)
scripts/test-check-sandbox.sh  # audit sandbox gate, with fake docker and curl, one round per awk
scripts/test-ralph-audit.sh    # ralph --audit, with a fake sandbox.sh, one round per awk
scripts/test-check-triage.sh   # triage gate, ckey parity with ralph --audit, one round per awk
```

---

## Getting started: a real example, from zero to commit

Let's build a real feature: **export the customer list as CSV**, in a multi-tenant
Laravel SaaS, with the export gated to the Business plan.

### Step 0 — the brief

Describe the feature in the command itself. You never author this document.

```
/mktux:plan customer-export "export the customer list as CSV, gated to the Business plan"
```

The brief does not exist, so the router hands off to `plan-feature-brief`. It
reads the codebase **before** asking anything — your role enum, your plan gating,
the screens next to the one you named — then interviews you in batches about only
what it could not detect. It pushes hardest on one question: *what must not change
behavior?* Answering "nothing" is not accepted until it has walked you through the
neighbouring screens it found.

The result is `docs/features/customer-export/feature-brief.md`, in your language,
filled in — no placeholders, no unticked checkboxes:

```markdown
# Feature Brief — Customer export

## O que é essa feature?

A button on the customer list that downloads a CSV of that tenant's customers,
respecting the filters already applied on screen.

## Por que estamos construindo isso?

The owner sends the list to their accountant every month and copies it off the
screen by hand today.

## O que DEVE entrar nessa feature?

- An "Export CSV" button on the customer list
- The CSV respects the search and period filters already applied on screen
- Columns: name, email, phone, signup date, total spent

## O que NÃO entra nessa feature (por hora)?

- Excel/xlsx export
- Scheduled export by email

## O que NÃO pode mudar de comportamento?

- The customer list itself: pagination, search and ordering stay identical
- The "total spent" calculation — it already exists and the dashboard uses it

## Regras de negócio que você já sabe?

- Only the Business plan exports. Starter and Pro see a disabled button with an
  upgrade hint.
- The national ID number never leaves in the file.

## Quem usa essa feature?

- admin (owner) — exports
- staff — deliberately out; does not see the button

## Mexe em dado pessoal?

Yes — name, email, phone. The data leaves the system in a file: yes.
```

> Section titles stay in Portuguese even when you write the content in English —
> they are addresses, and step 1 reads the brief by them.

> The **"O que NÃO pode mudar de comportamento"** section does the heaviest lifting. It
> becomes the `Do not touch` block the harness repeats inside every phase — the
> thing that stops a blind session from rewriting a list that already works.

Prefer to write it by hand? Still supported, same file and same shape — the
template ships next to the `plan-feature-brief` skill. The interview is a
convenience, not a requirement.

Changed your mind later? Re-run `/mktux:plan-feature-brief customer-export "<what
changed>"`. It re-reads what is there and asks only about the delta, then the
stamp goes stale and `/mktux:plan` tells you to regenerate step 1.

### Step 1 — the feature description

```
/mktux:plan customer-export
```

The router now reports state and advances one step:

```
| Artifact                 | State                     |
|--------------------------|---------------------------|
| feature-brief.md         | present                   |
| feature-description.md   | absent                    |
| user-stories.md          | absent                    |
| database-schema.md       | absent                    |
| project-phases.md        | absent                    |

Invoking plan-feature-description: first absent artifact in the chain.
```

The skill reads the brief, **inspects the codebase** (models, routes, policies,
the existing plan config) and writes
`docs/features/customer-export/feature-description.md` with numbered
`Business Rules`, `What exists and is reused`, `Data & Format Decisions`
(encoding, separator, filename) and `Out of Scope`.

If the brief is ambiguous about something that changes the design, the skill
**asks** via AskUserQuestion before writing. It does not resolve a real fork with
a guess.

Read the result. This is the cheapest moment to correct course.

### Step 2 — the user stories

```
/mktux:plan customer-export
```

The router sees the description is ready and advances to `plan-user-stories`. Out
comes `user-stories.md` with stable ids:

```markdown
**US-1.1** — As an owner on a **Business** plan, I want to download the customer
list filtered exactly as I see it on screen, so I can hand it to my accountant.

- Given I am on `/customers?search=maria&from=2026-01-01`
- When I click "Export CSV"
- Then a file named `customers-2026-01-01-to-2026-08-26.csv` downloads
- And it contains the same rows, in the same order, the table renders
- And no column contains a national ID number

**US-3.1** — As an owner on a **Starter** plan, I want to understand why I cannot
export, so I know what to upgrade to.

- Given I am on `/customers` on a Starter plan
- When I look at the export button
- Then it is disabled with an upgrade tooltip
- And a direct POST to `customers.export` returns 403
```

These ids become a **public interface**: every test in the phase plan cites which
stories it covers.

### Step 3 — the schema

```
/mktux:plan customer-export
```

This feature creates no table. The skill does **not** produce an empty document —
it opens with a verdict:

```markdown
## Summary

**This feature adds no migration.** It reads from existing tables only.
If any step of the implementation leads to a migration, the step is wrong —
re-read `feature-description.md`.

## New Tables
None.

## Modified Tables
None.
```

This is not bureaucracy. A cold session that cannot tell whether the feature has a
migration **will invent one**.

### Step 4 — the phase plan

This is where the harness earns its keep. Out comes `project-phases.md` in the
exact contract `ralph` executes:

```markdown
## Phase 2: Export action and plan gate

**Goal:** Build the CSV export action behind a Business-plan gate.

**Read first:** `feature-description.md` next to this file, section
"Data & Format Decisions".

**Do not touch in this phase:** `CustomerListController`, the customer index
Blade view, and `CustomerTotalSpentQuery` — the list, its pagination and the
total-spent calculation must behave exactly as before.

**Conventions here, to follow rather than "fix":** actions live in
`app/Actions/Customer/`, one class per use case, constructor property promotion.

**Tasks:**
- [ ] Create `App\Actions\Customer\ExportCustomersAction` returning a
      `CsvFile`, reading through the existing `CustomerQuery`.
  - accepts the same filter DTO the list screen already builds
  - never selects the national ID column
- [ ] `App\Policies\CustomerPolicy` gains an `export` ability that returns false
      unless the tenant's plan is Business.
- [ ] Register `POST /customers/export` as `customers.export`, behind the
      `auth` and `tenant` middleware, declared **before** the
      `customers/{customer}` wildcard route.
  - a cold session will otherwise append it at the end, where the wildcard
    swallows the literal segment
- [ ] No file under `app/`, `routes/` or `resources/views/` references the
      national ID column in the export path.
- [ ] `tests/Feature/Customer/ExportCustomersTest.php` (new file) covers these scenarios, at least one test case each, extra cases allowed:
  - Business tenant exports → CSV download with one row per customer (US-1.1)
  - export with a name filter → only the matching customers in the CSV (US-1.1)
  - Business tenant exports → header row has no national ID column (US-1.1)
- [ ] `tests/Feature/Customer/ExportCustomersPlanGateTest.php` (new file) covers these scenarios, at least one test case each, extra cases allowed:
  - Starter tenant POSTs to `customers.export` → 403 (US-3.1)
  - Pro tenant POSTs to `customers.export` → 403 (US-3.1)

**Completion criteria:** `ExportCustomersAction` exists and is covered.
`tests/Feature/Customer/CustomerListTest.php` still passes **unmodified** — if it
needs editing to go green, the list behavior changed and must be corrected
instead.

---
```

Six things there are deliberate:

1. **The phase repeats its own guards.** The `Do not touch` block lives inside the
   phase, not in a preamble — because `ralph` discards everything that is not
   between phase headings. A preamble is invisible to the agent.

2. **The last task is a state, not a command.** "No file references the ID column"
   is something the verifier can check with Grep. "Confirm with `grep -rn` that…"
   is not — that comes back `NOT-CODE` and becomes a manual pending item. A real
   procedure (formatter, asset build) goes in as `- [ ] (manual) …`, out of
   gate 3 by construction.

3. **Each task's first line stands on its own.** `ralph` counts the checkboxes and
   hands the verifier a numbered list of first lines, so the verifier never
   counts by reading. Details go in plain `-` sub-bullets: every `- [ ]`, at any
   indentation, becomes a task with its own verdict.

4. **Each test file is its own task, with a closed scenario list.** The verifier
   checks that every listed scenario has a test case — and asks for nothing
   beyond the list. "Tests prove every precondition" gives it nothing to close:
   in a real run it rebuilt its own list each cycle, and the fix session chased
   a target that moved while the plan stayed the same.

5. **A rule that crosses layers is cited in every phase it lands in.** "Write
   everything before swapping the column; on failure keep the column and show
   the admin a validation error" is an action clause *and* a controller clause.
   Each phase that gets a clause cites the `BR-NN` and carries a task and a
   scenario for it. In a real run only the action phase cited the rule: both
   phases passed all four gates, and a failed upload still reached the admin as
   a 500. A rule that names several artifacts ("reminders, weekly summaries and
   the ranking") is several clauses, so a range like `BR-10 through BR-16` only fits a
   phase where every rule in it lands whole. The plan's self-check prints each
   rule's text under the phases that cite it, so a gap shows.

6. **Every phase ends with the suite green on its own.** Gate 2 runs the whole
   suite after each phase. A phase that changes an existing contract — throws
   where it used to return, changes a signature — updates every caller it breaks
   in the same phase, or leaves the change to the phase that rewires them. A
   `Do not touch` never covers a caller the phase itself breaks: in a real run a
   phase made a method refuse the daily period while its caller was off-limits
   until three phases later, and the session had no way out.

`ralph` reads the `Read first:` line and the ids the phase cites, and hands the
session **only those excerpts** — the named section, the `BR-NN` rule, the
`US-N.N` story, the table — plus the documents' paths for a targeted lookup.
Telling the session to "read the context documents" made 25 of 26 sessions in a
real run read all of them end to end, some 19k tokens riding in the context of
every later turn. So cite by exact heading and by id: "see the description" is
not an address.

**Read this file carefully.** It is the last cheap correction point. After this,
every mistake costs a session.

### Step 5 — execute

Clean working tree, Sail up:

```bash
git status --short          # must be empty
vendor/bin/sail up -d

ralph docs/features/customer-export/project-phases.md
```

With a live panel in this terminal:

```bash
ralph docs/features/customer-export/project-phases.md --dashboard
```

Or the panel in a separate terminal while the run goes in the first:

```bash
ralph-watch
```

Switching engine and model:

```bash
ralph docs/features/customer-export/project-phases.md --engine claude --effort high
```

The run goes phase by phase. Each phase: cold session → 4 gates → commit. If a
phase fails, it opens a fix cycle with the cause (3 by default) and, when those
run out, stops — unless you pass `--keep-going`.

Resuming from phase 3 after fixing the plan by hand:

```bash
ralph docs/features/customer-export/project-phases.md --from 3
```

> Editing `project-phases.md` invalidates the stamp and zeroes the progress. Use
> `--from N` so you do not re-run a phase that is already committed.

### Step 6 — review

```
/mktux:review-phases 2
```

You get a report with three sections: convention violations against the project's
`CLAUDE.md`, the `security-auditor` subagent's audit, and the manual pending
items — `(manual)` tasks and `NOT-CODE` verdicts — left for you.

---

## The pipeline in detail

Each artifact stamps the hash of its inputs on **line 3**:

```markdown
# User Stories — Customer Export

<!-- inputs: feature-description.md@sha256:a1b2c3d4e5f6 -->
```

When you edit the feature description, `/mktux:plan` recomputes and warns:

```
stale: user-stories.md was born from an older version of feature-description.md
```

Re-running is an **upsert**: the skill interviews only about the delta and
refreshes the stamp.

| Skill | Produces | Reads |
|---|---|---|
| `plan` | nothing (router) | the folder's state |
| `plan-feature-description` | `feature-description.md` | `feature-brief.md` + codebase |
| `plan-user-stories` | `user-stories.md` | feature-description |
| `plan-database-schema` | `database-schema.md` | description + stories + real schema |
| `plan-project-phases` | `project-phases.md` | the three above + codebase |

To change the `docs/features/` root, set `MKTUX_SPEC_DIR`.

---

## ralph in detail

### Invariants

1. Every phase **and** every fix cycle runs in a **fresh session** with a
   self-contained prompt. Sessions are never reused.
2. Zero questions. Start to finish without human interaction.
3. A phase is "complete" only when it clears all 4 gates.
4. Usage limit hit → waits for the reset and re-runs the **same** phase, without
   consuming a fix cycle. Transient provider error (model at capacity,
   overloaded, 5xx) → re-runs the **same** session with backoff, also without
   consuming a cycle.
5. One commit per completed phase.

### Flags

| Flag | Effect |
|---|---|
| `--engine codex\|claude` | engine (default: `codex`; with `--audit` and on the security triage's `FIXES.md`, `claude`) |
| `--model <name>` | engine model |
| `--effort <level>` | codex: `low`..`ultra` · claude: `low`..`max` |
| `--from N` | start at phase N |
| `--to N` | stop after phase N |
| `--keep-going` | continue after a phase fails |
| `--max-cycles N` | fix cycles per phase (default: 3) |
| `--no-verify` | disable gate 3 |
| `--test-cmd "<cmd>"` | the project's test command |
| `--dashboard` | live panel in this terminal |
| `--verbose` | mirror engine output to screen |
| `--no-smoke` | skip the engine smoke test in preflight |
| `--audit` | security audit mode (see [Stage 3](#stage-3--ralph---audit)) |
| `--full` | audit mode: ignore the store and re-analyze every phase in range |

### Test command (gate 2)

First rule that resolves wins:

1. `--test-cmd "<cmd>"`
2. `RALPH_TEST_CMD`
3. the **stack profile** of the directory ralph runs from
   (`profiles/<name>/profile.sh`; it does not walk up):

| Profile | Detected by | Command |
|---|---|---|
| Laravel | `artisan` | `vendor/bin/sail artisan test --compact` with Sail; else `composer test` if there is a `scripts.test`; else `php artisan test` |
| Node.js | `package.json` | `npm run check` when available; else `npm test` |
| Python | `pyproject.toml` | `uv run pytest` with `uv.lock`; `poetry run pytest` with `poetry.lock`; else `pytest` |

4. manifest detection:

| Detected | Command |
|---|---|
| `composer.json` with `scripts.test` | `composer test` |
| `package.json` with `scripts.test` | `npm test` |
| `pytest.ini` / `pyproject [tool.pytest]` | `pytest`; `uv run pytest` with `uv.lock`; `poetry run pytest` with `poetry.lock` |
| `go.mod` | `go test ./...` |
| `Cargo.toml` | `cargo test` |

5. nothing resolved → loud warning and gate 2 skipped (gate 3 holds on its own)

The profile also checks the environment in preflight — containers down,
Node.js dependencies absent, or pytest missing from the project environment →
abort before every gate 2 burns a fix cycle — and adds notes to the
implementation prompt, including how to run a focused test in that stack. The
prompt asks for focused tests while working. Gate 2 runs the full command after
the session; the agent may run it to investigate or follow explicit project or
phase instructions. The
resolved command reaches every session as
`RALPH_TEST_CMD`, so the `test-runner` subagent runs exactly what gate 2 runs.
To see what ralph will resolve in a project without running anything:
`bash "$CLAUDE_PLUGIN_ROOT/scripts/mktux-profile.sh" test-cmd`.

### Environment variables

| Variable | Effect |
|---|---|
| `RALPH_TEST_CMD` | gate 2 command |
| `RALPH_VERIFY` | `always` (default) / `auto` / `off` |
| `RALPH_VERIFY_MODEL` | model for the auxiliary sessions (default: `haiku` on Claude, `gpt-6.2-sol` on Codex; with `--audit` and on the security triage's `FIXES.md`, `sonnet` on Claude) |
| `RALPH_VERIFY_EFFORT` | effort for those sessions (default on Codex: `low`; with `--audit` and on the triage's `FIXES.md`, `medium`. On Claude, the model's default) |
| `RALPH_MAX_CYCLES` | fix cycles per phase |
| `RALPH_SESSION_TIMEOUT` | seconds an engine session may run before ralph kills it and everything it started (default `3600`, `0` disables). The killed session fails gate 0 with the cause |
| `RALPH_MAX_LIMIT_WAITS` | consecutive limit waits, per phase |
| `RALPH_MAX_TRANSIENT_RETRIES` | re-runs of a session that died on a transient provider error (default `6`). A verifier or judge session switches to the implementation model from the 2nd re-run on |
| `RALPH_TRANSIENT_BACKOFF` | wait before the 1st re-run, in seconds; doubles each time, up to 600 (default `30`) |
| `RALPH_SMOKE` | `0` disables the smoke test |
| `RALPH_MEMORY` | `0` disables the per-phase page in [memory](#long-term-memory). With ai-memory, turns itself off when the binary is missing or the server is down |
| `RALPH_MEMORY_CMD` | command that writes the per-phase page instead of ai-memory: page path in `$1`, body on stdin (see [Another memory plugin](#another-memory-plugin)) |
| `RALPH_MEMORY_BIN` | ai-memory binary (default `ai-memory` on PATH) |
| `RALPH_ISOLATE` | names of hooks and plugins stripped from ralph's sessions, separated by spaces or commas (default `ai-memory`) |
| `RALPH_HOOK_ISOLATION` | `0` lets the hooks and plugins in `RALPH_ISOLATE` run inside ralph's sessions (default `1`: isolate). Independently, every Codex session ralph starts runs with `-c features.memories=false`, so Codex's native memory never brings earlier sessions into a cold one |
| `RALPH_REREAD_GUARD` | `0` turns off the block on re-reading instruction files the engine already loaded (`AGENTS.md` on Codex, `CLAUDE.md` and its `@imports` on Claude, and files mirrored whole inside them). The final report still counts re-reads |
| `RALPH_GATE2_REUSE` | `0` runs the suite on every gate 2 (default `1`: when the tree content matches the last green suite of the run, committed or not, the result is reused) |
| `RALPH_SNAPSHOT` | `0` runs straight from the plugin install (default `1`: the whole run uses a copy taken at start, so a plugin update mid-run does not break it; hooks inside sessions still come from the engine's install) |
| `RALPH_VERBOSE` | `1` mirrors engine output |
| `RALPH_DASHBOARD` | `1` enables the built-in panel |
| `RALPH_POC_TIMEOUT` | audit mode: timeout of each PoC, in seconds (default: 180) |
| `RALPH_DEPS_TIMEOUT` | audit mode: timeout of `deps-audit.sh` (default: 600) |
| `RALPH_SANDBOX_UP_TIMEOUT` | audit mode: timeout of the sandbox `up` (default: 1800) |
| `MKTUX_SPEC_DIR` | spec root (default `docs/features`) |
| `MKTUX_HARNESS_ROOT` | use a local clone instead of the plugin |
| `MKTUX_BIN_DIR` | where to install the wrappers (default `~/.local/bin`) |

### Where the run leaves its trail

```
.phases/
├── phase-NN.md              one file per phase, produced by the split
├── manifest.txt             input stamp
├── .progress                phases already completed
├── state/run.tsv            run snapshot, read by ralph-watch
└── logs/
    ├── run.log                    linear log (--dashboard), one block per invocation
    ├── phase-NN.cycle-M.log       implementation session
    ├── phase-NN.cycle-M.last.txt  the session's final message (Codex)
    ├── phase-NN.test-M.log        gate 2 output
    ├── phase-NN.verify-M.log      gate 3 session
    ├── phase-NN.verify-M.last.txt gate 3 final verdict
    ├── phase-NN.memory.log        `ai-memory write-page` output
    └── archive/<run start>/       a phase's logs from an earlier run, moved
                                   when the phase reopens (last 10 runs kept)
```

Log names repeat across runs and features, so a phase moves its old logs to
`archive/` before it reopens: what sits in `logs/` belongs to the latest run.

Each invocation also writes `.harness/runs/<run-id>.json` with the plan path and
hash, harness version and revision, configured models, attempts, and a usage
summary. `.harness/tokens.jsonl` keeps compatible snapshots tagged with that
run ID, phase, cycle, mode, observed model, and parent session. The summary
counts the latest Codex cumulative snapshot per session and the latest Claude
snapshot per session/model. Codex input already includes cache reads; Claude
input, cache creation, and cache reads are separate categories. Missing usage
is marked `partial`; an interrupted process may need reconciliation from the
original engine transcript. No token estimate or dollar cost is inferred.

`.phases/` and `.harness/` (hook telemetry) are registered in `.git/info/exclude`
automatically — ralph **does not touch** your project's `.gitignore`. A tracked
`.harness/` aborts the preflight: the telemetry changes on every tool call, so it
would land in every phase commit and gate 1 would see a write in every session.

---

## Hooks and telemetry

Hooks come from the plugin. There is nothing to configure per project.

| Hook | When | What it does |
|---|---|---|
| `profile-hook` | before every Bash call · Claude: after Edit/Write · Codex: end of turn | finds the stack profile walking up from the event's directory and hands the event to the profile's script; no profile, no-op |
| `log-event` | every event | appends to `.harness/events.jsonl` with timestamp and branch. Lean on purpose: a tool's output is kept only as its size (`tool_response_chars`), strings are clipped at 2,000 characters, and the file rotates to `events.jsonl.1` at 20 MB — kept whole, one real project's log reached 146 MB |
| `log-tokens` | end of session | records per-model usage in `.harness/tokens.jsonl`, with a `vendor` field so Claude and Codex land on the same chart. Each subagent gets its own line, with `parent`. Under ralph, each line also carries `ralph_phase`, `ralph_cycle` (0 = gates against HEAD before any session) and `ralph_mode` (`impl`/`verify`/`judge`), so a run can be measured phase by phase. Lines are cumulative snapshots, one per turn: to total a run, take the last line of each `session_id` (per model, on Claude) |

Laravel profile scripts (`profiles/laravel/hooks/`), called by `profile-hook`:

| Script | Event | What it does |
|---|---|---|
| `sail-guard` | `pre-bash` | blocks a command that would run PHP/DB on the host when the project uses Sail, and hands the agent the correct form |
| `pint-and-test` | `claude-post-edit` · `codex-stop` | runs Pint and the affected tests |

`pint-and-test` and `log-tokens` exist in **two versions, one per engine**, and
that is deliberate: Codex has no `Edit` hook, so it runs on `Stop` with git-driven
detection and returns `decision:block`; and it reads tokens from the rollout in
`~/.codex/sessions/`, while Claude reads the session transcript. Different data
sources. **Do not unify those two.**

Add to your project's `.gitignore`:

```gitignore
/.harness
```

ralph excludes `.harness/` on its own when it runs, but the hooks write it in
every session, not just ralph's: ignore it before your first commit.

---

## Stack profiles

The harness core — the planning skills, `ralph`, the four gates, the hooks, the
subagents — does not know any stack. What belongs to one stack lives in a
**stack profile**: the test command and how to check that the environment can
run it, the conventions a cold session must follow instead of inventing its own,
the hooks that guard the host, and the stack's security checklist.

That split is what lets one harness serve Laravel, Node and Python without
diluting any of them. Laravel's opinionated rules — PHP enums over lookup
tables, `created_by`/`updated_by`, never editing an executed migration, Sail for
everything — are exactly what keeps a cold session from improvising. They stay
intact; they just load only where they apply.

### What a profile decides

| Where | Without a profile | With the Laravel profile |
|---|---|---|
| ralph gate 2 — test command | manifest detection | `vendor/bin/sail artisan test --compact` with Sail; else `composer test`; else `php artisan test` |
| ralph preflight | — | Sail containers down → abort before the first session |
| ralph implementation prompt | the test command | + "artisan, composer, php and tests run INSIDE the container" |
| hook before every Bash call | no-op | `sail-guard` blocks PHP/DB on the host and hands back the Sail form |
| hook after an edit (Claude) / end of turn (Codex) | no-op | `pint-and-test`: Pint on the change, then the affected tests |
| `plan-database-schema` | your `CLAUDE.md`/`AGENTS.md` and the existing schema | + the Laravel database conventions |
| `plan-project-phases` | your commands, test framework and layout | + Sail commands, PHPUnit and `tests/Feature` paths, the Laravel phase order, Single Action Controllers, Blade |
| `test-runner` subagent | the resolved command | + artisan file/filter syntax, never on the host, the exact "Sail is not running" error |
| `security-auditor` / `review-phases` | the generic web checklist | + `route:list`, FormRequest, `$fillable`, `$request->all()`, `@csrf`, Actions not reading `request()` |

Your project's `CLAUDE.md` / `AGENTS.md` always wins over the profile: if Boost
says the project uses Pest, the plan uses Pest.

### How a profile is detected

A profile applies when its marker is present: `artisan` for Laravel,
`package.json` for Node.js and `pyproject.toml` for Python. More specific
profiles win; the Node.js detector does not claim a root that also carries a
Laravel or Python marker.

- **ralph** looks only at the directory it runs from: the paths a profile
  returns (`vendor/bin/sail`) are relative to that root.
- **Hooks and subagents** walk up from the current directory, so a Laravel app in
  a monorepo subfolder is still guarded while you work inside it.
- **Skills** look up the project root's markers in their profile table
  (`artisan` → `references/laravel.md`) and load the matching reference.

To see what applies to a project, without running anything:

```bash
P="$CLAUDE_PLUGIN_ROOT"                          # Codex: $PLUGIN_ROOT
bash "$P/scripts/mktux-profile.sh" name          # laravel, node, python — or exit 1
bash "$P/scripts/mktux-profile.sh" test-cmd      # what gate 2 and test-runner run
bash "$P/scripts/mktux-profile.sh" notes test-runner
```

### Node.js and Python profiles

- **Node.js:** prefers the project's complete `scripts.check` gate, falling back
  to `npm test`; requires `node`, `npm`, the major declared by `.node-version`
  / `.nvmrc`, and installed dependencies. Its
  `test-runner` notes preserve npm's `--` separator and never replace scripts
  with `npx` or a global binary.
- **Python:** preserves the project environment wrapper (`uv run`, `poetry run`
  or the active environment), checks that pytest is already available without
  installing anything, and points to `uv sync --extra dev` when that is where
  the project declares pytest.

Both profiles intentionally stop at test/lint mechanics. They do not impose a
framework, directory layout, database or web architecture.

### Projects without a profile (Go, Rust and others)

They run on the generic path — the whole harness, minus the stack rules:

- gate 2 and `test-runner` use manifest detection (see
  [Test command](#test-command-gate-2)): `go test ./...`, `cargo test`, or a
  supported manifest script. Override with `--test-cmd` or `RALPH_TEST_CMD`;
- the planning skills follow only your `CLAUDE.md` / `AGENTS.md` and the code
  that exists — so that is where your conventions go;
- `security-auditor` applies the generic web checklist;
- the stack hooks do nothing.

`test-runner` never prepares an environment: it does not install dependencies,
sync a virtualenv or start services. A missing dependency comes back as an
`ERROR:` line naming what to set up (for a uv project, `uv sync --extra dev`).

### Where a profile lives

```
plugins/mktux-harness/
├── profiles/laravel/
│   ├── profile.sh                 detection, test command, preflight, prompt notes, hook map
│   ├── agents/test-runner.md      notes only test-runner reads
│   └── hooks/                     sail-guard, pint-and-test
├── profiles/node/
│   ├── profile.sh                 npm gate, dependency preflight, prompt notes
│   └── agents/test-runner.md      npm argument and full-gate rules
├── profiles/python/
│   ├── profile.sh                 pytest command, environment preflight, prompt notes
│   └── agents/test-runner.md      pytest file/filter and wrapper rules
├── skills/<skill>/references/laravel.md
│                                  conventions a skill loads (schema, phases, security)
└── scripts/
    ├── lib/profile.sh             the contract, detection, manifest fallback
    └── mktux-profile.sh           the profile, answered for subagents
```

Conventions a skill loads live **next to the skill**, not under `profiles/`:
that is the one path both Claude Code and Codex resolve. A subagent that needs
the same text (the security checklist) reads it from there.

### Adding a profile

A profile is a `profiles/<name>/profile.sh` defining five functions, plus one
optional (the contract is in `scripts/lib/profile.sh`):

| Function | Answers |
|---|---|
| `profile_detect <dir>` | does this profile apply to `<dir>`? |
| `profile_test_cmd` | the default test command, from the project root |
| `profile_preflight <cmd>` | can the environment run `<cmd>`? `exit 1` with a message if not |
| `profile_prompt_notes` | extra lines for ralph's implementation prompt |
| `profile_hook <event>` | the script for `pre-bash`, `claude-post-edit` or `codex-stop`, if any |
| `profile_dev_wrappers` (optional) | the stack's dev environment wrappers, which the audit sandbox must never call |

Then, as the stack needs them: hook scripts under `profiles/<name>/hooks/`,
subagent notes under `profiles/<name>/agents/`, and a `references/<name>.md`
next to each skill that should carry conventions for it, plus a row in that
skill's profile table. The `ralph` and `setup` skills each get a heading under
their *Perfis de stack* section.

Stack names stay out of the core. `scripts/test-layout.sh` fails when a skill,
agent, hook or script names a stack anywhere but `profiles/`, a profile's skill
reference, or a registry block — the fence every profile table and *Perfis de
stack* section sits in:

```markdown
<!-- perfis -->
| Perfil | Marcador na raiz | Reference |
|---|---|---|
| Laravel | `artisan` | `references/laravel.md` |
<!-- /perfis -->
```

It also checks that every hook, reference and notes file a profile points at
exists, and that every reference in a registry block has its `profiles/<name>/`.
The `ai-context` skill loads its stack-specific ownership and wrapper rules from
the matching reference, so its core is covered by the same guard.

### Upgrading from 0.3

Nothing to change in your projects. What behaves differently:

- **Hooks** go through `profile-hook`, which calls the Laravel scripts only in a
  Laravel project. Other projects no longer run `sail-guard` or `pint-and-test`
  at all.
- **`test-runner`** resolves the command instead of hard-coding
  `sail artisan test`. Inside a ralph run it receives the gate 2 command through
  `RALPH_TEST_CMD`, so the two always agree.
- **Planning skills** stop pushing Laravel conventions onto Node and Python
  projects. In a Laravel project the plans come out the same — checked A/B on a
  real feature.
- **`review-phases` on Codex** now audits with the Laravel security checklist,
  instead of an unspecified "equivalent agent".
- **Python** projects with `uv.lock` or `poetry.lock` get `uv run pytest` /
  `poetry run pytest` instead of a bare `pytest` that failed on the host.
- **Node.js and Python** are now first-class profiles with dependency preflight,
  implementation notes and runner-specific argument rules.
- **`ai-context`** no longer assumes a container wrapper or ownership tool in
  its core; the Laravel-specific contract loads only when `artisan` matches.
- A plugin installed at **project scope** does not follow the user-scope update.
  List installs with `claude plugin list`, and update each project-scoped one
  from inside that project: `claude plugin update mktux@mktux-harness -s project`.

---

## Long-term memory

Memory is **optional**: without any, ralph runs the same. The default is
[ai-memory](https://github.com/akitaonrails/ai-memory): a local server
(`127.0.0.1:49374`) that keeps memory in a git-versioned markdown wiki, with
hooks in Claude Code and Codex. Another memory plugin works too; see
[Another memory plugin](#another-memory-plugin).

### Install (Linux, once per machine)

```bash
# binary in ~/.local/bin (install.sh checks the release SHA-256) and the
# server as a systemd --user service on 127.0.0.1:49374, no root
curl -fsSL https://github.com/akitaonrails/ai-memory/releases/latest/download/install.sh | sh
ai-memory setup --agent claude-code --agent codex

# hooks resolving the project from the repo root, as on macOS
ai-memory install-hooks --agent claude-code --project-strategy repo-root --apply
ai-memory install-hooks --agent codex       --project-strategy repo-root --apply
```

- **Service:** `systemctl --user status ai-memory.service`; log at
  `journalctl --user -u ai-memory.service -f`. To keep the server up after you
  log out (a loop running over ssh, say): `loginctl enable-linger "$USER"`.
- **Coming from another machine:** memory lives in ai-memory's data dir, not in
  the repo. `ai-memory backup` on the old machine and `ai-memory restore` here;
  see [lifecycle-ops](https://github.com/akitaonrails/ai-memory/blob/main/docs/lifecycle-ops.md).

### Install (macOS, once per machine)

```bash
# native binary (Apple Silicon; Intel: swap aarch64 for x86_64)
mkdir -p ~/Applications/ai-memory && cd ~/Applications/ai-memory
gh release download -R akitaonrails/ai-memory -p 'ai-memory-macos-aarch64.tar.gz*'
shasum -a 256 -c ai-memory-macos-aarch64.tar.gz.sha256
tar -xzf ai-memory-macos-aarch64.tar.gz && ./ai-memory init
ln -sf "$PWD/ai-memory" ~/.local/bin/ai-memory

# server as a login service (launchd), on 127.0.0.1:49374
mkdir -p ~/Library/Logs/ai-memory
sed -e "s|__AI_MEMORY_BIN__|$PWD/ai-memory|" -e "s|__HOME__|$HOME|" \
  packaging/launchd/com.github.akitaonrails.ai-memory.plist \
  > ~/Library/LaunchAgents/com.github.akitaonrails.ai-memory.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.github.akitaonrails.ai-memory.plist

# hooks + MCP on both engines
ai-memory install-hooks --agent claude-code --project-strategy repo-root --apply
ai-memory install-hooks --agent codex       --project-strategy repo-root --apply
ai-memory install-mcp   --client claude-code --apply
ai-memory install-mcp   --client codex       --apply
```

- **Codex:** new hooks only run once trusted. Open `codex` once and pick
  *Trust all* under `/hooks`.
- **Updating:** `ai-memory upgrade` (2.5+) downloads the release, checks its
  `.sha256`, swaps the binary and re-stages the hooks. Before a major version,
  back up first, since migrations are forward-only:
  `ai-memory backup --to ~/ai-memory-backup.tar.gz`. Then restart the server
  (Linux: `systemctl --user restart ai-memory.service`; macOS:
  `launchctl kickstart -k gui/$(id -u)/com.github.akitaonrails.ai-memory`)
  and check `ai-memory doctor`. Re-staging can reorder the groups in
  `~/.codex/hooks.json`; Codex keys hook trust by position, so it asks again
  under `/hooks`.
- **Project names (3.0+):** a checkout with a git remote is named after the
  remote path (`owner-repo`), not the folder. The first capture after the
  upgrade renames the existing project in place: same id, same pages.
- **Plugin (3.0+):** ai-memory also ships as a Claude Code and Codex plugin
  (`ai-memory@ai-memory`). Ralph isolates either form. Use one, not both.
- **`install-mcp --client codex` failing with `invalid inline table`:**
  ai-memory's TOML parser rejects multi-line inline tables (TOML 1.1) in your
  `~/.codex/config.toml`. Add it by hand:

  ```toml
  [mcp_servers.ai-memory]
  url = "http://127.0.0.1:49374/mcp"
  default_tools_approval_mode = "approve"
  ```

### What ralph does with it

- **One page per phase.** After the commit, ralph runs `ai-memory write-page`
  and writes `ralph/<feature>/phase-NN.md` (tier `episodic`, tags `ralph` and
  `<feature>`). The page holds the commit SHA, the engine, the cycles, the
  changed files and the phase plan. It is a deterministic POST: no LLM, no
  extra session, and it works on both engines. Re-running with `--from`
  updates the page instead of duplicating it.
- **Sessions isolated from ai-memory's hooks.** ai-memory's `SessionStart`
  claims the pending handoff (the GET is destructive) and injects it as
  context. Without isolation, phase 1 would eat the handoff *you* left, every
  session would get the previous one's "where you left off", and the gate 3
  judge would stop being independent. When preflight finds the hooks or the
  ai-memory plugin in the user config, every ralph session (smoke,
  implementation, gate 3) runs without them:
  - **Claude:** `--setting-sources project,local` plus `--settings` holding
    your `settings.json` *minus* ai-memory's hooks, with `ai-memory@…` set to
    `false` in `enabledPlugins`. Model, effort, other plugins and your other
    hooks stay.
  - **Codex:** `-c hooks.state={...={enabled=false}}` on ai-memory's handlers
    only, and `-c plugins={"ai-memory@…"={enabled=false}}` when the plugin is
    installed. Trust for every other hook stays.
  - Needs `jq` for the hooks. ai-memory hooks or plugin enabled in a
    **project** config are not detected.
- **Fails open.** With no binary, memory switches off silently. With the
  server down, preflight warns. If a write fails, the phase warns and stays
  valid. Memory is a record, not a gate.

To look things up later, ask the agent "search memory for phase 3 of feature
X" (MCP `memory_query`), or run `ai-memory search "..."`.

### Another memory plugin

Ralph touches memory in two places, and both accept another plugin:

- **Isolation: `RALPH_ISOLATE`.** Lists the names to strip from ralph's
  sessions, separated by spaces or commas (default `ai-memory`). For each
  name, ralph turns off the hook handlers whose command contains the name and
  the `<name>@<marketplace>` plugin, the same way as described above. List any
  plugin that injects context at `SessionStart` there, memory or not. The list
  replaces the default: to keep isolating ai-memory, include it.

  ```bash
  export RALPH_ISOLATE="ai-memory my-plugin"
  ```

- **Per-phase page: `RALPH_MEMORY_CMD`.** Replaces `ai-memory write-page` with
  a command of your own. Ralph runs it with `bash -c`, from the project root,
  with the page path (`ralph/<feature>/phase-NN.md`) in `$1` and the markdown
  body on stdin. Its output goes to `.phases/logs/phase-NN.memory.log`; a
  non-zero exit becomes a warning and the phase stays valid. When it is set,
  ralph neither calls ai-memory nor checks its server.

  ```bash
  # writes each phase into a notes folder
  export RALPH_MEMORY_CMD='mkdir -p ~/notes/"$(dirname "$1")" && cat > ~/notes/"$1"'
  ```

### `/mktux:ai-context` and the ai-memory block

`ai-memory install-instructions` writes a
`<!-- ai-memory:start -->…<!-- ai-memory:end -->` block into
`CLAUDE.md`/`AGENTS.md`. `/mktux:ai-context` treats that block as foreign: it
keeps the block intact when it regenerates `AGENTS.md` and never seeds it as
hand-written content.

---

## Security audit

A white-box security audit of the whole application, in four stages. Each stage
ends at a mechanical gate, and every decision that needs judgment goes to you at
a human checkpoint. The pipeline is built on one rule: **nothing is taken on an
agent's word.**

- **The map is checked, not trusted.** A script that does not depend on the
  agent lists every entry point of the application, and a gate compares that
  list with the inventory line by line. A missing route fails the gate.
- **A finding is reproduced, not just claimed.** For each finding, the analysis
  writes a proof of concept (PoC). `ralph` runs it, not the agent, in an
  isolated, disposable copy of the application. Exit 0 means the attack worked.
- **A second session checks the first.** An independent, read-only verifier
  judges every check, including the ones the analysis called clean.
- **You make the decisions.** You decide which role may do what, whether the
  sandbox is safe to run and what to do about each finding, at three
  checkpoints (CP1–CP3). No agent answers those for you.
- **Fixes are proven too.** Every fix starts with a regression test that
  replays the attack. A finding is closed only when the next audit can no
  longer reproduce it.

It works on your local copy only: it never touches a deployed environment and
never reads `.env`. Everything it writes goes to `.spec/security/`, which is kept
out of git through `.git/info/exclude`, because that folder holds a map of your
attack surface and working exploits.

### At a glance

```
  /mktux:security                       router: reports state, advances ONE step
        │
        ├──▶ 1. /mktux:security-recon      the map: LIFECYCLE.md, SURFACE.md, ACCESS.md
        │                                  gate check-surface.sh · CP1: roles and access rules
        ├──▶ 2. /mktux:security-sandbox    isolated Docker copy of the app, personas per role
        │                                  gate check-sandbox.sh --live · CP2: your approval
        ├──▶ 3. ralph --audit              terminal, unattended: one audit item per cold session
        │                                  analysis → PoCs run in the sandbox → verifier
        └──▶ 4. /mktux:security-triage     REPORT.md by root cause · CP3: a decision per finding
                                           FIXES.md: one ralph phase per root cause to fix
        │
        ▼
  ralph .spec/security/FIXES.md          regression test first, then the fix; one commit per phase
  ralph --audit                          re-audits only what the fixes changed
  /mktux:security-triage                 fixed findings come back as resolved
```

| Stage | Runs in | Writes (under `.spec/security/`) | Mechanical gate | Human checkpoint |
|---|---|---|---|---|
| 1 — map | a session | `LIFECYCLE.md`, `SURFACE.md`, `ACCESS.md`, `enumerate.sh`, `deps-audit.sh` | `check-surface.sh` | CP1: roles, entry kinds, the authorization questions the code cannot answer |
| 2 — sandbox | a session, with Docker Compose | `SANDBOX.md`, `sandbox/` | `check-sandbox.sh`, static and `--live` | CP2: you approve the sandbox |
| 3 — audit | the terminal, unattended | `audit/` | `ralph --audit`'s gates | none: it runs on its own |
| 4 — triage | a session | `REPORT.md`, `DECISIONS.tsv`, `FIXES.md`, `triage/` | `check-triage.sh` | CP3: a decision per finding |

`/mktux:security` shows the state of every artifact and calls the next step.

### Quick start

In a Claude Code session (in Codex, mention the skill: `$mktux:security`). The
four security skills only start when you call them: they stay out of the skill
list the model sees, in both engines.

```
/mktux:security                  # where am I, what's next
/mktux:security-recon            # stage 1, ends at CP1
/mktux:security-sandbox          # stage 2, ends at CP2
```

In the terminal:

```bash
ralph --audit --to 3             # stage 3: the three riskiest items first, to check the setup
ralph --audit --dashboard        # then the whole SURFACE.md; reuses what it already audited
```

Back in Claude Code:

```
/mktux:security-triage           # stage 4, ends at CP3 and writes FIXES.md
```

And the loop that closes the findings, in the terminal:

```bash
ralph .spec/security/FIXES.md --dashboard   # applies the fixes, one commit per phase
ralph --audit --dashboard                   # incremental re-audit: only what changed
```

Then `/mktux:security-triage` once more: the findings the fixes closed come back
as resolved.

### Stage 1 — `/mktux:security-recon`

```
/mktux:security-recon [optional context]
```

Maps the application before any auditing. This stage never looks for
vulnerabilities: it only records where requests enter and what guards them. It
writes:

| Artifact | Content |
|---|---|
| `LIFECYCLE.md` | where requests enter and every path they can take: entrypoints, pipeline stages in execution order, trust boundaries, roles, global mechanisms (mapped to the OWASP Top 10:2025) |
| `enumerate.sh` | read-only script that lists every entry point, one per line, in `.enum/<kind>.txt` |
| `deps-audit.sh` | read-only dependency audit of the lockfiles (each ecosystem's own tool; `osv-scanner` as fallback) into `audit/deps/` |
| `SURFACE.md` | the inventory, in `ralph`'s dialect: one `## Phase` per audit item. `[G]` global mechanisms, `[A]` access groups (routes, GraphQL operations, component actions, jobs, consumers, scheduled tasks, console commands), `[F]` multi-step flows |
| `ACCESS.md` | the role × entry matrix: the authorization answer key that tells a defect from a rule |

An `[A]` phase of `SURFACE.md` records facts only. The labels stay in
Portuguese because the gate parses them:

```markdown
## Phase 4: [A] Orders — order handler (tier: high)

Handler: `src/orders/handler.ext`
- [ ] E012 — `http GET /orders/{order}` → `show` (`src/orders/handler.ext:42`)
      Guarda: `auth` · authz: `OrderPolicy.view` (`src/orders/policy.ext:18`)
      Entrada: path `order` · query `include`
      Tags: takes-id, pii
```

And its row in `ACCESS.md`, one column per role:

```markdown
| ID | Entrada | guest | member | admin | Fonte | Confiança |
|---|---|---|---|---|---|---|
| E012 | `http GET /orders/{order}` | deny | own | allow | `src/orders/policy.ext:18` | medium |
```

A cell is `allow`, `deny`, `own` (only the actor's own records), `tenant` (only
inside the actor's tenant), `cond` (a business condition, stated in `Fonte`) or
`?` (no answer key yet).

- **Inventory, not analysis.** Each entry records facts only: handler, guards,
  input names, tags.
- **Completeness is mechanical.** The skill runs `enumerate.sh`, and
  `scripts/check-surface.sh` compares its output with the inventory line by
  line. Every mismatch has to be justified in the file itself.
- **Tier is computed, never judged.** It comes from each entry's tags
  (`critical` → `low`), and phases run in that order. An interrupted audit has
  already covered the riskiest items.
- **Human checkpoint (CP1).** You confirm the roles and entry kinds, and answer
  only the authorization questions the code cannot answer. A cell inferred from
  the *absence* of a check never becomes the rule: code that lacks a check
  cannot tell whether the check was meant to exist. An unanswered cell stays
  `?`.
- **Dependencies are audited, not remembered.** `deps-audit.sh` checks the
  lockfiles against the advisory databases. A fixed inventory item then decides,
  advisory by advisory, whether the vulnerable code is reachable in the app.

The stack profile says how to list the entries, where the global mechanisms
live and how to audit dependencies (`skills/security-recon/references/<profile>.md`,
for Laravel, Node.js and Python). A project without a profile is mapped with the
generic vocabulary, from the code and `AGENTS.md`.

### Stage 2 — `/mktux:security-sandbox`

```
/mktux:security-sandbox [optional context]
```

Builds the disposable copy of the application where the proofs of concept run,
on their own, with no human watching. That is why nothing here is taken on an
agent's word: the sandbox is checked by a gate, brought up and probed, and only
then shown to you for approval.

**Why not the dev environment.** Running attacks against your dev setup would
be both dangerous and misleading:

- the dev database holds your data, and a PoC may delete or rewrite records;
- dev runs with debug on, so a PoC would see stack traces an attacker never
  sees. The sandbox runs the application **as production runs it**: production
  mode, debug off;
- dev talks to real services: a PoC could send real e-mail or reach the
  internet;
- dev has no way to put the state back between two attacks.

**What a sandbox is made of.** A Docker Compose project of its own
(`<project>-secsandbox`), designed for the application at hand:

| Service | Role |
|---|---|
| `app` | the application, built from the project's runtime and dependency manifests. Source mounted read-only, entry by entry; never the real `.env` |
| database, cache, queue | the engines the application uses, at the dev versions, filled by the project's own seeders plus the personas |
| `runner` | where the PoCs run: `sh`, `curl` and whatever a PoC needs (e.g. `jq`). It never mounts the source or receives the app's configuration, so it attacks over HTTP only, like an outsider |
| one fake per external dependency | a mail catcher, an object-storage emulator, an HTTP stub answering for a third-party API (and logging every outbound request, which is how an SSRF shows up), or a null/log driver |
| worker | only when the surface has jobs or consumers |

It writes:

| Artifact | Content |
|---|---|
| `SANDBOX.md` | services, the fake for each external dependency, personas, reset strategy (measured), isolation and limits (what the sandbox does **not** reproduce from production) |
| `sandbox/compose.yaml` | the Compose project: `internal` networks only, no published port, no route to the host or the internet at run time |
| `sandbox/sandbox.sh` | the machine contract (table below) |
| `sandbox/.env.sandbox` | fake configuration, with secrets generated for the sandbox |
| `sandbox/personas.env` | synthetic credentials for every role in `ACCESS.md`: two actors per human role, to test "A acts on B's resource" |
| `sandbox/selftest-mutate.sh` | one state change in PoC form, which the gate uses to prove the reset |

`sandbox.sh` is the only way `ralph` and the gate touch the sandbox:

| Command | What it does |
|---|---|
| `up` | build, start, migrate, run the seeders and the personas, take the pristine snapshot |
| `health` | exit 0 when the application answers inside the sandbox network, probed from `runner` |
| `reset` | restore the snapshot: database, writable storage, the fakes' mailboxes and logs |
| `fingerprint` | one line: a hash of the state that matters, to prove a reset put everything back |
| `exec [--in runner\|app] <script>` | run a host script inside a container (default `runner`) |
| `status` | `running` or `stopped` |
| `down` | remove the containers, networks and volumes; the images stay |

- **Isolation proven, not promised.** `scripts/check-sandbox.sh` checks
  `compose.yaml` and `sandbox.sh` without starting anything. With `--live`, it
  brings the sandbox up and proves that:
  - the runner reaches the application, but not the internet or the host's ports;
  - the fingerprint is deterministic;
  - a mutation changes the state and `reset` restores it (timed);
  - `down` leaves nothing behind.
- **Read before running.** The skill reads `sandbox.sh` and `compose.yaml` in
  full before running anything on your machine.
- **Dev environment untouched.** The sandbox never extends, starts or stops the
  dev containers. The gate fails a `sandbox.sh` that names a dev environment
  wrapper: the generic ones (`ddev`, `lando`, `docksal`) and those each profile
  declares in `profile_dev_wrappers`.
- **No secret reused.** The gate compares the sandbox's values with the real
  `.env` without ever printing a value, only the key name.
- **Human checkpoint (CP2).** You approve once. The approval is bound to a hash
  of the files under `sandbox/`: any later change voids it, and `ralph --audit`
  refuses to run until you approve again.

**Day to day.** You never start the sandbox by hand: `ralph --audit` runs `up`
when it finds the sandbox down. In a real run, a reset took 1.5 s, the first
build about 2 minutes and an `up` with the images cached about 30 s. To free
the machine between audits:

```bash
bash .spec/security/sandbox/sandbox.sh down   # containers, networks, volumes; keeps the images
```

The approval survives a `down`, because the runtime state is not part of the
hash. A fix that changes dependencies (a lockfile) or migrations does make the
sandbox outdated: rebuild it with `/mktux:security-sandbox` before the
re-audit.

The stack profile says how the stack serves HTTP, runs migrations, seeders and
workers, where it writes and which secrets it needs
(`skills/security-sandbox/references/<profile>.md`). Requires Docker Compose.

### Stage 3 — `ralph --audit`

```bash
ralph --audit --dashboard            # the whole SURFACE.md
ralph --audit --to 3                 # a slice, to check the setup before the full run
ralph --audit --from 12 --to 20      # any range; the store keeps what was already audited
ralph --audit --full                 # ignore the store and re-analyze everything
ralph --audit --engine codex         # same gates on Codex (see "Claude Code and Codex")
```

Runs in the terminal, unattended. Each phase of `SURFACE.md` is one audit item,
run in a cold session, in three steps:

1. **Analysis.** The session reads the code and writes only under
   `.spec/security/audit/`: `findings/phase-NN.md`, with one
   `CHECK <ID>: CLEAN|NA|FINDING` per item and its `where:` (file:line), and,
   for each finding it can prove, a PoC `poc/<ID>.sh`. The session has no shell
   (Claude: Read, Glob, Grep, Write, Edit; Codex: `--sandbox workspace-write`,
   no network, no Docker) and never runs the PoC itself.
2. **PoCs.** `ralph` runs each PoC in the approved sandbox. It resets the
   sandbox before each one and at the end, and loads the personas into the
   environment. The contract is exit 0 when the attack reproduced and exit 3
   when the defense held. Any other exit, a timeout (`RALPH_POC_TIMEOUT`,
   180 s), or an exit 3 after a shell error counts as a broken PoC: it goes
   back to the analysis with its output.
3. **Independent verifier.** A read-only session (Claude: `sonnet`; Codex:
   `gpt-6.2-sol` at `medium` effort) judges every check against the code.
   Rejecting a CLEAN or NA sends the phase back to the analysis; rejecting a
   FINDING makes it `REJECTED`.

Each check ends with one verdict, in `results/phase-NN.tsv`:

| Verdict | Meaning |
|---|---|
| `CLEAN` | the defense is there, and the verifier agreed after reading the code |
| `NA` | the check does not apply to this item |
| `CONFIRMED` | a finding whose PoC reproduced the attack in the sandbox |
| `SUSPECT` | a finding whose PoC did not reproduce, or that could not be proven in the sandbox |
| `REJECTED` | a finding the verifier did not uphold; the triage still sees it |

A finding is not a failure: the phase is green when the gates pass, whatever
the verdicts. `ralph` never commits in this mode. The whole run aborts, even
with `--keep-going`, when:

- the analysis writes outside `audit/`. Nothing is reverted, and the report
  lists what changed;
- a sandbox `reset` fails;
- preflight finds a dirty tree, a sandbox that no longer matches its approval,
  a sandbox that `up` cannot bring back, or a `deps-audit.sh` that touched the
  project.

The stack profile adds to each tag's generic checklist what to check in that
stack (`profile_security_notes`). With `--dashboard`, the panel shows the
findings score, the phases reused from the store and what `ralph` is doing
between sessions.

**Incremental re-audit.** Every audited phase goes to the store
(`audit/store/<ckey>/`), keyed by content, not by the positional ID, together
with the hash of every file the analysis depended on: those cited in the phase,
the `where:` of the findings and those the session read. On the next run, a
phase whose files, `ACCESS.md` row and prompt version did not change is reused
without a session. So an interrupted run resumes where it stopped,
`--from`/`--to` audit in slices, and after a fix only the touched phases are
analyzed again. `--full` re-analyzes everything.

### Stage 4 — `/mktux:security-triage`

```
/mktux:security-triage [optional context]
```

Turns the audit's verdicts into decisions, and the decisions into work. It
never runs a PoC and never changes application code. It writes:

| Artifact | Content |
|---|---|
| `triage/inventory.tsv` | every finding of the audited phases (`CONFIRMED`, `SUSPECT`, `REJECTED`), plus the decided ones that disappeared, each with its state. Written by `scripts/check-triage.sh collect` |
| `REPORT.md` | the findings grouped by **root cause**: one control missing or broken, closed by one fix. Each root cause carries a severity, the evidence, the dependency advisories by reach, the sandbox's limits and a manual checklist |
| `DECISIONS.tsv` | your decision per finding, keyed by a stable finding key (content, not the positional ID) |
| `FIXES.md` | one `ralph` phase per root cause to fix: the regression test derived from the PoC first, then the minimal correction |

**Severity has written criteria.** Each root cause states impact × ease of
exploitation in writing: for example, *severe impact (money) × easy
exploitation (unauthenticated) = critical*. A root cause with no `CONFIRMED`
member stays at `medium` or below unless the report says in writing why the
risk stands without a reproduction.

**Every finding has a state**, recomputed on every triage, so you are only asked
about what changed:

| State | When | Asked again? |
|---|---|---|
| `new` | no decision recorded | yes |
| `revalidate` | accepted or false positive, and the code it depends on changed; or a fix was decided, the code changed and the finding persists; or under investigation | yes, showing the previous decision |
| `pending-fix` | fix decided, code unchanged: not applied yet | no; it stays in `FIXES.md` |
| `carried` | accepted or false positive, code unchanged | no; listed under inherited decisions |
| `resolved` | had an open decision and the audit no longer finds it | no; listed as resolved, once |

**You decide, at CP3 only**, in severity order. Each `critical` and `high`
root cause gets its own question. For `medium`, `low` and `info` you can first
settle a whole severity at once (fix, accept or investigate all of them) or go
one by one. A false positive is always judged one root cause at a time, and a
root cause with a `revalidate` member always gets its own question, showing the
previous decision and why it came back:

| Decision | Effect |
|---|---|
| fix (`fix`) | goes into `FIXES.md`: regression test from the PoC, then the fix; `ralph` applies it |
| accept the risk (`accept`) | known and accepted, with a mandatory reason; not asked again until its code changes |
| false positive (`false-positive`) | the finding does not hold, with a mandatory reason; not asked again until its code changes |
| investigate (`investigate`) | no decision now; asked again at the next triage |

**The fix plan is written for the verifier.** Gate 3 in `ralph` judges each
task item by item, so `FIXES.md` uses a closed list of scenarios that
`check-triage.sh fixes` enforces. One phase looks like this. The labels and
phrases are fixed and in Portuguese, because the gate parses them; the prose
follows the language you write in:

```markdown
## Phase 1: RC01 — Webhook de pagamento aceito sem verificar a assinatura (severity: critical)

Achados: 636a8b8f46344897/A08
**Read first:** `REPORT.md` `RC01: Webhook de pagamento aceito sem verificar a assinatura (severity: critical)`; findings `.spec/security/audit/findings/phase-15.md`

- [ ] **Task:** Teste de regressão — `tests/security/payment_webhook_signature.test.ext` (arquivo novo) cobre estes cenários, um caso de teste cada:
  - **Ordem:** escreva este teste antes da correção e confirme que ele falha contra o código atual; só então corrija
  - **Arquivos:** `tests/security/payment_webhook_signature.test.ext`
  - **Cenários:**
    - guest envia `POST /webhooks/payment` sem assinatura (PoC `.spec/security/audit/poc/E214.sh`) → resposta 401 e nenhum pedido liberado
    - o mesmo webhook com assinatura HMAC válida → resposta 200 e o pedido liberado (controle)
- [ ] **Task:** Correção — verificar a assinatura HMAC antes do handler
  - **Arquivos:** `src/webhooks/verify_signature.ext`, `src/routes.ext`
  - **Acceptance criteria:**
    - a rota `POST /webhooks/payment` passa pela verificação de assinatura antes do handler
    - assinatura ausente ou inválida devolve 401 antes de qualquer escrita no banco
```

What the gate checks in that plan:

- every decided fix sits in exactly one phase, with the regression test first;
- a test task names one file, says whether it is new or existing (an existing
  one gets cases added, never rewritten) and lists 1 to 8 scenarios of the form
  `<situation> → <result>`;
- each finding's scenario is
  ``<actor> envia `<entry>` <attack input> (PoC `<path>`) → <result>``: the
  attacked entry, exactly as on its `SURFACE.md` line (which takes the test
  through the route, not straight to the handler), then the one thing the
  attack changes, then the PoC as a reference;
- every PoC is cited in a scenario, never in a side note;
- the sub-items come from a closed set: `**Ordem:**`, `**Arquivos:**` and
  `**Cenários:**` for a test, `**Arquivos:**` and `**Acceptance criteria:**`
  for a fix;
- `**Read first:**` cites the root cause's heading in `REPORT.md`. `ralph` puts
  that section, and only that one, into the fix session's prompt.

A red artifact goes back to the agent that wrote it, for at most 2 cycles, and
never reaches you or `ralph`. The triage's other gates check that every finding
is in exactly one root cause, that confidence is recomputed, that the evidence
is cited and that the inherited and resolved lists are exact.

**Running the plan.** `ralph` recognizes the triage's stamp on line 2 of
`FIXES.md` and changes two defaults: the engine is Claude, as in the audit, and
gate 3 uses the audit's verifier (Sonnet on Claude, `gpt-6.2-sol` at `medium`
effort on Codex) instead of the cheap one. The verifier treats a PoC cited in a
scenario as the finding's reference, not a script to copy: the test sends the
same attack through the project's own test client, with its own values, and
never runs the PoC. The stack profile says how the regression test is written
and how one dependency is updated
(`skills/security-triage/references/<profile>.md`).

### Claude Code and Codex

Every stage runs on both engines, with the same gates. In Claude Code the
skills delegate to subagents (`security-recon`, `security-surface`,
`security-sandbox`, `security-triage`, `security-fixplan`); Codex has no
subagents, so the skill runs the same steps inline. The exception is the work
that replays an attack: OpenAI's cybersecurity policy refuses it or waters it
down, so that work defaults to Claude.

| Step | Claude Code | Codex |
|---|---|---|
| Stage 1 — recon | ✅ | ✅ |
| Stage 2 — sandbox | ✅ | ✅ |
| Stage 3 — `ralph --audit` | ✅ default | `--engine codex`: the classifier may refuse the phases that write PoCs (`[A]`/`[F]`), unless the account has OpenAI's authorized security access. A refused phase fails at once, without fix cycles, and the report lists the phases to run on Claude |
| Stage 4 — collect, `REPORT.md`, CP3 | ✅ | ✅ |
| Stage 4 — `FIXES.md` | ✅ | stops before the plan and prints the Claude Code command; that run reuses the report and your decisions |
| `ralph .spec/security/FIXES.md` | ✅ default | `--engine codex`: the session may refuse, or leave the test that replays the PoC "pending" |

### Design decisions, from real runs

Each rule above exists because something went wrong in a real run:

- **The fix plan is a closed list of scenarios, not prose.** With prose
  acceptance criteria, gate 3 failed a correct fix three cycles in a row,
  asking for a different detail each time. With the closed list, the same phase
  passed in 2 cycles.
- **The scenario names the attacked entry.** Without it, a test built the
  request by hand and called the handler directly, never going through the
  route the attack used.
- **The PoC is a reference, not a script.** A scenario that only said "sends
  the PoC's request" made the verifier demand an exact copy of the PoC and fail
  a correct test. Once the scenario spelled out the attack input, the same
  phase passed in 1 cycle (2m54s).
- **The verifier also checks the clean verdicts.** A verifier rejecting a
  CLEAN surfaced a real bug that the first audit had missed, which its PoC
  then confirmed.
- **A provider refusal fails fast.** OpenAI's classifier refused every session
  of a PoC-writing phase, and `ralph` spent all three fix cycles on the same
  refusal. Now a refusal fails the phase at once, and the work that replays
  attacks defaults to Claude.
- **The store tracks what the session read, not just what it cited.** In one
  phase, 37 of the 56 files the analysis depended on appeared only in the
  session's transcript. Without them, a re-audit could reuse a phase whose
  code had changed.
- **Audit sessions cannot load skills.** A Codex analysis session loaded the
  harness's security router on its own. Both audit prompts now forbid it, and
  on Claude `--disable-slash-commands` keeps skills out.

### Access matrix in `/mktux:review-phases`

With `.spec/security/ACCESS.md` in the project, the `security-auditor` that
reviews each phase judges authorization against the matrix. Code that grants
more than the cell says is a finding, citing the entry ID, the role and the
cell. A `?` cell is reported as *no answer key*.

---

## What your project needs

**Required**

- A git repository, with a **clean** working tree when ralph runs.
- `CLAUDE.md` and/or `AGENTS.md` with the project's conventions. Ralph's sessions
  are cold: what is not there does not exist for them.
- A test suite that runs from a single command — detected automatically (see
  [Stack profiles](#stack-profiles)), or set with `--test-cmd` / `RALPH_TEST_CMD`.

**Recommended**

- `docs/features/` for the specs.
- Laravel profile: Sail containers up, and a dedicated `.env.testing`.

  > ⚠️ Without `.env.testing`, running the suite with `--env=testing` falls back
  > to the development `.env` — and a `migrate:fresh` wipes the dev database.
  > Confirm the file exists **before** the first run.

- Other stacks: the dev environment set up once (`npm install`,
  `uv sync --extra dev`, ...). ralph and `test-runner` run the tests; they never
  install anything.

---

## Command reference

In Claude Code, everything lives under the `/mktux:` namespace. In Codex, ask in
natural language — the skill of the same name loads. The security skills are the
exception: they only load when you mention them (`$mktux:security`).

| Command | Skill | What it does |
|---|---|---|
| `/mktux:plan <slug> "<idea>"` | `plan` | router: chain state + advance one step |
| `/mktux:plan-feature-brief <slug> "<idea>"` | `plan-feature-brief` | step 0: interview → `feature-brief.md` |
| `/mktux:plan-feature-description <slug>` | `plan-feature-description` | step 1 |
| `/mktux:plan-user-stories <slug>` | `plan-user-stories` | step 2 |
| `/mktux:plan-database-schema <slug>` | `plan-database-schema` | step 3 |
| `/mktux:plan-project-phases <slug>` | `plan-project-phases` | step 4 |
| `/mktux:ralph` | `ralph` | operational reference and troubleshooting |
| `/mktux:review-phases N` | `review-phases` | review the phase N commit |
| `/mktux:setup` | `setup` | install `ralph` on PATH, prepare the project |
| `/mktux:ai-context [path] [+id] [-id] [--adopt]` | `ai-context` | generate/refresh `AGENTS.md` + `docs/agents/*.md` from the implemented code |
| `/mktux:security` | `security` | security audit router: state of `.spec/security/` + advance one step |
| `/mktux:security-recon [context]` | `security-recon` | stage 1: request map, entry inventory (`SURFACE.md`) and access matrix (`ACCESS.md`) |
| `/mktux:security-sandbox [context]` | `security-sandbox` | stage 2: isolated Docker Compose sandbox, personas per role, static and live gate, approval (CP2) |
| `/mktux:security-triage [context]` | `security-triage` | stage 4: findings by root cause (`REPORT.md`), your decisions (CP3), fix plan for `ralph` (`FIXES.md`) |

Stage 3 of the security audit is not a slash command: it runs in the terminal,
with `ralph --audit` (see [Stage 3](#stage-3--ralph---audit)).

Subagents (Claude Code): `test-runner`, `security-auditor`, `ai-context-inspector`,
`ai-context-core`, `ai-context-docs`, `security-recon`, `security-surface`,
`security-sandbox`, `security-triage`, `security-fixplan`.

---

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `Contrato de formato violado` in preflight | a `## Phase` heading outside `## Phase N: <title>`. A malformed heading makes the phase **vanish silently** from the run |
| gate 3 fails on `cobertura incompleta` or an out-of-range index | the verifier ignored the numbered list in its prompt. Read the verdict (`verify-M.last.txt`); if it repeats, change `RALPH_VERIFY_MODEL` |
| preflight aborts with `.harness/ esta versionado` | the telemetry was committed. `git rm -r --cached .harness` and commit |
| a task always comes back `NOT-CODE` | it is worded as a command (`run`, `confirm with git diff`). Reword it as a code state, or tag it `(manual)` if it really is a procedure |
| a close-out phase fails with nothing wrong in the code | a procedure task without `(manual)`: the verifier tries to judge what it cannot read. Tag it `(manual)` |
| phase fails every cycle until exhausted | a task with a conditional escape hatch (*"do X, but if it feels awkward, leave it"*). In doubt, the verifier picks INCOMPLETE |
| `Gate 3 — recurso aprovou` | the cheap verifier failed the phase, the fix cycle changed nothing, and the implementation model passed the same code. Normal. If it happens on every phase, the cheap verifier is not reading the code: raise `RALPH_VERIFY_EFFORT` or change `RALPH_VERIFY_MODEL` |
| `Gate 3 — veredito emitido sem nenhuma leitura de arquivo` | the verifier answered without opening a file, so the code was not judged. ralph retries once on the implementation model. If it happens on every phase, raise `RALPH_VERIFY_EFFORT` or change `RALPH_VERIFY_MODEL` |
| phase with work only under ignored paths reports `JA IMPLEMENTADA` | the tasks do not cite those paths in backticks, so ralph cannot see them. Cite the paths in the tasks |
| phase stuck after `recurso tambem reprovou` | the cheap verifier and the implementation model read the same code and both failed it: now the task is the likely cause |
| gate 2 red on the very first run | Laravel: Sail is down, or `.env.testing` is missing. Other stacks: the dev environment was never set up (dependencies, virtualenv) |
| ralph or `test-runner` picks the wrong test command | check with `mktux-profile.sh test-cmd` (see [Stack profiles](#stack-profiles)); override with `--test-cmd` or `RALPH_TEST_CMD` |
| `test-runner` returns `ERROR:` about a missing dependency | the environment is not set up. It never installs on its own: run the setup the line names (e.g. `uv sync --extra dev`) |
| the Laravel hooks do not fire | there is no `artisan` at or above the current directory — check with `mktux-profile.sh name` |
| gate 0 red with `recusou a sessao (politica de conteudo)` | the engine's provider refused the session on content policy (in a real run, a cybersecurity classifier refused every session of a phase). The phase gets no fix cycles: run it with the other engine, `--engine <other> --from N --to N` |
| `gate 1 — sessao sem nenhuma acao` | the model answered without calling a single tool, within seconds: it read and wrote nothing. The model is the cause, not the plan, so do not rewrite the tasks. Run the phase with another model (`--model <id> --from N --to N`; on Codex the message lists the ones your account has) or with the other engine |
| `ralph --audit` aborts with `Aprovacao do sandbox nao confere` | the files under `.spec/security/sandbox/` changed after your approval (CP2). No PoC runs in a sandbox nobody approved: run `/mktux:security-sandbox` again (live gate + CP2) |
| `ralph --audit` aborts with `Sandbox fora do ar` | `sandbox.sh up` failed and the application does not answer. Run `bash .spec/security/sandbox/sandbox.sh up` and then `health` by hand to see the error; is Docker running? |
| `ralph --audit` aborts with `deps-audit.sh alterou o projeto` | the dependency audit wrote outside `audit/deps/` (it must be read-only: never install, never write a lockfile). Nothing was reverted: review `git status`, then fix the script with `/mktux:security-recon` |
| the security triage in Codex stops before `FIXES.md` | expected: OpenAI's model refuses or waters down a plan of tests that replay a PoC. Run `/mktux:security-triage` in Claude Code; it reuses the report and your decisions and writes only the plan |
| a `FIXES.md` phase on Codex leaves the PoC test "pending", or is refused | the same policy, in the fix session. Run the phase without `--engine` (Claude is the default for that plan): `ralph .spec/security/FIXES.md --from N --to N` |
| `ralph --audit` keeps re-analyzing phases you did not touch | something they depend on changed: a cited file, a file the session read, their `ACCESS.md` row, or the audit prompt's version (a harness release that changes the analysis prompt bumps it, and every phase runs again once). Otherwise compare with `git diff` |
| gate 0 red with `passou de RALPH_SESSION_TIMEOUT` | a command inside the session waited for input that never came — a confirmation prompt, watch mode, a server in the foreground. The prompt asks for stdin closed (`< /dev/null`); fix the test or command that prompts |
| the run restarts from phase 1 after you edit the plan | editing `project-phases.md` invalidates the stamp and clears `.progress`. A phase already committed as `feat(phase-N): <title>` is revalidated against HEAD with no session; `--from N` skips the earlier ones outright |
| `ralph: command not found` | run installation step 3, and check `~/.local/bin` is on your PATH |
| `mktux-harness: não encontrei ralph.sh` | the plugin is not installed on that machine, or point `MKTUX_HARNESS_ROOT` at a clone |
| preflight aborts with `Hooks a isolar (...) em ... sem jq` | hooks listed in `RALPH_ISOLATE` are in your user config and isolating them needs `jq`. Install `jq`. Use `RALPH_HOOK_ISOLATION=0` only if you accept sessions getting their context (with ai-memory, claiming your handoffs) |
| `N hook(s) falharam nesta sessao` (or in the smoke test) | Codex did not run the plugin's hooks, so the session ran without the re-read guard, the profile hooks and token logging. Usually the plugin was just updated or installed: Codex drops hook trust on every plugin version, even when the hooks did not change, and `codex exec` skips untrusted hooks. So after every update: open `codex` in a terminal, review and approve the hooks, then run again |
| `Falha ao gravar a memoria da fase` | read `.phases/logs/phase-NN.memory.log`. With ai-memory, if the server died: `ai-memory status` and `systemctl --user restart ai-memory.service` (Linux) or `launchctl kickstart -k gui/$(id -u)/com.github.akitaonrails.ai-memory` (macOS). With `RALPH_MEMORY_CMD`, the log holds your command's output. The phase stays valid |

When a phase fails, read in this order:

1. `.phases/logs/phase-NN.verify-M.log` — what the verifier rejected
2. `.phases/logs/phase-NN.test-M.log` — what the suite rejected
3. `.phases/logs/phase-NN.cycle-M.log` — what the session tried to do

---

## What's in the box

```
mktux-harness/
├── .claude-plugin/marketplace.json     Claude Code manifest
├── .codex-plugin/marketplace.json      Codex manifest
├── .agents/plugins/marketplace.json    standard manifest
└── plugins/mktux-harness/
    ├── .claude-plugin/plugin.json
    ├── .codex-plugin/plugin.json       skills + hooks
    ├── skills/                         ← SINGLE SOURCE, both engines read it
    │   ├── plan/                       router
    │   ├── plan-feature-brief/          step 0: interview + brief template
    │   ├── plan-feature-description/
    │   ├── plan-user-stories/
    │   ├── plan-database-schema/      references/laravel.md: DB conventions
    │   ├── plan-project-phases/        ralph's contract + references/laravel.md
    │   ├── ralph/                      operation and troubleshooting
    │   ├── review-phases/              references/laravel.md: security audit
    │   ├── setup/
    │   ├── ai-context/               AGENTS tree from the implemented code
    │   ├── security/                   security audit router
    │   ├── security-recon/             stage 1 + references/{laravel,node,python}.md
    │   ├── security-sandbox/           stage 2 + references/{laravel,node,python}.md
    │   └── security-triage/            stage 4 + references/{laravel,node,python}.md
    ├── agents/                         Claude only: test-runner, security-auditor,
    │                                   ai-context-{inspector,core,docs},
    │                                   security-{recon,surface,sandbox,triage,fixplan}
    ├── hooks/
    │   ├── hooks.json                  Claude  (${CLAUDE_PLUGIN_ROOT})
    │   ├── codex-hooks.json            Codex   (${PLUGIN_ROOT})
    │   ├── shared/                     profile-hook (dispatcher), log-event
    │   ├── claude/                     log-tokens
    │   └── codex/                      log-tokens
    ├── profiles/laravel/               what only a Laravel project uses
    │   ├── profile.sh                  detection, test command, preflight, hook map
    │   ├── agents/                     test-runner notes
    │   └── hooks/                      sail-guard (shared/), pint-and-test
    │                                   (claude/, codex/)
    └── scripts/
        ├── lib/profile.sh              profile contract, detection, manifest fallback
        ├── lib/security-*.sh           ralph --audit: preflight, prompts, gates, store, run
        ├── mktux-profile.sh            the profile, for agents: name, test-cmd, notes
        ├── ralph.sh                    the orchestrator
        ├── ralph-watch.sh              live panel, read-only
        ├── test-ralph.sh               ralph's own test suite
        ├── test-layout.sh              manifests, profiles, references, hooks, mktux-profile
        ├── check-surface.sh            security inventory gate (SURFACE + ACCESS x enumeration)
        ├── test-check-surface.sh       check-surface.sh suite, one round per awk
        ├── check-sandbox.sh            sandbox gate (static, --live, --approve)
        ├── test-check-sandbox.sh       check-sandbox.sh suite, fake docker and curl
        ├── test-ralph-audit.sh         ralph --audit suite, fake sandbox.sh, one round per awk
        ├── check-triage.sh             triage gate (collect, report, decisions, fixes)
        ├── test-check-triage.sh        check-triage.sh suite, one round per awk
        └── mktux-setup.sh              installs the PATH wrappers
```

> The skills and ralph's own messages are written in Portuguese, by design — this
> is the language the team works in. The artifacts they produce
> (`feature-description.md`, `user-stories.md`, `project-phases.md`) are written
> in English, so the plan reads the same as the codebase. In the security audit,
> the prose follows the language you write in, while the headings, labels and
> fixed phrases of `.spec/security/` stay in Portuguese, because the gates parse
> them.

---

## Credits

Started from the
[Beer and Code Harness](https://github.com/beerandcodeteam/beer-and-code-harness)
(MIT © Beer and Code) and has since diverged: the four-gate contract, gate 3's
`NOT-CODE` verdict and `RALPH-CONTEST` judging, Check-only phases, session
timeouts, stack profiles, Codex support, the `ralph-watch` panel and the
phase-writing rules were built and hardened in production runs on this harness.

The security audit (`/mktux:security-recon`, `/mktux:security-sandbox`,
`ralph --audit`, `/mktux:security-triage` and their gates) was ported from the same project's audit pipeline, at commit
[`fa9c123`](https://github.com/beerandcodeteam/beer-and-code-harness/commit/fa9c123),
and adapted to the stack-agnostic core: commands became skills, stack idioms
moved to the profiles and the examples were rewritten.

License: [MIT](LICENSE).
