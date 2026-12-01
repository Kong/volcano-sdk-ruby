# frozen_string_literal: true

require 'rake'

RSpec.describe Rake::Application do
  let(:application) do
    Rake.with_application { load File.expand_path('../../Rakefile', __dir__) }
  end

  it 'keeps every mandatory check in the canonical quality task' do
    expect(application['quality'].prerequisites).to eq(
      %w[quality:audit quality:generated quality:lint quality:types quality:spec quality:defects
         quality:package]
    )
  end

  it 'retains executable checks for every quality prerequisite' do
    application['quality'].prerequisite_tasks.each do |task|
      expect(task.actions).not_to be_empty, task.name
    end
  end

  describe 'quality:audit' do
    let(:main) { TOPLEVEL_BINDING.receiver }
    let(:audit) { Gem.bin_path('bundler-audit', 'bundle-audit') }
    let(:comparison) { instance_double(Quality::DependencyAudit, verify!: nil) }

    around do |example|
      original = ENV.fetch('AUDIT_BASE', nil)
      example.run
    ensure
      ENV['AUDIT_BASE'] = original
    end

    before do
      application
      allow(main).to receive(:ruby)
      allow(Quality::DependencyAudit).to receive(:new).and_return(comparison)
    end

    it 'runs the unchanged full audit without a base' do
      ['', nil].each do |base|
        ENV['AUDIT_BASE'] = base
        application['quality:audit'].reenable
        application['quality:audit'].invoke
      end

      expect(main).to have_received(:ruby).with(audit, 'check', '--update').twice
      expect(Quality::DependencyAudit).not_to have_received(:new)
    end

    it 'updates the database once and compares with the base' do
      ENV['AUDIT_BASE'] = 'base-sha'
      application['quality:audit'].invoke

      expect(main).to have_received(:ruby).with(audit, 'update').once
      expect(main).not_to have_received(:ruby).with(audit, 'check', '--update')
      expect(Quality::DependencyAudit).to have_received(:new)
        .with(root: File.expand_path('../..', __dir__), base: 'base-sha')
      expect(comparison).to have_received(:verify!)
    end
  end
end
