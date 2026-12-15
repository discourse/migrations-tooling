# frozen_string_literal: true

require_relative "content_cache/transfer"

usage = <<~USAGE
  Usage: bin/rails runner #{__FILE__} restore --from-backup [--dry-run]
         bin/rails runner #{__FILE__} export [--from-backup] PATH
         bin/rails runner #{__FILE__} stats PATH
         bin/rails runner #{__FILE__} import [--dry-run] PATH
USAGE

if %w[-h --help].include?(ARGV.first)
  puts usage
  exit
end

command, *args = ARGV
from_backup = args.delete("--from-backup") if %w[export restore].include?(command)
dry_run = args.delete("--dry-run") if %w[import restore].include?(command)
cache = BulkImport::ContentCache.new(progress: $stderr)
if command == "restore"
  abort usage unless from_backup && args.empty?
  counts = cache.restore_from_backup(dry_run: !!dry_run)
else
  path = args.first
  abort usage unless args.one? && !path.start_with?("-") && !path.strip.empty?
  counts =
    case command
    when "export"
      begin
        cache.export(path, from_backup: !!from_backup)
      rescue Interrupt
        warn "Export interrupted."
        exit 130
      end
    when "stats"
      cache.stats(path)
    when "import"
      cache.import(path, dry_run: !!dry_run)
    else
      abort usage
    end
end
counts.each { |name, count| puts "#{name}: #{count}" }
