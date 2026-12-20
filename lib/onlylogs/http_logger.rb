# frozen_string_literal: true

require_relative "http_device"
require_relative "multi_device"
require_relative "process_stats"
require_relative "host_stats"

# Logs to $stdout (local fallback) and to onlylogs.io (or any Vector-compatible sink) directly via
# HTTP. Unlike SocketLogger it does not require a sidecar process or Puma plugin, so it works from
# any process: Puma, GoodJob, Sidekiq, rake tasks, migrations, etc.
#
# This is a plain Onlylogs::Logger whose log device is an Onlylogs::HttpDevice teed with the local
# fallback. It deliberately does NOT override #add: the stock Logger#add applies the level and
# formats each line before writing, so a below-level line reaches neither sink. Nor #flush: Rails
# calls it after every request, on the request thread, and it must stay the tag reset it inherits.
# When to ship is the sender's decision (batch size or interval); all the batching, circuit
# breaking and disk spooling lives in HttpDevice, and shutdown goes through #close.
module Onlylogs
  class HttpLogger < Onlylogs::Logger
    attr_reader :device

    def initialize(
      local_fallback: $stdout,
      process_stats: ENV["ONLYLOGS_PROCESS_STATS"],
      process_stats_interval: ENV.fetch("ONLYLOGS_PROCESS_STATS_INTERVAL", ProcessStats::DEFAULT_INTERVAL),
      host_stats: ENV["ONLYLOGS_HOST_STATS"],
      host_stats_paths: ENV["ONLYLOGS_HOST_STATS_PATHS"],
      **device_options
    )
      @device = HttpDevice.new(**device_options)
      @process_stats = ProcessStats.new(self, interval: process_stats_interval) if ProcessStats.enabled?(process_stats)
      if ProcessStats.enabled?(host_stats)
        @host_stats = HostStats.new(self, interval: process_stats_interval, disk_paths: host_stats_paths)
      end
      super(MultiDevice.new(local_fallback, @device, @process_stats, @host_stats))
    end

    # Only the remote device is ours to close; the local fallback ($stdout) belongs to the app, so
    # we deliberately do not call super (which would close the whole log device, fallback included).
    def close
      @process_stats&.stop
      @host_stats&.stop
      @device.close
    end
  end
end
