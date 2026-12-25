# frozen_string_literal: true

require "spec_helper"
require "acp/elicitations"
require "ui/dialog"

RSpec.describe Acp::Elicitations do
  def option(title, value)
    UI::Dialog::Option.new(title:, value:)
  end

  def dialog(options:, **kwargs)
    UI::Dialog.new(
      title: kwargs.delete(:title) || "Which approach?",
      options:,
      logger: nil,
      **kwargs)
  end

  let(:choice) { dialog(options: [option("Conservative", :conservative),
                                  option("Aggressive", :aggressive)]) }

  describe ".representable?" do
    it "takes a single-choice dialog" do
      expect(described_class.representable?(choice)).to be(true)
    end

    it "takes a single-choice dialog that lets the user type" do
      typed = dialog(options: [option("Yes", :yes)], free_text: true)
      expect(described_class.representable?(typed)).to be(true)
    end

    it "refuses a dialog that takes several picks" do
      multi = dialog(options: [option("a", :a)], multi_select: true)
      expect(described_class.representable?(multi)).to be(false)
    end

    it "refuses anything that is not a dialog" do
      expect(described_class.representable?(nil)).to be(false)
    end
  end

  describe ".params_for" do
    it "asks for one answer as a form enum of the option titles" do
      params = described_class.params_for("s1", choice)

      expect(params[:sessionId]).to eq("s1")
      expect(params[:mode]).to eq("form")
      expect(params[:requestedSchema]).to eq(
        type: "object",
        properties: { "answer" => { type: "string",
                                    enum: ["Conservative", "Aggressive", "Cancel"] } },
        required: ["answer"])
    end

    it "leaves the typed-answer option out of the enum" do
      typed = dialog(options: [option("Yes", :yes)], free_text: true)
      enum = described_class.params_for("s1", typed)
                             .dig(:requestedSchema, :properties, "answer", :enum)

      expect(enum).to eq(["Yes", "Cancel"])
    end

    it "carries the in-progress tool call when there is one" do
      params = described_class.params_for("s1", choice, tool_call_id: "call-9")

      expect(params[:toolCallId]).to eq("call-9")
    end

    it "puts the title and the notes in the message" do
      noted = dialog(options: [option("Yes", :yes)],
                     note: UI::Dialog::Note.new("Why we ask"))
      message = described_class.params_for("s1", noted)[:message]

      expect(message).to include("Which approach?")
      expect(message).to include("Why we ask")
    end
  end

  describe ".value_for" do
    it "maps the accepted title back to that option's own value" do
      result = { "action" => "accept", "content" => { "answer" => "Aggressive" } }

      expect(described_class.value_for(choice, result)).to eq(:aggressive)
    end

    it "maps an accepted Cancel to CANCEL_VALUE" do
      result = { "action" => "accept", "content" => { "answer" => "Cancel" } }

      expect(described_class.value_for(choice, result)).to eq(UI::Dialog::CANCEL_VALUE)
    end

    it "reads a decline and a cancel as a user decline" do
      [
        { "action" => "decline" },
        { "action" => "cancel" }
      ].each do |result|
        expect(described_class.value_for(choice, result))
          .to eq(UI::Dialog::CANCEL_VALUE)
      end
    end

    # A client that cannot answer - a transport failure, a missing field, a title
    # we never offered, an unknown action - is a CLIENT failure, distinct from a
    # user decline: the user may never have seen the dialog.
    it "reads a missing field, an unknown title or a bad result as a client failure" do
      [
        { "action" => "accept" },
        { "action" => "accept", "content" => {} },
        { "action" => "accept", "content" => { "answer" => "nope" } },
        { "action" => "nonsense" },
        nil
      ].each do |result|
        expect(described_class.value_for(choice, result))
          .to eq(UI::Dialog::CLIENT_FAILURE)
      end
    end
  end
end