#!/usr/bin/env ruby

require "json"
require "open-uri"
require "set"
require "time"
require "webrick"

ROOT = File.expand_path(__dir__)
PORT = Integer(ARGV[0] || ENV.fetch("PORT", "4173"))
BIND_ADDRESS = ENV.fetch("BIND_ADDRESS", "0.0.0.0")
SAILOR_PIECE_GAME_ID = "b97b498b-4ebc-49e9-a1da-d275d43edd53"
TRADE_ADS_SOURCE_URL = ENV.fetch("TRADE_ADS_SOURCE_URL", "https://sailor-piece.vaultedvaluesx.com/api/trade-ads")
VALUE_LIST_SOURCE_URL = ENV.fetch("VALUE_LIST_SOURCE_URL", "https://sailor-piece.vaultedvaluesx.com/value-list")
VALUE_LIST_CACHE_SECONDS = 60
TRADE_AVERAGE_WINDOW_HOURS = 12
TRADE_AVERAGE_CACHE_SECONDS = 300
TRADE_ADS_MAX_PAGES = 25

def concrete_trade_items(entries)
  Array(entries).each_with_object([]) do |entry, items|
    item_name = entry["item"].to_s.strip
    quantity = entry["amount"].to_f
    next if item_name.empty? || item_name.start_with?("trade-option:")
    next unless quantity.positive?

    items << {
      "item" => item_name,
      "amount" => quantity
    }
  end
end

OFFER_SIDE_ONLY_CATEGORIES = ["Game Pass"].freeze
UPPER_PERCENTILE_VALUE_TITLES = ["2x Drop", "2x Luck", "Madoka Set", "Ragna Set"].freeze
CRR_RANGE_REGEX = /
  (?<first>\d[\d,.]*)
  \s*(?<first_suffix>[kmb]?)
  \s*(?:-|to)\s*
  (?<second>\d[\d,.]*)
  \s*(?<second_suffix>[kmb]?)
  \s*(?:de\s+|pure\s+)?crr(?:s)?\b
/ix
CRR_SINGLE_REGEX = /
  (?<value>\d[\d,.]*)
  \s*(?<suffix>[kmb]?)
  \s*(?:de\s+|pure\s+)?crr(?:s)?\b
/ix
CRR_POSTFIX_REGEX = /
  \bcrr(?:s)?\b
  [^\d]{0,12}
  (?<value>\d[\d,.]*)
  \s*(?<suffix>[kmb]?)
/ix
TOTAL_CRR_REGEX = /
  (?:
    total(?:ling|s)? |
    in\s+total |
    altogether
  )
  [^\d]{0,12}
  (?<value>\d[\d,.]*)
  \s*(?<suffix>[kmb]?)
  \s*(?:de\s+|pure\s+)?crr(?:s)?\b
/ix
PER_UNIT_CRR_REGEX = /
  (?<value>\d[\d,.]*)
  \s*(?<suffix>[kmb]?)
  \s*(?:de\s+|pure\s+)?crr(?:s)?\b
  [^\w]{0,10}
  (?:
    each |
    per\b |
    for\s+each |
    for\s+every |
    \/ 
  )
/ix
PER_UNIT_PREFIX_CRR_REGEX = /
  (?:
    each |
    per\b |
    for\s+each |
    for\s+every
  )
  [^\d]{0,24}
  (?<value>\d[\d,.]*)
  \s*(?<suffix>[kmb]?)
  \s*(?:de\s+|pure\s+)?crr(?:s)?\b
/ix
VALUE_LIST_ITEM_PATTERN = /
  \\\"id\\\":\\\"(?<id>[^\\]+)\\\",
  \\\"slug\\\":\\\"(?<slug>[^\\]+)\\\",
  \\\"name\\\":\\\"(?<name>(?:\\\\.|[^\\])*)\\\",
  \\\"category\\\":\\\"(?<category>(?:\\\\.|[^\\])*)\\\",
  \\\"imageUrl\\\":\\\"(?<image>(?:\\\\.|[^\\])*)\\\",
  \\\"secondaryImageUrl\\\":(?:\\\"(?:\\\\.|[^\\])*\\\"|\$undefined),
  \\\"displayFields\\\":\[(?<display_fields>.*?)\],
  \\\"overflowFields\\\":
/mx
VALUE_LIST_FIELD_PATTERN = /
  \\\"id\\\":\\\"(?<id>[^\\]+)\\\",
  \\\"label\\\":\\\"(?<label>(?:\\\\.|[^\\])*)\\\",
  \\\"value\\\":(?<value>\\\"(?:\\\\.|[^\\])*\\\"|-?\d+(?:\.\d+)?),
  \\\"isOverflow\\\":(?:true|false)
/mx

def canonical_item_name(value)
  value.to_s.tr("’", "'").downcase.gsub(/\s+/, " ").strip
end

def parse_number_token(number_text, suffix_text = "")
  raw_text = number_text.to_s.strip.downcase.gsub(/\s+/, "")
  return nil if raw_text.empty?

  normalized_text =
    if raw_text.include?(".") && raw_text.include?(",")
      raw_text.delete(",")
    elsif raw_text.count(",") == 1 && !raw_text.include?(".") && raw_text.split(",").last.length != 3
      raw_text.tr(",", ".")
    else
      raw_text.delete(",")
    end

  numeric = Float(normalized_text)
  multiplier = case suffix_text.to_s.downcase
               when "k" then 1_000
               when "m" then 1_000_000
               when "b" then 1_000_000_000
               else 1
               end

  numeric * multiplier
rescue ArgumentError, TypeError
  nil
end

def parse_crr_amount_from_text(text)
  text = text.to_s
  return nil if text.empty?

  if (total_match = text.match(TOTAL_CRR_REGEX))
    value = parse_number_token(total_match[:value], total_match[:suffix])
    return value if value&.positive?
  end

  if (range_match = text.match(CRR_RANGE_REGEX))
    values = [
      parse_number_token(range_match[:first], range_match[:first_suffix]),
      parse_number_token(range_match[:second], range_match[:second_suffix])
    ].compact
    return values.sum / values.length if values.any?
  end

  if (single_match = text.match(CRR_SINGLE_REGEX))
    value = parse_number_token(single_match[:value], single_match[:suffix])
    return value if value&.positive?
  end

  if (postfix_match = text.match(CRR_POSTFIX_REGEX))
    value = parse_number_token(postfix_match[:value], postfix_match[:suffix])
    return value if value&.positive?
  end

  nil
end

def parse_per_unit_crr_amount(text)
  content = text.to_s
  return nil if content.empty?

  if (match = content.match(PER_UNIT_CRR_REGEX))
    value = parse_number_token(match[:value], match[:suffix])
    return value if value&.positive?
  end

  if (match = content.match(PER_UNIT_PREFIX_CRR_REGEX))
    value = parse_number_token(match[:value], match[:suffix])
    return value if value&.positive?
  end

  nil
end

def extract_crr_amount(ad, quantity_hint = nil)
  additional_amounts = [
    parse_number_token(ad["offerAdditionalAmount"]),
    parse_number_token(ad["requestAdditionalAmount"])
  ].compact.select(&:positive?)
  return additional_amounts.max if additional_amounts.any?

  text_candidates = [
    ad["title"],
    ad["description"],
    ad.dig("raw", "title"),
    ad.dig("raw", "description")
  ].compact.map(&:to_s).reject(&:empty?)

  text_candidates.each do |text|
    total_amount = parse_crr_amount_from_text(text)
    return total_amount if total_amount&.positive?
  end

  if quantity_hint.to_f > 1
    text_candidates.each do |text|
      per_unit_amount = parse_per_unit_crr_amount(text)
      return per_unit_amount * quantity_hint.to_f if per_unit_amount&.positive?
    end
  end

  nil
end

def decode_json_fragment(value)
  JSON.parse(%("#{value}"))
rescue JSON::ParserError
  value
end

def parse_value_list_field_value(raw_value)
  if raw_value.start_with?("\\\"")
    decode_json_fragment(raw_value[2...-2])
  elsif raw_value.include?(".")
    raw_value.to_f
  else
    raw_value.to_i
  end
end

def parse_value_list_html_items(html)
  html.to_s.scan(VALUE_LIST_ITEM_PATTERN).map do |id, slug, name, category, image, display_fields|
    field_values = {}

    display_fields.scan(VALUE_LIST_FIELD_PATTERN) do |field_id, _label, raw_value|
      field_values[field_id] = parse_value_list_field_value(raw_value)
    end

    {
      "_id" => id,
      "slug" => slug,
      "title" => decode_json_fragment(name),
      "category" => decode_json_fragment(category),
      "imageLink" => decode_json_fragment(image),
      "value" => field_values["value"],
      "value2" => field_values["value2"],
      "demand" => field_values["demand"],
      "stability" => field_values["stability"],
      "availability" => field_values["availability"]
    }
  end
end

def fetch_value_list_items
  html = URI.open(VALUE_LIST_SOURCE_URL, &:read)
  items = parse_value_list_html_items(html)
  raise "Value list page did not contain any parsable items." if items.empty?

  items
end

def fetch_trade_ads_page(offset = nil)
  query_parts = ["gameId=#{SAILOR_PIECE_GAME_ID}"]
  query_parts << "offset=#{offset}" if offset

  payload = JSON.parse(URI.open("#{TRADE_ADS_SOURCE_URL}?#{query_parts.join("&")}", &:read))
  ads = payload["ads"]
  raise "Trade ads payload was invalid." unless ads.is_a?(Array)

  {
    ads: ads,
    has_more: payload["hasMore"],
    next_offset: payload["nextOffset"]
  }
end

def fetch_trade_ads(cutoff: nil)
  collected_ads = []
  offset = nil
  pages_fetched = 0

  loop do
    page_payload = fetch_trade_ads_page(offset)
    page_ads = page_payload[:ads]
    break if page_ads.empty?

    collected_ads.concat(page_ads)
    pages_fetched += 1

    if cutoff
      oldest_timestamp = page_ads.each_with_object([]) do |ad, timestamps|
        timestamps << Time.parse(ad["createdAt"].to_s)
      rescue ArgumentError, TypeError
        next
      end.min

      break if oldest_timestamp && oldest_timestamp < cutoff
    end

    break unless page_payload[:has_more]
    break unless page_payload[:next_offset]
    break if pages_fetched >= TRADE_ADS_MAX_PAGES

    offset = page_payload[:next_offset]
  end

  collected_ads
end

def fetch_item_strategy_lookup(items)
  items.each_with_object({
    item_id_by_title: {},
    offer_side_only_item_ids: Set.new,
    upper_percentile_item_ids: Set.new
  }) do |item, strategy_lookup|
    item_id = item["_id"].to_s
    canonical_title = canonical_item_name(item["title"])
    next if item_id.empty? || canonical_title.empty?

    strategy_lookup[:item_id_by_title][canonical_title] = item_id
    strategy_lookup[:offer_side_only_item_ids] << item_id if OFFER_SIDE_ONLY_CATEGORIES.include?(item["category"].to_s)
    strategy_lookup[:upper_percentile_item_ids] << item_id if UPPER_PERCENTILE_VALUE_TITLES.include?(item["title"].to_s)
  end
end

def upper_percentile_value(sorted_values, percentile)
  return nil if sorted_values.empty?

  index = ((sorted_values.length - 1) * percentile).ceil
  sorted_values[index]
end

def build_trade_average_payload(value_items)
  cutoff = Time.now.utc - (TRADE_AVERAGE_WINDOW_HOURS * 60 * 60)
  ads = fetch_trade_ads(cutoff: cutoff)
  strategy_lookup = fetch_item_strategy_lookup(value_items)
  item_id_by_title = strategy_lookup[:item_id_by_title]
  offer_side_only_item_ids = strategy_lookup[:offer_side_only_item_ids]
  upper_percentile_item_ids = strategy_lookup[:upper_percentile_item_ids]
  item_prices = Hash.new { |hash, key| hash[key] = [] }

  ads.each do |ad|
    next unless ad["gameId"] == SAILOR_PIECE_GAME_ID

    created_at = Time.parse(ad["createdAt"].to_s) rescue nil
    next unless created_at && created_at >= cutoff

    offer_items = concrete_trade_items(ad["offerItems"])
    request_items = concrete_trade_items(ad["requestItems"])

    if offer_items.length == 1 && request_items.empty?
      item_id = item_id_by_title[canonical_item_name(offer_items.first["item"])]
      next unless item_id

      quantity = offer_items.first["amount"].to_f
      next unless quantity.positive?

      crr_amount = extract_crr_amount(ad, quantity)
      next unless crr_amount&.positive?

      item_prices[item_id] << (crr_amount / quantity)
      next
    end

    if request_items.length == 1 && offer_items.empty?
      item_id = item_id_by_title[canonical_item_name(request_items.first["item"])]
      next unless item_id
      next if offer_side_only_item_ids.include?(item_id)

      quantity = request_items.first["amount"].to_f
      next unless quantity.positive?

      crr_amount = extract_crr_amount(ad, quantity)
      next unless crr_amount&.positive?

      item_prices[item_id] << (crr_amount / quantity)
    end
  end

  averages = item_prices.each_with_object({}) do |(item_id, prices), hash|
    sorted = prices.compact.select { |price| price.finite? && price.positive? }.sort
    next if sorted.empty?

    computed_value = if upper_percentile_item_ids.include?(item_id)
      upper_percentile_value(sorted, 0.75)
    else
      trimmed = if sorted.length >= 5
        trim_count = [1, (sorted.length * 0.1).floor].max
        trimmed_slice = sorted[trim_count..-(trim_count + 1)]
        trimmed_slice.nil? || trimmed_slice.empty? ? sorted : trimmed_slice
      else
        sorted
      end

      trimmed.sum / trimmed.length
    end

    hash[item_id] = {
      "average_cRR" => computed_value,
      "sample_count" => sorted.length
    }
  end

  {
    "generated_at" => Time.now.utc.iso8601,
    "window_hours" => TRADE_AVERAGE_WINDOW_HOURS,
    "items" => averages
  }
end

def cached_payload(cache_entry, ttl)
  if cache_entry[:generated_at].nil? || (Time.now - cache_entry[:generated_at]) > ttl
    cache_entry[:payload] = yield
    cache_entry[:generated_at] = Time.now
  end

  cache_entry[:payload]
end

cache = {
  value_list: {
    generated_at: nil,
    payload: nil
  },
  trade_averages: {
    generated_at: nil,
    payload: nil
  }
}

server = WEBrick::HTTPServer.new(
  Port: PORT,
  BindAddress: BIND_ADDRESS,
  DocumentRoot: ROOT,
  AccessLog: [],
  Logger: WEBrick::Log.new($stderr, WEBrick::Log::INFO)
)

server.mount_proc "/health" do |_req, res|
  res.status = 200
  res["Content-Type"] = "application/json; charset=utf-8"
  res["Cache-Control"] = "no-store"
  res.body = JSON.generate({ status: "ok" })
end

server.mount_proc "/api/value-list" do |_req, res|
  begin
    value_list = cached_payload(cache[:value_list], VALUE_LIST_CACHE_SECONDS) do
      fetch_value_list_items
    end

    res.status = 200
    res["Content-Type"] = "application/json; charset=utf-8"
    res["Cache-Control"] = "no-store"
    res["Access-Control-Allow-Origin"] = "*"
    res.body = JSON.generate(value_list)
  rescue StandardError => error
    res.status = 500
    res["Content-Type"] = "application/json; charset=utf-8"
    res["Cache-Control"] = "no-store"
    res["Access-Control-Allow-Origin"] = "*"
    res.body = JSON.generate({ error: error.message })
  end
end

server.mount_proc "/api/live-trade-averages" do |_req, res|
  begin
    value_list = cached_payload(cache[:value_list], VALUE_LIST_CACHE_SECONDS) do
      fetch_value_list_items
    end
    trade_averages = cached_payload(cache[:trade_averages], TRADE_AVERAGE_CACHE_SECONDS) do
      build_trade_average_payload(value_list)
    end

    res.status = 200
    res["Content-Type"] = "application/json; charset=utf-8"
    res["Cache-Control"] = "no-store"
    res["Access-Control-Allow-Origin"] = "*"
    res.body = JSON.generate(trade_averages)
  rescue StandardError => error
    res.status = 500
    res["Content-Type"] = "application/json; charset=utf-8"
    res["Cache-Control"] = "no-store"
    res["Access-Control-Allow-Origin"] = "*"
    res.body = JSON.generate({ error: error.message })
  end
end

server.mount_proc "/render-upload.zip" do |_req, res|
  res.status = 404
  res["Content-Type"] = "text/plain; charset=utf-8"
  res["Cache-Control"] = "no-store"
  res.body = "Not found"
end

server.mount "/", WEBrick::HTTPServlet::FileHandler, ROOT

trap("INT") { server.shutdown }
trap("TERM") { server.shutdown }

puts "Serving Purple Document Hub from #{ROOT} on http://#{BIND_ADDRESS}:#{PORT}"
server.start
