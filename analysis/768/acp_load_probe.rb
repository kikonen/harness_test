#!/usr/bin/env ruby
# frozen_string_literal: true

# Evidence for issue #768: `session/load` restores a session a PREVIOUS harness
# run served, in the process that run left behind.
#
# It writes the two things an ACP run leaves on disk (a job's record and chain,
# and the run's acp.json mapping), then drives `bin/harness --acp` over stdio
# the way a client that restarted its agent does: initialize, session/load, and
# a load for an id nobody mapped. No model is contacted - the load path builds a
# job and replays the saved chain, which is all the restart loop needs.
#
#   ruby analysis/768/acp_load_probe.rb <checkout> <scratch-workdir>
#
# Prints what came back, then the run's own acp.json: the mapping the NEXT
# restart reads, which is the half of the loop this probe cannot finish on its
# own (it would need a model to serve a real turn).

require "json"
require "open3"
require "fileutils"
require "securerandom"

checkout, workdir = ARGV
abort "usage: #{__FILE__} <checkout> <scratch-workdir>" if checkout.nil? || workdir.nil?

OLD_RUN = "aaaa01#{SecureRandom.hex(2)}"
ACP_ID  = SecureRandom.uuid
JOB_ID  = 3
CHAIN   = [
  { role: "system", content: "rules" },
  { role: "user", content: "what is the capital of France?" },
  {
    role: "assistant",
    reasoning: "think",
    content: "Paris.",
    tool_calls: [{ id: "c1", function: { name: "file.read", arguments: "{}" } }]
  },
  { role: "tool", tool_call_id: "c1", content: "the file" }
].freeze

def seed_saved_run(workdir)
  sessions = File.join(workdir, ".harness", "sessions")
  dir = File.join(sessions, OLD_RUN, "jobs", JOB_ID.to_s)
  FileUtils.mkdir_p(dir)
  File.write(File.join(dir, "session.json"), JSON.generate({ "kind" => "main" }))
  File.write(File.join(dir, "messages.json"), JSON.generate(CHAIN))
  File.write(
    File.join(sessions, OLD_RUN, "acp.json"),
    JSON.generate({ ACP_ID => { "job_id" => JOB_ID } }))
  ACP_ID
end

def call(stdin, stdout, id, method, params)
  stdin.puts(JSON.generate({ jsonrpc: "2.0", id:, method:, params: }))
  stdin.flush
  updates = []
  loop do
    line = stdout.gets
    raise "harness closed stdout before answering #{id}" if line.nil?

    message = JSON.parse(line)
    return [updates, message] if message["id"] == id

    updates << message
  end
end

acp_id = seed_saved_run(workdir)
stdin, stdout, stderr, _ = Open3.popen3(
  File.join(checkout, "bin", "harness"), "--acp", "-d", workdir, chdir: checkout)

_updates, init = call(stdin, stdout, 1, "initialize", { "protocolVersion" => 1 })
puts "loadSession: #{init.dig("result", "agentCapabilities", "loadSession").inspect}"

updates, load = call(
  stdin,
  stdout,
  2,
  "session/load",
  { "sessionId" => acp_id, "cwd" => workdir, "mcpServers" => [] })
puts "session/load: #{load["error"] || load["result"]&.keys.inspect}"
updates.each do |note|
  update = note.dig("params", "update")
  text = update.dig("content", "text")
  puts "  #{update["sessionUpdate"]} #{(text || update["name"]).inspect[0, 60]}"
end

_updates, unknown = call(
  stdin,
  stdout,
  3,
  "session/load",
  { "sessionId" => SecureRandom.uuid, "cwd" => workdir })
puts "unknown id: #{unknown.dig("error", "code").inspect}"

stdin.close
Process.waitall
Dir.glob(File.join(workdir, ".harness", "sessions", "*", "acp.json")).each do |path|
  puts "#{File.basename(File.dirname(path))}: #{File.read(path)}"
end
warn stderr.read unless stderr.eof?
