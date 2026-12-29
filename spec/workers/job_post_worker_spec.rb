require "spec_helper"

module Asyncapi::Client
  describe JobPostWorker, "#perform", cleaning_strategy: :truncation do

    let(:job) do
      build_stubbed(:asyncapi_client_job, {
        body: body,
        headers: headers,
      })
    end
    let(:body) { {my: "body"}.to_json }
    let(:headers) { {my: "head"} }
    let(:server_url) { "server.url" }
    let(:server_params) do
      { job: { callback_url: job.url, params: body, secret: job.secret } }
    end

    before do
      allow(Job).to receive(:find).with(job.id).and_return(job)
      allow(Typhoeus).to receive(:post).
        with(server_url, body: server_params, headers: headers).
        and_return(server_response)
    end

    context "successful response from server" do
      context "job is queued and successfully updated" do
        let(:server_response) do
          double(
            success?: true,
            body: { job: {url: "server/job/99", status: "queued"} }.to_json,
            response_code: 200,
          )
        end

        it "enqueues the JobStatusWorker" do
          expect(job).to receive(:assign_attributes).
            with({server_job_url: "server/job/99", response_code: 200}).
            and_return(true)
          expect(job).to receive(:enqueue)
          expect(job).to receive(:save!).and_return(true)
          expect(JobStatusWorker).to receive(:perform_async).with(job.id)
          described_class.new.perform(job.id, server_url)
        end
      end
    end

    context "when posting a saved job" do
      let(:job) { create(:asyncapi_client_job, body: body, headers: headers) }
      let(:headers) { {"Accept" => "application/json"} }
      let(:server_response) { Typhoeus::Response.new(code: 200, return_code: :ok) }

      [
        "", "<html>Not an API</html>", "[]", "{}",
        '{"job":null}', '{"job":{}}', '{"job":{"url":" "}}', '{"job":{"url":42}}',
      ].each do |payload|
        it "reports a queue error for a 200 response containing #{payload.inspect}" do
          allow(server_response).to receive(:body).and_return(payload)
          described_class.new.perform(job.id, server_url)

          expect(job.reload).to be_queue_error
          expect(job.server_job_url).to be_nil
          expect(job.response_code).to eq 200
          expect(job.message).to include("job.url")
          expect(JobStatusWorker).to have_enqueued_sidekiq_job(job.id)
        end
      end

      context "when the server returns a job URL" do
        let(:server_response) do
          payload = {job: {url: "https://server.test/jobs/1"}}.to_json
          Typhoeus::Response.new(code: 201, body: payload, return_code: :ok)
        end

        it "stores the remote URL and marks the job as queued" do
          described_class.new.perform(job.id, server_url)

          expect(job.reload).to be_queued
          expect(job.server_job_url).to eq "https://server.test/jobs/1"
          expect(job.response_code).to eq 201
          expect(JobStatusWorker).to have_enqueued_sidekiq_job(job.id)
        end
      end

      context "when the server cannot be reached" do
        let(:server_response) do
          Typhoeus::Response.new(code: 0, body: "", return_code: :couldnt_resolve_host)
        end

        it "records the transport error when the response body is empty" do
          described_class.new.perform(job.id, server_url)

          expect(job.reload).to be_queue_error
          expect(job.response_code).to eq 0
          expect(job.message).to be_present
          expect(job.message).to eq server_response.return_message
          expect(JobStatusWorker).to have_enqueued_sidekiq_job(job.id)
        end
      end

      context "when the server returns a 404 without a body" do
        let(:server_response) { Typhoeus::Response.new(code: 404, body: "", return_code: :ok) }

        it "reports the HTTP status" do
          described_class.new.perform(job.id, server_url)

          expect(job.reload).to be_queue_error
          expect(job.response_code).to eq 404
          expect(job.message).to include("HTTP 404")
          expect(JobStatusWorker).to have_enqueued_sidekiq_job(job.id)
        end
      end
    end

    context "unsuccessful response from server" do
      let(:server_response) do
        double(success?: false, body: "response body", response_code: 404)
      end

      context "successfully updated job with error" do
        it "updates the job with error and the response body" do
          expect(job).to receive(:fail_queue)
          expect(job).to receive(:update!).
            with(message: "response body", response_code: 404).
            and_return(true)
          expect(JobStatusWorker).to receive(:perform_async).with(job.id)
          described_class.new.perform(job.id, server_url)
        end
      end

      context "unsuccessfuly updated job with error" do
        it "does nothing" do
          expect(job).to receive(:fail_queue)
          expect(job).to receive(:update!).
            with(message: "response body", response_code: 404).
            and_return(false)
          expect(JobStatusWorker).to_not receive(:perform_async).with(job.id)
          described_class.new.perform(job.id, server_url)
        end
      end
    end

  end
end
