# frozen_string_literal: true

require "spec_helper"
require "acp/thread_name"

RSpec.describe Acp::ThreadName do
  it "names a thread for the session it serves" do
    expect(described_class.build("s1")).to eq("acp-s1")
  end

  it "tags a role when the thread has one" do
    expect(described_class.build("s1", role: "drain")).to eq("acp-s1-drain")
    expect(described_class.build("s1", role: "window")).to eq("acp-s1-window")
  end

  it "leaves the bare prefix when the request names no session" do
    expect(described_class.build(nil)).to eq("acp")
    expect(described_class.build("   ")).to eq("acp")
    expect(described_class.build(42)).to eq("acp")
    expect(described_class.build(nil, role: "drain")).to eq("acp-drain")
  end

  it "keeps a name on one line whatever the wire supplied" do
    expect(described_class.build("a b\tc\nd")).to eq("acp-a_b_c_d")
  end

  it "keeps the id an agent mints whole" do
    id = "3f2b8c1e-9d4a-4f6b-8c2e-1a5b7d9e0f42"
    expect(described_class.build(id)).to eq("acp-#{id}")
  end

  it "bounds an id long enough to pad a log line" do
    expect(described_class.build("x" * 500)).to eq("acp-#{"x" * 64}")
  end

  it "gives two sessions two distinguishable names" do
    names = %w[s1 s2].map { |id| described_class.build(id, role: "drain") }
    expect(names).to eq(%w[acp-s1-drain acp-s2-drain])
  end
end
