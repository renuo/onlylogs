# frozen_string_literal: true

require "test_helper"

module Onlylogs
  class ProcessStatsTest < ActiveSupport::TestCase
    setup do
      @local = StringIO.new
      @loggers = []
    end

    teardown do
      @loggers.each(&:close)
    end

    test "is off unless asked for" do
      logger = build_logger

      logger.info("a request")
      sleep 0.1

      assert_not_includes @local.string, "[process_stats]"
    end

    test "logs the numbers of the process once the first line is written" do
      logger = build_logger(process_stats: "true")

      logger.info("a request")

      line = wait_for_stats_lines(1).first
      assert_match(/\[process_stats\] pid=#{Process.pid} .*heap_live_slots=\d+ gc_count=\d+ threads=\d+$/, line)
    end

    test "logs again after the interval, with the CPU used in between" do
      logger = build_logger(process_stats: "1", process_stats_interval: 0.05)

      logger.info("a request")

      lines = wait_for_stats_lines(2)
      assert_no_match(/cpu_percent=/, lines.first)
      assert_match(/cpu_percent=\d+\.\d/, lines.second)
    end

    test "stops when the logger is closed" do
      logger = build_logger(process_stats: "true", process_stats_interval: 0.05)
      logger.info("a request")
      wait_for_stats_lines(1)

      logger.close
      count = stats_lines.size
      sleep 0.2

      assert_equal count, stats_lines.size
    end

    test "a forked process logs its own numbers" do
      skip "fork is not available" unless Process.respond_to?(:fork)

      reader, writer = IO.pipe
      logger = build_logger(process_stats: "true", local_fallback: writer)
      logger.info("logged by the parent")

      pid = fork do
        logger.info("logged by the child")
        sleep 0.2
        exit!(0)
      end
      Process.wait(pid)
      writer.close

      assert_match(/\[process_stats\] pid=#{pid} /, reader.read)
    end

    test "falls back to the default interval when the setting is not a positive number" do
      _out, err = capture_io do
        stats = ProcessStats.new(nil, interval: "soon")

        assert_equal ProcessStats::DEFAULT_INTERVAL, stats.instance_variable_get(:@interval)
      end

      assert_includes err, "ONLYLOGS_PROCESS_STATS_INTERVAL"
    end

    private

    def build_logger(local_fallback: @local, **options)
      Onlylogs::HttpLogger.new(drain_url: nil, local_fallback: local_fallback, **options).tap { |l| @loggers << l }
    end

    def stats_lines
      @local.string.lines.grep(/\[process_stats\]/)
    end

    def wait_for_stats_lines(count, timeout: 3)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      sleep 0.02 until stats_lines.size >= count || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      assert_operator stats_lines.size, :>=, count
      stats_lines
    end
  end
end
