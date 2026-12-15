# Migrations Tooling — Agent Guide

Start with **[README.md](README.md)** — it is the single source of truth for this
project: gem layout and namespaces, the `disco` CLI, converters, the schema DSL,
and the install / test / lint workflow.

This file is reserved for **agent-specific** guidance that does not belong in the
README (conventions, gotchas, do/don't notes for automated contributors).

## Gotchas

- **Pass the plugin load path to Ruby subprocesses.** Inside Discourse the plugin
  gems are activated outside Bundler. A fresh Ruby process sees core's bundle.
  When the child needs a plugin gem, pass
  `{ "RUBYLIB" => $LOAD_PATH.join(File::PATH_SEPARATOR) }` as the environment to
  `Open3` or `Process.spawn`, or activate the plugin gems in the child.
  See `MarkdownEngine::Bundle.build_in_subprocess` for a working example.

- **Preserve source user IDs when possible.** Keep creator/owner user IDs as optional
  IntermediateDB attributes when the destination table supports them. The importer
  should map a supplied ID and fall back to the system user when it is absent or
  cannot be mapped.

- **Samovar reserves `name` on commands.** `Nested#parse` instantiates a
  sub-command with `name:` (its invocation name), which Samovar stores and exposes
  as `name`. So don't declare a positional `one :name` on a `disco` command — when
  the argument is omitted the accessor silently reads back the command's own name
  (e.g. a `schema add` command would read back `"add"`) instead of `nil`. Name the
  positional something else (`one :table_name, …`).

- **Samovar positionals are never required.** Don't use `one :x, required: true` —
  it raises during parsing, before `call` runs, which breaks the `-h/--help`
  handling. Leave positionals optional and validate them at the top of `call` with
  `require_positional!` (see `DiscourseDisco::CLI::Command`); it raises a presentable
  error, so the user gets a clean message instead of a backtrace.

- **Don't give command groups a `-h/--help` option.** The option hoisting in
  `Command#parse` moves recognized flags to the front, so a group-level help
  option steals `--help` from the subcommands — `group sub --help` would run
  the subcommand instead of printing its help. Leave groups without options;
  a bare `group --help` surfaces as an unparsable token, which `Bootstrap`
  turns into usage with exit 0.

## Benchmarks

- **Benchmark scripts live on the `benchmarks` branch, not on `main`.** The branch
  is `main` plus scripts under `gems/tooling/benchmarks/`. Don't add benchmark or
  profiling scripts to a PR. Commit them to `benchmarks` instead and say in the PR
  description that the scripts are there.

- **Measured numbers go into the PR description or the commit message.** Never
  into a file in the repo, on either branch.

- **Rebase `benchmarks` onto `main` before using it**, and fix the scripts that no
  longer run. Nothing in CI runs them, so they go stale silently. The branch only
  adds files in its own directory, so the rebase itself doesn't conflict.

- **Clean it up while you're there.** Delete scripts that only compared `main`
  with a branch that is merged by now. Keep the ones that measure something we
  will ask again (whole-run timing, memory, reliability).

- Tools that people use outside of benchmarking, like
  `gems/tooling/scripts/compare_intermediate_dbs.rb`, stay on `main`.
