require "rails_helper"

RSpec.describe Stats::Cache do
  self.use_transactional_tests = false

  def web_fetch(kind, &block)
    app = WebDatabaseBudget.new(lambda do |_env|
      result = described_class.fetch_trend(kind, &block)
      [ 200, {}, [ result ] ]
    end)
    ActiveRecord::Base.connection_pool.with_connection { app.call(Rack::MockRequest.env_for("/stats")) }
  end

  before do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
  end

  it "lets only one connection fill a key while unrelated requests proceed" do
    ready = Queue.new
    finish = Queue.new
    worker = Thread.new do
      web_fetch(:year) do
        ready << true
        finish.pop
        "done"
      end
    end
    begin
      expect(ready.pop(timeout: 5)).to be(true)
      expect(web_fetch(:year) { raise "duplicate" }.first).to eq(503)
      expect(web_fetch(:cycle) { "other" }.first).to eq(200)
    ensure
      finish << true
      worker.value
    end
    expect(web_fetch(:year) { raise "miss" }.last).to eq([ "done" ])
  end

  it "rechecks the shared cache after another request filled a local miss" do
    cache = Rails.cache
    cache.singleton_class.prepend(ActiveSupport::Cache::Strategy::LocalCache)
    allow(cache).to receive(:read).and_wrap_original do |read, key|
      read.call(key).tap do
        Thread.new { cache.write(key, "finished") }.value
      end
    end
    cache.with_local_cache do
      expect(web_fetch(:year) { raise "duplicate" }.last).to eq([ "finished" ])
    end
  end

  it "releases the lock on expiry and keeps completed components" do
    response = web_fetch(:year) do
      described_class.fetch_lists(:volume, [ 1 ]) { "part" }
      WebDatabaseBudget.current.expire!
    end
    expect(response.first).to eq(503)
    Thread.new do
      response = web_fetch(:year) do
        described_class.fetch_lists(:volume, [ 1 ]) { raise "lost component" }
      end
      expect(response.last).to eq([ "part" ])
    end.value
  end
end
