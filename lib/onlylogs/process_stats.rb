# frozen_string_literal: true

# Logs one line with the numbers of the current process at a fixed interval, so that memory, CPU
# and thread charts can be built from the logs alone:
#
#   [process_stats] pid=12 rss_mb=239 container_mb=251 cpu_percent=3.2 heap_live_slots=412000 gc_count=85 threads=11
#
# It sits in the logger's device chain only to be told about writes: the first line a process logs
# starts the thread. Threads do not survive a fork, so a Puma worker starts its own with its first
# line, and every process that logs reports its own numbers under its own pid.
#
# Memory is read from /proc and the cgroup files, so rss_mb and container_mb are only there on Linux.
module Onlylogs
  class ProcessStats
    DEFAULT_INTERVAL = 60

    TRUTHY = %w[true 1 yes on].freeze

    def self.enabled?(value)
      TRUTHY.include?(value.to_s.strip.downcase)
    end

    def initialize(logger, interval: DEFAULT_INTERVAL)
      @logger = logger
      @interval = parse_interval(interval)
    end

    # No lock: Logger::LogDevice already serializes the writes that reach us.
    def write(_message)
      return if @pid == Process.pid && @thread&.alive?

      @pid = Process.pid
      @thread = Thread.new { run }
    end

    def stop
      @thread&.kill if @pid == Process.pid
      @thread = nil
    end

    def lines(previous, current)
      ["[process_stats] #{format(stats(previous, current))}"]
    end

    private

    def parse_interval(value)
      number = Float(value, exception: false)
      return number if number&.positive?

      Kernel.warn "Onlylogs::ProcessStats: ONLYLOGS_PROCESS_STATS_INTERVAL is #{value.inspect}, " \
        "expected a positive number; using #{DEFAULT_INTERVAL}"
      DEFAULT_INTERVAL
    end

    def run
      previous = nil
      loop do
        current = sample
        lines(previous, current).each { |line| @logger.info(line) } if current
        previous = current
        sleep @interval
      end
    rescue => e
      Kernel.warn "#{self.class.name} stopped: #{e.class}: #{e.message}"
    end

    def format(stats)
      stats.map { |name, value| "#{name}=#{value}" }.join(" ")
    end

    def stats(previous_cpu, cpu)
      {
        pid: Process.pid,
        rss_mb: rss_mb,
        container_mb: container_mb,
        cpu_percent: cpu_percent(previous_cpu, cpu),
        heap_live_slots: GC.stat(:heap_live_slots),
        gc_count: GC.count,
        threads: Thread.list.size
      }.compact
    end

    def rss_mb
      kilobytes = read("/proc/self/status")&.[](/^VmRSS:\s+(\d+)/, 1)
      kilobytes.to_i / 1024 if kilobytes
    end

    CGROUP_MEMORY_FILES = %w[/sys/fs/cgroup/memory.current /sys/fs/cgroup/memory/memory.usage_in_bytes].freeze

    def container_mb
      bytes = CGROUP_MEMORY_FILES.lazy.filter_map { |path| read(path) }.first
      bytes.to_i / (1024 * 1024) if bytes
    end

    def read(path)
      ::File.read(path)
    rescue SystemCallError
      nil
    end

    def sample
      times = Process.times
      [times.utime + times.stime, Process.clock_gettime(Process::CLOCK_MONOTONIC)]
    end

    # Share of one core used since the previous line.
    def cpu_percent(previous, current)
      return unless previous

      elapsed = current[1] - previous[1]
      ((current[0] - previous[0]) / elapsed * 100).round(1) if elapsed.positive?
    end
  end
end
