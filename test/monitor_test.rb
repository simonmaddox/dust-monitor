require 'minitest/autorun'
require 'tmpdir'
require_relative '../monitor'

class ParserTest < Minitest::Test
  def response(slot_a, slot_b)
    slot = lambda do |vals|
      return nil unless vals
      { 'dateTime' => { 'data' => vals.keys },
        'NO2' => { 'data' => vals.values },
        'particulatePM25' => { 'data' => vals.values.map { |v| v && v / 10.0 } } }
    end
    { 'data' => { 'Hourly average on the hour' =>
        { 'slotA' => slot.call(slot_a), 'slotB' => slot.call(slot_b) } } }
  end

  def test_merges_slots_and_skips_nils
    series = Dust::Parser.hourly_series(response(
      { '2026-07-03T06:00:00+00:00' => 10.0, '2026-07-03T07:00:00+00:00' => nil },
      { '2026-07-03T07:00:00+00:00' => 20.0 }
    ))
    assert_equal({ '2026-07-03T06:00:00Z' => 10.0, '2026-07-03T07:00:00Z' => 20.0 }, series['NO2'])
    assert_equal 2.0, series['particulatePM25']['2026-07-03T07:00:00Z']
  end

  def test_slot_b_wins_when_both_present
    series = Dust::Parser.hourly_series(response(
      { '2026-07-03T06:00:00+00:00' => 10.0 }, { '2026-07-03T06:00:00+00:00' => 30.0 }
    ))
    assert_equal 30.0, series['NO2']['2026-07-03T06:00:00Z']
  end

  def test_empty_response
    assert_equal({}, Dust::Parser.hourly_series({}))
  end
end

class RulesTest < Minitest::Test
  H1, H2 = '2026-07-03T06:00:00Z', '2026-07-03T07:00:00Z'

  def test_qualifies_on_ratio_and_diff
    q = Dust::Rules.qualifying_hours({ H1 => 100.0 }, [{ H1 => 20.0 }, { H1 => 20.0 }],
                                     ratio: 2.5, diff: 30.0)
    assert_includes q, H1
  end

  def test_ratio_alone_insufficient
    # 10 vs mean 2: ratio 5x but diff only 8 < 30
    q = Dust::Rules.qualifying_hours({ H1 => 10.0 }, [{ H1 => 2.0 }, { H1 => 2.0 }],
                                     ratio: 2.5, diff: 30.0)
    assert_empty q
  end

  def test_diff_alone_insufficient
    # 130 vs mean 100: diff 30 but ratio 1.3 < 2.5
    q = Dust::Rules.qualifying_hours({ H1 => 130.0 }, [{ H1 => 100.0 }, { H1 => 100.0 }],
                                     ratio: 2.5, diff: 30.0)
    assert_empty q
  end

  def test_needs_two_comparators
    q = Dust::Rules.qualifying_hours({ H1 => 100.0, H2 => 100.0 },
                                     [{ H1 => 20.0 }, { H1 => 20.0, H2 => 20.0 }],
                                     ratio: 2.5, diff: 30.0)
    assert_includes q, H1
    refute_includes q, H2
  end
end

class ArchiveTest < Minitest::Test
  def test_append_window_last_hour_roundtrip
    Dir.mktmpdir do |dir|
      a = Dust::Archive.new(dir)
      a.append('2026-07-03T06:00:00Z' => { 'no2_682' => 10.0, 'no2_856' => 5.0 })
      a.append('2026-07-03T07:00:00Z' => { 'no2_682' => 20.0, 'pm25_682' => 3.0 }) # new column
      a.append('2026-07-03T06:00:00Z' => { 'no2_682' => 11.0 }) # idempotent overwrite

      assert_equal '2026-07-03T07:00:00Z', a.last_hour
      hours, series = a.window(12, '2026-07-03T07:00:00Z')
      assert_equal ['2026-07-03T06:00:00Z', '2026-07-03T07:00:00Z'], hours
      assert_equal 11.0, series['no2_682']['2026-07-03T06:00:00Z']
      assert_equal 20.0, series['no2_682']['2026-07-03T07:00:00Z']
      assert_equal 5.0,  series['no2_856']['2026-07-03T06:00:00Z']
      assert_nil series['no2_856']['2026-07-03T07:00:00Z']
      assert_equal ['2026.csv'], Dir.children(dir).sort
    end
  end

  def test_window_spans_year_boundary
    Dir.mktmpdir do |dir|
      a = Dust::Archive.new(dir)
      a.append('2025-12-31T23:00:00Z' => { 'no2_682' => 1.0 },
               '2026-01-01T00:00:00Z' => { 'no2_682' => 2.0 })
      assert_equal ['2025.csv', '2026.csv'], Dir.children(dir).sort
      hours, series = a.window(4, '2026-01-01T00:00:00Z')
      assert_equal ['2025-12-31T23:00:00Z', '2026-01-01T00:00:00Z'], hours
      assert_equal 1.0, series['no2_682']['2025-12-31T23:00:00Z']
    end
  end

  def test_empty_archive
    Dir.mktmpdir do |dir|
      a = Dust::Archive.new(dir)
      assert_nil a.last_hour
      hours, series = a.window(6, '2026-07-03T07:00:00Z')
      assert_empty hours
      assert_empty series.to_h
    end
  end
end

class AlertsTest < Minitest::Test
  def test_bst_boundaries
    assert Dust::Alerts.bst?(Time.utc(2026, 7, 3, 12))        # midsummer
    refute Dust::Alerts.bst?(Time.utc(2026, 1, 15, 12))       # winter
    refute Dust::Alerts.bst?(Time.utc(2026, 3, 29, 0, 30))    # before 01:00 UTC last Sun of March
    assert Dust::Alerts.bst?(Time.utc(2026, 3, 29, 1, 30))    # after switch
    assert Dust::Alerts.bst?(Time.utc(2026, 10, 25, 0, 30))   # before 01:00 UTC last Sun of Oct
    refute Dust::Alerts.bst?(Time.utc(2026, 10, 25, 1, 30))   # after switch back
  end

  def test_london_rendering
    assert_equal '03 Jul 13:00', Dust::Alerts.london('2026-07-03T12:00:00Z')
    assert_equal '15 Jan 12:00', Dust::Alerts.london('2026-01-15T12:00:00Z')
  end

end

class ApiClientTest < Minitest::Test
  def test_with_retry_retries_once_then_raises
    client = Dust::ApiClient.new(retry_delay: 0)
    calls = 0
    result = client.with_retry { calls += 1; raise 'boom' if calls == 1; :ok }
    assert_equal :ok, result
    assert_equal 2, calls

    calls = 0
    assert_raises(RuntimeError) { client.with_retry { calls += 1; raise 'boom' } }
    assert_equal 2, calls
  end

  def test_station_filter
    raw = [{ 'zNumber' => 682, 'type' => 0, 'alias' => 'Hawcliffe Rd., Mountsorrel' },
           { 'zNumber' => 967, 'type' => 0, 'alias' => nil },
           { 'zNumber' => 999, 'type' => 100, 'alias' => 'Virtual' }]
    assert_equal [682], Dust::ApiClient.filter_stations(raw).map { |z| z['zNumber'] }
  end
end

class NotifierTest < Minitest::Test
  FakeResponse = Struct.new(:code, :body)

  def test_github_notifier_posts_issue
    captured = nil
    transport = lambda do |uri, headers, body|
      captured = [uri.to_s, headers['Authorization'], JSON.parse(body)]
      FakeResponse.new('201', '{}')
    end
    n = Dust::GitHubIssueNotifier.new(token: 'tok', repo: 'simon/dust', transport: transport)
    n.notify('the title', 'the body')
    assert_equal ['https://api.github.com/repos/simon/dust/issues', 'Bearer tok',
                  { 'title' => 'the title', 'body' => 'the body' }], captured
  end

  def test_github_notifier_raises_on_failure
    n = Dust::GitHubIssueNotifier.new(token: 'tok', repo: 'simon/dust',
                                      transport: ->(*) { FakeResponse.new('403', 'nope') })
    assert_raises(RuntimeError) { n.notify('t', 'b') }
  end

  def test_console_notifier_prints
    out, = capture_io { Dust::ConsoleNotifier.new.notify('t', 'b') }
    assert_includes out, 'ALERT: t'
    assert_includes out, 'b'
  end
end

class FakeClient
  attr_reader :calls
  def initialize(stations, series_by_station)
    @stations = stations
    @series = series_by_station
    @calls = []
  end

  def stations
    @stations
  end

  def measurements(z, from, to)
    @calls << [z, from, to]
    slot_vals = @series.fetch(z, {})
    { 'data' => { 'Hourly average on the hour' => { 'slotB' => {
      'dateTime' => { 'data' => slot_vals.keys },
      'NO2' => { 'data' => slot_vals.values.map { |v| v[0] } },
      'particulatePM25' => { 'data' => slot_vals.values.map { |v| v[1] } }
    } } } }
  end
end

class Collector
  attr_reader :alerts
  def initialize
    @alerts = []
  end

  def notify(title, body)
    @alerts << [title, body]
  end
end

class MonitorTest < Minitest::Test
  NOW = Time.utc(2026, 6, 24, 6, 15) # digest morning, covering 23 June
  STATIONS = [
    { 'zNumber' => 682, 'alias' => 'Hawcliffe Rd., Mountsorrel', 'locationStartTimeDate' => '2022-06-28 15:12:29' },
    { 'zNumber' => 856, 'alias' => 'Ashby Rd., Loughborough',    'locationStartTimeDate' => '2022-06-28 15:12:29' },
    { 'zNumber' => 616, 'alias' => 'Whetstone Way, Whetstone',   'locationStartTimeDate' => '2022-06-28 15:12:29' }
  ].freeze

  # Replay of the real 23 June 2026 NO2 spike: Hawcliffe ramps to 210/235 µg/m³
  # while the others sit near 70. Since 10 Jul 2026 (CBC EH advice: the monitor's
  # siting cannot support NO2 conclusions) this must NOT produce NO2 alert
  # sections — but the NO2 data must still be archived.
  def spike_series
    hours = (10..20).map { |h| format('2026-06-23T%02d:00:00+00:00', h) }
    haw   = [20, 25, 30, 28, 26, 30, 35, 60, 210.5, 235.6, 180]
    other = [22, 24, 28, 27, 25, 28, 30, 45, 68.8, 77.4, 70]
    { 682 => hours.zip(haw).to_h { |(t, v)| [t, [v.to_f, 3.0]] },
      856 => hours.zip(other).to_h { |(t, v)| [t, [v.to_f, 3.1]] },
      616 => hours.zip(other).to_h { |(t, v)| [t, [v.to_f, 2.9]] } }
  end

  # PM2.5 elevation at Hawcliffe (12 vs ~3 across the others, ratio and diff both
  # over threshold for 3 consecutive hours) — must still alert.
  def pm25_spike_series
    hours = (10..20).map { |h| format('2026-06-23T%02d:00:00+00:00', h) }
    haw   = [3.0, 3.0, 3.0, 3.0, 3.0, 3.0, 3.0, 3.0, 12.0, 14.5, 12.0]
    { 682 => hours.zip(haw).to_h { |(t, v)| [t, [15.0, v]] },
      856 => hours.to_h { |t| [t, [15.0, 3.1]] },
      616 => hours.to_h { |t| [t, [15.0, 2.9]] } }
  end

  def run_monitor(dir, collector, series = spike_series)
    monitor = Dust::Monitor.new(client: FakeClient.new(STATIONS, series),
                                archive: Dust::Archive.new(File.join(dir, 'history')),
                                notifiers: [collector], now: NOW, root: dir)
    capture_io { monitor.run }
    monitor
  end

  def test_no2_spike_day_produces_no_alert_sections
    Dir.mktmpdir do |dir|
      collector = Collector.new
      run_monitor(dir, collector)
      # fixture day has only 11/24 PM2.5 hours (a data problem) and no PM2.5
      # breach: since 18 Dec 2026 only limit breaches open an issue
      assert_empty collector.alerts

      state = JSON.parse(File.read(File.join(dir, 'state.json')))
      assert_nil state['no2']
      assert state.key?('pm25')
      assert_equal '2026-06-23', state['last_digest_day']
      assert_nil (state['limits'] || {})['no2']

      stations = JSON.parse(File.read(File.join(dir, 'stations.json')))
      assert_equal({ 'alias' => 'Hawcliffe Rd., Mountsorrel', 'slug' => 'hawcliffe_rd_mountsorrel' },
                   stations['682'])
      # archiving of the NO2 channel continues — analysis still needs the tracer
      header = File.open(File.join(dir, 'history', '2026.csv'), &:readline)
      assert_includes header, 'no2_hawcliffe_rd_mountsorrel'
      refute_includes header, 'no2_682'
      row = File.readlines(File.join(dir, 'history', '2026.csv')).grep(/T19:00:00Z/).first
      assert_includes row, '235.6'

      # second run the same morning: already digested, nothing new
      run_monitor(dir, collector)
      assert_empty collector.alerts
    end
  end

  def test_pm25_elevation_without_breach_posts_nothing_but_advances_state
    Dir.mktmpdir do |dir|
      collector = Collector.new
      run_monitor(dir, collector, pm25_spike_series)
      assert_empty collector.alerts
      state = JSON.parse(File.read(File.join(dir, 'state.json')))
      assert_equal '2026-06-23T18:00:00Z', state['pm25']['since']
    end
  end

  def test_quiet_day_posts_nothing_but_advances_state
    Dir.mktmpdir do |dir|
      collector = Collector.new
      hours = (0..23).map { |h| format('2026-06-23T%02d:00:00+00:00', h) }
      series = { 682 => hours.to_h { |t| [t, [10.0, 3.0]] },
                 856 => hours.to_h { |t| [t, [11.0, 3.1]] },
                 616 => hours.to_h { |t| [t, [9.0, 2.9]] } }
      monitor = Dust::Monitor.new(client: FakeClient.new(STATIONS, series),
                                  archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [collector], now: NOW, root: dir)
      capture_io { monitor.run }
      assert_empty collector.alerts
      state = JSON.parse(File.read(File.join(dir, 'state.json')))
      assert_equal '2026-06-23', state['last_digest_day']
    end
  end

  def test_implausible_readings_reported_as_data_problem_not_elevation
    Dir.mktmpdir do |dir|
      collector = Collector.new
      hours = (0..23).map { |h| format('2026-06-23T%02d:00:00+00:00', h) }
      series = { 682 => hours.to_h { |t| [t, [10.0, 2600.0]] },   # broken PM2.5 sensor all day
                 856 => hours.to_h { |t| [t, [10.0, 3.0]] },
                 616 => hours.to_h { |t| [t, [10.0, 3.0]] } }
      monitor = Dust::Monitor.new(client: FakeClient.new(STATIONS, series),
                                  archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [collector], now: NOW, root: dir)
      out, = capture_io { monitor.run }
      assert_empty collector.alerts # a data problem alone doesn't open an issue
      assert_includes out, '0 episode(s), 0 limit event(s), 2 data problem(s)'
    end
  end

  def test_daily_mean_over_25_opens_issue_with_context
    Dir.mktmpdir do |dir|
      collector = Collector.new
      hours = (0..23).map { |h| format('2026-06-23T%02d:00:00+00:00', h) }
      haw = hours.each_with_index.to_h { |t, i| [t, [10.0, i < 20 ? 30.0 : 18.0]] } # mean 28.0
      series = { 682 => haw,
                 856 => hours.to_h { |t| [t, [10.0, 26.0]] }, # regional: no elevation episode
                 616 => hours.to_h { |t| [t, [10.0, 24.0]] } }
      monitor = Dust::Monitor.new(client: FakeClient.new(STATIONS, series),
                                  archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [collector], now: NOW, root: dir)
      capture_io { monitor.run }
      assert_equal 1, collector.alerts.size
      title, body = collector.alerts.first
      assert_equal 'Air quality digest — Hawcliffe Rd, Tue 23 Jun 2026', title
      assert_includes body, '## Over limits'
      assert_includes body, 'PM2.5 daily mean over 25 µg/m³ at Hawcliffe Rd: 28 µg/m³'
      assert_includes body, '| Hawcliffe Rd., Mountsorrel | 28.0 |'
      state = JSON.parse(File.read(File.join(dir, 'state.json')))
      assert_equal '2026-06-23', state['limits']['pm25']['daily']['last_alerted']

      Dust::Monitor.new(client: FakeClient.new(STATIONS, series),
                        archive: Dust::Archive.new(File.join(dir, 'history')),
                        notifiers: [collector], now: NOW + 86_400, root: dir).tap { |m| capture_io { m.run } }
      assert_equal 1, collector.alerts.size # not re-reported next day
    end
  end

  def test_dry_run_writes_nothing
    Dir.mktmpdir do |dir|
      collector = Collector.new
      monitor = Dust::Monitor.new(client: FakeClient.new(STATIONS, spike_series),
                                  archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [collector], dry_run: true, now: NOW, root: dir)
      capture_io { monitor.run }
      assert_empty collector.alerts
      refute File.exist?(File.join(dir, 'state.json'))
      refute File.exist?(File.join(dir, 'stations.json'))
    end
  end

  def test_backfill_walks_months_from_install_date
    Dir.mktmpdir do |dir|
      client = FakeClient.new(STATIONS, spike_series)
      monitor = Dust::Monitor.new(client: client, archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [], now: Time.utc(2022, 8, 15), root: dir)
      capture_io { monitor.backfill }
      # 2022-06, 2022-07, 2022-08 for each of 3 stations
      assert_equal 9, client.calls.size
      assert_equal Time.utc(2022, 6, 1), client.calls.first[1]
    end
  end

  def test_backfill_skips_months_before_each_stations_install
    Dir.mktmpdir do |dir|
      stations = [STATIONS[0],
                  STATIONS[1].merge('locationStartTimeDate' => '2022-08-02 09:00:00')]
      client = FakeClient.new(stations, spike_series)
      monitor = Dust::Monitor.new(client: client, archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [], now: Time.utc(2022, 8, 15), root: dir)
      capture_io { monitor.backfill }
      # 682 fetched for Jun/Jul/Aug; 856 only for Aug
      assert_equal 4, client.calls.size
      assert_equal [682, 682, 682, 856], client.calls.map(&:first).sort
      assert_equal Time.utc(2022, 8, 1), client.calls.find { |c| c[0] == 856 }[1]
    end
  end

  def test_run_fails_without_hawcliffe
    Dir.mktmpdir do |dir|
      monitor = Dust::Monitor.new(client: FakeClient.new([STATIONS[1]], {}),
                                  archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [], now: NOW, root: dir)
      assert_raises(RuntimeError) { capture_io { monitor.run } }
    end
  end

  def test_legacy_stations_json_upgraded_and_slugs_pinned
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'stations.json'),
                 JSON.generate('682' => 'Old Hawcliffe Name', '999' => { 'alias' => 'Gone', 'slug' => 'gone' }))
      collector = Collector.new
      run_monitor(dir, collector)
      reg = JSON.parse(File.read(File.join(dir, 'stations.json')))
      # legacy string entry upgraded; slug pinned from the OLD alias, new alias recorded
      assert_equal 'old_hawcliffe_name', reg['682']['slug']
      assert_equal 'Hawcliffe Rd., Mountsorrel', reg['682']['alias']
      assert_equal 'gone', reg['999']['slug'] # absent stations keep their entry
    end
  end

  def test_slug_collision_gets_id_suffix
    Dir.mktmpdir do |dir|
      stations = [STATIONS[0], STATIONS[1].merge('alias' => 'Hawcliffe Rd., Mountsorrel')]
      monitor = Dust::Monitor.new(client: FakeClient.new(stations, spike_series),
                                  archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [Collector.new], now: NOW, root: dir)
      capture_io { monitor.run }
      reg = JSON.parse(File.read(File.join(dir, 'stations.json')))
      slugs = reg.values.map { |v| v['slug'] }.sort
      assert_equal ['hawcliffe_rd_mountsorrel', 'hawcliffe_rd_mountsorrel_856'], slugs
    end
  end
end

class LimitsTest < Minitest::Test
  def h(day, hour)
    format('2026-07-%02dT%02d:00:00Z', day, hour)
  end

  def test_plausible_drops_garbage
    s = { h(1, 0) => 5.0, h(1, 1) => -1.0, h(1, 2) => 2600.0 }
    assert_equal({ h(1, 0) => 5.0 }, Dust::Limits.plausible(s, 'pm25'))
    assert_equal({ h(1, 0) => 5.0 }, Dust::Limits.plausible(s, 'no2')) # 2600 > 1000 dropped too
    assert_equal({ h(1, 0) => 600.0 }, Dust::Limits.plausible({ h(1, 0) => 600.0 }, 'no2')) # <1000 kept
  end

  def test_exceedance_hours
    s = { h(1, 8) => 210.0, h(1, 9) => 199.9, h(2, 8) => 250.0 }
    assert_equal [h(1, 8), h(2, 8)], Dust::Limits.exceedance_hours(s, 200.0)
  end

  def test_daily_means_require_coverage
    full = (0..23).to_h { |i| [h(1, i), 60.0] }          # complete day, mean 60
    sparse = (0..10).to_h { |i| [h(2, i), 60.0] }        # only 11 hours
    means = Dust::Limits.daily_means(full.merge(sparse))
    assert_equal({ '2026-07-01' => 60.0 }, means)
    assert_equal ['2026-07-01'], Dust::Limits.exceedance_days(means, 50.0)
    assert_equal [], Dust::Limits.exceedance_days(means, 60.0) # not strictly greater
  end

  def test_annual_mean_gate
    few = (0..100).to_h { |i| [h(1 + i / 24, i % 24), 30.0] }
    mean, _count = Dust::Limits.annual_mean(few)
    assert_nil mean
    many = (0..999).to_h { |i| [format('2026-%02d-%02dT%02d:00:00Z', 1 + i / 480, 1 + (i / 24) % 20, i % 24), 30.0] }
    mean, count = Dust::Limits.annual_mean(many)
    assert_in_delta 30.0, mean
    assert_operator count, :>=, 720
  end
end

class ArchiveYearTest < Minitest::Test
  def test_column_year
    Dir.mktmpdir do |dir|
      a = Dust::Archive.new(dir)
      a.append('2026-07-03T06:00:00Z' => { 'no2_682' => 10.0 },
               '2025-07-03T06:00:00Z' => { 'no2_682' => 9.0 })
      assert_equal({ '2026-07-03T06:00:00Z' => 10.0 }, a.column_year('no2_682', 2026))
      assert_equal({}, a.column_year('no2_682', 2024))
      assert_equal({}, a.column_year('pm25_682', 2026))
    end
  end
end

class LimitAlertsTest < Minitest::Test
  def test_ordinals
    assert_equal %w[1st 2nd 3rd 4th 11th 12th 13th 21st 22nd 23rd 101st],
                 [1, 2, 3, 4, 11, 12, 13, 21, 22, 23, 101].map { |n| Dust::Alerts.ordinal(n) }
  end

  def test_hourly_limit_title
    assert_equal 'NO₂ over EU hourly limit at Hawcliffe Rd: 236 µg/m³ (limit 200) — 19th exceedance this year, 18 permitted',
                 Dust::Alerts.limit_title('no2', :hourly, 235.58, 19, 18)
  end

  def test_daily_limit_title_flags_not_in_force
    assert_equal 'PM2.5 daily mean over 25 µg/m³ at Hawcliffe Rd: 31 µg/m³ — 3rd such day this year ' \
                 '(EU 2030 daily limit, not in force in the UK; 18 permitted)',
                 Dust::Alerts.limit_title('pm25', :daily, 31.2, 3, 18)
  end

  def test_annual_limit_title
    assert_equal 'PM2.5 year-to-date mean over EU annual limit at Hawcliffe Rd: 26.4 µg/m³ (limit 25)',
                 Dust::Alerts.limit_title('pm25', :annual, 26.41, nil, nil)
  end

  def test_limit_body
    body = Dust::Alerts.limit_body('no2', :hourly, ['2026-07-03T12:00:00Z'], 5, 18)
    assert_includes body, '03 Jul 13:00'
    assert_includes body, '5 exceedance hours so far this year (18 permitted)'
    assert_includes body, '2008/50/EC'
    assert_includes body, 'https://portal.earthsense.co.uk/LeicestershireCCPublic'
  end
end

class LimitsCheckTest < Minitest::Test
  W = '2026-07-03T00:00:00Z'
  TODAY = Date.new(2026, 7, 3)

  def test_new_hourly_exceedance_alerts_and_dedupes
    s = { '2026-06-23T19:00:00Z' => 235.6, '2026-07-03T09:00:00Z' => 250.0 }
    state, alerts = Dust::Limits.check('no2', s, nil, window_start: W, today: TODAY)
    assert_equal 1, alerts.size
    period, items, value, count = alerts.first
    assert_equal :hourly, period
    assert_equal ['2026-07-03T09:00:00Z'], items   # June exceedance predates baseline
    assert_in_delta 250.0, value
    assert_equal 2, count                          # but the YTD count includes June
    assert_equal '2026-07-03T09:00:00Z', state['hourly']['last_alerted']
    # second run: nothing new
    _, again = Dust::Limits.check('no2', s, state, window_start: W, today: TODAY)
    assert_empty again
  end

  def test_no_daily_check_under_current_limits
    day_hours = (0..23).to_h { |i| [format('2026-07-02T%02d:00:00Z', i), 60.0] } # mean 60, over the 2030 daily 50
    _, alerts = Dust::Limits.check('no2', day_hours, nil, window_start: W, today: TODAY)
    assert_nil alerts.find { |p, *_| p == :daily }
  end

  def test_daily_machinery_works_when_configured # dormant until the 2030 limits apply
    day_hours = (0..23).to_h { |i| [format('2026-07-02T%02d:00:00Z', i), 60.0] }
    today_hours = (0..9).to_h { |i| [format('2026-07-03T%02d:00:00Z', i), 60.0] } # incomplete day, ignored
    cfg = { daily: { limit: 50.0, allowed: 18 } }
    state, alerts = Dust::Limits.check('no2', day_hours.merge(today_hours), nil,
                                       window_start: W, today: TODAY, cfg: cfg)
    daily = alerts.find { |p, *_| p == :daily }
    refute_nil daily
    assert_equal ['2026-07-02'], daily[1]
    assert_equal '2026-07-02', state['daily']['last_alerted']
    _, again = Dust::Limits.check('no2', day_hours.merge(today_hours), state,
                                  window_start: W, today: TODAY, cfg: cfg)
    assert_nil again.find { |p, *_| p == :daily }
  end

  def test_daily_catch_up_after_outage_covers_report_period
    # digest catching up from 29 Jun (window starts 6h before) on 3 Jul
    day_hours = (0..23).to_h { |i| [format('2026-06-30T%02d:00:00Z', i), 60.0] }
    older = (0..23).to_h { |i| [format('2026-06-27T%02d:00:00Z', i), 60.0] } # before the period
    cfg = { daily: { limit: 50.0, allowed: 18 } }
    _, alerts = Dust::Limits.check('no2', day_hours.merge(older), nil,
                                   window_start: '2026-06-28T18:00:00Z', today: TODAY, cfg: cfg)
    daily = alerts.find { |p, *_| p == :daily }
    refute_nil daily
    assert_equal ['2026-06-30'], daily[1]
    assert_equal 2, daily[3] # YTD count still includes 27 Jun
  end

  def test_annual_crossing_alerts_once_per_year
    s = (0..999).to_h { |i| [format('2026-%02d-%02dT%02d:00:00Z', 1 + i / 480, 1 + (i / 24) % 20, i % 24), 45.0] }
    state, alerts = Dust::Limits.check('no2', s, nil, window_start: W, today: TODAY)
    annual = alerts.find { |p, *_| p == :annual }
    refute_nil annual
    assert_in_delta 45.0, annual[2]
    assert_equal 2026, state['annual']['alerted_year']
    _, again = Dust::Limits.check('no2', s, state, window_start: W, today: TODAY)
    assert_nil again.find { |p, *_| p == :annual }
  end

  def test_annual_mean_under_current_limit_no_alert
    s = (0..999).to_h { |i| [format('2026-%02d-%02dT%02d:00:00Z', 1 + i / 480, 1 + (i / 24) % 20, i % 24), 30.0] }
    _, alerts = Dust::Limits.check('no2', s, nil, window_start: W, today: TODAY)
    assert_nil alerts.find { |p, *_| p == :annual } # 30 breaches the 2030 limit (20) but not today's (40)
  end

  def test_no_pm25_hourly_check
    s = { '2026-07-03T09:00:00Z' => 400.0 } # over NO2 hourly limit but pm25 has no hourly rule
    _, alerts = Dust::Limits.check('pm25', s, nil, window_start: W, today: TODAY)
    assert_nil alerts.find { |p, *_| p == :hourly }
  end
end

class SlugTest < Minitest::Test
  def test_slugify
    assert_equal 'hawcliffe_rd_mountsorrel', Dust.slugify('Hawcliffe Rd., Mountsorrel')
    assert_equal 'test_site', Dust.slugify('(Test) Site!')
    assert_equal 'ashby_rd_loughborough', Dust.slugify('Ashby Rd., Loughborough')
  end
end

class MigrateColumnsTest < Minitest::Test
  def test_migrates_id_headers_to_slugs_idempotently
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'stations.json'),
                 JSON.generate('682' => 'Hawcliffe Rd., Mountsorrel'))
      FileUtils.mkdir_p(File.join(dir, 'history'))
      csv = File.join(dir, 'history', '2026.csv')
      File.write(csv, "hour_utc,no2_682,pm25_682\n2026-07-03T06:00:00Z,10.5,3.2\n")
      monitor = Dust::Monitor.new(client: nil, archive: Dust::Archive.new(File.join(dir, 'history')),
                                  notifiers: [], root: dir)
      capture_io { monitor.migrate_columns }
      content = File.read(csv)
      assert_includes content, 'hour_utc,no2_hawcliffe_rd_mountsorrel,pm25_hawcliffe_rd_mountsorrel'
      assert_includes content, '2026-07-03T06:00:00Z,10.5,3.2'
      reg = JSON.parse(File.read(File.join(dir, 'stations.json')))
      assert_equal 'hawcliffe_rd_mountsorrel', reg['682']['slug']
      capture_io { monitor.migrate_columns } # idempotent
      assert_equal content, File.read(csv)
    end
  end
end

class RunsTest < Minitest::Test
  def hours(n, from: Time.utc(2026, 7, 3, 0))
    (0...n).map { |i| (from + i * 3600).strftime('%Y-%m-%dT%H:00:00Z') }
  end

  def test_detects_runs_of_two_or_more
    w = hours(12)
    runs = Dust::Episodes.runs(w, Set[w[3], w[4], w[5], w[8]])
    assert_equal [{ start: w[3], last: w[5], len: 3 }], runs
  end

  def test_ignores_isolated_hours
    w = hours(12)
    assert_empty Dust::Episodes.runs(w, Set[w[2], w[6]])
  end

  def test_non_adjacent_qualifying_hours_split
    w = hours(12)
    runs = Dust::Episodes.runs(w, Set[w[1], w[2], w[7], w[8], w[9]])
    assert_equal [w[1], w[7]], runs.map { |r| r[:start] }
  end

  def test_new_runs_since_dedupe
    w = hours(12)
    q = Set[w[1], w[2], w[7], w[8]]
    assert_equal [w[1], w[7]], Dust::Episodes.new_runs(w, q, nil).map { |r| r[:start] }
    assert_equal [w[7]], Dust::Episodes.new_runs(w, q, w[1]).map { |r| r[:start] }
    assert_empty Dust::Episodes.new_runs(w, q, w[7])
  end
end

class DigestFormatTest < Minitest::Test
  def test_titles
    assert_equal 'Air quality digest — Hawcliffe Rd, Fri 3 Jul 2026',
                 Dust::Alerts.digest_title('2026-07-03', '2026-07-03')
    assert_equal 'Air quality digest — Hawcliffe Rd, Mon 29 Jun 2026 to Fri 3 Jul 2026',
                 Dust::Alerts.digest_title('2026-06-29', '2026-07-03')
  end

  def test_body_sections
    episodes = [{ species: 'pm25', start: '2026-06-23T18:00:00Z', last: '2026-06-23T20:00:00Z',
                  ongoing: false, peak: 14.5, others_mean: 3.0 }]
    limit_titles = ['PM2.5 year-to-date mean over EU annual limit at Hawcliffe Rd: 26.1 µg/m³ (limit 25)']
    problems = ['2026-06-23: only 11/24 hourly PM2.5 values reported']
    day_means = { '2026-06-23' => { '682' => { 'pm25' => 8.2 } } }
    aliases = { '682' => 'Hawcliffe Rd., Mountsorrel' }
    body = Dust::Alerts.digest_body(episodes, limit_titles, problems, day_means, aliases)
    assert_includes body, '## Elevated vs other stations'
    assert_includes body, '**PM2.5** 23 Jun 19:00–23 Jun 21:00: peak **14.5 µg/m³** vs 3.0 across the other stations (4.8×)'
    assert_includes body, '## Over limits'
    assert_includes body, 'year-to-date mean'
    assert_includes body, 'not in force in the UK'
    assert_includes body, '## Data problems'
    assert_includes body, '## Daily means (µg/m³)'
    assert_includes body, '| Station | PM2.5 |'
    assert_includes body, '| Hawcliffe Rd., Mountsorrel | 8.2 |'
    assert_includes body, 'https://portal.earthsense.co.uk/LeicestershireCCPublic'
  end

  def test_body_omits_empty_sections_and_marks_ongoing
    episodes = [{ species: 'pm25', start: '2026-07-03T01:00:00Z', last: '2026-07-03T04:00:00Z',
                  ongoing: true, peak: 22.0, others_mean: 5.5 }]
    body = Dust::Alerts.digest_body(episodes, [], [], {}, {})
    assert_includes body, '(ongoing)'
    refute_includes body, '## Over limits'
    refute_includes body, '## Data problems'
  end
end

class ConstantsTest < Minitest::Test
  def test_rules_calibrated_per_spec
    assert_equal({ ratio: 1.5, diff: 5.0 }, Dust::RULES['pm25'])
    assert_equal 2, Dust::PERSIST_HOURS
  end

  def test_limits_are_the_currently_in_force_eu_values
    # NO2 entry is dormant (not in RULES, never alerted) — kept as the
    # documented in-force values and to exercise the hourly-limit machinery.
    assert_equal({ hourly: { limit: 200.0, allowed: 18 }, annual: { limit: 40.0 } },
                 Dust::LIMITS['no2'])
    # daily: the EU 2030 value, alerted early as the only realistic breach
    # signal (annual mean runs ~7 against 25) — titled as not in force.
    assert_equal({ daily: { limit: 25.0, allowed: 18, in_force: false }, annual: { limit: 25.0 } },
                 Dust::LIMITS['pm25'])
  end

  def test_archived_species
    assert_equal({ 'NO2' => 'no2', 'particulatePM25' => 'pm25', 'particulatePM10' => 'pm10',
                   'particulatePM1' => 'pm1', 'NO' => 'no', 'O3' => 'o3' }, Dust::SPECIES)
    # alerting deliberately covers only PM2.5 since 10 Jul 2026 (CBC EH: the
    # monitor's siting can't support NO2 conclusions); NO2 remains archived
    assert_equal %w[pm25], Dust::RULES.keys
  end

  def test_parser_extracts_new_species_and_tolerates_missing_ones
    resp = { 'data' => { 'Hourly average on the hour' => { 'slotB' => {
      'dateTime' => { 'data' => ['2026-07-03T06:00:00+00:00'] },
      'NO2' => { 'data' => [10.0] },
      'particulatePM10' => { 'data' => [21.5] },
      'NO' => { 'data' => [55.0] }
      # no PM2.5/PM1/O3 channels at all
    } } } }
    series = Dust::Parser.hourly_series(resp)
    assert_equal 21.5, series['particulatePM10']['2026-07-03T06:00:00Z']
    assert_equal 55.0, series['NO']['2026-07-03T06:00:00Z']
    assert_equal({}, series['particulatePM1'])
    assert_equal({}, series['O3'])
  end
end
