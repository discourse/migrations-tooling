# Migration databases

The converter and importer exchange data through SQLite databases. The importer
writes the final records to Discourse's PostgreSQL database.

| Database | Who writes it | What it holds |
| --- | --- | --- |
| IntermediateDB | Converter steps | Forum data keyed by source IDs, upload sources, and conversion logs. Write through the models in `Migrations::Database::IntermediateDB`. |
| FilesDB | Upload pipeline | Download records, upload results, and metadata for uploads and optimized images. The row importer attaches this database as `files` when configured. |
| Mappings DB | Row importer | Source-to-destination IDs by record type and original-to-destination usernames. The importer attaches it as `mapped` so later steps and reruns can resolve existing records. Keep it with the destination it describes. |

For example, a converter writes a user's original ID and an avatar's upload
source to the IntermediateDB. The upload pipeline records the result in FilesDB.
The row importer can then map the user and upload IDs when it creates the avatar.

## Changing a schema

For IntermediateDB or FilesDB, edit the table or enum definition under
`gems/tooling/config/schema/intermediate_db/` or `gems/tooling/config/schema/files_db/`.
From the plugin inside a migrated Discourse install, run the matching generator
and check the result:

```sh
bin/disco schema generate --db intermediate_db
bin/disco schema generate --db files_db
bin/disco check schema --db files_db
bin/disco check
```

Commit the configuration and its generated SQL and Ruby files together. Each
database's `config.rb` names the output locations. See the
[schema DSL guide](../../../docs/schema-configuration.md) for table, model, and enum options.

The mappings schema is maintained directly in [mappings_db_schema](mappings_db_schema).
Add a numbered SQL migration for a change that existing mappings databases need.
The migrator applies SQL files in filename order and records their paths in
`schema_migrations`. Editing an already-applied file, including a regenerated
base schema, only affects newly built databases. To change an existing database,
supply a new migration or rebuild it from its source.
