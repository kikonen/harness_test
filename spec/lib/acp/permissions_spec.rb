# frozen_string_literal: true

require "spec_helper"
require "acp/permissions"
require "ui/dialog"

RSpec.describe Acp::Permissions do
  def option(title, value)
    UI::Dialog::Option.new(title:, value:)
  end

  def dialog(options:, **kwargs)
    UI::Dialog.new(
      title: kwargs.delete(:title) || "Access requested (delete): tmp/x",
      options:,
      logger: nil,
      **kwargs)
  end

  let(:plain) do
    dialog(options: [option("Allow", :flat), option("Allow only this file", :file)])
  end

  describe ".representable?" do
    it "takes a single-choice dialog" do
      expect(described_class.representable?(plain)).to be(true)
    end

    it "refuses a dialog that takes a typed answer" do
      typed = dialog(options: [option("Allow", :flat)], free_text: true)

      expect(described_class.representable?(typed)).to be(false)
    end

    it "refuses a dialog that takes several picks" do
      several = dialog(options: [option("Allow", :flat)], multi_select: true)

      expect(described_class.representable?(several)).to be(false)
    end

    it "refuses anything that is not a dialog" do
      expect(described_class.representable?(nil)).to be(false)
      expect(described_class.representable?(:dialog)).to be(false)
    end
  end

  describe ".params_for" do
    it "carries the session, the waiting tool call and every option" do
      params = described_class.params_for(
        "s1", plain, open_call: { id: "tool-call-3", name: "file.delete" })

      expect(params[:sessionId]).to eq("s1")
      expect(params[:toolCall]).to eq({
        toolCallId: "tool-call-3",
        title: "Access requested (delete): tmp/x",
        name: "file.delete",
        kind: "delete",
        status: "pending"
      })
      expect(params[:options]).to eq([
        { optionId: "option-0", name: "Allow", kind: "allow_once" },
        { optionId: "option-1", name: "Allow only this file", kind: "allow_once" },
        { optionId: "option-2", name: "Cancel", kind: "reject_once" }
      ])
    end

    it "names a synthetic call when the turn has none open" do
      params = described_class.params_for("s1", plain)

      expect(params[:toolCall][:toolCallId]).to eq("permission-request")
      expect(params[:toolCall][:kind]).to eq("other")
      expect(params[:toolCall]).not_to have_key(:name)
    end

    it "puts the dialog's notes in the call's content" do
      noted = dialog(
        options: [option("Allow", :flat)],
        note: ["purpose: clean up", UI::Dialog::Note.new("OUTSIDE workdir", kind: "warn")])

      content = described_class.params_for("s1", noted)[:toolCall][:content]

      expect(content).to eq([{
        type: "content",
        content: { type: "text", text: "purpose: clean up\n\nOUTSIDE workdir" }
      }])
    end

    it "omits content when the dialog has no notes" do
      params = described_class.params_for("s1", plain)

      expect(params[:toolCall]).not_to have_key(:content)
    end
  end

  describe "option kinds" do
    it "marks a saved grant allow_always, keyed on the value not the title" do
      saved = dialog(options: [
        option("Allow", :allow),
        option("Always allow 'example.com'", { always_allow: "example.com" })
      ])

      expect(described_class.params_for("s1", saved)[:options].map { |o| o[:kind] })
        .to eq(%w[allow_once allow_always reject_once])
    end

    it "marks Cancel reject_once and everything else allow_once" do
      kinds = described_class.params_for("s1", plain)[:options].map { |o| o[:kind] }

      expect(kinds).to eq(%w[allow_once allow_once reject_once])
    end
  end

  describe ".value_for" do
    def result(outcome)
      { "outcome" => outcome }
    end

    it "returns the picked option's own value" do
      picked = result("outcome" => "selected", "optionId" => "option-1")

      expect(described_class.value_for(plain, picked)).to eq(:file)
    end

    it "round-trips every option it offered" do
      params = described_class.params_for("s1", plain)

      plain.options.each_with_index do |opt, index|
        picked = result("outcome" => "selected",
                        "optionId" => params[:options][index][:optionId])

        expect(described_class.value_for(plain, picked)).to eq(opt.value)
      end
    end

    it "reads a cancelled turn as a cancel, never as an approval" do
      expect(described_class.value_for(plain, result("outcome" => "cancelled")))
        .to eq(UI::Dialog::CANCEL_VALUE)
    end

    # A client that cannot answer - a transport failure, an outcome we cannot map
    # - is a CLIENT failure, distinct from a user cancel: the user may never have
    # seen the dialog. Neither is an approval.
    it "reads an option we never offered as a client failure, not a user cancel" do
      picked = result("outcome" => "selected", "optionId" => "option-9")

      expect(described_class.value_for(plain, picked)).to eq(UI::Dialog::CLIENT_FAILURE)
    end

    it "reads a malformed or missing outcome as a client failure, not a user cancel" do
      expect(described_class.value_for(plain, nil)).to eq(UI::Dialog::CLIENT_FAILURE)
      expect(described_class.value_for(plain, "selected")).to eq(UI::Dialog::CLIENT_FAILURE)
      expect(described_class.value_for(plain, result("outcome" => "selected")))
        .to eq(UI::Dialog::CLIENT_FAILURE)
      expect(described_class.value_for(
        plain, result("outcome" => "selected", "optionId" => "option-0x")))
        .to eq(UI::Dialog::CLIENT_FAILURE)
    end

    it "keeps a client failure distinct from a cancel and from an approval" do
      failure = described_class.value_for(plain, nil)

      expect(failure).not_to eq(UI::Dialog::CANCEL_VALUE)
      expect(failure).not_to eq(:allow)
      expect(failure).not_to be_a(Hash)
    end
  end
end
