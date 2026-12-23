# frozen_string_literal: true

# Logs how long each Active Job waited in its queue before it started, so that queue time charts can
# be built from the logs alone:
#
#   [job_queue_time] job=ReportJob queue=default queue_time_ms=1234
#
# The wait counts from when the job was due: its scheduled time for a delayed job or a retry, its
# enqueue time otherwise. Turned on with ONLYLOGS_JOB_QUEUE_TIME=true (also 1, yes or on).
module Onlylogs
  module JobQueueTime
    TRUTHY = %w[true 1 yes on].freeze

    def self.enabled?(value = ENV["ONLYLOGS_JOB_QUEUE_TIME"])
      TRUTHY.include?(value.to_s.strip.downcase)
    end

    def self.subscribe
      ActiveSupport::Notifications.subscribe("perform_start.active_job") do |event|
        job = event.payload[:job]
        message = line(job)
        job.logger&.info(message) if message
      end
    end

    def self.line(job, now = Time.now)
      due_at = job.scheduled_at || job.enqueued_at
      return unless due_at

      queue_time_ms = ((now - due_at) * 1000).round.clamp(0..)
      "[job_queue_time] job=#{job.class.name} queue=#{job.queue_name} queue_time_ms=#{queue_time_ms}"
    end
  end
end
