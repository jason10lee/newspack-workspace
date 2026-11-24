---
name: forge-dispatch
description: Run the forge dispatcher. Launch forge runs on Linear issues the operator names, check on them, and carry out the operator's decision when one delivers (rework, keep, or publish through an approved batch). Use when the operator says "forge NPPM-1234", asks about forge runs, or decides on a delivered run.
---

# forge-dispatch

The forge takes an issue the operator names to a reviewed local branch, unattended, and stops at delivery. This session is its dispatcher: it holds the queue, starts each run as a background session, watches it, and acts on the operator's decision. The runs do the work, each following the `forge` skill. The design is `_tooling/specs/2026-10-22-forge-design.md` in the agent-knowledge repo, and `tools/forge/README.md` describes the commands.

Run every command from the root checkout, `~/Repositories/A8C/newspack-workspace.git`, which stays on `main`. Give `launch`, `next` and `rework` a Bash timeout of 600000: each can wait for a session to start, and the default two minutes can cut one off partway.

## Launch

```
bash tools/forge/bin/forge launch <ISSUE> [--profile <name>]
```

`newspack-workspace` is the default profile, for product code under `plugins/` and `themes/`. Use `newspack-workspace-tooling` for this machine's tooling layer: `n`, `bin/`, `config/`, `tools/` and `.claude/skills/`. A run's tooling is pinned to local `main` at launch, so merge any tooling change the run needs first.

| Output | Meaning |
|---|---|
| `LAUNCHED` | The run is working. `claude agents` lists it under its run id. |
| `QUEUED` | The slot or the pool is busy. `forge next` starts it later. |
| `ALREADY` | A run of this issue is working or waiting on a decision. |
| `ROUTED-SECURE` | The issue carries the Security label. Tell the operator. Never start `autofix-secure` yourself: it needs the operator at every gate. |
| `EXISTING-PR` | The issue already has a PR. Nothing was written. |
| `ABANDONED` with "not trusted" | Ask the operator to trust the pool root once: run `claude` in `~/.local/state/newspack/forge/dirs`, accept the trust prompt and quit. Every pool directory under it is then trusted. Then launch again. |
| `ABANDONED` otherwise | The session did not start. Report it. |

## While runs work

- `bash tools/forge/bin/forge check` stops a run whose session died, and restores its claim. It also restores, once, a claim that a run which lost its claim race left standing, and reports `LOST-CLAIM` with what it restored. It leaves the issue alone when someone else holds it or a later run has taken it up; a claim you took by hand after a lost race looks the same as the run's, so run `check` before taking one. A run that has gone two hours without progress is first only marked (`STALE-MARKED`), because the clock includes the Mac's sleep; a later check at least 45 minutes on stops it if it still has none (`STALE-WAITING` means it is too soon to tell). Run `check` whenever the operator asks about runs, and before `next`. `WAITING` means the run's session is waiting on a question or a prompt: it holds the slot until the operator answers it with `claude attach <id>`, and `check` never stops it; once answered, its stall clock starts from the last check that saw it waiting. `retire` refuses a waiting run. To drop one instead, run `claude stop <id>`: the next `check` reads the session as gone, bails the run and restores its Linear claim, and `retire` then accepts it. `UNKNOWN-STATE` (it names the state it saw) and `STOP-UNCONFIRMED` change nothing; report them.
- `bash tools/forge/bin/forge next` starts the head of the queue when the slot is free.
- `bash tools/forge/bin/forge status` lists the runs, the queue and the secure queue.

Never edit a run's worktree, and never work its issue yourself.

## When a run delivers or stops

`forge status` shows `delivered` or `stopped`. The packet's path is in the run's ledger: `bash tools/autofix/bin/ledger.sh get <RID> .delivery.packet`. Present the packet to the operator, starting with **Contested decisions** for a delivery and **Why it stopped** for a stop. Do not summarize the contested decisions away: they are what the operator is there to audit. A run routed to `autofix-secure` shows `routed-secure`, and its packet names what reached outside models.

Then wait for the operator's choice.

- **Rework**: `bash tools/forge/bin/forge rework <RID> <suggestion>`. The run resumes at the stage the suggestion touches. A stopped or dead run claims the issue again first. Rework refuses once the issue has a PR, and once it carries the Security label: changes to a published run are made by hand on its branch.
- **Keep**: `bash tools/forge/bin/forge retire <RID>`. It frees the run's pool directory and keeps the branch. For a monorepo run it prints the command that destroys the env; run that only when the operator says so.
- **Publish**: only for a run that delivered. Follow the steps below.

## Publish

The PR is the forge's first write to a public surface, and it goes out as one approved batch.

1. Run `bash tools/forge/bin/forge batch <RID>`. It re-reads the issue, refusing one that now carries the Security label or already has a PR, and checks that the branch and every body are still what `pr.sh prepare` recorded. Then it writes the plan: the push of the exact head, the draft PR, the review summary comment, and the Linear closeout. It prints `BATCH=<path>`.
2. Run the humanize pass over every body in the plan, in a subagent on Sonnet, as your preferences say: give it the body files and their surfaces, and have it return findings rather than a rewrite. Tell it to invoke `team-os:editorial-guidelines` and `timbre` with the Skill tool, and to Read their files only if the Skill tool cannot load them, saying so. `publish-guard` counts the pass only from a Skill call, so a pass done by reading the files gets the preview denied and has to run again. Once you have decided a body's findings, and before you edit the body, record the pass: `bash tools/forge/bin/forge pass <RID> <role> --applied '<finding>' --declined '<finding> — <why>'`, one flag per finding, or `--none` when the pass found nothing. The role is the body's role in `.prepared.files` (`body`, `summary` or `closeout`). Record every pass, including one whose findings you all declined. If you apply a finding, edit that body in the run directory, run `pr.sh prepare` again from the run's pinned tooling with the same files (`.prepared.files` in the ledger lists them), and go back to step 1; the edited body then needs a pass of its own. Record a pass before applying its findings: `forge pass` refuses a body edited since `prepare`, and a pass recorded after the edit is stamped with text it never read, so `forge passes` does not count a last pass that applied findings.
3. Preview the plan in a command of its own, naming the plan by its literal path: `~/.agent-knowledge/bin/batch-approval preview <path>`. Do not paste, retype or summarize the preview. Give the operator the command that prints it, `! ~/.agent-knowledge/bin/batch-approval show <id>`, so they read the batch from the tool's own output. Beside it, say only what the preview cannot show: for each body, what its humanize passes changed and which findings you declined, or that they changed nothing. Take this from `bash tools/forge/bin/forge passes <RID>`, not from memory. It lists the passes of the current delivery; if it exits non-zero, a body has no pass, changed after its last one, or its last pass applied findings, so go back to step 2 for that body before previewing.
4. Wait for the operator's approval line for that batch. Nothing else counts.
5. Make each call exactly as the plan has it: each Bash command verbatim, and the Linear comment through `mcp__plugin_linear_linear__save_comment` with the plan's input. Before the push, check that the pre-push guard is armed, as `CLAUDE.local.md` says. A tooling-profile run pushes to `fork`, never to `origin`.

Then give the operator the PR's URL. Once every call in the batch has succeeded, run `bash tools/autofix/bin/intake.sh check <ISSUE>`; when it exits 3 (Linear shows the PR on the issue), retire the run with `bash tools/forge/bin/forge retire <RID>`. Retiring before that point loses something: a run retired after a partial publish can no longer rebuild its batch, and until Linear shows the PR, nothing stops a second launch of the issue, because the unretired run was what made `launch` refuse it. If the check exits 0, Linear has not picked the PR up yet; keep the run and check again before you next launch or report. Once the PR is attached, `rework` refuses the run, so its pool directory has no further use; holding it sends later launches to another pool directory, and queues them once every pool directory is held. Retiring keeps the branch, so changes asked for in review are made by hand on it, and a run with an env keeps its env and worktree for reporter QA. If `retire` refuses a worktree with uncommitted changes, tell the operator what they are rather than discarding them: the pushed head should be the worktree's head, so they were not in the PR.
