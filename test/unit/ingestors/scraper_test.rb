# test/tasks/automated_ingestion_test.rb

require 'test_helper'

class ScraperTest < ActiveSupport::TestCase
  setup do
    mock_ingestions
    Source.destroy_all # use destroy_all instead of delete_all to delete related objects correctly
  end

  test 'imports a provider and its resources with separate source counts and reuses them on subsequent runs' do
    user = users(:scraper_user)
    source = Source.create!(url: 'https://source.example.org',
                            method: 'bioschemas',
                            enabled: true,
                            content_provider: content_providers(:portal_provider),
                            user:,
                            approval_status: 'approved')
    stub_request(:get, source.url).to_return(body: {
      '@context' => 'http://schema.org',
      '@type' => 'LearningResource',
      name: 'Imported material', description: 'Training material',
      url: 'https://material.example.org',
      provider: { '@type' => 'Organization', name: 'Imported provider', url: 'https://provider.example.org' }
    }.to_json)
    stub_request(:get, 'https://provider.example.org').to_return(body: '')
    scraper = Scraper.new({ sources: [], loglevel: 2 })

    assert_difference('ContentProvider.count') do
      assert_difference('Material.count') { scraper.scrape(source, user) }
    end
    source.reload
    assert_equal 1, source.content_providers_added
    assert_equal 0, source.content_providers_updated
    assert_equal 0, source.content_providers_rejected
    assert_equal 1, source.records_written
    assert_equal 1, source.resources_added
    refute_includes source.log, '**Failed:**'
    assert_includes scraper.log_file.string, 'content providers added[1], updated[0], rejected[0]'

    assert_no_difference('ContentProvider.count') do
      assert_no_difference('Material.count') { scraper.scrape(source, user) }
    end
    source.reload
    assert_equal 0, source.content_providers_added
    assert_equal 1, source.content_providers_updated
    assert_equal 0, source.resources_added
    assert_equal 1, source.resources_updated
    assert_equal 1, source.records_written
    assert_includes scraper.log_file.string, 'content providers added[0], updated[1], rejected[0]'
  end

  test 'reports provider updates when a later run finds more metadata' do
    user = users(:scraper_user)
    source = Source.create!(url: 'https://source.example.org',
                            method: 'bioschemas', enabled: true,
                            content_provider: content_providers(:portal_provider),
                            user:, approval_status: 'approved')
    stub_request(:get, source.url).to_return(body: {
      '@context' => 'http://schema.org', '@type' => 'LearningResource',
      name: 'Imported material', description: 'Training material',
      url: 'https://material.example.org',
      provider: { '@type' => 'Organization', name: 'Imported provider', url: 'https://provider.example.org' }
    }.to_json)
    homepage = stub_request(:get, 'https://provider.example.org').to_return(body: '')
    scraper = Scraper.new({ sources: [], loglevel: 2 })

    assert_difference('ContentProvider.count') { scraper.scrape(source, user) }
    assert_equal 0, source.reload.content_providers_updated
    assert_nil ContentProvider.find_by!(url: 'https://provider.example.org').description

    homepage.to_return(body: '<meta property="og:description" content="Provider homepage description">')

    assert_no_difference('ContentProvider.count') { scraper.scrape(source, user) }
    provider = ContentProvider.find_by!(url: 'https://provider.example.org')
    assert_equal 'Provider homepage description', provider.description
    assert_equal 1, source.reload.content_providers_updated
    assert_equal 0, source.content_providers_added
    assert_equal source, provider.last_scraped_by_source
    assert_includes scraper.log_file.string, 'content providers added[0], updated[1], rejected[0]'
  end

  test 'non-portal runs omit provider logging and still log resource counts' do
    user = users(:scraper_user)
    source = Source.create!(url: 'https://source.example.org',
                            method: 'bioschemas', enabled: true,
                            content_provider: content_providers(:organisation_provider),
                            user:, approval_status: 'approved')
    stub_request(:get, source.url).to_return(body: {
      '@context' => 'http://schema.org', '@type' => 'LearningResource',
      name: 'Imported material', description: 'Training material',
      url: 'https://material.example.org',
      provider: { '@type' => 'Organization', name: 'Ignored provider', url: 'https://provider.example.org' }
    }.to_json)
    scraper = Scraper.new({ sources: [], loglevel: 2 })

    assert_no_difference('ContentProvider.count') do
      assert_difference('Material.count') { scraper.scrape(source, user) }
    end
    assert_includes scraper.log_file.string, 'resources read[1], added[1], updated[0], rejected[0]'
    refute_includes scraper.log_file.string, 'content providers added['
    refute_includes source.reload.log, '**Failed:**'
    assert_equal 0, source.content_providers_added
    assert_equal 0, source.content_providers_rejected
  end

  def run
    with_dresa_dictionaries do
      super
    end
  end

  test 'default configuration file' do
    # set config file
    scraper = Scraper.new(load_scraper_config('test_ingestion.yml'))
    assert_equal 'test', scraper.name

    # run task
    freeze_time(2019) do
      scraper.run
    end

    logfile = scraper.log_file
    assert File.exist?(logfile), "logfile[#{logfile}] missing"
    assert logfile_contains(logfile, 'ingestion file = test')
  end

  test 're-use existing user' do
    existing = users(:scraper_user)
    config = load_scraper_config('test_ingestion_example.yml').merge(username: existing.username)
    scraper = Scraper.new(config)
    assert_equal 'production', scraper.name

    # check user exists
    user = User.find_by_username(scraper.username)
    assert user

    # run task
    assert_no_difference('User.count') do
      freeze_time(2019) do
        scraper.run
      end
    end

    # check user exists
    user = User.find_by_username(scraper.username)
    assert user
    assert_equal config[:username], user.username
    assert_equal 'scraper_user', user.role.name
  end

  test 'check user has role scraper_user' do
    # set config file
    scraper = Scraper.new(load_scraper_config('test_ingestion_bad.yml'))
    assert_equal 'dummy', scraper.name

    # check user does exist
    user = User.find_by_username(scraper.username)
    refute user.nil?
    refute user.role.nil?
    assert_equal 'registered_user', user.role.name

    # run task
    freeze_time(2019) do
      scraper.run
    end

    logfile = scraper.log_file
    # check ingestion config rejected: bad user role
    assert File.exist?(logfile)
    assert logfile_contains(logfile, 'Validation error: User has invalid role')
  end

  test 'create user if does not exist' do
    # set config file
    config = load_scraper_config('test_ingestion.yml')
    scraper = Scraper.new(config)
    assert_equal 'test', scraper.name

    # check user does not exist
    user = User.find_by_username(scraper.username)
    assert_nil user

    # run task
    assert_difference('User.count', 1) do
      freeze_time(2019) do
        scraper.run
      end
    end

    # check user exists
    user = User.find_by_username(scraper.username)
    assert user
    assert_equal config[:username], user.username
    assert_equal 'scraper_user', user.role.name
  end

  test 'check contains at least one source' do
    # set config file
    config = load_scraper_config('test_ingestion.yml')
    scraper = Scraper.new(config)
    logfile = scraper.log_file
    assert_equal 'test', scraper.name
    assert scraper.sources.size > 0

    # run task
    freeze_time(2019) do
      scraper.run
    end

    assert check_task_finished(logfile)
  end

  test 'check missing provider fails validation' do
    # set config file
    config = load_scraper_config('test_ingestion.yml')
    scraper = Scraper.new(config)
    logfile = scraper.log_file
    assert_equal 'test', scraper.name
    assert scraper.sources.size > 0

    source = scraper.sources[0]
    refute source.nil?
    title = source[:provider]
    provider = ContentProvider.find_by_title(title)
    assert provider.nil?

    # run task
    freeze_time(2019) do
      scraper.run
    end

    assert check_task_finished(logfile)
    error_message = 'Validation error: Provider not found: ' + title.to_s
    assert logfile_contains(logfile, error_message), "Error message '#{error_message}' not found in logfile!"
  end

  test 'check valid provider does not error' do
    # set config file
    config = load_scraper_config('test_ingestion.yml')
    scraper = Scraper.new(config)
    logfile = scraper.log_file
    assert_equal 'test', scraper.name
    assert scraper.sources.size > 1

    source = scraper.sources[1]
    refute source.nil?
    title = source[:provider]
    provider = ContentProvider.find_by_title(title)
    refute provider.nil?, "Provider title[#{title}] not found!"

    # run task
    freeze_time(2019) do
      scraper.run
    end

    assert check_task_finished(logfile)
    error_message = 'Content provider must exist: ' + title.to_s
    refute logfile_contains(logfile, error_message), "Unexpected error message: #{error_message}"
  end

  test 'check for invalid source parameters' do
    # set config file
    config = load_scraper_config('test_ingestion.yml')
    scraper = Scraper.new(config)
    logfile = scraper.log_file
    assert_equal 'test', scraper.name

    # run task
    freeze_time(2019) do
      scraper.run
    end

    # check validation errors
    error_message = 'Provider not found: Dummy Provider'
    assert logfile_contains(logfile, error_message), 'Error message not found: ' + error_message
    error_message = 'Method is invalid: xtc'
    assert logfile_contains(logfile, error_message), 'Error message not found: ' + error_message
  end

  test 'handles non-user ingestion methods' do
    with_settings(user_ingestion_methods: ['bioschemas']) do
      config = load_scraper_config('test_ingestion.yml')
      scraper = Scraper.new(config)
      logfile = scraper.log_file
      assert_equal 'test', scraper.name

      freeze_time(2019) do
        scraper.run
      end

      refute logfile_contains(logfile, 'Method is not included in the list: event_csv')
      refute logfile_contains(logfile, 'Method is not included in the list: material_csv')
    end
  end

  test 'does not crash for legacy config' do
    logfile = nil
    Kernel.silence_warnings do
      config = load_scraper_config('test_ingestion_legacy.yml')
      scraper = Scraper.new(config)
      logfile = scraper.log_file
      assert_equal 'legacy', scraper.name

      freeze_time(2019) do
        scraper.run
      end
    end

    refute logfile_contains(logfile, 'Run Scraper failed with')
    assert logfile_contains(logfile, 'Method is invalid: rest')
  end

  test 'logs backtrace on error' do
    config = load_scraper_config('test_ingestion_crash.yml')
    scraper = Scraper.new(config)
    logfile = scraper.log_file
    assert_equal 'crash', scraper.name

    Ingestors::IngestorFactory.stub(:get_ingestor, -> { raise 'oh no' }) do
      scraper.run
    end

    assert logfile_contains(logfile, 'Run Scraper failed with: unknown attribute')
    assert logfile_contains(logfile, "in 'block in Scraper#run'")
    assert logfile_contains(logfile, "in 'Array#map'")
    assert logfile_contains(logfile, "in 'Scraper#run'")
  end

  test 'does not scrape disabled or unapproved sources' do
    WebMock.stub_request(:get, %r{https://app.com/\d}).to_return(status: 200,
                                                                 body: File.open(Rails.root.join('test', 'fixtures', 'files', 'ingestion',
                                                                                                 'events.csv')))

    scraper = Scraper.new(load_scraper_config('test_ingestion_disabled.yml'))
    provider = content_providers(:goblet)
    user = users(:admin)
    unapproved_source = provider.sources.create!(url: 'https://app.com/2', method: 'event_csv', user:,
                                                 enabled: true, approval_status: 'not_approved')
    approval_requested_source = provider.sources.create!(url: 'https://app.com/3', method: 'event_csv', user:,
                                                         enabled: true, approval_status: 'requested')
    User.current_user = user # Admin is required to save approved status
    enabled_source = provider.sources.create!(url: 'https://app.com/1', method: 'event_csv', user:,
                                              enabled: true, approval_status: 'approved')
    disabled_source = provider.sources.create!(url: 'https://app.com/4', method: 'event_csv', user:,
                                               enabled: false, approval_status: 'approved')

    scraper.run

    logfile = scraper.log_file
    # From Config
    assert logfile_contains(logfile, 'Source URL[https://app.com/events/sitemap.xml]')
    refute logfile_contains(logfile, 'Source URL[https://app.com/events/disabled.xml]')
    # From Database
    assert logfile_contains(logfile, "Source URL[#{enabled_source.url}]")
    refute logfile_contains(logfile, "Source URL[#{disabled_source.url}]")
    refute logfile_contains(logfile, "Source URL[#{unapproved_source.url}]")
    refute logfile_contains(logfile, "Source URL[#{approval_requested_source.url}]")
  end

  test 'scrape a specific source' do
    provider = content_providers(:portal_provider)
    source = Source.create!(url: 'https://somewhere.com/stuff', method: 'bioschemas',
                            enabled: true, approval_status: 'approved',
                            content_provider: provider, user: users(:admin))

    existing_event = provider.events.create!(url: 'https://uppsala.instructure.com/courses/73110', title: 'Existing', user: users(:regular_user))
    existing_activities = existing_event.activities.to_a

    file = Rails.root.join('test', 'fixtures', 'files', 'ingestion', 'nbis-course-instances.json')
    WebMock.stub_request(:get, source.url).to_return(status: 200, headers: {}, body: file.read)
    scraper = Scraper.new

    refute provider.events.where(url: 'https://uppsala.instructure.com/courses/75565').exists?
    assert provider.events.where(url: 'https://uppsala.instructure.com/courses/73110').exists?
    assert_difference('provider.events.count', 22) do
      assert_difference('PublicActivity::Activity.where(key: "event.create").count', 22) do
        assert_difference('PublicActivity::Activity.where(key: "event.update").count', 1) do
          scraper.scrape(source)
        end
      end
    end
    assert provider.events.where(url: 'https://uppsala.instructure.com/courses/75565').exists?
    source.reload
    assert_equal 23, source.records_read
    assert_equal 23, source.records_written
    assert_equal 22, source.resources_added
    assert_equal 1, source.resources_updated
    assert_equal 0, source.resources_rejected
    assert source.finished_at > 1.day.ago
    assert_includes source.log, 'Bioschemas summary'
    assert_includes source.log, '- CourseInstances: 23'

    create_activity = PublicActivity::Activity.last
    assert_equal 'event.create', create_activity.key
    assert_equal 'scraper', create_activity.owner.username
    parameters = create_activity.parameters[:source]
    assert_equal source.id, parameters[:id]
    assert_equal 'bioschemas', parameters[:method]
    assert_equal 'https://somewhere.com/stuff', parameters[:url]

    new_activities = existing_event.reload.activities.to_a - existing_activities
    update_activities = new_activities.select { |a| a.key == 'event.update' }
    assert_equal 1, update_activities.count
    update_activity = update_activities.first
    assert_equal 'scraper', update_activity.owner.username
    parameters = update_activity.parameters[:source]
    assert_equal source.id, parameters[:id]
    assert_equal 'bioschemas', parameters[:method]
    assert_equal 'https://somewhere.com/stuff', parameters[:url]
    parameter_update_activities = new_activities.select { |a| a.key == 'event.update_parameter' }
    assert_equal 9, parameter_update_activities.count
  end

  def set_up_event_check
    provider = content_providers(:portal_provider)
    @source = Source.create!(url: 'https://somewhere.com/stuff', method: 'bioschemas',
                             enabled: true, approval_status: 'approved',
                             content_provider: provider, user: users(:admin))
    file = Rails.root.join('test', 'fixtures', 'files', 'ingestion', 'nbis-course-instances.json')
    WebMock.stub_request(:get, @source.url).to_return(status: 200, headers: {}, body: file.read)
    @scraper = Scraper.new

    refute provider.events.where(url: 'https://uppsala.instructure.com/courses/75565').exists?
    assert_difference('provider.events.count', 23) do
      @scraper.scrape(@source)
    end
    assert provider.events.where(url: 'https://uppsala.instructure.com/courses/75565').exists?
    @source.reload
  end

  test 'event_check_stale' do
    freeze_time(2019) do
      set_up_event_check
      with_settings({ scraper_event_check: { enabled: true, stale_threshold: 0.3 } }) do
        assert_not @scraper.scraper_event_check({ config: [@source] })
        @source.content_provider.events.each do |event|
          event.last_scraped = 10.days.freeze.ago
          event.timezone = 'Amsterdam'
          event.save!
          event.reload
        end
        assert @scraper.scraper_event_check({ config: [@source] })
      end
    end
  end

  test 'event_check_rejected' do
    set_up_event_check
    with_settings({ scraper_event_check: { enabled: true, rejected_threshold: 0.3 } }) do
      assert_not @scraper.scraper_event_check({ config: [@source] })
      @source.records_written = 10
      @source.resources_rejected = 90
      @source.save!
      @source.reload
      assert @scraper.scraper_event_check({ config: [@source] })
    end
  end

  private

  def check_task_finished(logfile)
    logfile_contains logfile, 'Scraper.run: finish'
  end

  def logfile_contains(logfile, message)
    if logfile.is_a?(IO)
      logfile.rewind
      logfile.readlines.any? { |l| message.is_a?(Regexp) ? l.match(message) : l.include?(message) }
    else
      return false unless File.exist?(logfile)

      File.readlines(logfile).any? { |l| message.is_a?(Regexp) ? l.match(message) : l.include?(message) }
    end
  end

  def load_scraper_config(config_file)
    test_config_file = File.join(Rails.root, 'test', 'config', config_file)
    config = YAML.safe_load(File.read(test_config_file)).deep_symbolize_keys!
    # Separate log file per parallel test worker
    config[:logfile] = config[:logfile].sub(/\.log\z/, "#{ENV['TEST_ENV_NUMBER']}.log") if config[:logfile]
    config
  end
end
