require "rails_helper"

# A host's workers serve the queues the host names. The gem's jobs went on a
# literal "default", which a host that does not serve that queue cannot run.
RSpec.describe "the queue the gem's jobs go on" do
  jobs = Dir[File.expand_path("../app/jobs/instagram_connect/*_job.rb", __dir__)]
         .map { |path| "InstagramConnect::#{File.basename(path, '.rb').camelize}".constantize }
         .reject { |job| job == InstagramConnect::ApplicationJob }

  it "covers every job the gem ships" do
    expect(jobs.size).to eq(13)
  end

  jobs.each do |job|
    it "is 'default' for #{job.name.demodulize}, as it always was" do
      expect(job.new.queue_name).to eq("default")
    end

    it "follows config.queue_name for #{job.name.demodulize}" do
      InstagramConnect.configuration.queue_name = :instagram

      expect(job.new.queue_name).to eq("instagram")
    end
  end

  it "is used when a job is actually enqueued" do
    InstagramConnect.configuration.queue_name = :instagram

    expect { InstagramConnect::ReplayEventsJob.perform_later }
      .to have_enqueued_job(InstagramConnect::ReplayEventsJob).on_queue("instagram")
  end
end
