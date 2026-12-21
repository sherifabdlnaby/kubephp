# AGENTS.md

Guidance for AI agents working in this repo. KubePHP is a **template Docker image** (Nginx + PHP-FPM) for Cloud-Native PHP apps; the repo itself ships no application code (the `app/` dir is a mounted demo).

## Setup

```bash
mise run setup
```

`mise.toml` is the single source of truth for **tools** (linters/formatters), **tasks** (the docker compose wrappers) and the **local dev stack** (`[daemons]`). There is no Makefile and no app runtime. `mise run dev` stops and names `mise run setup` when the setup is missing or stale: run it, never work around it. Never install a tool by hand or add an ad-hoc script: add a `[tools]` entry or a `[tasks]` task to `mise.toml` instead.

## Run via mise

- `mise run check` — all linters/formatters/validators (alias `lint`; `--fix` to autofix, `--all` for the whole tree, `--pr` for changed-vs-main). **Run this before declaring work done.** It's the exact command the pre-commit hook and CI run.
- `mise run build` / `mise run dev` / `mise run deploy`: build / dev stack / prod stack.
- `mise run demo:symfony:setup` / `mise run demo:laravel:setup` — pull a demo app into `./app` to exercise the image.
- `mise tasks` to discover everything; `mise run <task> --help` for a task's flags.

## Local dev stack (mise daemons)

- `mise run dev` runs the dev compose stack as one background service, `kubephp`, and is the repair command. It leaves a running stack as it is: after a change in `mise.toml` or the compose file, `mise run dev:down`, then `mise run dev`.
- Host ports come from mise (`KUBEPHP_PORT`, `KUBEPHP_HTTPS_PORT`, `KUBEPHP_URL`), different per checkout. In a shell with no mise activation, run compose as `mise x -- docker compose …`; a bare `docker compose up` fails on purpose.
- The stack mounts `APP_BASE_DIR`. The daemon reads it from the config files only (a task's `env` does not reach it), so a demo or another app folder goes under `[env]` in `mise.local.toml`.
- Check the stack with `mise run dev:status` and `mise run dev:logs -n 50`, and stop it with `mise run dev:down`. `.config/mise/tasks/shared.toml` is shared with other repos: never edit it; a task of the same name in `mise.toml` replaces one of its tasks (`dev:reset` does).

## Hooks

`mise run setup` installs [hk](https://hk.jdx.dev) git hooks. On Git 2.54+ they live in git config (`hook.*`), so an empty `.git/hooks/` does not mean hooks are missing. Commits run the commit gates on staged files, pushes run the push gates and the tests, and CI runs the gates as `mise run check`, so a green commit is not yet a green CI. If a commit is blocked, fix it with `mise run check --fix`. Do **not** disable a step or bypass the hook to get a commit through. For a shorter loop, target steps with `mise run check --step <name>` (or `--skip-step`).

Prerequisites mise can't install (a running Docker engine) are `[doctor.checks]` in `mise.toml`; setup runs them before it writes the stamp, and `mise doctor project` re-runs them.

## Extending the setup

- **New tool:** add it under `[tools]` in `mise.toml`, then `mise install`. Commit `mise.lock`; after a `[tools]` change regenerate it with `mise lock`.
- **New task:** add a `[tasks.<name>]` block in `mise.toml` (see existing ones for the pattern).
- **New linter:** add an hk builtin step to a gate tier in `.config/hk.pkl` (`commitGates` for fast per-file checks, `pushGates` for slower ones; `check` runs both). Accept a finding on purpose with the tool's own ignore (an inline `# hadolint ignore=…`, or an entry with a `reason` in `.config/arbitre.yaml` for workflows), not an hk baseline: hk 2.18 drops the baseline in `--fix` runs, so the pre-commit hook would still fail. Run `hk builtins` to list available ones. Linter configs live beside it in `.config/`; wire a new one to its tool in the step (config env var or `--config` flag), since most tools only auto-discover configs at the repo root.
- **New prerequisite** mise can't install: add a `[doctor.checks.<name>]` probe with a `hint` in `mise.toml`.
- Run `mise fmt` after each edit of `mise.toml`; the `mise` lint step fails on an unformatted file.
- `.config/mise/` holds the gitignored setup stamp that `setup` writes and the `enter` hook and `mise run dev` read, and `tasks/shared.toml` (the shared tasks). Bump `vars.setup_version` only for a change nothing reconciles on its own (a new manual step or prerequisite).
- The image itself is built from `Dockerfile` + the `docker/` directory (entrypoints, php/nginx/fpm configs, post-build/pre-run hooks). CI is in `.github/workflows/` (`lint.yml` runs `mise run check`; `build-test-scan.yml` builds/tests/scans the image; `release.yml` tags and publishes a release when a PR merges). Each PR needs one label: `release:major`, `release:minor`, `release:patch` or `release:skip` (CI-only changes); the PR check fails without one.
