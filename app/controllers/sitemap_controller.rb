# frozen_string_literal: true
require 'cgi'
require 'erb'

# All sitemaps list only URLs that render real content:
#   - live (non-expired) deals, split into files of DEALS_PER_FILE
#   - stores, brands and categories that have live deals right now
#   - landing pages with lastmod
# Names are encoded with %20 (ERB::Util.url_encode), never "+": the SPA and the
# edge middleware read "+" literally, so "/stores/Big+W" rendered an empty page.
class SitemapController < ApplicationController
  SITE_URL = 'https://www.ozvfy.com'
  DEALS_PER_FILE = 45_000
  MIN_DEALS_CATEGORY = 3
  MIN_DEALS_BRAND = 2
  DEALS_UNDER = [20, 50, 100, 200, 500].freeze

  STATIC_PAGES = %w[
    / /deals/new /best-drops /deals/popular /deals/expiring /deals/this-week
    /stores /brands /collections /deals-under /coupons /gift-guide
    /sales-calendar /boxing-day /black-friday /about /subscribe /privacy-policy
  ].freeze

  before_action { response.set_header('Cache-Control', 'public, max-age=3600') }

  def sitemap_index
    files = %w[/sitemap.xml /sitemap_landing.xml /sitemap_stores.xml /sitemap_brands.xml
               /sitemap_categories.xml /sitemap_collections.xml /sitemap_best_prices.xml]
    deal_files = [(live.count / DEALS_PER_FILE.to_f).ceil, 1].max
    files += (1..deal_files).map { |n| "/sitemap_deals.xml?page=#{n}" }
    today = Date.current.iso8601

    xml = +"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    xml << "<sitemapindex xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n"
    files.each { |f| xml << "  <sitemap><loc>#{CGI.escapeHTML(SITE_URL + f)}</loc><lastmod>#{today}</lastmod></sitemap>\n" }
    xml << '</sitemapindex>'
    render plain: xml, content_type: 'application/xml'
  end

  # Kept for old links and the Bing/Google submissions that already point here.
  def index
    render_urlset(STATIC_PAGES.map { |p| [p, nil] })
  end

  def sitemap_landing
    entries = DEALS_UNDER.map { |p| ["/deals-under-#{p}", Date.current] }
    render_urlset(entries)
  end

  def sitemap_deals
    page = [params[:page].to_i, 1].max
    rows = live.order(:id).offset((page - 1) * DEALS_PER_FILE).limit(DEALS_PER_FILE).pluck(:id, :updated_at)
    render_urlset(rows.map { |id, updated| ["/deals/#{id}", updated] })
  end

  def sitemap_stores
    rows = live.group(:store).maximum(:updated_at)
    render_urlset(rows.map { |store, updated| ["/stores/#{enc(store)}", updated] })
  end

  def sitemap_brands
    rows = live.where.not(brand: [nil, ''])
               .group(:brand)
               .having('COUNT(*) >= ?', MIN_DEALS_BRAND)
               .maximum(:updated_at)
    render_urlset(rows.map { |brand, updated| ["/brands/#{enc(brand)}", updated] })
  end

  def sitemap_categories
    counts = Hash.new(0)
    lastmod = {}
    live.where('array_length(categories, 1) > 0').pluck(:categories, :updated_at).each do |cats, updated|
      cats.uniq.each do |c|
        counts[c] += 1
        lastmod[c] = updated if lastmod[c].nil? || updated > lastmod[c]
      end
    end
    keep = counts.select { |_, n| n >= MIN_DEALS_CATEGORY }.keys.sort
    render_urlset(keep.map { |c| ["/categories/#{enc(c)}", lastmod[c]] })
  end

  def sitemap_collections
    rows = Collection.where(active: true).pluck(:slug, :updated_at)
    render_urlset(rows.map { |slug, updated| ["/collections/#{enc(slug)}", updated] })
  end

  def sitemap_best_prices
    rows = live.order(deal_score: :desc, view_count: :desc).limit(1000).pluck(:name, :updated_at)
    slugs = rows.map { |name, updated| [name.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/^-|-$/, ''), updated] }
                .uniq(&:first)
    render_urlset(slugs.map { |slug, updated| ["/best-price/#{slug}", updated] })
  end

  private

  def live
    Product.where(expired: false)
  end

  def enc(value)
    ERB::Util.url_encode(value.to_s)
  end

  def render_urlset(entries)
    xml = +"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    xml << "<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n"
    entries.each do |path, updated|
      xml << "  <url><loc>#{CGI.escapeHTML(SITE_URL + path)}</loc>"
      xml << "<lastmod>#{updated.to_date.iso8601}</lastmod>" if updated
      xml << "</url>\n"
    end
    xml << '</urlset>'
    render plain: xml, content_type: 'application/xml'
  rescue StandardError => e
    Rails.logger.error("SitemapController error: #{e.message}")
    render plain: '<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9"></urlset>',
           content_type: 'application/xml'
  end
end
