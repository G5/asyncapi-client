module Asyncapi::Client
  class JobPostWorker

    include Sidekiq::Worker
    sidekiq_options retry: false

    def perform(job_id, server_url)
      job = Job.find(job_id)
      server_params = server_params_from(job, job.body)
      response = Typhoeus.post(server_url, 
        body: server_params,
        headers: job.headers,
      )
      process response, job
    end

    private

    def process(response, job)
      server_job_url = server_job_url_from(response) if response.success?
      if server_job_url
        job.assign_attributes({server_job_url: server_job_url, response_code: response.response_code})
        job.enqueue
        return unless job.save!
      else
        job.fail_queue
        return unless job.update!(message: queue_error_message(response), response_code: response.response_code)
      end

      ActiveRecord::Base.after_transaction do
        JobStatusWorker.perform_async(job.id)
      end
    end

    def server_job_url_from(response)
      body = JSON.parse(response.body.to_s)
      return unless body.is_a?(Hash) && body["job"].is_a?(Hash)

      url = body["job"]["url"]
      url if url.is_a?(String) && url.present?
    rescue JSON::ParserError
      nil
    end

    def queue_error_message(response)
      return "Expected a JSON response containing job.url. Check the server URL." if response.success?
      return response.body if response.body.present?
      return "Job request returned HTTP #{response.response_code}." if response.response_code.to_i > 0

      transport_error = response.return_message if response.respond_to?(:return_message)
      transport_error.presence || "Could not reach the server. Check the server URL."
    end

    def server_params_from(job, params)
      params = params.to_json if params.is_a? Hash
      {
        job: {
          callback_url: job.url,
          params: params,
          secret: job.secret,
        }
      }
    end

  end
end
