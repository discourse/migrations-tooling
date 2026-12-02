# frozen_string_literal: true

# Compares the IntermediateDB of a forked run with the one of an inline
# (`--no-fork`) run: row counts per table, then each table's sorted rows after
# masking the values that differ between any two runs:
#
#   * `schema_migrations` (wall-clock migration times) is skipped
#   * `log_entries.created_at` is a wall-clock time
#   * placeholder tokens carry a random per-run nonce and a sequence number
#     that depends on which worker read which chunk, so each token becomes
#     `<n>`, its ordinal of first appearance. The tables whose text holds the
#     tokens (posts) come before the linkage tables (those with a `placeholder`
#     column), and rows are read in the order of their content with every token
#     masked. So a token keeps pointing at the same place in its owner's text,
#     and a linkage row pointing at another token than inline compares different.
#
#   ruby gems/tooling/benchmarks/compare_output.rb inline.db forked.db
#
# Prints one JSON line and exits non-zero when the databases differ.

require "extralite"
require "digest"
require "json"

PLACEHOLDER = /\u{E000}[^\u{E000}]+\u{E000}/
SKIPPED_TABLES = %w[schema_migrations].freeze
MASKED_COLUMNS = { "log_entries" => %w[created_at] }.freeze

def open_read_only(path)
  abort "Database not found: #{path}" unless File.file?(path)
  Extralite::Database.new(path, read_only: true, legacy: true)
end

def quote(identifier)
  %("#{identifier.gsub('"', '""')}")
end

def columns(db, table)
  db.query_splat("SELECT name FROM pragma_table_info(?)", table)
end

# Without `ordinals` every token becomes the same literal.
def mask(value, ordinals = nil)
  return value unless value.is_a?(String)
  text = value.dup.force_encoding(Encoding::UTF_8)
  return value.b unless text.valid_encoding?
  text
    .gsub(PLACEHOLDER) do |token|
      ordinals ? "<#{ordinals[token] ||= ordinals.size + 1}>" : "<placeholder>"
    end
    .b
end

def line(row, ordinals = nil)
  row.map { |value| mask(value, ordinals).inspect }.join("\x1F")
end

def table_summary(db, table, ordinals)
  selected = columns(db, table) - MASKED_COLUMNS.fetch(table, [])
  rows = db.query_array("SELECT #{selected.map { |c| quote(c) }.join(", ")} FROM #{quote(table)}")
  rows = rows.each_with_index.sort_by { |row, index| [line(row), index] }.map(&:first)
  lines = rows.map { |row| line(row, ordinals) }.sort
  [lines.size, Digest::SHA256.hexdigest(lines.join("\x1E"))]
end

def summary(path)
  db = open_read_only(path)
  ordinals = {}
  tables = (db.tables - SKIPPED_TABLES).sort
  tables = tables.sort_by { |table| [columns(db, table).include?("placeholder") ? 1 : 0, table] }
  tables.to_h { |table| [table, table_summary(db, table, ordinals)] }
ensure
  db&.close
end

expected_path, actual_path = ARGV
abort "usage: compare_output.rb INLINE_DB FORKED_DB" unless expected_path && actual_path

expected = summary(expected_path)
actual = summary(actual_path)
tables = (expected.keys | actual.keys).sort
count_differences = tables.reject { |t| expected[t]&.first == actual[t]&.first }
content_differences = tables.reject { |t| expected[t] == actual[t] } - count_differences

puts JSON.generate(
       equal: count_differences.empty? && content_differences.empty?,
       tables: tables.size,
       rows: actual.values.sum(&:first),
       count_differences:
         count_differences.to_h { |t| [t, [expected[t]&.first, actual[t]&.first]] },
       content_differences:,
     )
exit(count_differences.empty? && content_differences.empty? ? 0 : 1)
