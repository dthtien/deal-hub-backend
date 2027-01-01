require 'ipaddr'

class Rack::Attack
  # Count in Redis when it is available, so every web process and every web
  # pod shares the same counters. Without this each pod keeps its own count
  # and the real limits are multiplied by the number of pods.
  if ENV['REDIS_URL'].present?
    self.cache.store = ActiveSupport::Cache::RedisCacheStore.new(url: ENV['REDIS_URL'], namespace: 'rack-attack')
  end

  # Networks that have sent swarms of crawler traffic: thousands of addresses,
  # each making only a few requests. Two kinds of limit apply to them.
  # Override the list with THROTTLED_NETWORKS, a comma separated list of CIDR
  # ranges (set it to an empty string to switch both off).
  #   43.160.0.0/12 and 161.120.176.0/20: Tencent Cloud (Aceville Pte Ltd)
  THROTTLED_NETWORKS = ENV.fetch('THROTTLED_NETWORKS', '43.160.0.0/12,161.120.176.0/20')
                          .split(',').map(&:strip).reject(&:empty?)
                          .to_h { |cidr| [cidr, IPAddr.new(cidr)] }.freeze

  # 1. Per address: tighter than the general limit, because we cannot tell a
  #    real visitor on these networks from a crawler. All three apply at once.
  NETWORK_ADDRESS_LIMITS = [[10, 1.minute], [100, 20.minutes], [200, 1.hour]].freeze

  # 2. Per network: a ceiling shared by every address in the network. Ordinary
  #    traffic from these networks is well under 20 requests a minute, while a
  #    swarm sends 1,400 to 3,700, with no single address exceeding limit 1.
  NETWORK_CEILING_PER_MINUTE = Integer(ENV.fetch('THROTTLED_NETWORK_CEILING', 300))

  def self.throttled_network(ip)
    address = IPAddr.new(ip.to_s)
    THROTTLED_NETWORKS.each { |cidr, range| return cidr if range.include?(address) }
    nil
  rescue IPAddr::Error
    nil
  end

  NETWORK_ADDRESS_LIMITS.each do |limit, period|
    throttle("network-address/#{period.to_i}s", limit: limit, period: period) do |req|
      req.ip if req.path.start_with?('/api/') && throttled_network(req.ip)
    end
  end

  throttle('network-ceiling/60s', limit: NETWORK_CEILING_PER_MINUTE, period: 1.minute) do |req|
    throttled_network(req.ip) if req.path.start_with?('/api/')
  end

  # Google's own crawlers and fetchers, from the address lists Google publishes
  # (config/google_crawler_networks.yml). They render our pages for search, so
  # one of their addresses makes many API calls a minute on behalf of many pages.
  # They are exempt from the general limit below and get a much higher one.
  # TRUSTED_CRAWLER_NETWORKS adds more ranges (comma separated CIDR).
  TRUSTED_CRAWLER_NETWORKS = (
    YAML.load_file(Rails.root.join('config/google_crawler_networks.yml')).fetch('networks') +
    ENV.fetch('TRUSTED_CRAWLER_NETWORKS', '').split(',').map(&:strip).reject(&:empty?)
  ).map { |cidr| IPAddr.new(cidr) }.freeze
  TRUSTED_CRAWLER_LIMIT_PER_MINUTE = 600

  def self.trusted_crawler?(ip)
    address = IPAddr.new(ip.to_s)
    TRUSTED_CRAWLER_NETWORKS.any? { |range| range.include?(address) }
  rescue IPAddr::Error
    false
  end

  throttle('api/trusted-crawler', limit: TRUSTED_CRAWLER_LIMIT_PER_MINUTE, period: 1.minute) do |req|
    req.ip if req.path.start_with?('/api/') && trusted_crawler?(req.ip)
  end

  # Crawlers that public/robots.txt bans from the whole site (the groups ending
  # in "Disallow: /") are refused outright, so one that ignores robots.txt gets
  # nothing. robots.txt itself and the health check stay open to them.
  # BLOCKED_USER_AGENTS adds more names (comma separated, matched anywhere in
  # the User-Agent, case ignored).
  def self.banned_robots_agents(text)
    text.split(/\n\s*\n/).flat_map do |group|
      lines = group.lines.map(&:strip)
      next [] unless lines.include?('Disallow: /')

      lines.filter_map { |line| line[/\AUser-agent:\s*(.+)\z/i, 1]&.strip }.reject { |name| name == '*' }
    end
  end

  BLOCKED_AGENT_NAMES = (
    banned_robots_agents(Rails.public_path.join('robots.txt').read) +
    ENV.fetch('BLOCKED_USER_AGENTS', '').split(',').map(&:strip).reject(&:empty?)
  ).uniq.freeze
  BLOCKED_AGENTS = Regexp.union(BLOCKED_AGENT_NAMES.map { |name| /#{Regexp.escape(name)}/i }).freeze

  def self.blocked_agent?(user_agent)
    BLOCKED_AGENT_NAMES.any? && BLOCKED_AGENTS.match?(user_agent.to_s)
  end

  blocklist('banned-crawlers') do |req|
    !%w[/robots.txt /up].include?(req.path) && blocked_agent?(req.user_agent)
  end

  # Crawlers that name themselves ("...Bot", "...crawler", "...spider") but are
  # not a search engine share one allowance per name, however many addresses
  # they use. ExaSearchBot sent 333,000 requests in one day (Jan 1, 2027) from
  # 256 addresses, about one a minute each, so no per-address limit saw it.
  # CRAWLER_LIMIT_PER_MINUTE overrides the allowance.
  CRAWLER_AGENT = /bot|crawl|spider|scrap|fetcher/i
  SEARCH_ENGINE_AGENT = /googlebot|google-inspectiontool|storebot-google|adsbot-google|mediapartners-google|
                         bingbot|adidxbot|msnbot|applebot|duckduckbot|duckassistbot|yandex|baiduspider|slurp|
                         facebookexternalhit|twitterbot|linkedinbot|discordbot|telegrambot|whatsapp|slackbot/xi
  CRAWLER_LIMIT_PER_MINUTE = Integer(ENV.fetch('CRAWLER_LIMIT_PER_MINUTE', 120))

  # The key: the crawler's name, e.g. "ExaSearchBot" from "Mozilla/5.0 (compatible;
  # ExaSearchBot/1.0; +https://crawler.exa.ai/)", so version changes count together.
  def self.crawler_name(user_agent)
    agent = user_agent.to_s
    return nil unless CRAWLER_AGENT.match?(agent) && !SEARCH_ENGINE_AGENT.match?(agent)
    # A crawler links to its info page, or is not pretending to be a browser at
    # all. This keeps out phones whose model name contains "bot" (CUBOT).
    return nil unless agent.include?('http') || !agent.start_with?('Mozilla/')

    agent[/[\w.-]*(?:bot|crawl\w*|spider|scrap\w*|fetcher)[\w.-]*/i]&.downcase || agent.first(100).downcase
  end

  throttle('api/crawler-name', limit: CRAWLER_LIMIT_PER_MINUTE, period: 1.minute) do |req|
    crawler_name(req.user_agent) if req.path.start_with?('/api/')
  end

  # Every network (/24 for IPv4, /48 for IPv6) shares one allowance, so a swarm
  # spread over many neighbouring addresses is capped even when it hides its
  # name. High enough for an office, a campus or a mobile carrier's shared
  # addresses. Google's crawlers are exempt. NETWORK_LIMIT_PER_MINUTE overrides it.
  NETWORK_LIMIT_PER_MINUTE = Integer(ENV.fetch('NETWORK_LIMIT_PER_MINUTE', 600))

  def self.network_of(ip)
    address = IPAddr.new(ip.to_s)
    address.ipv4? ? "#{address.mask(24)}/24" : "#{address.mask(48)}/48"
  rescue IPAddr::Error
    nil
  end

  throttle('api/network', limit: NETWORK_LIMIT_PER_MINUTE, period: 1.minute) do |req|
    network_of(req.ip) if req.path.start_with?('/api/') && !trusted_crawler?(req.ip)
  end

  # General API throttle per address. The website makes many API calls per page
  # (one page of deals is well over 100), and a household shares one address,
  # so this has to allow a few page loads a minute. API_RATE_LIMIT_PER_MINUTE
  # overrides it.
  GENERAL_LIMIT_PER_MINUTE = Integer(ENV.fetch('API_RATE_LIMIT_PER_MINUTE', 300))

  throttle('api/ip', limit: GENERAL_LIMIT_PER_MINUTE, period: 1.minute) do |req|
    req.ip if req.path.start_with?('/api/') && !trusted_crawler?(req.ip)
  end

  # File downloads (price history CSVs). A visitor downloads one now and then;
  # scrapers collect them by the hundred from many addresses. So there is a
  # per-address limit and a shared ceiling across all addresses.
  CSV_LIMITS_PER_ADDRESS = [[5, 1.minute], [20, 1.hour]].freeze
  CSV_CEILING_PER_MINUTE = Integer(ENV.fetch('CSV_DOWNLOADS_PER_MINUTE', 30))

  # The CSV can be asked for by extension, by ?format=csv or by Accept header
  def self.csv_download?(req)
    return false unless (req.get? || req.head?) && req.path.start_with?('/api/')

    req.path.end_with?('.csv') ||
      req.GET['format'].to_s.casecmp?('csv') ||
      req.get_header('HTTP_ACCEPT').to_s.include?('text/csv')
  end

  CSV_LIMITS_PER_ADDRESS.each do |limit, period|
    throttle("api/csv/#{period.to_i}s", limit: limit, period: period) do |req|
      req.ip if csv_download?(req)
    end
  end

  throttle('api/csv/all', limit: CSV_CEILING_PER_MINUTE, period: 1.minute) do |req|
    'all' if csv_download?(req)
  end

  # Subscriber creation: 5 req/min per IP
  throttle('api/subscribers', limit: 5, period: 1.minute) do |req|
    req.ip if req.path == '/api/v1/subscribers' && req.post?
  end

  # Deal view counter: 10 req/min per IP
  throttle('api/deal_view', limit: 10, period: 1.minute) do |req|
    req.ip if req.path.match?(%r{/api/v1/deals/\d+/view}) && req.post?
  end

  # Custom response for throttled requests
  self.throttled_responder = lambda do |_env|
    [429, { 'Content-Type' => 'application/json' }, ['{"error":"Rate limit exceeded"}']]
  end

  self.blocklisted_responder = lambda do |_env|
    [403, { 'Content-Type' => 'application/json' }, ['{"error":"Crawling is not allowed, see /robots.txt"}']]
  end
end
