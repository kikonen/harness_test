# frozen_string_literal: true

# Synthetic saved run for measuring resume cost (issue #652).
#
# It writes the layered layout a real save writes (doc/session_layers_design.md)
# into a scratch project dir, so the measurement runs from a fresh clone and no
# real session is read or copied. Usage (from the repo root):
#
#   ruby analysis/652/make_fixture.rb DIR [--jobs N] [--messages M] [--bytes B] [--mcp K]
#
# stdout is the session uuid (what `bin/harness --resume` takes); the description
# of what was written goes to stderr.
require "json"
require "fileutils"
require "securerandom"
require "time"

ROOT = File.expand_path(File.join(__dir__, "..", ".."))

dir = File.expand_path(ARGV.shift || File.join(ROOT, "tmp/scratch/652/proj"))
opt = { jobs: 4, messages: 400, bytes: 400_000, mcp: 0 }
ARGV.each_slice(2) { |flag, value| opt[flag.sub("--", "").to_sym] = value.to_i }
jobs, messages, bytes, mcp_count, clutter =
  opt.values_at(:jobs, :messages, :bytes, :mcp, :sessions)

FileUtils.rm_rf(dir)
session_dir = File.join(dir, ".harness", "sessions")
uuid        = SecureRandom.uuid
clutter     = (clutter || 1) - 1
run_dir     = File.join(session_dir, uuid)
FileUtils.mkdir_p(run_dir)

# A chain that reads like a real one: alternating roles, tool-result-sized text,
# so the byte count (not the message count) is what a resume pays for.
body  = "context line " + ("x" * [(bytes / messages) - 13, 8].max)
chain = Array.new(messages) do |i|
  { role: (i.even? ? "user" : "assistant"), content: format("%05d %s", i, body) }
end

index = jobs.times.map do |job_id|
  job_path = File.join(run_dir, "jobs", job_id.to_s)
  FileUtils.mkdir_p(job_path)
  kind = job_id.zero? ? "main" : "sub_agent"
  File.write(
    File.join(job_path, "session.json"),
    JSON.generate(
      version: 1,
      created_at: Time.now.utc.iso8601,
      user_prompts: [],
      last_stats: nil,
      active_profile_id: "m",
      param_overrides: {}
    ))
  File.write(File.join(job_path, "messages.json"), JSON.generate(chain))
  File.write(
    File.join(job_path, "job.json"),
    JSON.generate(
      id: job_id, kind:, status: "finished", result: nil,
      requested_by: (job_id.zero? ? nil : 0),
      launch: (job_id.zero? ? nil : "explore"),
      dependencies: []
    ))
  File.write(File.join(job_path, "replay.json"), "[]")
  { id: job_id, kind:, status: "finished", dir: "jobs/#{job_id}", messages: }
end

File.write(
  File.join(run_dir, "system.json"),
  JSON.generate(
    version: 1, session_id: uuid, tag: nil,
    created_at: Time.now.utc.iso8601, workdir: dir,
    "file_cache" => nil, access: [],
    yolo: false, stream: false, markdown: false, output_palette: "default",
    mcp_connected: [], foreground_job: 0, next_id: jobs, jobs: index
  ))

# A profile the run never calls: the measurement never sends a prompt, it exits
# at the first prompt boundary, so the endpoint is never contacted.
config = +<<~YAML
  default_profile_id: m
  models:
    - id: m
      model: fixture-m
      url: http://127.0.0.1:9/v1
  grant_workdir: true
YAML
if mcp_count.positive?
  config << "mcp_servers:\n"
  mcp_count.times do |i|
    config << "  - name: s#{i}\n    command: ruby\n"
    config << "    args:\n      - \"#{File.join(ROOT, "examples/mcp/echo_server.rb")}\"\n"
  end
end
File.write(File.join(dir, ".harness", "config.yml"), config)

# Other saved runs sitting in the same working directory: a heavy user has them,
# and every one of them is scanned by id resolution and by /sessions.
clutter.times do |n|
  other   = File.join(session_dir, SecureRandom.uuid)
  tiny    = [{ role: "user", content: "old run" }, { role: "assistant", content: "ok" }]
  job_dir = File.join(other, "jobs", "0")
  FileUtils.mkdir_p(job_dir)
  File.write(File.join(job_dir, "session.json"),
             JSON.generate(version: 1, created_at: Time.now.utc.iso8601,
                           user_prompts: [], last_stats: nil,
                           active_profile_id: "m", param_overrides: {}))
  File.write(File.join(job_dir, "messages.json"), JSON.generate(tiny))
  File.write(File.join(job_dir, "job.json"),
             JSON.generate(id: 0, kind: "main", status: "finished", result: nil,
                           requested_by: nil, launch: nil, dependencies: []))
  File.write(File.join(job_dir, "replay.json"), "[]")
  File.write(File.join(other, "system.json"),
             JSON.generate(version: 1, session_id: File.basename(other), tag: nil,
                           created_at: Time.now.utc.iso8601, workdir: dir, access: [],
                           foreground_job: 0, next_id: 1,
                           jobs: [{ id: 0, kind: "main", status: "finished",
                                    dir: "jobs/0", messages: tiny.size }]))
end

puts uuid
warn format(
  "fixture %s: %d job(s), %d message(s) x %d bytes per job, %d mcp server(s), %d other session(s)",
  dir, jobs, messages, bytes, mcp_count, clutter
)
