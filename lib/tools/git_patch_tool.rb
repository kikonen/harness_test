# frozen_string_literal: true

require "tempfile"

require_relative "../git_runner"

# Applies a git-PRODUCED diff to the working tree (`git apply`): a patch that came from
# `git.diff` / `git.show` / a bundle, where the context lines are exact. For editing a file,
# `file.patch` is the tool - it locates hunks by context search and so tolerates an
# imprecise model-authored diff, which this one hard-rejects (issue #547).
#
# Options: dry_run (validate with `git apply --check`), three_way (retry a failed apply as a
# 3-way merge against the repo's blob objects; can leave conflict markers in the files).
#
# The diff is normalized before git sees it (CRLF -> LF, trailing whitespace stripped) and
# structurally broken diffs fail up front with an actionable message (#171, #22). The trailing
# `file_cache` argument gives the same external-change detection and digest refresh as
# file.write / file.patch (#170).
module Tools
  class GitPatchTool < GitRunner
    def initialize(file_list, file_cache = nil, logger)
      @file_list = file_list
      @file_cache = file_cache
      super(
        name: "git.patch",
        description:
          "Applies a diff that came FROM GIT (git.diff, git.show, a bundle) to the " \
          "working tree, across multiple files in one call. For EDITING a file use " \
          "file.patch instead: it locates hunks by matching context, so it tolerates " \
          "an imprecise diff, while this tool requires the context to be exact " \
          "(like `git apply`). Provide the full unified diff (--- / +++ / @@ hunks). " \
          "dry_run validates without applying; three_way retries a failed apply as a " \
          "3-way merge (may leave conflict markers in the files).",
        parameters: {
          type: "object",
          properties: {
            diff: {
              type: "string",
              description: "Unified diff to apply (--- / +++ / @@ hunks)"
            },
            dry_run: {
              type: "boolean",
              description: "Validate with `git apply --check`, applying nothing"
            },
            three_way: {
              type: "boolean",
              description: "Retry a failed apply as a 3-way merge " \
                "(default false; may leave conflict markers)"
            }
          },
          required: ["diff"]
        },
        logger:)
    end

    def execute(args)
      diff = args["diff"].to_s
      return "error: 'diff' is required" if diff.strip.empty?

      # issue #22: catch structurally broken diffs before git sees them.
      bad = structural_error(diff)
      return bad if bad

      dry_run   = args["dry_run"] == true
      three_way = args["three_way"] == true

      files = touched_files(diff)

      # Applying a patch modifies files: every file the diff touches must be
      # writable. Missing grants are requested one by one (the user can grant
      # a parent directory recursively, which may cover several targets at once).
      targets = files.map { |rel| resolve_path(rel) }
      targets.each do |target|
        next if @file_list.writable?(target)

        result = @file_list.grant_access(target, :w)
        next if Tool.granted?(result)

        denied = @file_list.display_path(target)
        return Tool.denial_error("error: write access denied for '#{denied}'", result)
      end

      if files.any?
        status(:info, "#{dry_run ? 'would patch' : 'patching'}: #{files.join(', ')}")
      end

      # issue #170: external-change detection (see file.write /
      # file.patch) - the on-disk digest of every known file must still
      # match what we cached, otherwise a re-read is needed first.
      guard = external_change_guard(files)
      return guard if guard

      Tempfile.create(["harness_git_patch", ".diff"]) do |tmp|
        # issue #171: normalize before git sees the diff - consistent LF
        # line endings and no trailing whitespace on any line (a common
        # model output quirk that would otherwise hard-fail context lines).
        tmp.write(normalize_diff(diff))
        tmp.flush

        result = run_git("git", "apply", *apply_flags(dry_run), tmp.path)

        # `git apply` is atomic (nothing is changed when a hunk fails), so
        # a 3-way retry after a failure is always safe.
        if result[:status] != 0 && three_way && !dry_run
          result = run_git("git", "apply", *apply_flags(false, true), tmp.path)
        end

        if result[:status] != 0
          detail = result[:stderr].strip.empty? ? result[:stdout] : result[:stderr]
          detail = detail.strip.lines.first&.strip || "no error message"
          msg = "error: git apply failed (exit #{result[:status]}): #{detail}"
          # git apply needs EXACT context; a model-authored diff usually does not have it, and
          # file.patch is the tool built for that case.
          msg += ". The context lines do not match the working tree exactly - for an " \
            "edit use file.patch (it locates hunks by context search); this tool is " \
            "for a diff that came from git."
          status(:fail, msg)
          return "#{msg}\nfiles: #{files.join(', ')}" if files.any?

          msg
        end

        # issue #170: our own patch refreshes the cache.
        record_cache(files) unless dry_run

        applied = result[:stdout].strip
        label   = dry_run ? "validated (dry run)" : "applied"
        message = files.any? ? "#{label} (#{files.join(', ')})" : label
        status(:ok, message)
        note = applied.empty? ? "" : "\n#{applied}"
        files_note = files.any? ? " [#{files.join(', ')}]" : ""
        dry_run ? "ok: patch is valid (dry run, nothing changed)#{files_note}#{note}" \
                : "ok: patch applied to the working tree#{files_note}#{note}"
      end
    end

    private

    def apply_flags(check, three_way = false)
      flags = []
      flags << "--check" if check
      flags << "--3way"  if three_way
      # Be lenient about whitespace (a common model output quirk).
      flags << "--whitespace=nowarn"
      flags
    end

    # issue #22: pre-validate the diff's structure so the model gets an
    # actionable message for inputs git would reject outright. Returns an
    # error string, or nil when the structure looks plausible and git can
    # be trusted to judge content:
    #   - no '@@' line at all -> "No valid patches in input"
    #   - hunks but no file headers (--- / +++ / diff --git) ->
    #     "patch fragment without header at line N"
    def structural_error(diff)
      text = diff.gsub("\r\n", "\n")
      if text.scan(/^@@ /).empty?
        'error: the diff contains no hunks (no "@@ -x,y +a,b @@" lines). ' \
          "Provide the full unified diff, or use file.patch for a single file."
      elsif touched_files(text).any?
        nil
      else
        "error: the diff has hunks but no file headers. Each hunk must be " \
          'preceded by a "--- a/<file>" and "+++ b/<file>" line (a full ' \
          '"diff --git" header is also fine). For single-file edits, ' \
          "file.patch is more forgiving."
      end
    end

    # issue #171: normalize a model-produced diff before handing it to
    # git: CRLF -> LF (git apply expects consistent line endings) and
    # trailing whitespace stripped from every line, so stray spaces in
    # context lines do not hard-fail the match (a common model quirk).
    def normalize_diff(diff)
      diff.gsub("\r\n", "\n")
        # Strip trailing whitespace before each newline; a blank context
        # line ("" or " ") is left empty either way, and the file's own
        # final newline is preserved.
        .gsub(/[ \t]+\n/, "\n")
    end

    # issue #170: external-change detection (same rule as file.write and
    # file.patch) - every touched file that has a cached digest must still
    # match the on-disk bytes, otherwise someone changed it outside us.
    # Returns an error string for the first offending file, else nil.
    def external_change_guard(files)
      return nil unless @file_cache && files.any?

      files.each do |rel|
        path = resolve_path(rel)
        next unless File.file?(path)

        current = FileList.sha256(path)
        cached  = @file_cache.digest(path, workdir:)
        next unless cached && current != cached

        shown = @file_list.display_path(path)
        status(:fail, "#{shown} (externally changed since last read)")
        return "error: '#{shown}' has changed externally since you last read it. " \
          "Re-read the file with file.read, or report the external change " \
          "with file.touch if you know what happened."
      end
      nil
    end

    # issue #170: our own patch refreshes the cache for every touched
    # file (new files get an entry; missing ones are left alone).
    def record_cache(files)
      return unless @file_cache

      files.each do |rel|
        path = resolve_path(rel)
        next unless File.file?(path)

        sha = FileList.sha256(path)
        @file_cache.record(path, sha, workdir:) if sha
      end
    end

    # Extracts the list of files a unified diff touches, from its
    # "diff --git a/x b/y" / "--- a/x" / "+++ b/y" header lines.
    # Returns workdir-relative paths (deduplicated). "/dev/null"
    # entries (new/deleted files) are skipped - the other side of the
    # pair still names the real file.
    def touched_files(diff)
      diff.gsub("\r\n", "\n").lines.map do |line|
        m = line.match(/\A(?:diff --git a\/\S+ b\/|\+\+\+ b\/)(\S+)/)
        m && m[1] != "/dev/null" ? m[1] : nil
      end.compact.uniq
    end
  end
end
