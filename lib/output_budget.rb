# frozen_string_literal: true

# Byte budget for text that reaches the conversation chain (issue #551).
# Design: doc/tool_output_budget_design.md.
#
# A line count is not a size limit. Output with few newlines and huge lines (a
# base64 dump, minified JSON, a one-line blob) passes any line gate whole,
# becomes one giant message in the chain, and the backend then refuses the WHOLE
# request ("requests are never truncated") - including the auto-compact request
# that would have repaired it. So size is bounded in BYTES as well as lines, and
# a single oversized line is clipped within itself: that is the shape no
# line-shaped rule can catch.
module OutputBudget
  DEFAULT_RESULT_BYTES = 100_000
  # A line is clipped only when it is grossly oversized - an ordinary diff or
  # log line must survive intact. It stays BELOW DEFAULT_RESULT_BYTES on
  # purpose: a huge SINGLE-line file (minified JSON, a one-line blob) read whole
  # is caught by this clip too, because clamp_bytes drops WHOLE lines and would
  # keep nothing at all when every line is longer than the byte budget.
  OVERSIZED_LINE_BYTES = 20_000
  # Head-biased split, the same shape the line budget uses (issue #537): the
  # header of a run is at the head, its failure block at the tail.
  HEAD_RATIO           = 0.6
  # A tool result as it goes to harness.log. The same overflow, in the log
  # instead of the chain.
  LOG_RESULT_BYTES     = 2_000
  NO_LINE_LIMIT        = Float::INFINITY

  # A capped result reaches the chain WITH one notice line after it, so the byte
  # limit bounds the text PLUS that notice. The clamp reserves this much room for
  # whatever notice the caller appends (a spill path is only known outside the
  # budget), and it is longer than any notice #notice can produce - pinned by
  # spec. Without the reservation a clamped result landed over the limit by the
  # notice length, and near the limit a "cap" made the result LONGER than the
  # output it came from (issue #606).
  NOTICE_RESERVE = 320

  # The spill path a capped result's notice names, or nil (#869). The notice
  # prose is fixed by .notice, so the reclaimer finds evictable results by
  # matching it; a stray match is harmless because ResultSpill#covers? refuses
  # any path outside this job's spill dir before the body is evicted.
  SPILL_NOTICE_RE = /read the full text saved to (\S+)\)/

  Result = Struct.new(:text, :lines_dropped, :lines_clipped, :bytes_dropped) do
    def truncated?
      lines_dropped.positive? || lines_clipped.positive? || bytes_dropped.positive?
    end
  end

  # Clips ONE line to `line_bytes`, keeping both ends of it.
  def self.clip_line(line, line_bytes = OVERSIZED_LINE_BYTES)
    return line if line.bytesize <= line_bytes

    tail_bytes = (line_bytes * (1 - HEAD_RATIO)).floor
    head_bytes = line_bytes - tail_bytes
    head, tail = split_bytes(line, head_bytes, tail_bytes)
    "#{head} ...#{line.bytesize - line_bytes} bytes of this line omitted... #{tail}"
  end

  # Bounds `text` to `limit` bytes and `limit_lines` lines, clipping any single
  # line over `line_bytes`. Returns an OutputBudget::Result.
  def self.fit(text, limit:, limit_lines: NO_LINE_LIMIT,
               line_bytes: OVERSIZED_LINE_BYTES)
    source  = text.to_s
    lines   = source.split("\n")

    # A result that already fits is returned whole: the split/join below drops a
    # trailing newline, which would make an in-budget result look truncated.
    if source.bytesize <= limit && lines.size <= limit_lines &&
        lines.none? { |l| l.bytesize > line_bytes }
      return Result.new(source, 0, 0, 0)
    end

    clipped = 0

    if lines.size > limit_lines
      tail_n  = limit_lines / 2
      head_n  = limit_lines - tail_n
      picked  = lines.first(head_n) + lines.last(tail_n)
      dropped = lines.size - picked.size
    else
      picked  = lines
      dropped = 0
    end

    kept = picked.map do |line|
      next line if line.bytesize <= line_bytes

      clipped += 1
      clip_line(line, line_bytes)
    end

    joined  = kept.join("\n")
    clamped = clamp_bytes(joined, content_limit(limit))
    # A byte clamp has to pay for the notice it brings: if the clamped text plus
    # one notice is no smaller than the result it came from, the chain receives a
    # longer message than the original. Keep the text and let it run over budget
    # instead - an over-budget result is a cost, a grown one is a trap.
    if clamped.bytesize < joined.bytesize &&
        clamped.bytesize + NOTICE_RESERVE >= source.bytesize
      clamped = joined
    end
    dropped_bytes = [source.bytesize - clamped.bytesize, 0].max
    Result.new(clamped, dropped, clipped, dropped_bytes)
  end

  # The budget a clamp works to: one notice is reserved out of it, so the capped
  # text plus that notice fits the limit. The floor keeps the reservation from
  # eating a small limit whole - half of it is the most the notice may cost.
  def self.content_limit(limit)
    [limit - NOTICE_RESERVE, limit / 2].max
  end

  # Drops WHOLE lines from the tail so `text` fits `limit` bytes. Only reached
  # when line clipping was not enough. The text comes back WITHOUT a notice: the
  # caller appends the single notice it can actually describe, and embedding one
  # here as well gave every byte-clamped result two "output too large" lines.
  def self.clamp_bytes(text, limit)
    return text if text.bytesize <= limit

    lines  = text.split("\n")
    kept   = []
    budget = limit
    lines.each do |line|
      cost = line.bytesize + 1
      break if cost > budget

      kept << line
      budget -= cost
    end
    kept.join("\n")
  end

  # A tool result as it goes to a log line: the head, with the size named. A
  # full dump in harness.log is the same overflow in a different place.
  def self.log_excerpt(result, limit: LOG_RESULT_BYTES)
    text = result.to_s
    return text if text.bytesize <= limit

    "#{text[0, limit]} ...#{text.bytesize - limit} bytes not logged..."
  end

  # Read a file WITHOUT loading it whole: the head half and the tail half of its
  # BYTES, with the middle named. Used by the file readers so an oversized file
  # never becomes a huge string in the tool, in harness.log, or in the chain.
  # Returns [text, total_bytes]; total_bytes is nil when the file is absent.
  def self.read_capped(path, limit:)
    total = File.size(path)
    return [File.read(path), total] if total <= limit

    tail_bytes = (limit * (1 - HEAD_RATIO)).floor
    head_bytes = limit - tail_bytes
    File.open(path, "rb") do |io|
      head = io.read(head_bytes).to_s
      io.seek(total - tail_bytes)
      tail = io.read(tail_bytes).to_s
      # A head slice that ends mid-character is repaired by the read boundary
      # normalizer downstream; the byte counts stay exact.
      dropped = total - head.bytesize - tail.bytesize
      [
        "#{head}\n... (file too large: #{dropped} bytes omitted from the " \
          "middle of #{total} - read it in slices, or search it for the part " \
          "you need) ...\n#{tail}",
        total
      ]
    end
  end

  # Read a LINE slice of a file WITHOUT loading it whole: up to `limit` lines
  # from line `offset` (1-based), stopping early when `byte_limit` bytes would
  # be exceeded. Lines, not bytes: the model knows line numbers (search and
  # grep report them) but no byte offset into a UTF-8 file it could name, and a
  # byte cut can land mid-character. A huge line is clipped within itself and
  # the first line of a slice always comes back. Returns [text, first_line,
  # last_line, total_bytes, budget_stopped]; the line numbers are nil when
  # nothing was read (offset past the end of the file).
  def self.read_slice(path, offset:, limit: nil, byte_limit:)
    start_line = [offset.to_i, 1].max
    want       = limit.to_i
    stop_after = want.positive? ? start_line + want - 1 : Float::INFINITY
    lines     = []
    bytes     = 0
    last      = 0
    stopped   = false
    total     = File.size(path)
    File.open(path, "rb") do |io|
      io.each_line.with_index(1) do |line, n|
        next if n < start_line
        break if n > stop_after

        line = clip_line(line) if line.bytesize > OVERSIZED_LINE_BYTES
        cost = line.bytesize
        if lines.empty? || bytes + cost <= byte_limit
          lines << line
          bytes += cost
          last = n
        else
          stopped = true
          break
        end
      end
    end
    [
      lines.join, lines.empty? ? nil : start_line,
      lines.empty? ? nil : last, total, stopped
    ]
  end

  # The line a capped result ends with: what went, and what to do about it.
  # `spill` is the workdir-relative path of the full text when it was saved.
  # Exactly ONE of these belongs on a capped result - see NOTICE_RESERVE.
  def self.notice(bytes_dropped, spill: nil)
    head = "... (output too large: #{bytes_dropped} bytes omitted - pipe the " \
      "command through head or tail to see more"
    head += ", or read the full text saved to #{spill}" if spill
    "#{head})"
  end

  # The spill path .notice wrote into a capped result, or nil when the text
  # carries no spill notice.
  def self.spill_path_in(text)
    text.to_s[SPILL_NOTICE_RE, 1]
  end

  # Byte-slices a line on CHARACTER boundaries (never mid-character).
  def self.split_bytes(line, head_bytes, tail_bytes)
    chars   = line.each_char.to_a
    head    = +""
    size    = 0
    index   = 0
    while index < chars.size && size + chars[index].bytesize <= head_bytes
      head << chars[index]
      size += chars[index].bytesize
      index += 1
    end
    tail   = +""
    size   = 0
    cursor = chars.size - 1
    while cursor > index && size + chars[cursor].bytesize <= tail_bytes
      tail = chars[cursor] + tail
      size += chars[cursor].bytesize
      cursor -= 1
    end
    [head, tail]
  end
end
