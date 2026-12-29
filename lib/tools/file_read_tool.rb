# frozen_string_literal: true

require_relative "../tool"
require_relative "../file_list"
require_relative "../text_normalizer"
require_relative "../output_budget"
require_relative "../result_spill"

module Tools

  class FileReadTool < Tool
    # spill_reader: an object with read_spilled_result(path) (the run's TurnEngine),
    # or nil. A tool result too large for the conversation is spilled into the
    # session dir, which FileList blocks as harness state, so the owner answers
    # a spill read (issue #551).
    # byte_budget: the largest file returned whole; a bigger one comes back as a
    # head+tail byte slice, and it also bounds an offset/limit line slice.
    # nil = OutputBudget::DEFAULT_RESULT_BYTES.
    def initialize(file_list, file_cache, spill_reader: nil, byte_budget: nil, logger:)
      @file_list = file_list
      # issue #170: the digest cache - files read by the model are recorded in
      # it (external-change detection for later write/patch).
      @file_cache   = file_cache
      @spill_reader = spill_reader
      @byte_budget  = byte_budget || OutputBudget::DEFAULT_RESULT_BYTES
      super(
        name: "file.read",
        description: "Reads the contents of a file. " \
                     "Paths are relative to the turn_engine working directory. " \
                     "Returns the full file content. A file larger than the " \
                     "byte budget returns its first and last bytes with the " \
                     "middle named - search it, or read a narrower file, for " \
                     "the rest. To read one part of a large file, pass " \
                     "offset (line number) and limit (line count) for it.",
        parameters: {
          type: "object",
          properties: {
            path: { type: "string", description: "Path to the file to read (relative to the working directory)" },
            offset: {
              type: "integer",
              description: "Optional 1-based line number to start reading at; " \
                           "with limit, that line range is returned."
            },
            limit: {
              type: "integer",
              description: "Optional maximum number of lines to return from " \
                           "the offset (the byte budget still bounds it)."
            }
          },
          required: ["path"]
        },
        logger:)
    end

    def execute(args)
      path = @file_list.resolve(args["path"])
      shown = @file_list.display_path(path)

      # A spilled tool result lives in the session dir, which FileList blocks as
      # harness state - no grant can make it readable through the normal route,
      # so the owner is asked BEFORE the grant dialog (issue #551).
      spilled = @spill_reader&.read_spilled_result(path) if File.file?(path)
      if spilled&.start_with?(ResultSpill::ALREADY_CAPPED_MARK)
        status(:ok, "#{shown} (spilled tool output)")
        return clean_text(spilled)
      end

      unless @file_list.readable?(path)
        result = @file_list.grant_access(path, :r)
        return Tool.denial_error("error: access denied for '#{shown}'", result) unless Tool.granted?(result)
      end

      unless File.file?(path)
        status(:fail, "#{shown} (not found)")
        return "error: file not found: #{shown}"
      end

      # offset given: the model named a line range - return just that slice.
      return read_slice(path, shown, args["offset"], args["limit"]) if args["offset"]

      # The pre-read size gate (issue #551): an oversized file is never loaded
      # whole, so one read cannot blow up this tool's string, context.log, or
      # the chain. Same head+tail rule the byte budget uses, applied to BYTES.
      if File.size(path) > @byte_budget
        content, total = OutputBudget.read_capped(path, limit: @byte_budget)
        record_digest(path)
        status(:warn, "#{shown} (#{total} bytes - capped to #{@byte_budget})")
        return clean_text(content)
      end

      # issue #257: a file on disk can hold bytes that are not valid UTF-8
      # (or a code page tagged by Encoding.default_external). Reading it raw
      # leaves the string byte-invalid, so the gsub below - and everything
      # downstream (JSON session save, the console) - raises. Normalize at
      # this read boundary so every consumer sees valid UTF-8.
      content = clean_text(File.read(path))

      # issue #170: remember what the model just read so a later write/patch
      # can detect EXTERNAL changes (the cache is part of the session's
      # persistence).
      record_digest(path)

      status(:ok, shown)

      content
    end

    private

    # Slice mode: never loading the file whole. The model names a LINE range:
    # offset is the 1-based first line, limit the line count. Lines, not bytes
    # - the model knows line numbers (search and grep report them) but no byte
    # offset into a UTF-8 file it could name. The byte budget still bounds the
    # slice; the digest stays the WHOLE file, so a later write/patch still
    # detects external changes.
    def read_slice(path, shown, offset, limit)
      text, first, last, total, stopped =
        OutputBudget.read_slice(path, offset:, limit:, byte_limit: @byte_budget)
      record_digest(path)
      if first.nil?
        past = "line #{offset.to_i} is past the end"
        status(:warn, "#{shown} (#{past} - file is #{total} bytes)")
        # status is owner-only; the model sees just this string, so it carries
        # the explanation too rather than an opaque empty result.
        return "error: #{past} - the file is #{total} bytes"
      end

      verdict = stopped ? :warn : :ok
      msg = "#{shown} (lines #{first}-#{last} of #{total} bytes)"
      msg += " - stopped at the byte budget" if stopped
      status(verdict, msg)
      if stopped
        text += "\n... (byte budget: stopped at line #{last} - request fewer " \
                "lines for the rest) ..."
      end
      clean_text(text)
    end

    # Normalization at the read boundary plus LF line endings (issue #257).
    def clean_text(text)
      TextNormalizer.normalize(text).gsub("\r\n", "\n")
    end

    def record_digest(path)
      sha = FileList.sha256(path)
      @file_cache.record(path, sha, workdir: @file_list.workdir) if sha
    end
  end
end
