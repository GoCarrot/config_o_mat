# frozen_string_literal: true

# Copyright 2026 Teak.io, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require 'config_o_mat/configurator'
require 'config_o_mat/shared/types'

require 'aws-sdk-appconfig'
require 'erb'
require 'tmpdir'

# Steady-state behaviour: a running configurator receives a profile version its templates can't render.
RSpec.describe ConfigOMat::Configurator::VM do
  # Starts at :refreshing_profiles with a profile already applied, as a host that has been up a while.
  let(:steady_vm_class) do
    parent = described_class
    Class.new(parent) do
      @config = parent.config.dup
      @config.initial_state = :refreshing_profiles
    end
  end

  let(:log) { [] }
  let(:logger) do
    entries = log
    Object.new.tap do |l|
      l.define_singleton_method(:method_missing) { |level, event = nil, **data| entries << [level, event, data] }
      l.define_singleton_method(:respond_to_missing?) { |*| true }
    end
  end

  let(:template) { 'answer=<%= profiles[:app].to_h[:answer] %>' }
  let(:compiled) do
    ERB.new(template, trim_mode: '<>').def_class(Object, 'render(profiles)').new
  end

  # The version AppConfig serves: [version, body].
  let(:served) { nil }
  let(:appconfig) do
    served_version = served
    Aws::AppConfig::Client.new(stub_responses: true).tap do |client|
      client.stub_responses(:get_configuration, proc do |request|
        version, body = served_version
        if request.params[:client_configuration_version] == version
          { content: StringIO.new(''), configuration_version: version, content_type: 'application/json' }
        else
          { content: StringIO.new(body.to_json), configuration_version: version, content_type: 'application/json' }
        end
      end)
    end
  end

  def loaded(version, body)
    ConfigOMat::LoadedProfile.new(
      ConfigOMat::LoadedAppconfigProfile.new(:app, version, body.to_json, 'application/json'), nil
    )
  end

  let(:runtime_directory) { Dir.mktmpdir }
  after { FileUtils.remove_entry runtime_directory }

  let(:rendered_path) { File.join(runtime_directory, 'app.conf') }

  let(:memory) do
    ConfigOMat::Configurator::Memory.new(
      run_count: 1,
      refresh_interval: -1,
      profile_defs: { app: ConfigOMat::Profile.new(application: 'app', environment: 'test', profile: 'app-profile') },
      template_defs: { app: ConfigOMat::Template.new(src: 'app.conf', dst: 'app.conf') },
      compiled_templates: { app: compiled },
      dependencies: {},
      applied_profiles: { app: loaded('1', { answer: 42 }) },
      generated_templates: { app: ConfigOMat::GeneratedTemplate.new('answer=42') },
      runtime_directory: runtime_directory,
      appconfig_client: appconfig,
      client_id: 'test',
      logger: logger
    )
  end

  # Runs the VM until it has slept `ticks` times, or until it terminates on its own.
  def run(ticks)
    sleeps = 0
    allow(Kernel).to receive(:sleep) do
      sleeps += 1
      throw :stop if sleeps >= ticks
    end
    allow(SdNotify).to receive(:watchdog)
    vm = steady_vm_class.new(memory)
    still_running = true
    catch(:stop) do
      vm.call
      still_running = false
    end
    [vm, still_running]
  end

  before { File.write(rendered_path, 'answer=42') }

  context 'when a new version drops a key the template reads' do
    let(:served) { ['2', { other: 1 }] }

    it 'exits with an error, keeps the old output, and logs the application and version' do
      vm, still_running = run(50)

      expect(still_running).to be false
      expect(vm.errors?).to be true
      expect(File.read(rendered_path)).to eq 'answer=42'
      expect(log).to include(
        [:error, :profile_render_failed,
         hash_including(
           application: 'app', environment: 'test', appconfig_profile: 'app-profile', profile: :app,
           profile_version: '2', errors: { app: a_string_including('answer') }
         )]
      )
    end
  end

  # IMDS dropping out on a host loses EC2 facts, e.g. "No key :tags in profile facter".
  context 'when facts lose a key a template reads' do
    def facts(tags)
      Marshal.load(Marshal.dump(Fixtures::Facter::DEFAULT)).tap do |f|
        f['ec2_tags'] = { 'Name' => 'web' } if tags
      end
    end

    let(:template) { 'name=<%= profiles[:facter].to_h[:ec2_tags][:Name] %>' }

    let(:memory) do
      ConfigOMat::Configurator::Memory.new(
        run_count: 1,
        refresh_interval: -1,
        profile_defs: { facter: ConfigOMat::FacterProfile.new },
        template_defs: { app: ConfigOMat::Template.new(src: 'app.conf', dst: 'app.conf') },
        compiled_templates: { app: compiled },
        dependencies: {},
        applied_profiles: { facter: @good_facts },
        generated_templates: { app: ConfigOMat::GeneratedTemplate.new('name=web') },
        runtime_directory: runtime_directory,
        logger: logger
      )
    end

    before do
      allow(Facter).to receive(:to_hash).and_return(facts(true))
      @good_facts = ConfigOMat::LoadedProfile.new(ConfigOMat::LoadedFacterProfile.new(:facter), nil)
      allow(Facter).to receive(:to_hash).and_return(facts(false))
      File.write(rendered_path, 'name=web')
    end

    # Rolling back a deployment can't fix lost facts, so this must never reach the rollback alarm.
    it 'stays up, keeps the old output, and warns without logging profile_render_failed' do
      vm, still_running = run(50)

      expect(still_running).to be true
      expect(vm.errors?).to be false
      expect(File.read(rendered_path)).to eq 'name=web'
      expect(log).to include([:warning, :facter_keys_missing, hash_including(name: :facter, keys: [:ec2_tags])])
      expect(log.map { |l| l[1] }).not_to include(:profile_render_failed)
    end

    # Interfaces and disks come and go; that must not freeze the host's facts.
    context 'when only per-device facts disappear' do
      before do
        with_devices = facts(true).merge('blockdevice_sda_size' => 1)
        allow(Facter).to receive(:to_hash).and_invoke(-> { Marshal.load(Marshal.dump(with_devices)) })
        @good_facts = ConfigOMat::LoadedProfile.new(ConfigOMat::LoadedFacterProfile.new(:facter), nil)

        refreshed = facts(true).tap do |f|
          f['ec2_tags'] = { 'Name' => 'db' }
          f.delete('ipaddress_en0')
        end
        allow(Facter).to receive(:to_hash).and_invoke(-> { Marshal.load(Marshal.dump(refreshed)) })
      end

      it 'renders the refreshed facts without warning' do
        vm, still_running = run(50)

        expect(still_running).to be true
        expect(vm.errors?).to be false
        expect(File.read(rendered_path)).to eq 'name=db'
        expect(log.map { |l| l[1] }).not_to include(:facter_keys_missing)
      end
    end
  end

  context 'when AppConfig fails one refresh' do
    let(:served) { ['2', { answer: 43 }] }
    let(:calls) { [] }

    before do
      fail_next = true
      seen = calls
      served_version = served
      appconfig.stub_responses(:get_configuration, proc do |request|
        seen << request.params[:client_configuration_version]
        if fail_next
          fail_next = false
          'ThrottlingException'
        else
          version, body = served_version
          { content: StringIO.new(body.to_json), configuration_version: version, content_type: 'application/json' }
        end
      end)
    end

    it 'stays up, logs the failure, and applies the next refresh' do
      vm, still_running = run(10)

      expect(still_running).to be true
      expect(vm.errors?).to be false
      expect(log).to include([:error, :refresh_failed, hash_including(errors: hash_including(:app))])
      expect(File.read(rendered_path)).to eq 'answer=43'
      expect(calls).to start_with('1', '1', '2')
    end
  end

  context 'when AppConfig keeps failing' do
    let(:calls) { [] }

    before do
      seen = calls
      appconfig.stub_responses(:get_configuration, proc do |request|
        seen << request
        'ThrottlingException'
      end)
      memory.refresh_interval = 5
    end

    # The VM starts with a refresh due (last_refresh_time 0), and that refresh fails. The first tick refreshes and
    # fails again; after that the next try waits refresh_interval.
    it 'waits a refresh interval between attempts' do
      _vm, still_running = run(10)

      expect(still_running).to be true
      expect(calls.size).to eq 2
    end
  end
end
