require 'test_helper'

class DashboardMetricsTest < ActiveSupport::TestCase
  STATS = DashboardMetrics::METRIC_GROUPS['stats']

  setup do
    @now = Time.zone.local(2026, 12, 3, 12)
    @user = users(:regular_user)
    # A fresh space, so counts scoped to it start at zero
    @space = Space.create!(title: 'Metrics space', host: 'metrics.mytess.training', user: @user)
    @dir = Dir.mktmpdir
  end

  teardown do
    FileUtils.remove_entry(@dir)
  end

  test 'counts materials and events in a space' do
    add_material(created_at: @now - 1.month)
    add_material(created_at: @now - 2.years)
    add_event(created_at: @now - 1.month, start: @now + 1.week)
    add_event(created_at: @now - 2.years, start: @now - 2.years)
    add_event(created_at: @now - 2.months, start: @now - 1.month)
    add_learning_path

    m = metrics
    assert_equal 2, m.materials_count
    assert_equal 1, m.materials_last_12m_count
    assert_equal 2, m.events_last_12m_count
    assert_equal 1, m.upcoming_event_count
    assert_equal 2, m.past_event_count
    assert_equal 1, m.learning_paths_count
  end

  test 'only counts content in the given space' do
    add_material
    add_event(start: @now + 1.week)
    other = spaces(:plants)

    assert_equal 1, metrics.materials_count
    assert_equal 1, metrics.upcoming_event_count
    assert_equal other.materials.from_verified_users.count, metrics(space: other).materials_count
    refute_includes other.materials, @space.materials.first
  end

  test 'default space only counts content without a space' do
    add_material
    default = metrics(space: DefaultSpace.new)
    global = metrics(space: GlobalSpace.new)

    assert_equal Material.where(space_id: nil).from_verified_users.count, default.materials_count
    assert_equal Material.from_verified_users.count, global.materials_count
    assert_operator global.materials_count, :>, default.materials_count
  end

  test 'excludes content from unverified and rejected users' do
    add_material
    add_material(user: users(:unverified_user))
    add_material(user: users(:basic_user))
    add_event(user: users(:unverified_user))

    assert_equal 1, metrics.materials_count
    assert_equal 0, metrics.events_last_12m_count + metrics.upcoming_event_count + metrics.past_event_count
  end

  test 'percentage of scraped content' do
    add_material(scraper_record: true)
    add_material
    add_event(scraper_record: true, start: @now + 1.week)
    add_event(start: @now + 1.week)

    assert_in_delta 50.0, metrics.scraped_content
  end

  test 'counts dead links once they pass the failure threshold' do
    dead = add_material
    flaky = add_material
    add_material
    dead_event = add_event(start: @now + 1.week)
    LinkMonitor.create!(link_checkable: dead, url: dead.url, fail_count: LinkMonitor::FAILURE_THRESHOLD)
    LinkMonitor.create!(link_checkable: flaky, url: flaky.url, fail_count: LinkMonitor::FAILURE_THRESHOLD - 1)
    LinkMonitor.create!(link_checkable: dead_event, url: dead_event.url, fail_count: LinkMonitor::FAILURE_THRESHOLD + 2)

    row = metrics.row(@now.to_date, STATS)
    assert_equal 1, row['Materials with dead links']
    assert_equal 1, row['Events with dead links']
  end

  test 'counts users with an authenticated ORCID' do
    assert_difference(-> { metrics.user_orcid_count }, 1) do
      user_with_orcid('0000-0002-1694-233X', authenticated: true)
      user_with_orcid('0000-0001-5109-3700', authenticated: false)
      user_with_orcid(nil, authenticated: true)
    end
  end

  test 'counts materials crediting a person with an ORCID' do
    with_orcid = add_material
    with_orcid.authors.create!(name: 'Ada', orcid: '0000-0002-1694-233X')
    with_orcid.contributors.create!(name: 'Bob', orcid: '0000-0001-5109-3700') # same material, counted once
    without = add_material
    without.authors.create!(name: 'Cy')

    assert_equal 1, metrics.material_orcid_creator_count
  end

  test 'averages outbound link clicks per month over the last 12 months, site-wide only' do
    visit = Ahoy::Visit.create!(visit_token: 'v1', visitor_token: 'u1', started_at: @now)
    12.times { |i| 2.times { Ahoy::Event.create!(visit:, name: 'Visited Link', time: @now - i.months - 1.day, properties: {}) } }
    Ahoy::Event.create!(visit:, name: 'Visited Link', time: @now - 13.months, properties: {}) # too old
    Ahoy::Event.create!(visit:, name: 'Something else', time: @now, properties: {})

    assert_equal 2, metrics(space: GlobalSpace.new).monthly_visits
    assert_equal '-', metrics.monthly_visits
    assert_equal '-', metrics(space: DefaultSpace.new).monthly_visits
  end

  test 'scraped content is 0 for a space with no content' do
    assert_equal 0, metrics.scraped_content
  end

  test 'counts ingestion sources in the space' do
    add_source
    add_source(space: spaces(:plants))
    add_source(space_id: nil)

    assert_equal 1, metrics.sources_count
    assert_equal Source.where(space_id: nil).count, metrics(space: DefaultSpace.new).sources_count
    assert_equal Source.count, metrics(space: GlobalSpace.new).sources_count
  end

  test 'a metric that raises is logged and written as ERROR' do
    logger = ActiveSupport::Logger.new(log = StringIO.new)
    m = DashboardMetrics.new(now: @now, space: @space, logger:)
    m.define_singleton_method(:materials_count) { raise ArgumentError, 'boom' }
    add_event(start: @now + 1.week)

    row = m.row(@now.to_date, STATS)

    assert_equal 'ERROR', row['Materials']
    assert_equal 1, row['Upcoming events']
    assert_includes log.string, 'ArgumentError: boom'
  end

  test 'row has every stat, labelled with the date' do
    add_material

    row = metrics.row(Date.new(2026, 12, 3), STATS)

    assert_equal ['date', *STATS.keys], row.keys
    assert_equal '2026-12-03', row['date']
    assert_equal 1, row['Materials']
    assert_equal '-', row['Uptime']
  end

  test 'update_csvs writes one file per metric group' do
    files = DashboardMetrics.update_csvs(@dir, date: Date.new(2026, 12, 3), metrics: metrics)

    assert_equal [Pathname(@dir).join('stats.csv')], files
    rows = CSV.read(files.first, headers: true)
    assert_equal ['date', *STATS.keys], rows.headers
    assert_equal ['2026-12-03'], rows.map { |r| r['date'] }
  end

  test 'update_csvs appends new dates and replaces an existing one' do
    DashboardMetrics.update_csvs(@dir, date: Date.new(2026, 12, 2), metrics: metrics)
    DashboardMetrics.update_csvs(@dir, date: Date.new(2026, 12, 3), metrics: metrics)
    add_material
    DashboardMetrics.update_csvs(@dir, date: Date.new(2026, 12, 3), metrics: metrics)

    rows = CSV.read(File.join(@dir, 'stats.csv'), headers: true)
    assert_equal %w[2026-12-02 2026-12-03], rows.map { |r| r['date'] }
    assert_equal %w[0 1], rows.map { |r| r['Materials'] }
  end

  test 'update_csvs keeps old rows and columns it no longer computes' do
    File.write(File.join(@dir, 'stats.csv'), "date,Materials,Retired metric\n2026-01-01,5,x\n")

    DashboardMetrics.update_csvs(@dir, date: Date.new(2026, 12, 3), metrics: metrics)

    rows = CSV.read(File.join(@dir, 'stats.csv'), headers: true)
    assert_equal ['date', *STATS.keys, 'Retired metric'], rows.headers
    assert_equal %w[5 x], rows[0].fields('Materials', 'Retired metric')
    assert_nil rows[1]['Retired metric']
  end

  test 'update_csvs creates missing directories' do
    dir = File.join(@dir, 'spaces', @space.host)

    DashboardMetrics.update_csvs(dir, metrics: metrics)

    assert File.exist?(File.join(dir, 'stats.csv'))
  end

  test 'rake task writes site-wide, default space and per-space files' do
    with_rake_task do |dir|
      with_settings(feature: { 'spaces' => true }) { run_rake_task }

      assert File.exist?(File.join(dir, 'stats.csv'))
      assert File.exist?(File.join(dir, 'spaces', '_default', 'stats.csv'))
      Space.find_each { |s| assert File.exist?(File.join(dir, 'spaces', s.host, 'stats.csv')), s.host }
    end
  end

  test 'rake task only writes site-wide file when spaces are disabled' do
    with_rake_task do |dir|
      with_settings(feature: { 'spaces' => false }) { run_rake_task }

      assert File.exist?(File.join(dir, 'stats.csv'))
      refute Dir.exist?(File.join(dir, 'spaces'))
    end
  end

  private

  def with_rake_task
    Rails.application.load_tasks unless Rake::Task.task_defined?('tess:dashboard_metrics')
    old = ENV['DASHBOARD_METRICS_DIR']
    ENV['DASHBOARD_METRICS_DIR'] = @dir
    yield @dir
  ensure
    ENV['DASHBOARD_METRICS_DIR'] = old
  end

  def run_rake_task
    task = Rake::Task['tess:dashboard_metrics']
    task.reenable
    capture_io { task.invoke }
  end

  def add_source(**space)
    space = { space: @space } if space.empty?
    Source.new(url: "https://example.com/source/#{Source.count}", method: 'bioschemas', enabled: true,
               content_provider: content_providers(:goblet), user: @user, **space).tap { |s| s.save!(validate: false) }
  end

  def metrics(space: @space)
    DashboardMetrics.new(now: @now, space:)
  end

  def add_material(user: @user, created_at: @now - 1.day, **attrs)
    n = Material.count
    Material.create!(title: "Material #{n}", url: "https://example.com/materials/#{n}", description: 'A material',
                     user:, space: @space, created_at:, **attrs)
  end

  def add_event(user: @user, created_at: @now - 1.day, start: @now - 1.month, **attrs)
    n = Event.count
    event = Event.new(title: "Event #{n}", url: "https://example.com/events/#{n}", description: 'An event',
                      user:, space: @space, created_at:, start:, end: start + 2.hours, timezone: 'UTC', **attrs)
    event.save!(validate: false)
    event
  end

  def add_learning_path
    LearningPath.create!(title: 'Path', description: 'A path', user: @user, space: @space)
  end

  def user_with_orcid(orcid, authenticated:)
    n = User.count
    user = User.create!(username: "orcid#{n}", email: "orcid#{n}@example.com", password: 'Passw0rd!x', processing_consent: '1')
    user.profile.update_columns(orcid:, orcid_authenticated: authenticated)
    user
  end
end
