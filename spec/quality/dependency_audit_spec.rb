# frozen_string_literal: true

require 'stringio'
require 'tmpdir'
require_relative '../../maintainers/quality/dependency_audit'

RSpec.describe Quality::DependencyAudit do
  let(:root) { Dir.mktmpdir('volcano-dependency-audit-') }
  let(:output) { StringIO.new }
  let(:findings) { { 'base' => [], 'head' => [] } }
  let(:scanner) { ->(directory) { findings.fetch(File.read(File.join(directory, 'Gemfile.lock')).strip) } }

  before do
    system('git', 'init', '--quiet', root, exception: true)
    write_lock('base')
    system('git', '-C', root, 'add', 'Gemfile.lock', exception: true)
    system('git', '-C', root, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.com',
           'commit', '--quiet', '--message', 'base', exception: true)
    write_lock('head')
  end

  after { FileUtils.remove_entry(root) }

  def write_lock(content) = File.write(File.join(root, 'Gemfile.lock'), "#{content}\n")

  def advisory(id, cve: nil, ghsa: nil)
    Bundler::Audit::Advisory.new(nil, id, 'https://example.com/advisory', 'Fixture advisory', nil, nil, nil, 7.5,
                                 cve, nil, ghsa, [], [])
  end

  def unpatched(name, version, advisory)
    Bundler::Audit::Results::UnpatchedGem.new(Gem::Specification.new(name, version), advisory)
  end

  def verify(base: 'HEAD', scan: scanner)
    described_class.new(root: root, base: base, scanner: scan, output: output).verify!
  end

  it 'warns without failing on an advisory also present at the base' do
    findings['base'] << unpatched('rack', '2.2.0', advisory('CVE-2099-0001', cve: '2099-0001'))
    findings['head'] << unpatched('rack', '2.2.0', advisory('CVE-2099-0001', cve: '2099-0001'))

    expect { verify }.not_to raise_error
    expect(output.string).to include(
      '::warning::CVE-2099-0001 (high criticality) in rack 2.2.0 also affects HEAD; it is pre-existing'
    )
    expect(output.string).not_to include('::error::')
  end

  it 'fails on an advisory introduced at the head' do
    findings['head'] << unpatched('rack', '2.2.0', advisory('CVE-2099-0001', cve: '2099-0001'))

    expect { verify }.to raise_error(/1 finding\(s\) absent from HEAD/)
    expect(output.string).to include('::error::CVE-2099-0001 (high criticality) in rack 2.2.0 is new in this change')
  end

  it 'treats an advisory as pre-existing across versions and alternative identifiers' do
    findings['base'] << unpatched('rack', '2.1.0', advisory('CVE-2099-0001', cve: '2099-0001'))
    renamed = advisory('GHSA-aaaa-bbbb-cccc', cve: '2099-0001', ghsa: 'aaaa-bbbb-cccc')
    findings['head'] << unpatched('rack', '2.2.0', renamed)

    expect { verify }.not_to raise_error
    expect(output.string).to include('::warning::GHSA-aaaa-bbbb-cccc / CVE-2099-0001 (high criticality) in rack 2.2.0')
  end

  it 'does not exempt the same advisory identifier in another gem' do
    findings['base'] << unpatched('rack', '2.2.0', advisory('CVE-2099-0001', cve: '2099-0001'))
    findings['head'] << unpatched('rails', '7.0.0', advisory('CVE-2099-0001', cve: '2099-0001'))

    expect { verify }.to raise_error(/absent from HEAD/)
  end

  it 'always fails on an insecure source' do
    findings['base'] << Bundler::Audit::Results::InsecureSource.new('http://gems.example.com/')
    findings['head'] << Bundler::Audit::Results::InsecureSource.new('http://gems.example.com/')

    expect { verify }.to raise_error(/1 finding\(s\)/)
    expect(output.string).to include('::error::Insecure gem source: http://gems.example.com/')
  end

  it 'fails closed when the base commit cannot be read' do
    findings['head'] << unpatched('rack', '2.2.0', advisory('CVE-2099-0001', cve: '2099-0001'))

    expect { verify(base: 'missing-ref') }.to raise_error(/absent from missing-ref/)
    expect(output.string).to include('::error::Cannot audit base missing-ref (', 'failing on every head finding')
  end

  it 'fails closed when the base lockfile cannot be scanned' do
    findings['head'] << unpatched('rack', '2.2.0', advisory('CVE-2099-0001', cve: '2099-0001'))
    failing = ->(directory) { directory == root ? scanner.call(directory) : raise(ArgumentError, 'bad lockfile') }

    expect { verify(scan: failing) }.to raise_error(/absent from HEAD/)
    expect(output.string).to include('::error::Cannot audit base HEAD (bad lockfile); failing')
  end

  it 'passes when the head has no findings' do
    expect { verify }.not_to raise_error
    expect(output.string).to eq("No dependency audit findings absent from HEAD\n")
  end

  it 'skips the base when the head is clean' do
    scanned = []
    recording = lambda do |directory|
      scanned << directory
      scanner.call(directory)
    end

    expect { verify(base: 'missing-ref', scan: recording) }.not_to raise_error
    expect(scanned).to eq([root])
    expect(output.string).to eq("No dependency audit findings absent from missing-ref\n")
  end

  context 'with the native scanner and a local advisory database' do
    let(:database) { File.join(root, 'advisories') }

    def write_advisory(name)
      FileUtils.mkdir_p(File.join(database, 'gems', name))
      File.write(File.join(database, 'gems', name, 'CVE-2099-00001.yml'), <<~YAML)
        ---
        gem: #{name}
        cve: 2099-00001
        url: https://example.com/advisory
        title: Deliberately injected audit fixture
        patched_versions:
          - '>= 2.0.0'
      YAML
    end

    def lock(specs)
      lines = specs.map { |name, version| "    #{name} (#{version})\n" }.join
      "GEM\n  remote: https://rubygems.org/\n  specs:\n#{lines}\nPLATFORMS\n  ruby\n\n" \
        "DEPENDENCIES\n#{specs.keys.map { |name| "  #{name}\n" }.join}"
    end

    def commit_base(specs)
      File.write(File.join(root, 'Gemfile.lock'), lock(specs))
      system('git', '-C', root, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.com',
             'commit', '--quiet', '--all', '--message', 'base fixture', exception: true)
    end

    def native_verify
      described_class.new(root: root, base: 'HEAD', database: Bundler::Audit::Database.new(database),
                          output: output).verify!
    end

    before { %w[volcano-audit-base volcano-audit-head].each { |name| write_advisory(name) } }

    it 'accepts a version change between vulnerable releases and rejects a newly vulnerable gem' do
      commit_base('volcano-audit-base' => '1.0.0')
      File.write(File.join(root, 'Gemfile.lock'), lock('volcano-audit-base' => '1.1.0'))
      expect { native_verify }.not_to raise_error
      expect(output.string).to include('::warning::CVE-2099-00001 (unknown criticality) in volcano-audit-base 1.1.0')

      File.write(File.join(root, 'Gemfile.lock'),
                 lock('volcano-audit-base' => '1.1.0', 'volcano-audit-head' => '1.0.0'))
      expect { native_verify }.to raise_error(/1 finding\(s\) absent from HEAD/)
      expect(output.string).to include('::error::CVE-2099-00001 (unknown criticality) in volcano-audit-head 1.0.0')
    end
  end
end
