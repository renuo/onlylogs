# frozen_string_literal: true

require "test_helper"

module Onlylogs
  class JobQueueTimeTest < ActiveSupport::TestCase
    class ReportJob < ActiveJob::Base
      queue_as :reports

      def perform
      end
    end

    setup do
      @now = Time.utc(2026, 12, 20, 10, 0, 0)
      @job = ReportJob.new
    end

    test "counts the wait from the enqueue time" do
      @job.enqueued_at = @now - 1.5

      assert_equal "[job_queue_time] job=Onlylogs::JobQueueTimeTest::ReportJob queue=reports queue_time_ms=1500",
        JobQueueTime.line(@job, @now)
    end

    test "counts the wait of a delayed job from when it was due" do
      @job.enqueued_at = @now - 60
      @job.scheduled_at = @now - 0.25

      assert_match "queue_time_ms=250", JobQueueTime.line(@job, @now)
    end

    test "never reports a negative wait" do
      @job.enqueued_at = @now + 1

      assert_match "queue_time_ms=0", JobQueueTime.line(@job, @now)
    end

    test "logs nothing for a job that was never enqueued" do
      assert_nil JobQueueTime.line(@job, @now)
    end

    test "logs the queue time when a job starts" do
      output = StringIO.new
      previous_logger = ActiveJob::Base.logger
      ActiveJob::Base.logger = ActiveSupport::Logger.new(output)
      subscriber = JobQueueTime.subscribe

      @job.enqueued_at = Time.now - 2
      @job.perform_now

      assert_match(/\[job_queue_time\] job=Onlylogs::JobQueueTimeTest::ReportJob queue=reports queue_time_ms=2\d{3}/,
        output.string)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
      ActiveJob::Base.logger = previous_logger
    end

    test "is turned on with a truthy value" do
      assert JobQueueTime.enabled?("true")
      assert JobQueueTime.enabled?(" ON ")
      assert_not JobQueueTime.enabled?(nil)
      assert_not JobQueueTime.enabled?("false")
    end
  end
end
