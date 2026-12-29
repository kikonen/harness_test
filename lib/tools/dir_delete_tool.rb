# frozen_string_literal: true

require_relative "../tool"
require_relative "../file_list"

# Deletes a directory WITH ITS WHOLE TREE (issue #290): the whole tree is
# validated BEFORE a single entry is removed, one DELETE grant covers it, and
# every path removed is written to context.log. Children are removed before
# their directory; a symlink INSIDE the tree is unlinked as a leaf and never
# followed, and a target path that is itself a symlink is refused outright
# (following it would delete a tree outside the granted path).
module Tools

  class DirDeleteTool < Tool
    def initialize(file_list, file_cache:, logger:)
      @file_list  = file_list
      # issue #170: the run's digest cache, always injected by the builder; each
      # deleted file loses its digest-cache entry.
      @file_cache = file_cache
      @logger     = logger
      super(
        name: "dir.delete",
        description: "Deletes a directory and, when it is not empty, its whole tree " \
                     "(every file and subdir under it). Paths outside the working " \
                     "directory require explicit user approval; the working directory " \
                     "itself can never be deleted, and a tree containing a sensitive " \
                     "subdir (.git, .turn_engine, .env*) is refused, except under " \
                     "tmp/scratch/<n>/ or tmp/keep/<n>/ (a disposable scratch clone) " \
                     "or in .harness/skills (the project's own skill files). Deleting " \
                     "requires explicit user approval. " \
                     "A path that is itself a symlink is refused - unlink it with " \
                     "file.delete. Every deleted path is recorded in context.log.",
        parameters: {
          type: "object",
          properties: {
            path: {
              type: "string",
              description: "Path of the directory to delete (relative to the working dir)"
            }
          },
          required: ["path"]
        },
        logger:)
    end

    def execute(args)
      path  = @file_list.resolve(args["path"])
      shown = @file_list.display_path(path)

      if @file_list.sensitive?(path)
        status(:fail, "#{shown} (blocked: sensitive path)")
        return "error: path '#{shown}' is blocked and can never be deleted"
      end

      # A symlink is deleted by file.delete: following it here would delete
      # the target's tree, which lives OUTSIDE what the grant and the log
      # describe. Checked before File.directory?, which follows the link.
      if File.symlink?(path)
        status(:fail, "#{shown} (a symlink)")
        return "error: '#{shown}' is a symlink - delete it with file.delete " \
               "(following it here would delete a tree outside the granted path)"
      end

      unless File.directory?(path)
        status(:fail, "#{shown} (not a directory)")
        return "error: '#{shown}' does not exist or is not a directory"
      end

      if path == @file_list.workdir
        status(:fail, "#{shown} (the working directory itself)")
        return "error: '#{shown}' is the working directory - it can never be deleted"
      end

      # Post-order (children before their directory) so Dir.rmdir never sees
      # a non-empty directory. Walked up front: the whole tree is validated
      # before a single entry is removed.
      entries = post_order(path)

      blocked = entries.find { |e| @file_list.sensitive?(e) }
      if blocked
        blocked_shown = @file_list.display_path(blocked)
        status(:fail, "#{shown} (blocked: contains #{blocked_shown})")
        return "error: directory '#{shown}' contains the sensitive path " \
               "'#{blocked_shown}' - nothing was deleted"
      end

      denial = grant_error(path, shown, entries)
      return denial if denial

      files, dirs = delete_tree(entries)
      Dir.rmdir(path)
      # issue #105: the top directory itself (delete_tree only sees its
      # descendants) keeps no grant once it is gone.
      @file_list.revoke_grants(path)
      log("deleted directory #{shown} (#{files} file(s), #{dirs} dir(s))")

      status(:ok, "#{shown} (#{files} file(s), #{dirs} dir(s) deleted)")
      "ok: directory '#{shown}' and its contents have been deleted " \
        "(#{files} file(s), #{dirs} dir(s); each path logged)"
    end

    private

    # -- Tree walk -----------------------------------------------------------

    # Children first, then each entry itself; a symlink-to-directory is a
    # leaf (unlinked, never descended into).
    def post_order(dir)
      list = []
      Dir.children(dir).sort.each do |name|
        child = File.join(dir, name)
        list.concat(post_order(child)) if real_dir?(child)
        list << child
      end
      list
    end

    def real_dir?(path)
      !File.symlink?(path) && File.directory?(path)
    end

    # -- Consent -------------------------------------------------------------

    # One grant for the whole tree. A grant that does not cover every entry
    # (a flat choice on a nested tree) is refused rather than deleting half
    # the tree, so the user can re-run and pick recursive.
    def grant_error(path, shown, entries)
      return nil if entries.all? { |e| @file_list.deletable?(e) }

      purpose = "to delete directory '#{shown}' with its contents " \
                "(#{entries.size} entries)"
      result  = @file_list.grant_access(path, :d, purpose:)
      unless Tool.granted?(result)
        return Tool.denial_error("error: delete access denied for '#{shown}'", result)
      end

      uncovered = entries.find { |e| !@file_list.deletable?(e) }
      return nil unless uncovered

      status(:fail, "#{shown} (approval does not cover the tree)")
      "error: deleting '#{shown}' needs approval for its whole tree, but the " \
        "current approval does not cover its contents " \
        "(#{uncovered_entry(uncovered)}) - retry, and the user can allow the " \
        "whole tree (recursive)"
    end

    def uncovered_entry(path)
      "#{@file_list.display_path(path)} (#{File.directory?(path) ? 'subdir' : 'file'})"
    end

    # -- Deletion ----------------------------------------------------------

    def delete_tree(entries)
      files = 0
      dirs  = 0
      entries.each do |entry|
        dir = real_dir?(entry)
        if dir
          Dir.rmdir(entry)
          dirs += 1
          # issue #105: a removed path keeps no grant - a re-created path of
          # the same name needs a fresh consent decision.
          @file_list.revoke_grants(entry)
        else
          File.unlink(entry)
          files += 1
          @file_list.revoke_grants(entry)
          @file_cache.clear(entry, workdir: @file_list.workdir)
        end
        log("deleted #{dir ? 'directory' : 'file'} #{@file_list.display_path(entry)}")
      end
      [files, dirs]
    end

    def log(line)
      @logger.info "dir.delete: #{line}"
    end
  end
end
