# frozen_string_literal: true

require "digest"
require "tmpdir"
require_relative "process_stats"

# Logs the numbers of the machine (or container), at the same interval as ProcessStats:
#
#   [host_stats] load1=0.42 load5=0.31 load15=0.25 swap_used_mb=12 swap_free_mb=2035 disk_read_bytes_per_s=4096 ...
#   [disk_stats] mount=/ used_mb=18234 free_mb=21012 used_percent=47
#
# The numbers are the same for every process, so only one writes them: the one holding an
# exclusive lock on a file in the tmp dir. The kernel drops the lock when that process exits, and
# another one takes over at its next tick.
#
# Load, swap, disk IO and network come from /proc and /sys, so they are only there on Linux. Disk
# usage comes from `df -Pk`, as Ruby cannot call statvfs.
module Onlylogs
  class HostStats < ProcessStats
    SECTOR_BYTES = 512
    VIRTUAL_DISKS = /\A(loop|ram|zram|dm-|md|sr|nbd)/

    def self.default_lock_path
      ::File.join(Dir.tmpdir, "onlylogs-host-stats-#{Digest::SHA256.hexdigest(Dir.pwd)[0, 12]}.lock")
    end

    def initialize(logger, interval: DEFAULT_INTERVAL, disk_paths: nil, lock_path: self.class.default_lock_path,
      root: "/")
      super(logger, interval: interval)
      paths = disk_paths.to_s.split(",").map(&:strip).reject(&:empty?)
      @disk_paths = paths.empty? ? ["/", Dir.pwd] : paths
      @lock_path = lock_path
      @root = root
    end

    def write(message)
      release_lock unless @pid == Process.pid
      super
    end

    def stop
      super
      release_lock
    end

    def lines(previous, current)
      host = {**load_average, **swap, **rates(previous, current)}
      lines = host.empty? ? [] : ["[host_stats] #{format(host)}"]
      lines + disk_usage.map { |mount, stats| "[disk_stats] mount=#{mount} #{format(stats)}" }
    end

    private

    def sample
      return unless holds_lock?

      {time: Process.clock_gettime(Process::CLOCK_MONOTONIC), disk: disk_bytes, net: network}
    end

    def holds_lock?
      return true if @lock_file

      file = ::File.open(@lock_path, ::File::RDWR | ::File::CREAT, 0o644)
      if file.flock(::File::LOCK_EX | ::File::LOCK_NB)
        @lock_file = file
      else
        file.close
        false
      end
    rescue SystemCallError
      false
    end

    # In a forked child this closes only its copy: the parent keeps the lock.
    def release_lock
      @lock_file&.close
      @lock_file = nil
    end

    def path(name)
      ::File.join(@root, name)
    end

    def load_average
      values = read(path("proc/loadavg"))&.split
      return {} unless values

      {load1: values[0], load5: values[1], load15: values[2]}
    end

    def swap
      meminfo = read(path("proc/meminfo"))
      total = meminfo&.[](/^SwapTotal:\s+(\d+)/, 1)
      free = meminfo&.[](/^SwapFree:\s+(\d+)/, 1)
      return {} unless total && free

      {swap_used_mb: (total.to_i - free.to_i) / 1024, swap_free_mb: free.to_i / 1024}
    end

    # Partitions are left out, so that their bytes are not counted twice.
    def disk_bytes
      diskstats = read(path("proc/diskstats"))
      disks = Dir.children(path("sys/block")).grep_v(VIRTUAL_DISKS)
      return unless diskstats

      diskstats.each_line.map(&:split).select { |fields| disks.include?(fields[2]) }
        .map { |fields| [fields[5].to_i * SECTOR_BYTES, fields[9].to_i * SECTOR_BYTES] }
        .transpose.map(&:sum).then { |sums| sums.empty? ? [0, 0] : sums }
    rescue SystemCallError
      nil
    end

    def network
      dev = read(path("proc/net/dev"))
      return unless dev

      dev.each_line.drop(2).map { |line| line.split(":", 2) }
        .reject { |name, _| name.strip == "lo" }
        .map { |_, counters| counters.split.values_at(0, 8, 2, 10).map(&:to_i) }
        .transpose.map(&:sum).then { |sums| sums.empty? ? [0, 0, 0, 0] : sums }
    end

    def rates(previous, current)
      elapsed = current[:time] - previous[:time] if previous
      return {} unless elapsed&.positive?

      per_second = ->(key, index) { ((current[key][index] - previous[key][index]) / elapsed).round }
      stats = {}
      if previous[:disk] && current[:disk]
        stats[:disk_read_bytes_per_s] = per_second.call(:disk, 0)
        stats[:disk_written_bytes_per_s] = per_second.call(:disk, 1)
      end
      if previous[:net] && current[:net]
        stats[:net_rx_bytes_per_s] = per_second.call(:net, 0)
        stats[:net_tx_bytes_per_s] = per_second.call(:net, 1)
        stats[:net_rx_errors] = current[:net][2] - previous[:net][2]
        stats[:net_tx_errors] = current[:net][3] - previous[:net][3]
      end
      stats
    end

    def disk_usage
      output = IO.popen(["df", "-Pk", *@disk_paths], err: ::File::NULL, &:read)
      output.lines.drop(1).map(&:split).select { |fields| fields.size >= 6 }.to_h do |fields|
        _, _, used, free, capacity, *mount = fields
        [mount.join(" "), {used_mb: used.to_i / 1024, free_mb: free.to_i / 1024, used_percent: capacity.to_i}]
      end
    rescue SystemCallError
      {}
    end
  end
end
