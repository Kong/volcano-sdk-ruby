# frozen_string_literal: true

require 'bundler/audit/database'
require 'bundler/audit/scanner'
require 'open3'
require 'tmpdir'

module Quality
  # Fail only on advisories absent from the base lockfile; insecure sources always fail.
  class DependencyAudit
    LOCKFILE = 'Gemfile.lock'
    CONFIG = '.bundler-audit.yml'

    def initialize(root:, base:, database: nil, scanner: nil, output: $stdout)
      @root = root
      @base = base
      @database = database
      @scanner = scanner || method(:scan)
      @output = output
    end

    def verify!
      head = @scanner.call(@root)
      compare(head) unless head.empty?
      @output.puts "No dependency audit findings absent from #{@base}"
    end

    private

    def compare(head)
      known = base_advisories
      existing, introduced = head.partition { |result| pre_existing?(result, known) }
      existing.each { |result| annotate('warning', existing_message(result)) }
      introduced.each { |result| annotate('error', introduced_message(result)) }
      raise "Dependency audit found #{introduced.length} finding(s) absent from #{@base}" unless introduced.empty?
    end

    def scan(directory)
      @database ||= Bundler::Audit::Database.new
      scanner = Bundler::Audit::Scanner.new(directory, LOCKFILE, @database, File.join(@root, CONFIG))
      scanner.scan.to_a
    end

    def base_advisories
      Dir.mktmpdir('volcano-audit-base-') do |directory|
        File.write(File.join(directory, LOCKFILE), base_lockfile)
        @scanner.call(directory).grep(Bundler::Audit::Results::UnpatchedGem).flat_map { |result| keys(result) }.to_set
      end
    rescue StandardError => e
      annotate('error', "Cannot audit base #{@base} (#{e.message}); failing on every head finding")
      Set.new
    end

    def base_lockfile
      output, error, status = Open3.capture3('git', 'show', '--end-of-options', "#{@base}:#{LOCKFILE}", chdir: @root)
      raise error.strip unless status.success?

      output
    end

    def pre_existing?(result, known)
      result.is_a?(Bundler::Audit::Results::UnpatchedGem) && keys(result).any? { |key| known.include?(key) }
    end

    def keys(result)
      identifiers(result.advisory).map { |identifier| [result.gem.name, identifier] }
    end

    def identifiers(advisory) = [advisory.id, *advisory.identifiers].uniq

    def describe(result)
      advisory = result.advisory
      "#{identifiers(advisory).join(' / ')} (#{advisory.criticality || 'unknown'} criticality) " \
        "in #{result.gem.name} #{result.gem.version}"
    end

    def existing_message(result)
      "#{describe(result)} also affects #{@base}; it is pre-existing and does not block this change"
    end

    def introduced_message(result)
      return "Insecure gem source: #{result.source}" if result.is_a?(Bundler::Audit::Results::InsecureSource)

      advisory = result.advisory
      "#{describe(result)} is new in this change: #{advisory.title} #{advisory.url}"
    end

    def annotate(level, message)
      escaped = message.gsub('%', '%25').gsub("\r", '%0D').gsub("\n", '%0A')
      @output.puts "::#{level}::#{escaped}"
    end
  end
end
