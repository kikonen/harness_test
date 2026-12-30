# frozen_string_literal: true

# Spec helper: load the harness library from lib/.
$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))

require 'tmpdir'
require 'fileutils'
require 'tins/terminal'
require 'ui/console'
require 'ui/dialog'
require 'file_list'
require 'engine'
require 'session'
require 'tools/dialog_tool'

# A valid model profile for specs: a real profile needs an id, a model and an
# http(s) url (issue #556/#572), so a fixture that only names a display label
# is a config error. Builds one with a dummy endpoint, as a ModelProfile so it
# is identical to the real config-resolved shape.
module SpecModelProfile
  def spec_profile(name, **extra)
    ModelProfile.new(
      { id: name, model: "#{name}-model", url: "http://#{name}.test/v1" }.merge(extra)
    )
  end
end

RSpec.configure { |config| config.include SpecModelProfile }

# Temp paths a spec creates, reclaimed after each example so tracked paths leave
# nothing in the system tmp dir. Use tmp_dir / track_tmp (example context only);
# cleanup is guarded and idempotent.
module TmpRegistry
  def self.register(path)
    (@tracked ||= []) << path
    path
  end

  def self.dir(prefix = nil)
    register(prefix ? Dir.mktmpdir(prefix) : Dir.mktmpdir)
  end

  def self.cleanup!
    Array(@tracked).each do |path|
      FileUtils.remove_entry(path) if File.exist?(path) || File.symlink?(path)
    end

    @tracked = []
  end
end

module TmpHelpers
  def tmp_dir(prefix = nil)
    TmpRegistry.dir(prefix)
  end

  def track_tmp(path)
    TmpRegistry.register(path)
  end
end

RSpec.configure do |config|
  config.include TmpHelpers
  config.after { TmpRegistry.cleanup! }
  config.after(:suite) { TmpRegistry.cleanup! }
end
# The terminal width specs wrap at. Specs assert exact WRAPPED text, so that
# width must be a spec fact, never the machine's: Tins' last-resort answer is
# this box's real terminal (176 here, something else in CI), so a wrapped spec
# could pass locally and fail in CI. 176 is the width the suite was written
# against (renderer_spec: "the default basis at a 176-col terminal is 120").
# Detection itself stays live - a spec about detection (width_spec, spinner_spec)
# must still see a StringIO answer nil. A spec wanting another terminal stubs
# UI::Width itself.
SPEC_TERMINAL_COLUMNS = 176
Tins::Terminal.define_singleton_method(:columns) { SPEC_TERMINAL_COLUMNS }

RSpec.configure do |config|
  # Keep specs deterministic and independent of execution order.
  config.order = :random
  config.expect_with :rspec do |c|
    c.syntax = :expect
  end
  # UI::Dialog.capability is process-wide - a front end declares it once, and
  # Acp::Bridge declares it - so a spec that changes it must not leak into the
  # next one. The console default is both affordances.
  config.after do
    UI::Dialog.capability = UI::Dialog::Capability.new(
      free_text: true, multi_select: true
    )
  end

  # A Engine seeds its sandbox Gemfile and locks it offline, and every spec
  # starts from a fresh temp workdir - so an unstubbed seed shells out to a
  # real `bundle lock --local` (~1.5s measured) in EVERY example that builds
  # one, and the wiring asserts would then depend on which gems this box
  # happens to have. Whether bundler can resolve is bundler's business, not
  # ours; a spec that tests the lock itself opts out with :bundle_lock.
  config.before do |example|
    next if example.metadata[:bundle_lock]

    allow_any_instance_of(SandboxGemfile).to receive(:lock_seeded?).and_return(true)
  end
end

