# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"
require "acp/session_store"
require "session_locator"
require "logger"

RSpec.describe Acp::SessionStore do
  let(:logger) { Logger.new(File::NULL) }
  let(:workdir) { Dir.mktmpdir("acp-store") }
  let(:locator) { SessionLocator.new(workdir, session_id: "run1") }
  subject(:store) { described_class.new(locator:, logger:) }

  after { FileUtils.remove_entry(workdir) }

  def map(run_id)
    path = File.join(workdir, SessionLocator::SESSIONS_DIR, run_id, "acp.json")
    File.file?(path) ? JSON.parse(File.read(path)) : nil
  end

  def save_run(session_id, job_id, messages)
    dir = File.join(
      workdir, SessionLocator::SESSIONS_DIR, session_id,
      SessionLocator::JOBS_DIR, job_id.to_s)
    FileUtils.mkdir_p(dir)
    File.write(
      File.join(dir, SessionLocator::SESSION_FILE),
      JSON.generate({ "kind" => "main" }))
    File.write(
      File.join(dir, SessionLocator::MESSAGES_FILE), JSON.generate(messages))
  end

  it "writes the mapping beside the run it describes" do
    store.remember("s1", 4)

    expect(map("run1")).to eq({ "s1" => { "job_id" => 4 } })
  end

  it "keeps the runs' other mappings when one is added" do
    store.remember("s1", 4)
    store.remember("s2", 5)

    expect(map("run1")).to eq(
      { "s1" => { "job_id" => 4 }, "s2" => { "job_id" => 5 } })
  end

  it "finds the run and job an id maps to" do
    store.remember("s1", 4)

    expect(store.find("s1")).to eq(
      session_id: "run1", job_id: 4, path: File.join(
        workdir, SessionLocator::SESSIONS_DIR, "run1", "acp.json"))
  end

  it "finds nothing for an id no run mapped" do
    store.remember("s1", 4)

    expect(store.find("gone")).to be_nil
    expect(store.find("")).to be_nil
    expect(store.find(nil)).to be_nil
  end

  it "prefers the newest run when several mapped the same id" do
    old = SessionLocator.new(workdir, session_id: "aaaa01")
    described_class.new(locator: old, logger:).remember("s1", 3)
    sleep 0.01
    store.remember("s1", 7)

    expect(store.find("s1")[:session_id]).to eq("run1")
    expect(store.find("s1")[:job_id]).to eq(7)
  end

  it "reads a saved run's job record with its chain" do
    save_run("aaaa01", 3, [{ role: "user", content: "hi" }])

    expect(store.resume_data_for("aaaa01", 3)).to eq(
      kind: "main", messages: [{ role: "user", content: "hi" }])
  end

  it "reads nothing when the saved run holds no job record" do
    expect(store.resume_data_for("aaaa01", 3)).to be_nil
  end

  it "falls back to a flat session's own file" do
    dir = File.join(workdir, SessionLocator::SESSIONS_DIR, "cccc03")
    FileUtils.mkdir_p(dir)
    File.write(
      File.join(dir, SessionLocator::SESSION_FILE),
      JSON.generate(messages: [{ role: "user", content: "hi" }]))

    expect(store.resume_data_for("cccc03", 0)).to eq(
      messages: [{ role: "user", content: "hi" }])
  end

  it "survives a map file it cannot parse" do
    path = File.join(
      workdir, SessionLocator::SESSIONS_DIR, "run1", "acp.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "not json")

    expect(store.find("s1")).to be_nil
    expect(store.remember("s1", 4)).to eq(4)
    expect(map("run1")).to eq({ "s1" => { "job_id" => 4 } })
  end
end