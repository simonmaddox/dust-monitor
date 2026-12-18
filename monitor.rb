#!/usr/bin/env ruby
# monitor.rb — Hawcliffe Rd. air quality monitor.
# Spec: docs/superpowers/specs/2026-07-03-dust-air-quality-monitor-design.md
require 'net/http'
require 'json'
require 'csv'
require 'time'
require 'date'
require 'set'
require 'fileutils'

module Dust
  BASE = 'https://service.earthsense.co.uk'
  SLUG = 'LeicestershireCCPublic'
  PORTAL_URL = "https://portal.earthsense.co.uk/#{SLUG}"
  TARGET_ALIAS = /hawcliffe/i
  # All species archived from the API. Alerting (RULES.keys drives every digest
  # section) deliberately covers only PM2.5; the rest are stored for analysis:
  # NO2 (combustion tracer — alerting removed 10 Jul 2026 after CBC
  # Environmental Health advised the monitor's siting, inside the LCC highways
  # depot car park, doesn't meet NO2 deployment guidelines and its raw NO2
  # can't support air-quality conclusions), PM10 (coarse dust), PM1
  # (fine/combustion fraction), NO (fresh-exhaust tracer), O3 (suppressed by
  # fresh NO plumes).
  SPECIES = { 'NO2' => 'no2', 'particulatePM25' => 'pm25', 'particulatePM10' => 'pm10',
              'particulatePM1' => 'pm1', 'NO' => 'no', 'O3' => 'o3' }.freeze
  RULES = {
    'pm25' => { ratio: 1.5, diff: 5.0 }
    # 'no2' was { ratio: 2.5, diff: 30.0 } until 10 Jul 2026 — see SPECIES note.
  }.freeze
  # Limit values currently in force in the UK (Air Quality Standards Regulations
  # 2010, same numbers as EU 2008/50/EC). The EU's stricter 2030 values — NO2
  # hourly allowance 18 -> 3, NO2 annual 40 -> 20, PM2.5 annual 25 -> 10, plus
  # new daily limits (NO2 50, PM2.5 25, 18 exceedances each) — do NOT bind the
  # UK post-Brexit; England's own binding path is PM2.5 annual 12 by 2028 and
  # 10 by 2040 (Environmental Targets (England) Regs 2023), no NO2 tightening.
  # See README "What changes in 2030". Update these constants only if UK law
  # changes; the :daily machinery in Limits.check is built and tested for that.
  # Exception, 18 Dec 2026: PM2.5 :daily is the EU 2030 value, flagged
  # in_force: false. Since then only limit events open an issue, and the
  # in-force annual limit (25) sits far above Hawcliffe's ~7 µg/m³ annual mean,
  # so the daily value is the practical "real breach" signal. Its alerts say
  # it isn't UK law.
  # The 'no2' entry is dormant (only RULES.keys are alerted — see SPECIES note);
  # it stays here as the documented in-force values and keeps the limit
  # machinery tested against a species with an hourly rule.
  LIMITS = {
    'no2'  => { hourly: { limit: 200.0, allowed: 18 },
                annual: { limit: 40.0 } },
    'pm25' => { daily: { limit: 25.0, allowed: 18, in_force: false },
                annual: { limit: 25.0 } }
  }.freeze
  PLAUSIBLE_MAX = { 'no2' => 1000.0, 'pm25' => 500.0 }.freeze
  DAILY_MIN_HOURS = 18 # 75% data capture, per the directive
  ANNUAL_MIN_HOURS = 720
  PERSIST_HOURS = 2
  MIN_COMPARATORS = 2
  CONTEXT_HOURS = 6    # window context before the first reported day, for run continuity
  FETCH_MIN_HOURS = 42 # always refetch at least this far back (covers a digest day + margin)
  DIGEST_MAX_DAYS = 7  # cap on catch-up after outages
  ROOT = File.expand_path(__dir__)

  def self.slugify(name)
    name.downcase.gsub(/[^a-z0-9]+/, '_').gsub(/\A_+|_+\z/, '')
  end

  module Parser
    module_function

    def hourly_series(response)
      hourly = response.dig('data', 'Hourly average on the hour')
      return {} unless hourly
      out = SPECIES.keys.to_h { |sp| [sp, {}] }
      %w[slotA slotB].each do |slot_name|
        slot = hourly[slot_name]
        next unless slot
        times = slot.dig('dateTime', 'data')
        next unless times
        SPECIES.each_key do |sp|
          vals = slot.dig(sp, 'data')
          next unless vals
          times.zip(vals).each do |t, v|
            out[sp][normalize_hour(t)] = v.to_f unless v.nil?
          end
        end
      end
      out
    end

    def normalize_hour(iso)
      Time.parse(iso).utc.strftime('%Y-%m-%dT%H:00:00Z')
    end
  end

  module Rules
    module_function

    def qualifying_hours(target, others, ratio:, diff:)
      target.each_with_object(Set.new) do |(hour, tv), set|
        vals = others.map { |o| o[hour] }.compact
        next if vals.size < MIN_COMPARATORS
        mean = vals.sum / vals.size
        set << hour if tv >= ratio * mean && tv - mean >= diff
      end
    end
  end

  module Limits
    module_function

    def plausible(series, species)
      max = PLAUSIBLE_MAX.fetch(species)
      series.select { |_h, v| v >= 0 && v <= max }
    end

    def exceedance_hours(series, limit)
      series.select { |_h, v| v > limit }.keys.sort
    end

    def daily_means(series)
      out = {}
      series.group_by { |hour, _v| hour[0, 10] }.each do |day, pairs|
        next if pairs.size < DAILY_MIN_HOURS
        out[day] = pairs.map { |_h, v| v }.sum / pairs.size
      end
      out
    end

    def exceedance_days(daily_means, limit)
      daily_means.select { |_d, m| m > limit }.keys.sort
    end

    def annual_mean(series)
      vals = series.values
      return [nil, vals.size] if vals.size < ANNUAL_MIN_HOURS
      [vals.sum / vals.size, vals.size]
    end

    # Evaluate all EU limit checks for one species over a calendar year of data.
    # Returns [new_state, alerts]; alerts are [period, items, headline_value, ytd_count].
    def check(species, year_series, state, window_start:, today:, cfg: LIMITS.fetch(species))
      state = { 'hourly' => {}, 'daily' => {}, 'annual' => {} }.merge(state || {})
      series = plausible(year_series, species)
      alerts = []

      if cfg[:hourly]
        exc = exceedance_hours(series, cfg[:hourly][:limit])
        baseline = state['hourly']['last_alerted'] || window_start
        fresh = exc.select { |h| h > baseline }
        if fresh.any?
          peak = fresh.max_by { |h| series[h] }
          alerts << [:hourly, fresh, series[peak], exc.size]
          state['hourly'] = state['hourly'].merge('last_alerted' => exc.last)
        end
      end

      if cfg[:daily]
        means = daily_means(series)
        exc = exceedance_days(means, cfg[:daily][:limit]).select { |d| d < today.to_s }
        # first-alert baseline reaches back to the start of the report period,
        # so a catch-up digest after an outage still sees its earlier days
        baseline = state['daily']['last_alerted'] ||
                   [(today - 2).to_s, window_start[0, 10]].min
        fresh = exc.select { |d| d > baseline }
        if fresh.any?
          peak = fresh.max_by { |d| means[d] }
          alerts << [:daily, fresh, means[peak], exc.size]
          state['daily'] = state['daily'].merge('last_alerted' => exc.last)
        end
      end

      if cfg[:annual]
        mean, = annual_mean(series)
        if mean && mean > cfg[:annual][:limit] && state['annual']['alerted_year'] != today.year
          alerts << [:annual, [], mean, nil]
          state['annual'] = state['annual'].merge('alerted_year' => today.year)
        end
      end

      [state, alerts]
    end
  end

  module Episodes
    module_function

    # Maximal runs of adjacent qualifying hours with length >= PERSIST_HOURS.
    def runs(hours, qualifying)
      out = []
      current = nil
      hours.each do |h|
        unless qualifying.include?(h)
          current = nil
          next
        end
        if current && Time.parse(h) - Time.parse(current[:last]) == 3600
          current[:last] = h
          current[:len] += 1
        else
          current = { start: h, last: h, len: 1 }
          out << current
        end
      end
      out.select { |r| r[:len] >= PERSIST_HOURS }
    end

    def new_runs(hours, qualifying, since)
      runs(hours, qualifying).select { |r| since.nil? || r[:start] > since }
    end
  end

  class Archive
    def initialize(dir = File.join(ROOT, 'history'))
      @dir = dir
    end

    def append(rows)
      rows.group_by { |hour, _| hour[0, 4] }.each do |year, group|
        path = File.join(@dir, "#{year}.csv")
        cols = ['hour_utc']
        data = {}
        if File.exist?(path)
          table = CSV.read(path, headers: true)
          cols = table.headers
          table.each { |r| data[r['hour_utc']] = r.to_h }
        end
        group.each do |hour, values|
          row = data[hour] || { 'hour_utc' => hour }
          values.each do |col, val|
            cols << col unless cols.include?(col)
            row[col] = val
          end
          data[hour] = row
        end
        FileUtils.mkdir_p(@dir)
        CSV.open(path, 'w') do |csv|
          csv << cols
          data.keys.sort.each { |h| csv << cols.map { |c| data[h][c] } }
        end
      end
    end

    def last_hour
      files = Dir[File.join(@dir, '*.csv')].sort
      return nil if files.empty?
      CSV.read(files.last, headers: true).map { |r| r['hour_utc'] }.compact.max
    end

    def window(hours_back, end_hour)
      end_t = Time.parse(end_hour)
      wanted = (0...hours_back).map { |i| (end_t - i * 3600).strftime('%Y-%m-%dT%H:00:00Z') }.reverse
      rows = {}
      wanted.map { |h| h[0, 4] }.uniq.each do |year|
        path = File.join(@dir, "#{year}.csv")
        next unless File.exist?(path)
        CSV.read(path, headers: true).each { |r| rows[r['hour_utc']] = r.to_h }
      end
      hours = wanted.select { |h| rows.key?(h) }
      series = Hash.new { |h, k| h[k] = {} }
      hours.each do |h|
        rows[h].each do |col, val|
          series[col][h] = val.to_f unless col == 'hour_utc' || val.nil? || val == ''
        end
      end
      [hours, series]
    end

    def column_year(column, year)
      path = File.join(@dir, "#{year}.csv")
      return {} unless File.exist?(path)
      out = {}
      CSV.read(path, headers: true).each do |r|
        v = r[column]
        out[r['hour_utc']] = v.to_f unless v.nil? || v == ''
      end
      out
    end
  end

  module Alerts
    LABELS = { 'no2' => 'NO₂', 'pm25' => 'PM2.5' }.freeze
    module_function

    PERIOD_LABELS = { hourly: 'hourly', daily: 'daily', annual: 'annual' }.freeze

    def ordinal(n)
      return "#{n}th" if (11..13).cover?(n % 100)
      { 1 => "#{n}st", 2 => "#{n}nd", 3 => "#{n}rd" }.fetch(n % 10, "#{n}th")
    end

    def limit_title(species, period, value, count, allowed)
      limit = LIMITS[species][period][:limit]
      if period == :daily && LIMITS[species][:daily][:in_force] == false
        format('%s daily mean over %g µg/m³ at Hawcliffe Rd: %.0f µg/m³ — %s such day this year ' \
               '(EU 2030 daily limit, not in force in the UK; %d permitted)',
               LABELS[species], limit, value, ordinal(count), allowed)
      elsif period == :annual
        format('%s year-to-date mean over EU annual limit at Hawcliffe Rd: %.1f µg/m³ (limit %g)',
               LABELS[species], value, limit)
      else
        format('%s over EU %s limit at Hawcliffe Rd: %.0f µg/m³ (limit %g) — %s exceedance this year, %d permitted',
               LABELS[species], PERIOD_LABELS[period], value, limit, ordinal(count), allowed)
      end
    end

    def limit_body(species, period, items, count, allowed)
      lines = []
      case period
      when :hourly
        lines << "New exceedance hours at **Hawcliffe Rd., Mountsorrel** " \
                 "(#{LABELS[species]} > #{LIMITS[species][:hourly][:limit].to_i} µg/m³):"
        items.each { |h| lines << "- #{london(h)}" }
        lines << ''
        lines << "#{count} exceedance hours so far this year (#{allowed} permitted)."
      when :daily
        lines << "New exceedance days at **Hawcliffe Rd., Mountsorrel** " \
                 "(#{LABELS[species]} daily mean > #{LIMITS[species][:daily][:limit].to_i} µg/m³):"
        items.each { |d| lines << "- #{d}" }
        lines << ''
        lines << "#{count} exceedance days so far this year (#{allowed} permitted)."
      when :annual
        lines << "The calendar-year-to-date mean #{LABELS[species]} at " \
                 '**Hawcliffe Rd., Mountsorrel** is above the EU annual limit.'
      end
      lines << ''
      lines << '_Limits are the EU values currently in force (Directive 2008/50/EC, carried ' \
               'by the 2024/2881 recast until 2030 — see the README for what tightens then)._ ' \
               "[View the portal](#{PORTAL_URL})"
      lines.join("\n")
    end

    def pretty_day(day)
      Date.parse(day).strftime('%a %-d %b %Y')
    end

    def digest_title(from_day, to_day)
      range = from_day == to_day ? pretty_day(from_day) : "#{pretty_day(from_day)} to #{pretty_day(to_day)}"
      "Air quality digest — Hawcliffe Rd, #{range}"
    end

    def digest_body(episodes, limit_titles, problems, day_means, aliases)
      lines = []
      unless episodes.empty?
        lines << '## Elevated vs other stations'
        episodes.each do |e|
          ratio = e[:others_mean].positive? ? e[:peak] / e[:others_mean] : Float::INFINITY
          lines << format('- **%s** %s–%s%s: peak **%.1f µg/m³** vs %.1f across the other stations (%.1f×)',
                          LABELS[e[:species]], london(e[:start]), london(e[:last]),
                          e[:ongoing] ? ' (ongoing)' : '', e[:peak], e[:others_mean], ratio)
        end
        lines << ''
      end
      unless limit_titles.empty?
        lines << '## Over limits'
        limit_titles.each { |t| lines << "- #{t}" }
        lines << ''
        lines << '_Annual and hourly limits are the values in force in the UK (Air Quality Standards ' \
                 'Regulations 2010, same as EU 2008/50/EC). The PM2.5 daily limit is the EU 2030 value, ' \
                 'not in force in the UK; it is used here as an early warning. Sensor readings are ' \
                 'indicative, not reference-grade._'
        lines << ''
      end
      unless problems.empty?
        lines << '## Data problems'
        problems.each { |p| lines << "- #{p}" }
        lines << ''
      end
      unless day_means.empty?
        lines << '## Daily means (µg/m³)'
        day_means.keys.sort.each do |day|
          lines << ''
          lines << "**#{pretty_day(day)}**"
          lines << ''
          lines << "| Station | #{RULES.keys.map { |sp| LABELS[sp] }.join(' | ')} |"
          lines << "|---#{'|---' * RULES.size}|"
          aliases.each do |id, name|
            m = day_means[day][id] || {}
            cells = RULES.keys.map { |sp| m[sp] ? m[sp].round(1) : '–' }
            lines << "| #{name} | #{cells.join(' | ')} |"
          end
        end
        lines << ''
      end
      lines << "[View the portal](#{PORTAL_URL})"
      lines.join("\n")
    end

    def london(hour)
      t = Time.parse(hour)
      t.getlocal(bst?(t) ? '+01:00' : '+00:00').strftime('%d %b %H:%M')
    end

    # BST: 01:00 UTC last Sunday of March -> 01:00 UTC last Sunday of October
    def bst?(t)
      t >= Time.utc(t.year, 3, last_sunday(t.year, 3), 1) &&
        t < Time.utc(t.year, 10, last_sunday(t.year, 10), 1)
    end

    def last_sunday(year, month)
      d = Date.new(year, month, -1)
      (d - d.wday).day
    end
  end

  class ApiClient
    def initialize(retry_delay: 5)
      @retry_delay = retry_delay
    end

    def self.filter_stations(raw)
      raw.select { |z| z['type'] == 0 && z['alias'] }
    end

    def token
      @token ||= begin
        auth = ["#{SLUG}:#{SLUG}"].pack('m0')
        get_json("#{BASE}/auth/api/authuser?auth=#{auth}").fetch('token')
      end
    end

    def stations
      self.class.filter_stations(get_json("#{BASE}/zephyr/api/v2/getzephyrs", bearer: token))
    end

    def measurements(z_number, from_time, to_time)
      from = from_time.utc.strftime('%Y%m%d%H%M')
      to = to_time.utc.strftime('%Y%m%d%H%M')
      get_json("#{BASE}/zephyr/api/v2/measurementdata/#{z_number}/#{from}/#{to}" \
               '/AB/1/MyAirLocation/production', bearer: token)
    end

    def get_json(url, bearer: nil)
      with_retry do
        uri = URI(url)
        req = Net::HTTP::Get.new(uri)
        req['Authorization'] = "Bearer #{bearer}" if bearer
        res = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, read_timeout: 180) do |http|
          http.request(req)
        end
        return {} if res.code == '240' # EarthSense: no data for the requested period
        raise "HTTP #{res.code} for #{url}" unless res.code == '200'
        JSON.parse(res.body)
      end
    end

    def with_retry
      attempts = 0
      begin
        yield
      rescue StandardError
        attempts += 1
        raise if attempts > 1
        sleep @retry_delay
        retry
      end
    end
  end

  class ConsoleNotifier
    def notify(title, body)
      puts "ALERT: #{title}\n#{body}"
    end
  end

  class GitHubIssueNotifier
    def initialize(token: ENV['GITHUB_TOKEN'], repo: ENV['GITHUB_REPOSITORY'], transport: nil)
      @token = token
      @repo = repo
      @transport = transport || method(:post)
    end

    def notify(title, body)
      uri = URI("https://api.github.com/repos/#{@repo}/issues")
      headers = { 'Authorization' => "Bearer #{@token}",
                  'Accept' => 'application/vnd.github+json',
                  'Content-Type' => 'application/json' }
      res = @transport.call(uri, headers, JSON.generate(title: title, body: body))
      raise "GitHub issue creation failed: HTTP #{res.code} #{res.body.to_s[0, 200]}" unless res.code == '201'
    end

    private

    def post(uri, headers, body)
      req = Net::HTTP::Post.new(uri, headers)
      req.body = body
      Net::HTTP.start(uri.hostname, uri.port, use_ssl: true) { |http| http.request(req) }
    end
  end

  class Monitor
    def initialize(client: ApiClient.new, archive: Archive.new, notifiers: nil,
                   dry_run: false, now: Time.now.utc, root: ROOT)
      @client = client
      @archive = archive
      @dry_run = dry_run
      @now = now
      @root = root
      @notifiers = notifiers ||
                   (dry_run ? [ConsoleNotifier.new] : [ConsoleNotifier.new, GitHubIssueNotifier.new])
    end

    def run
      stations = @client.stations
      target = stations.find { |z| z['alias'] =~ TARGET_ALIAS }
      raise 'No Hawcliffe station found in portal station list' unless target
      @registry = station_registry(stations)
      write_json('stations.json', @registry) unless @dry_run

      each_month_chunk(fetch_start, @now) do |c_from, c_to|
        stations.each { |z| @archive.append(rows_for(z, c_from, c_to)) }
      end
      digest(target, stations - [target])
    end

    def backfill
      stations = @client.stations
      @registry = station_registry(stations)
      write_json('stations.json', @registry)
      starts = stations.to_h do |z|
        t = Time.parse("#{z['locationStartTimeDate']} UTC")
        [z['zNumber'], Time.utc(t.year, t.month, 1)]
      end
      each_month_chunk(starts.values.min, @now) do |c_from, c_to|
        stations.each do |z|
          next if c_to <= starts[z['zNumber']]
          @archive.append(rows_for(z, c_from, c_to))
        end
        puts "backfilled #{c_from.strftime('%Y-%m')}"
      end
    end

    # One-off: rewrite history CSV headers from no2_<id> to no2_<slug>.
    def migrate_columns
      @registry = station_registry([])
      write_json('stations.json', @registry)
      Dir[File.join(@root, 'history', '*.csv')].sort.each do |path|
        rows = CSV.read(path)
        rows[0] = rows[0].map do |c|
          m = c.match(/\A(no2|pm25)_(\d+)\z/)
          if m && @registry[m[2]]
            "#{m[1]}_#{@registry[m[2]]['slug']}"
          else
            warn "unknown station id in #{File.basename(path)}: #{c}" if m
            c
          end
        end
        CSV.open(path, 'w') { |csv| rows.each { |r| csv << r } }
        puts "migrated #{File.basename(path)}"
      end
    end

    private

    # id => {'alias','slug'}; slugs are assigned once and pinned in stations.json
    def station_registry(stations)
      path = File.join(@root, 'stations.json')
      reg = {}
      if File.exist?(path)
        JSON.parse(File.read(path)).each do |id, v|
          reg[id] = v.is_a?(Hash) ? v : { 'alias' => v, 'slug' => Dust.slugify(v) }
        end
      end
      stations.each do |z|
        id = z['zNumber'].to_s
        if reg[id]
          reg[id] = reg[id].merge('alias' => z['alias'])
        else
          slug = Dust.slugify(z['alias'])
          slug = "#{slug}_#{id}" if reg.values.any? { |v| v['slug'] == slug }
          reg[id] = { 'alias' => z['alias'], 'slug' => slug }
        end
      end
      reg
    end

    def col(species, z_or_id)
      id = z_or_id.is_a?(Hash) ? z_or_id['zNumber'].to_s : z_or_id.to_s
      "#{species}_#{@registry.fetch(id).fetch('slug')}"
    end

    def fetch_start
      lookback = @now - FETCH_MIN_HOURS * 3600
      last = @archive.last_hour
      last ? [Time.parse(last) + 3600, lookback].min : lookback
    end

    def each_month_chunk(from, to)
      while from < to
        month_end = Time.utc(from.year + (from.month == 12 ? 1 : 0), from.month % 12 + 1, 1)
        c_to = [month_end, to].min
        yield from, c_to
        from = c_to
      end
    end

    def rows_for(station, from, to)
      series = Parser.hourly_series(@client.measurements(station['zNumber'], from, to))
      cutoff = @now.strftime('%Y-%m-%dT%H:00:00Z')
      rows = Hash.new { |h, k| h[k] = {} }
      series.each do |sp, by_hour|
        by_hour.each do |hour, val|
          rows[hour][col(SPECIES[sp], station)] = val if hour < cutoff
        end
      end
      rows
    end

    def digest(target, others)
      state = load_state
      today = @now.to_date
      to_day = today - 1
      from_day = state['last_digest_day'] ? Date.parse(state['last_digest_day']) + 1 : to_day
      from_day = to_day - (DIGEST_MAX_DAYS - 1) if to_day - from_day >= DIGEST_MAX_DAYS
      if from_day > to_day
        puts "digest: #{to_day} already digested, nothing to report"
        return
      end

      end_hour = (@now - 3600).strftime('%Y-%m-%dT%H:00:00Z')
      window_start_t = Time.utc(from_day.year, from_day.month, from_day.day) - CONTEXT_HOURS * 3600
      hours_back = ((Time.parse(end_hour) - window_start_t) / 3600).to_i + 1
      hours, series = @archive.window(hours_back, end_hour)
      report_days = (from_day..to_day).map(&:to_s)

      episodes = []
      RULES.each do |species, rule|
        tseries = Limits.plausible(series[col(species, target)] || {}, species)
        oseries = others.map { |z| Limits.plausible(series[col(species, z)] || {}, species) }
        qualifying = Rules.qualifying_hours(tseries, oseries,
                                            ratio: rule[:ratio], diff: rule[:diff])
        since = (state[species] || {})['since']
        Episodes.new_runs(hours, qualifying, since).each do |r|
          run_hours = hours.select { |h| h >= r[:start] && h <= r[:last] }
          peak = run_hours.max_by { |h| tseries[h] || 0.0 }
          vals = oseries.map { |o| o[peak] }.compact
          episodes << { species: species, start: r[:start], last: r[:last],
                        ongoing: r[:last] == hours.last,
                        peak: tseries[peak],
                        others_mean: vals.empty? ? 0.0 : vals.sum / vals.size }
          since = [since, r[:start]].compact.max
        end
        state[species] = { 'since' => since }
      end

      limit_titles = []
      limits_state = state['limits'] || {}
      RULES.each_key do |species|
        year_series = @archive.column_year(col(species, target), @now.year)
        new_ls, limit_alerts = Limits.check(species, year_series, limits_state[species],
                                            window_start: window_start_t.strftime('%Y-%m-%dT%H:00:00Z'),
                                            today: today)
        limit_alerts.each do |period, _items, value, count|
          limit_titles << Alerts.limit_title(species, period, value, count,
                                             LIMITS[species][period][:allowed])
        end
        limits_state[species] = new_ls
      end
      state['limits'] = limits_state

      problems = []
      day_means = {}
      target_id = target['zNumber'].to_s
      report_days.each do |day|
        day_means[day] = {}
        ([target] + others).each do |z|
          id = z['zNumber'].to_s
          means = {}
          RULES.each_key do |species|
            raw_day = (series[col(species, z)] || {}).select { |h, _| h[0, 10] == day }
            good = Limits.plausible(raw_day, species)
            means[species] = good.empty? ? nil : good.values.sum / good.size
            if id == target_id
              dropped = raw_day.size - good.size
              problems << "#{day}: #{dropped} implausible #{Alerts::LABELS[species]} reading(s) filtered" if dropped.positive?
              problems << "#{day}: only #{good.size}/24 hourly #{Alerts::LABELS[species]} values reported" if good.size < DAILY_MIN_HOURS
            end
          end
          day_means[day][id] = means
        end
      end

      # Only limit breaches open an issue (18 Dec 2026). Episodes and data
      # problems are still evaluated, deduped via state, logged, and included
      # as context when a breach digest is posted.
      noteworthy = limit_titles.any?
      puts "digest #{from_day}..#{to_day}: #{episodes.size} episode(s), " \
           "#{limit_titles.size} limit event(s), #{problems.size} data problem(s)"
      if noteworthy
        title = Alerts.digest_title(from_day.to_s, to_day.to_s)
        aliases = ([target] + others).to_h { |z| [z['zNumber'].to_s, z['alias']] }
        body = Alerts.digest_body(episodes, limit_titles, problems, day_means, aliases)
        if @dry_run
          puts "dry-run digest: #{title}\n#{body}"
        else
          @notifiers.each { |n| n.notify(title, body) }
        end
      end
      state['last_digest_day'] = to_day.to_s
      if @dry_run
        puts "dry-run: state not written: #{JSON.generate(state)}"
      else
        write_json('state.json', state)
      end
    end

    def load_state
      path = File.join(@root, 'state.json')
      raw = File.exist?(path) ? JSON.parse(File.read(path)) : {}
      state = RULES.keys.to_h { |sp| [sp, { 'since' => (raw[sp] || {})['since'] }] }
      state['limits'] = raw['limits'] || {}
      state['last_digest_day'] = raw['last_digest_day']
      state
    rescue JSON::ParserError
      RULES.keys.to_h { |sp| [sp, { 'since' => nil }] }.merge('limits' => {}, 'last_digest_day' => nil)
    end

    def write_json(name, obj)
      File.write(File.join(@root, name), JSON.pretty_generate(obj) + "\n")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  mode = (ARGV - ['--dry-run']).first || 'run'
  case mode
  when 'run'
    Dust::Monitor.new(dry_run: ARGV.include?('--dry-run')).run
  when 'backfill'
    Dust::Monitor.new.backfill
  when 'migrate-columns'
    Dust::Monitor.new(client: nil).migrate_columns
  else
    abort 'usage: ruby monitor.rb [run [--dry-run] | backfill | migrate-columns]'
  end
end
