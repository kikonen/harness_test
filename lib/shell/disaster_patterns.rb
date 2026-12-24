# frozen_string_literal: true

require_relative "../shell_tokenizer"
require_relative "../text_normalizer"

# The disaster denylist: the floor under every shell-consent posture. A
# well-known disaster keeps the consent dialog in EVERY posture - a stored
# grant, an AUTO-APPROVE verdict, YOLO alike - and never offers "Always
# allow". Detection inspects the RAW command, including the unsafe constructs
# YOLO would otherwise auto-approve. Behaviour:
# doc/command_allowlist_design.md; the one config-gated exception:
# doc/denylist_safe_approve_design.md.
module Shell
  # Stateless detection: the pattern constants and the query methods - no
  # state, no persistence. Production caller: CommandRunner#run (the floor
  # check and its DENYLISTED note).
  module DisasterPatterns
    # Separator token kinds (ShellTokenizer) used to split a command for the disaster scan.
    SEPARATORS = %i[pipe and or semi pipe_and].freeze

    # Well-known disaster commands - POSIX side. Matched against every raw segment
    # AND the whole command. Deliberately broad: a false positive only costs one dialog.
    DISASTER_PATTERNS = [
      /\bmkfs(\.|\s|$)/,                            # make filesystem
      /\bfsck\b.*(?<!\w)-f(\s|$)/,                  # force filesystem check
      /\bdd\b.*\bof=\/dev\//,                       # raw write to a device
      /\b(shutdown|reboot|halt|poweroff)\b/,        # power off the machine
      /\bsudo\b/,                                   # privilege escalation
      # --force-with-lease is deliberately NOT matched: it is the safe variant.
      /\bgit\s+push\b(?=.*(--force(?![\w-])|(?<!\w)-f(\s|$)))/,
      /\bkill\b.*\s-\d+\s+-1\b/,                    # kill every process
      /\bchmod\b.*-[A-Za-z]*R[A-Za-z]*\b.*\b777\b/, # world-writable everything
      /\bchown\b.*\s-R\b.*\s\/(\s|$)/,              # chown the whole tree
      /\bDROP\s+DATABASE\b/i,                       # sql
    ].freeze

    # Patterns whose construct spans a separator (pipe, subshell), so they match the
    # whole command string - the tokenizer drops the separator when segmenting.
    WHOLE_COMMAND_PATTERNS = [
      /\bcurl\b[^|]*\|\s*(sh|bash|zsh|perl|python)\b/,        # download -> shell
      /\bwget\b[^|]*\|\s*(sh|bash|zsh|perl|python)\b/,        # download -> shell
      /:\s*\(\s*\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;?/           # fork bomb
    ].freeze

    # cmd.exe recursive-force delete (del /s /q, rd /q /s): the Windows twin of
    # rm -rf. Lookaheads over the whole segment text so the construct is also
    # caught inside a quoted payload (where the verb is not its own word).
    WIN_CMD_RECURSIVE_DELETE = /
      (?=.*\b(?:del|erase|rd|rmdir)(\.exe)?\b)
      (?=.*\/s(\s|$))
      (?=.*\/[qfp](\s|$))
    /ix
    # PowerShell recursive-force delete (Remove-Item -Recurse -Force, and the
    # short -r / -f forms, including inside a quoted powershell -Command payload).
    WIN_PS_RECURSIVE_DELETE = /
      (?=.*\bRemove-Item\b)
      (?=.*(?:-(?:Rec|Recursive)|(?<!\w)-r(\s|$)))
      (?=.*-F)
    /ix

    # Well-known disaster commands - Windows / PowerShell side. Commands reach us
    # through `sh -c` but invoke cmd.exe and PowerShell just as easily, so the
    # Windows spellings are recognized too. Case-insensitive: Windows tools are.
    # Quoted payloads are visible here, which catches `powershell -Command
    # "Remove-Item -Recurse -Force ..."`; the price is a commit message containing
    # such a phrase also trips the gate - accepted, it costs a confirmation not a run.
    WINDOWS_DISASTER_PATTERNS = [
      /\bformat\b\s+[a-z]:/i,                       # format C:
      /\b(diskpart|sdelete|cleanmgr)\b/i,           # partition / wipe tools
      /\bdiskpart\b.*\bclean\b/i,                   # wipe a disk's partition table
      /\bvssadmin\b.*\bdelete\b/i,                  # delete shadow copies
      /\breg(\.exe)?\s+delete\b/i,                  # delete registry keys
      /\bbcdedit\b.*\s\/(set|create|delete)/i,      # boot configuration store edits
      /\bmountvol\b.*\/[dD]\b/i,                    # remove volume mount points
      # takeown is typed without .exe in practice, so the suffix must be optional.
      /\btakeown(\.exe)?\b/i, # seize ownership of a tree
      # blanket ACL grant ("give everyone full control"); icacls, not *ir*cacls.
      /\bicacls?\b.*\/(grant|reset)\b.*\beveryone\b/i,
      /\bClear-Disk\b/i,                            # PowerShell: wipe a disk
      /\bInitialize[-.]?Disk\b.*(-Force|(?<!\w)-Confirm:)/i,
      WIN_CMD_RECURSIVE_DELETE,
      WIN_PS_RECURSIVE_DELETE,
      /\bSet-Content\b.*\bNUL\b/i,                  # overwrite a device name
    ].freeze

    # cmd.exe delete verbs whose recursive + quiet/force combination is the
    # Windows equivalent of rm -rf (see win_recursive_force_delete?).
    WIN_DELETE_COMMANDS = %w[del erase rd rmdir].freeze

    # The POSIX twin of WIN_DELETE_COMMANDS. Path verbs matter because a directory
    # grant ('bin/*') would otherwise stand for 'bin/rm -rf /'.
    RM_COMMANDS = %w[rm].freeze

    # What a path token carries as its separator; the verb match below names a
    # program by its BASENAME, the same rule a directory grant follows.
    SEPARATOR_CHARS = %r{[/\\]}

    # Split a command into RAW segments at the separator tokens. Unlike split_segments
    # (which returns [] for unsafe constructs) this keeps every segment even when the
    # command has redirects/substitutions/subshells - the disaster scan must see the
    # whole command, including the shapes YOLO auto-approves.
    def self.raw_segments(command)
      tokens = ShellTokenizer.tokenize(TextNormalizer.normalize(command.to_s))
      segments = []
      current  = []
      tokens.each do |kind, text|
        if SEPARATORS.include?(kind)
          segments << current.join(" ") unless current.empty?
          current = []
        else
          current << text.to_s
        end
      end
      segments << current.join(" ") unless current.empty?
      segments.reject { |s| s.strip.empty? }
    end

    # True when the command is a well-known disaster: either a separator-spanning
    # construct in the whole string, or any single segment matching the per-segment patterns.
    def self.disaster?(command)
      text = TextNormalizer.normalize(command.to_s)
      return true if WHOLE_COMMAND_PATTERNS.any? { |re| re.match?(text) }

      raw_segments(text).any? { |seg| disaster_segment?(seg) }
    end

    # Short label for the denylist dialog note: names the matched construct so the
    # user sees WHY the command is refused rather than a bare "denylisted".
    def self.disaster_label(command)
      text = TextNormalizer.normalize(command.to_s)
      (WHOLE_COMMAND_PATTERNS + DISASTER_PATTERNS +
       WINDOWS_DISASTER_PATTERNS).each do |re|
        m = re.match(text)
        # Skip a ZERO-length match: the recursive-delete twins are pure lookaheads,
        # so their m[0] is empty and would render as "DENYLISTED:  - ...". Falling
        # through lands on the fallback label below, which is what they mean.
        next if m.nil? || m[0].to_s.strip.empty?

        return m[0].strip
      end
      "recursive-force delete"
    end

    def self.disaster_segment?(segment)
      return true if DISASTER_PATTERNS.any? { |re| re.match?(segment) }
      return true if WINDOWS_DISASTER_PATTERNS.any? { |re| re.match?(segment) }
      return true if win_recursive_force_delete?(segment)

      recursive_force_rm?(segment)
    end

    # True when a token IS one of `verbs`: the bare word, or a PATH naming that
    # program. A path counts by its BASENAME (after the last separator, .exe
    # dropped, case-insensitive) because a directory grant stands for every program
    # in that directory - the mitigation the gate needs before such a grant is offered.
    def self.verb_token?(token, verbs)
      text = verb_text(token)
      return false if text.nil?
      return verbs.include?(bare_word(text)) unless SEPARATOR_CHARS.match?(text)

      verbs.include?(bare_word(text.split(SEPARATOR_CHARS).last.to_s))
    end

    # The text a token spells as a WORD: its own text, or the inside of quotes when
    # the whole token is ONE quoted word ('"rm"' - quoting a verb does not change
    # what runs). A quoted PHRASE yields nil: it names no program, which keeps the
    # quoted-message rule.
    def self.verb_text(token)
      text  = token.to_s
      quote = text[0]
      return text unless quote == '"' || quote == "'"
      return nil unless text.end_with?(quote)

      inner = text[1..-2].to_s
      return nil if inner.empty? || /\s/.match?(inner)

      inner
    end

    # A verb as the command names it: lower-case, without an '.exe' suffix.
    def self.bare_word(text)
      text.to_s.downcase.sub(/\.exe\z/, "")
    end

    # cmd.exe recursive-force delete: matched on the command word plus its flags so
    # `git commit -m "del /s /q"` inside quotes does not trip it (quoted words are
    # not :word-kind flags here). PowerShell cousins are handled by Remove-Item above.
    def self.win_recursive_force_delete?(segment)
      words = ShellTokenizer.tokenize(segment)
        .select { |kind, _t| kind == :word }
        .map { |_k, t| t.to_s }
      idx   = words.index { |w| verb_token?(w, WIN_DELETE_COMMANDS) }
      return false unless idx

      recursive = false
      force     = false
      words[(idx + 1)..].each do |w|
        next unless w.start_with?("/") || w.start_with?("-")

        flag = w[1..].to_s.downcase.delete(":")
        recursive ||= %w[s recursive].include?(flag)
        force     ||= %w[q quiet f force p prompt-].include?(flag)
      end
      recursive && force
    end

    # `rm` with BOTH a recursive and a force flag, any spelling/order, bare or path.
    # Split from DISASTER_PATTERNS because the test is a flag combination, not a fixed
    # phrase. Quoted arguments are skipped so a message about rm is not flagged.
    def self.recursive_force_rm?(segment)
      words = ShellTokenizer.tokenize(segment)
        .select { |kind, _t| kind == :word }
        .map { |_k, t| t.to_s }
      rm_idx = words.index { |w| verb_token?(w, RM_COMMANDS) }
      return false unless rm_idx

      recursive = false
      force     = false
      words[(rm_idx + 1)..].each do |w|
        next unless w.start_with?("-")

        if w.start_with?("--")
          recursive ||= (w == "--recursive")
          force     ||= (w == "--force")
        else
          chars = w[1..].chars
          recursive ||= chars.include?("r") || chars.include?("R")
          force     ||= chars.include?("f")
        end
      end
      recursive && force
    end
  end
end
