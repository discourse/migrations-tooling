# How we track work

All todos for the migration tooling are GitHub issues in this repo. The two gems we use, [mini_progress](https://github.com/discourse/mini_progress) and [discourse-disco-cli](https://github.com/discourse/discourse-disco-cli), have their own issues for changes inside the gem. Those issues are linked as sub-issues of an issue here, so you only need to look in this repo.

## Issue types

- **Feature**: something new, like an importer step, a converter or a `disco` command
- **Bug**: something that behaves wrong
- **Task**: everything else, such as cleanup, CI, docs and parent issues

## Labels

Area labels tell you which part of the tooling an issue touches. Most issues have one or two.

| Label | Covers |
|---|---|
| `area:converter` | converters that read the source forum |
| `area:importer` | importer steps that write to Discourse |
| `area:intermediate-db` | schema config, code generation, `disco check` |
| `area:uploads` | files, the uploader, upload references |
| `area:markdown` | markup conversion and the Markdown engine |
| `area:cli` | `disco` commands, progress display |
| `area:plugins` | data owned by Discourse plugins |
| `area:ci` | GitHub workflows |
| `area:docs` | documentation |
| `area:performance` | speed and memory |

Other labels:

- `needs-decision`: there's an open question in the issue. Don't start until it's answered.
- `priority:high` and `priority:low`: no priority label means normal.

## Milestones

Milestones describe what an imported forum can do once they're finished:

- **Imported forum works**: without these, an import is broken or unsafe.
- **Complete migration**: everything else a normal forum needs, including recalculating counters and stats after the import.
- **Plugin data**: data owned by Discourse plugins, like chat, reactions or solved topics.

CI, performance and cleanup work has no milestone.

## Bigger topics

A bigger topic is one parent issue with sub-issues, roughly one PR each. The sub-issues are listed in the order they should be done. The parent issues we're focusing on right now are pinned at the top of the issue list.

## Status

We don't use a project board. The status of an issue follows from what GitHub already shows:

- no assignee: nobody is working on it yet
- `needs-decision`: not ready to start
- assignee: someone is working on it
- linked PR: in review
- closed: done. Write "Closes #123" in the PR description so merging closes the issue.

## Useful searches

- [High priority](https://github.com/discourse/migrations-tooling/issues?q=is%3Aopen+label%3Apriority%3Ahigh)
- [Needs a decision](https://github.com/discourse/migrations-tooling/issues?q=is%3Aopen+label%3Aneeds-decision)
- [Ready to pick up](https://github.com/discourse/migrations-tooling/issues?q=is%3Aopen+no%3Aassignee+-label%3Aneeds-decision)
- [Bugs](https://github.com/discourse/migrations-tooling/issues?q=is%3Aopen+type%3ABug)
