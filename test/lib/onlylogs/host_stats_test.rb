# frozen_string_literal: true

require "test_helper"

module Onlylogs
  class HostStatsTest < ActiveSupport::TestCase
    setup do
      @root = Dir.mktmpdir
      @lock_path = ::File.join(@root, "host_stats.lock")
      @stats = []
      write_proc(disk_sectors: [100, 200], network: [1000, 2000, 1, 0])
    end

    teardown do
      @stats.each(&:stop)
      FileUtils.rm_rf(@root)
    end

    test "is off unless asked for" do
      local = StringIO.new
      logger = Onlylogs::HttpLogger.new(drain_url: nil, local_fallback: local, process_stats_interval: 0.05)

      logger.info("a request")
      sleep 0.1
      logger.close

      assert_not_includes local.string, "[host_stats]"
    end

    test "logs load, swap and disk usage once the first line is written" do
      output = StringIO.new
      start_stats(output)

      host, disk = wait_for_lines(output, 2)

      assert_equal "[host_stats] load1=0.42 load5=0.31 load15=0.25 swap_used_mb=1 swap_free_mb=3", host
      assert_match(%r{\A\[disk_stats\] mount=/ used_mb=\d+ free_mb=\d+ used_percent=\d+\z}, disk)
    end

    test "logs disk and network traffic per second since the previous line" do
      output = StringIO.new
      start_stats(output, interval: 0.2)
      wait_for_lines(output, 1)

      write_proc(disk_sectors: [300, 600], network: [5000, 9000, 3, 1])

      line = wait_for_lines(output, 3).grep(/\A\[host_stats\]/).second
      assert_match(/disk_read_bytes_per_s=[1-9]\d* disk_written_bytes_per_s=[1-9]\d* /, line)
      assert_match(/net_rx_bytes_per_s=[1-9]\d* net_tx_bytes_per_s=[1-9]\d* net_rx_errors=2 net_tx_errors=1\z/, line)
    end

    test "only the process holding the lock writes, and another takes over when it stops" do
      first_output = StringIO.new
      second_output = StringIO.new
      first = start_stats(first_output)
      wait_for_lines(first_output, 1)
      start_stats(second_output)
      sleep 0.2

      assert_empty second_output.string

      first.stop

      wait_for_lines(second_output, 1)
    end

    test "leaves out what the system does not have" do
      FileUtils.rm_rf(::File.join(@root, "proc"))
      output = StringIO.new
      start_stats(output)

      assert_match(/\A\[disk_stats\] mount=\//, wait_for_lines(output, 1).first)
      assert_not_includes output.string, "[host_stats]"
    end

    test "reads the numbers of a real Linux machine" do
      skip "not on Linux" unless RUBY_PLATFORM.include?("linux")
      output = StringIO.new
      start_stats(output, interval: 0.1, root: "/")

      line = wait_for_lines(output, 4).grep(/\A\[host_stats\]/).second
      assert_match(/load1=\S+ load5=\S+ load15=\S+ swap_used_mb=\d+ swap_free_mb=\d+ disk_read_bytes_per_s=\d+ /, line)
      assert_match(/net_rx_bytes_per_s=\d+ net_tx_bytes_per_s=\d+ net_rx_errors=\d+ net_tx_errors=\d+\z/, line)
    end

    private

    def start_stats(output, interval: 0.05, root: @root)
      logger = ::Logger.new(output, formatter: ->(_, _, _, message) { "#{message}\n" })
      HostStats.new(logger, interval: interval, disk_paths: "/", lock_path: @lock_path, root: root).tap do |stats|
        @stats << stats
        stats.write("a request")
      end
    end

    def write_proc(disk_sectors:, network:)
      read, written = disk_sectors
      rx, tx, rx_errors, tx_errors = network
      write_file("proc/loadavg", "0.42 0.31 0.25 1/123 4567\n")
      write_file("proc/meminfo", "MemTotal: 8000000 kB\nSwapTotal:        4096 kB\nSwapFree:         3072 kB\n")
      write_file("proc/diskstats", <<~DISKSTATS)
        8       0 sda 10 0 #{read} 5 20 0 #{written} 7 0 9 12 0 0 0 0
        8       1 sda1 10 0 #{read} 5 20 0 #{written} 7 0 9 12 0 0 0 0
        7       0 loop0 1 0 999999 1 0 0 999999 0 0 1 1 0 0 0 0
      DISKSTATS
      write_file("proc/net/dev", <<~DEV)
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo: 999999     10    0    0    0     0          0         0   999999     10    0    0    0     0       0          0
          eth0: #{rx}     10    #{rx_errors}    0    0     0          0         0   #{tx}     10    #{tx_errors}    0    0     0       0          0
      DEV
      FileUtils.mkdir_p(::File.join(@root, "sys/block/sda"))
      FileUtils.mkdir_p(::File.join(@root, "sys/block/loop0"))
    end

    def write_file(name, content)
      path = ::File.join(@root, name)
      FileUtils.mkdir_p(::File.dirname(path))
      ::File.write(path, content)
    end

    def wait_for_lines(output, count, timeout: 3)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      sleep 0.02 until output.string.lines.size >= count || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      assert_operator output.string.lines.size, :>=, count
      output.string.lines.map(&:chomp)
    end
  end
end
