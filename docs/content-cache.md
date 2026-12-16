# Transfer translations between imports

Use this when two Discourse sites contain imports of the same source. The
destination must already have the posts and topics with their original
`import_id` custom fields. The script does not create missing posts, users,
topics or uploads.

Only posts and topics with translations are transferred. Source locales and
eligible cooked HTML travel with those records. A post and its topic qualify
independently. The script can read a topic's first post to verify its content
even when the post itself has no translation.

## Recover translations after restoring a new backup

Discourse moves the previous site's tables into the PostgreSQL `backup`
schema during a restore. Run this on the restored site **before the next
restore**. The daily cleanup job can remove the schema once the last restore
is more than seven days old.

Use a checkout of this repository outside the Discourse directory, for example
`/shared/migrations-tooling`. Run the following commands **from the Discourse
root** on either `main` or `release/2026.11`. Leave the plugin outside
`plugins/` on 2026.11 because that release bundles its own migration gems.
Direct recovery needs no SQLite file, extra gems or changes to Discourse.
For a first checkout, run the following where the Discourse process can
read the files.

```sh
git clone https://github.com/discourse/migrations-tooling.git /shared/migrations-tooling
```

After restoring the new backup, preview the transfer from the Discourse root.

```sh
export RAILS_ENV=production
cache=/shared/migrations-tooling/scripts/content_cache.rb
bin/rails runner "$cache" restore --from-backup --dry-run
```

Check `would_restore_post_translations` and `would_restore_topic_translations`.
The `would_restore_locales` count shows how many translated records have a
missing source language that can be filled. The `exported_*` counts show
eligible source translations before matching them to the restored site.
The preview leaves the site and its settings untouched. To apply the changes,
omit `--dry-run`.

```sh
bin/rails runner "$cache" restore --from-backup
```

The script checks the required tables, reads the previous site in read-only
batches, then applies matching translations and source locales to the live site.
It leaves the original cooked posts and absolute URLs alone. Discourse renders
the translated Markdown into HTML using the destination site's settings.
This uses no translation API or translation tokens. A real restore temporarily
pauses automatic translation as described [below](#apply-the-import).

### Using disco

On a Discourse version that supports the installed migrations-tooling plugin,
the same actions are available from the Discourse root through `script/disco cache`.
Replace `bin/rails runner "$cache"` in any example with `script/disco cache`.

```sh
RAILS_ENV=production script/disco cache restore --from-backup --dry-run
RAILS_ENV=production script/disco cache restore --from-backup
```

## Transfer a file between sites

Use a file to keep a copy beyond the lifetime of the backup schema or to
transfer content between servers. Both sites need the SQLite gem from the `generic_import` group.

```sh
export RAILS_ENV=production
cache=/shared/migrations-tooling/scripts/content_cache.rb
bundle config set --local with generic_import
bundle install
```

On the source, keep the imported content stable and export before replacing
the site. Translations completed after their post was read will need a later
export.

```sh
bin/rails runner "$cache" export /shared/content.db
```

To save translations and source locales from the previous site after a restore,
use this export command instead. Import the file with the same commands below.

```sh
bin/rails runner "$cache" export --from-backup /shared/content.db
```

Both exports start with IDs from the translation tables. Progress counts each
post or topic once, even if it has several translations. The exporter checks
each candidate's import ID against all mappings, so a duplicate on an
untranslated record still disqualifies a match. Records with no eligible
translations are skipped.

After processing posts and topics, the exporter builds the lookup index and
publishes the completed file. Progress goes to standard error. Redirected
output uses plain lines, so you can save the final counts from standard
output separately.

If an export spends 15 seconds on the same batch or query, it prints
the current phase, elapsed time and PostgreSQL backend PID. To check for a
lock wait, use that PID in a second database session.

```sql
SELECT state, wait_event_type, wait_event, pg_blocking_pids(pid)
FROM pg_stat_activity
WHERE pid = 12345;
```

Ctrl-C stops an export. The previous completed file stays in place until
the replacement is complete. Rerunning the command starts a new export.

Check the export counts and copy the completed SQLite file to the destination.
Use a separate file per project. A successful export replaces the previous
file. Treat it as a private backup because it contains rendered content and
translations, potentially including private messages. Import only trusted files.

### Check the file and preview an import

To see how many translations a completed export contains, run the following
command on either site. Each language on a post or topic counts separately.

```sh
bin/rails runner "$cache" stats /shared/content.db
```

To see both the file totals and what can be applied, run a dry run on the
destination. This works with regular exports and `--from-backup` files.

Preview and import look up only the translated records in the file. Progress
counts those records, including skipped matches. Older files can also contain
entries with only a locale or cooked HTML. Both commands ignore those entries
without requiring a new export.

```sh
bin/rails runner "$cache" import --dry-run /shared/content.db
```

- `exported_post_translations` and `exported_topic_translations` count all translations in the file.
- `would_restore_post_translations` and `would_restore_topic_translations` count eligible translations, including replacements for stale post translations.
- `would_restore_locales` counts blank source languages that will be filled on posts and topics.
- `unmatched_post_translations` and `unmatched_topic_translations` include missing or ambiguous mappings, changed source content and conflicting source locales.
- The remaining skip counts cover existing translations, unmapped translators, missing uploads and unresolved URLs.

The dry run reads both databases without writing, generating translations or
running rendering jobs. Automatic translation can stay enabled. The preview
uses the current data and skips save-time validations. When the preview
reports `first_posts_needing_rebake`, topic counts may change if rendering those
posts changes their excerpts.

### Apply the import

A real import or direct restore temporarily disables `ai_translation_enabled` site-wide on the
destination and restores its previous value on completion or error. If it was
already off, it stays off. Exports, stats and dry runs leave the setting alone.
A globally enforced on setting prevents the import.

Jobs already in progress can finish. Let them finish before importing if you
need to avoid concurrent translation writes. Avoid overlapping imports or
changing the setting during the run. After a forced process kill or server
crash, check the setting manually because cleanup may not have run.

```sh
bin/rails runner "$cache" import /shared/content.db
```

The import commits each matched record separately. It is safe to retry after an
interruption. It keeps existing topic translations, current post translations,
and posts already baked at the current version. It replaces stale post
translations only when it has a matching translation for the current text.

Run the transfer after the importer has finished creating posts, topics,
and their mappings. A standalone import cannot detect earlier edits that
bypassed post versioning. It leaves existing translations alone in that case.

The automatic pause ends before any separate rebake. To keep translation off
through rebaking, turn it off before importing and turn it back on after the
selective rebake finishes.

```sh
RAILS_ENV=production bin/rake posts:rebake_uncooked_posts
```

## Matching and skipped records

- An exact, unique `import_id` and a SHA-256 digest of the stored raw post
  must match. Topics match separately on their original ID, title, excerpt
  and first-post raw. A change to a resolved link in the raw text counts as
  an edit. Conflicting source locales are skipped.
- The export excludes post translations whose version is stale. Topic
  translations have no source version and are assumed current. Human
  translators are matched by user `import_id`. System translations stay
  attributed to the system user. Missing or ambiguous mappings are skipped.
- Translation text can travel across revisions. Reusing cooked HTML requires
  a matching Discourse revision, rendering settings, plugins, cooking context
  and upload references. Only simple HTML is eligible. The importer renders
  other translations locally and processes uncooked first posts to finalize
  topic excerpts. Remaining uncooked replies are handled by the selective task.
- The importer rewrites recognized site and upload URL prefixes. It cannot
  remap IDs inside links. It reports ambiguous URLs and missing short URL
  uploads instead of guessing their destinations.
