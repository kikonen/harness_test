# frozen_string_literal: true

require "spec_helper"
require "acp/mcp_servers"

RSpec.describe Acp::McpServers do
  describe ".normalize" do
    it "translates a stdio entry into the turn_engine's declared shape" do
      servers, skipped = described_class.normalize([
        { "name" => "fs", "command" => "/bin/mcp-fs", "args" => ["--stdio"],
          "env" => [{ "name" => "K", "value" => "v" }] }
      ])

      expect(skipped).to eq([])
      expect(servers).to eq([{ name: "fs", command: "/bin/mcp-fs",
                               args: ["--stdio"], env: { "K" => "v" } }])
    end

    it "defaults args and env when a stdio entry omits them" do
      servers, = described_class.normalize(
        [{ "name" => "fs", "command" => "/bin/mcp-fs" }])

      expect(servers).to eq([{ name: "fs", command: "/bin/mcp-fs",
                               args: [], env: {} }])
    end

    it "translates an http entry with its headers" do
      servers, skipped = described_class.normalize([
        { "type" => "http", "name" => "api", "url" => "https://example.com/mcp",
          "headers" => [{ "name" => "Authorization", "value" => "Bearer t" }] }
      ])

      expect(skipped).to eq([])
      expect(servers).to eq([{ name: "api", url: "https://example.com/mcp",
                               headers: { "Authorization" => "Bearer t" } }])
    end

    it "translates an sse entry like an http one" do
      servers, = described_class.normalize(
        [{ "type" => "sse", "name" => "old", "url" => "http://example.com/sse" }])

      expect(servers).to eq([{ name: "old", url: "http://example.com/sse",
                               headers: {} }])
    end

    it "accepts a bare hash for env and headers" do
      servers, = described_class.normalize([
        { "name" => "fs", "command" => "/bin/mcp-fs", "env" => { "K" => "v" } },
        { "type" => "http", "name" => "api", "url" => "https://e.com/mcp",
          "headers" => { "X" => "y" } }
      ])

      expect(servers.map { |s| s[:env] || s[:headers] })
        .to eq([{ "K" => "v" }, { "X" => "y" }])
    end

    it "skips malformed entries with a reason instead of failing" do
      servers, skipped = described_class.normalize([
        "not a mapping",
        { "command" => "/bin/x" },
        { "name" => "stdio-no-command" },
        { "type" => "http", "name" => "no-url" },
        { "type" => "http", "name" => "bad-url", "url" => "ftp://example.com" },
        { "type" => "grpc", "name" => "unknown" }
      ])

      expect(servers).to eq([])
      expect(skipped.map { |s| s[:reason] }).to eq([
        "not a mapping",
        "needs a name",
        "a stdio entry needs a command",
        "a http entry needs a url",
        "a http entry needs an http(s) url",
        "unknown transport type \"grpc\""
      ])
    end

    it "returns nothing for a missing or junk list" do
      expect(described_class.normalize(nil)).to eq([[], []])
      expect(described_class.normalize("fs")).to eq([[], []])
    end
  end
end