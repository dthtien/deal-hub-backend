# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Rate limiting', type: :request do
  include ActiveSupport::Testing::TimeHelpers

  # The test environment uses a null cache, so give Rack::Attack a real one here.
  # Limits are counted per calendar minute, so hold the clock mid-minute: a run
  # of 300 requests that crossed a minute boundary would start a new count.
  around do |example|
    original = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    travel_to(Time.utc(2026, 1, 1, 12, 0, 30)) { example.run }
  ensure
    Rack::Attack.cache.store = original
  end

  def hit(ip)
    get '/api/v1/exchange_rates', headers: { 'REMOTE_ADDR' => ip }
    response.status
  end

  describe 'networks that send crawler swarms' do
    it 'limits each address in the network to 10 requests a minute' do
      statuses = (1..12).map { hit('43.173.1.1') }

      expect(statuses.first(10)).to all(satisfy { |s| s != 429 })
      expect(statuses.last(2)).to eq([429, 429])
      expect(hit('43.173.1.2')).not_to eq(429) # a neighbour has its own allowance
    end

    it 'cuts a swarm off at the shared ceiling of 300 a minute for the network' do
      # 301 different addresses, one request each: nobody exceeds the per-address limit
      statuses = (0..300).map { |i| hit("43.173.#{i / 250}.#{(i % 250) + 1}") }

      expect(statuses.first(300)).to all(satisfy { |s| s != 429 })
      expect(statuses.last).to eq(429)
      expect(hit('161.120.180.5')).not_to eq(429) # the other network is counted separately
    end

    it 'does not touch addresses outside the listed networks' do
      12.times { hit('43.173.0.9') }

      expect(hit('203.0.113.7')).not_to eq(429)
      expect(Rack::Attack.throttled_network('203.0.113.7')).to be_nil
      expect(Rack::Attack.throttled_network('43.160.0.1')).to eq('43.160.0.0/12')
      expect(Rack::Attack.throttled_network('not an address')).to be_nil
    end
  end

  describe "Google's crawlers" do
    it 'are not held to the general 300 a minute' do
      statuses = (1..320).map { hit('108.177.2.97') } # one of Google's published special-crawler addresses

      expect(statuses).to all(satisfy { |s| s != 429 })
    end

    it 'are recognised from the published ranges only' do
      expect(Rack::Attack.trusted_crawler?('66.249.75.166')).to be true  # Googlebot
      expect(Rack::Attack.trusted_crawler?('108.177.2.99')).to be true   # special crawlers
      expect(Rack::Attack.trusted_crawler?('34.22.220.76')).to be false  # a Google Cloud customer, not Google
      expect(Rack::Attack.trusted_crawler?('203.0.113.9')).to be false
      expect(Rack::Attack.trusted_crawler?('not an address')).to be false
    end
  end

  describe 'price history CSV downloads' do
    def download(ip, deal_id = 1)
      get "/api/v1/deals/#{deal_id}/price_histories.csv", headers: { 'REMOTE_ADDR' => ip }
      response.status
    end

    it 'allows an address 5 a minute and 20 an hour' do
      statuses = (1..6).map { download('203.0.113.20') }
      expect(statuses.first(5)).to all(satisfy { |s| s != 429 })
      expect(statuses.last).to eq(429)
      expect(hit('203.0.113.20')).not_to eq(429) # the rest of the API is unaffected

      # 5 a minute for 4 minutes is 20 in the hour; the 21st is refused
      hourly = (1..4).flat_map do
        travel 1.minute
        (1..5).map { download('203.0.113.21') }
      end
      expect(hourly).to all(satisfy { |s| s != 429 })
      travel 1.minute
      expect(download('203.0.113.21')).to eq(429)
    end

    it 'counts the CSV however it is asked for' do
      ip = '203.0.113.30'
      get '/api/v1/deals/1/price_histories', params: { format: 'csv' }, headers: { 'REMOTE_ADDR' => ip }
      get '/api/v1/deals/1/price_histories', headers: { 'REMOTE_ADDR' => ip, 'HTTP_ACCEPT' => 'text/csv' }
      head '/api/v1/deals/1/price_histories.csv', headers: { 'REMOTE_ADDR' => ip }
      2.times { download(ip) }
      expect(download(ip)).to eq(429)

      # the JSON version is not a download
      6.times { get '/api/v1/deals/1/price_histories', headers: { 'REMOTE_ADDR' => '203.0.113.31' } }
      expect(response.status).not_to eq(429)
    end

    it 'caps downloads from all addresses together at 30 a minute' do
      statuses = (1..31).map { |i| download("198.51.100.#{i}", i) }

      expect(statuses.first(30)).to all(satisfy { |s| s != 429 })
      expect(statuses.last).to eq(429)
      expect(hit('198.51.100.99')).not_to eq(429)
    end
  end

  describe 'crawlers banned in robots.txt' do
    let(:exa) { 'Mozilla/5.0 (compatible; ExaSearchBot/1.0; +https://crawler.exa.ai/)' }

    def fetch(path, agent, ip = '198.15.137.10')
      get path, headers: { 'REMOTE_ADDR' => ip, 'HTTP_USER_AGENT' => agent }
      response.status
    end

    it 'are refused, but may still read robots.txt' do
      expect(fetch('/api/v1/exchange_rates', exa)).to eq(403)
      expect(fetch('/api/v1/exchange_rates', 'Mozilla/5.0 (compatible; GPTBot/1.2; +https://openai.com/gptbot)')).to eq(403)
      expect(fetch('/robots.txt', exa)).to eq(200)
    end

    it 'takes the names from the groups that disallow everything' do
      expect(Rack::Attack::BLOCKED_AGENT_NAMES).to include('ExaSearchBot', 'GPTBot', 'AhrefsBot')
      expect(Rack::Attack::BLOCKED_AGENT_NAMES).not_to include('*')
      expect(Rack::Attack.blocked_agent?('Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)')).to be false
      expect(Rack::Attack.blocked_agent?('Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/145.0.0.0 Safari/537.36')).to be false
    end
  end

  describe 'self-named crawlers' do
    def crawl(agent, ip)
      get '/api/v1/exchange_rates', headers: { 'REMOTE_ADDR' => ip, 'HTTP_USER_AGENT' => agent }
      response.status
    end

    it 'share 120 a minute per crawler name, whatever address they use' do
      agent = 'Mozilla/5.0 (compatible; SwarmBot/2.0; +https://swarm.example/bot)'
      statuses = (1..121).map { |i| crawl(agent, "198.51.#{i / 200}.#{(i % 200) + 1}") }

      expect(statuses.first(120)).to all(satisfy { |s| s != 429 })
      expect(statuses.last).to eq(429)
      # a new version of the same crawler is the same crawler
      expect(crawl('Mozilla/5.0 (compatible; SwarmBot/3.0; +https://swarm.example/bot)', '192.0.2.1')).to eq(429)
      # another crawler has its own allowance
      expect(crawl('OtherCrawler/1.0 (+https://other.example)', '192.0.2.2')).not_to eq(429)
    end

    it 'leaves search engines, browsers and phones alone' do
      expect(Rack::Attack.crawler_name('Mozilla/5.0 (compatible; ExaSearchBot/1.0; +https://crawler.exa.ai/)')).to eq('exasearchbot')
      expect(Rack::Attack.crawler_name('Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)')).to be_nil
      expect(Rack::Attack.crawler_name('Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)')).to be_nil
      expect(Rack::Attack.crawler_name('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15 (Applebot/0.1; +http://www.apple.com/go/applebot)')).to be_nil
      expect(Rack::Attack.crawler_name('Mozilla/5.0 (Linux; Android 10; CUBOT X30) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36')).to be_nil
      expect(Rack::Attack.crawler_name('Vercel Edge Functions')).to be_nil
      expect(Rack::Attack.crawler_name(nil)).to be_nil
    end
  end

  describe 'neighbouring addresses' do
    it 'share 600 a minute per /24 network' do
      statuses = (0..600).map { |i| hit("198.18.7.#{(i % 250) + 1}") }

      expect(statuses.first(600)).to all(satisfy { |s| s != 429 })
      expect(statuses.last).to eq(429)
      expect(hit('198.18.8.1')).not_to eq(429) # the next network is counted separately
    end

    it 'groups IPv4 by /24 and IPv6 by /48' do
      expect(Rack::Attack.network_of('198.15.137.201')).to eq('198.15.137.0/24')
      expect(Rack::Attack.network_of('2001:db8:1234:5678::1')).to eq('2001:db8:1234::/48')
      expect(Rack::Attack.network_of('not an address')).to be_nil
    end
  end

  it 'limits a single ordinary address to 300 requests a minute' do
    statuses = (1..301).map { hit('203.0.113.9') }

    expect(statuses.first(300)).to all(satisfy { |s| s != 429 })
    expect(statuses.last).to eq(429)
  end
end
