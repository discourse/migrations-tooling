# frozen_string_literal: true

require "prism"

# Every fork must go through `ForkServer.fork`, which refuses to fork while
# another thread runs or a connection is open.
RSpec.describe "Forking in the migration gems" do # rubocop:disable RSpec/DescribeClass
  def fork_calls(node, found = [])
    if node.is_a?(Prism::CallNode) && node.name == :fork &&
         (node.receiver.nil? || %w[Process Kernel].include?(node.receiver.slice))
      found << node.location.start_line
    end
    node.compact_child_nodes.each { |child| fork_calls(child, found) }
    found
  end

  it "happens only in the fork server" do
    gems_root = File.dirname(Migrations.root_path)
    allowed = File.join(gems_root, "core", "lib", "migrations", "common", "fork_server.rb")

    offenses =
      Dir[File.join(gems_root, "*", "lib", "**", "*.rb")].flat_map do |path|
        next [] if path == allowed
        fork_calls(Prism.parse_file(path).value).map { |line| "#{path}:#{line}" }
      end

    expect(offenses).to be_empty
    expect(fork_calls(Prism.parse_file(allowed).value)).not_to be_empty
  end
end
