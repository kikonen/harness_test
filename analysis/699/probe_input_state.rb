# frozen_string_literal: true

# Characterises the interactive input path for issue #699. Run it in the SAME
# terminal the harness uses, during normal (unfrozen) operation:
#   ruby analysis/699/probe_input_state.rb
require "rbconfig"

puts "ruby: #{RUBY_VERSION} (#{RbConfig::CONFIG['host_os']})"
puts "env: MSYSTEM=#{ENV['MSYSTEM']} TERM=#{ENV['TERM']} " \
     "WT_SESSION=#{ENV['WT_SESSION']}"
puts "stdin: #{STDIN.class} tty=#{STDIN.tty?}"
puts "input_pending? present: #{STDIN.respond_to?(:input_pending?)}"
puts "wait_readable impl: #{IO.instance_method(:wait_readable).source_location.inspect}"
puts "IO.select([STDIN],[],[],0) -> #{IO.select([STDIN], [], [], 0).inspect} " \
     "(nil = select unsupported, [] = supported, no data)"

require "reline"
puts "reline: #{Reline::VERSION} gate=#{Reline::IOGate.class}"

puts "\nPhase 1: plain gets - type a few lines, each should echo back (Ctrl+C quits):"
begin
  lines = 0
  while (line = STDIN.gets)
    lines += 1
    puts "  line #{lines}: #{line.chomp.inspect}"
    break if lines >= 3
  end
rescue Interrupt
  puts "  (interrupted)"
end

puts "\nPhase 2: Reline.readline - type one line, press Enter:"
begin
  line = Reline.readline("probe> ", false)
  puts "  reline got: #{line.inspect}"
rescue Interrupt
  puts "  (interrupted)"
end
puts "done"
