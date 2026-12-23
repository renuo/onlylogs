# frozen_string_literal: true

require "sqlite_shards"

module Onlylogs
  class QueriesController < ViewerController
    include LogFileScoped

    rescue_from(ActiveRecord::RecordInvalid) { |e| render_invalid(e.record) }
    rescue_from(ActiveRecord::RecordNotUnique) { render_error("Name has already been taken", :unprocessable_entity) }
    rescue_from(ActiveRecord::RecordNotFound) { render_error("Query not found", :not_found) }
    rescue_from(SqliteShards::UnavailableError) { |e| render_error("Saved queries are unavailable: #{e.message}", :service_unavailable) }

    def index
      render json: {queries: @log_file.queries}
    end

    def show
      render json: query
    end

    def create
      render json: @log_file.queries.create!(query_params), status: :created
    end

    def update
      query.update!(query_params)

      render json: query
    end

    def destroy
      query.destroy!

      head :no_content
    end

    private

    def query
      @query ||= @log_file.queries.find(params[:id])
    end

    def query_params
      params.expect(query: [:name, :filter, :regexp_mode, :case_insensitive])
    end

    def render_invalid(record)
      render json: {
        error: record.errors.full_messages.to_sentence,
        errors: record.errors.to_hash
      }, status: :unprocessable_entity
    end
  end
end
