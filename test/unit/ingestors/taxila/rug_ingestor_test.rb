require 'test_helper'

class RugIngestorTest < ActiveSupport::TestCase
  setup do
    @user = users(:regular_user)
    @content_provider = content_providers(:another_portal_provider)
    mock_ingestions
    mock_timezone # System time zone should not affect test result
  end

  teardown do
    reset_timezone
  end

  test 'can ingest events from rug in various timezones' do
    source = @content_provider.sources.build(
      url: 'https://www.rug.nl/about-ug/latest-news/events/calendar/',
      method: 'rug',
      enabled: true
    )

    ingestor = Ingestors::Taxila::RugIngestor.new
    ingestor.source = source
    # check event doesn't exist
    new_title = 'Mingle & Jingle: Alumni Christmas Drink Hong Kong'
    new_url = 'https://www.rug.nl/alumni/news-events/events/2026/2026-12-17hongkong'
    refute Event.where(title: new_title, url: new_url).any?

    # Scrape the initial events
    assert_difference 'Event.count', 111 do
      freeze_time(2016) do
        VCR.use_cassette("ingestors/rug") do
          ingestor.read(source.url)
          ingestor.write(@user)
        end
      end
    end

    year = 2016
    ['Europe/London', 'Asia/Damascus', 'Australia/Adelaide', 'America/Barbados', 'Asia/Colombo'].each do |timezone|
      ingestor = Ingestors::Taxila::RugIngestor.new # Reset ingestor
      ingestor.source = source
      mock_timezone(timezone)
      year += 1

      assert_no_difference 'Event.count' do
        freeze_time(year) do
          VCR.use_cassette("ingestors/rug") do
            ingestor.read(source.url)
            ingestor.write(@user)
          end
        end
      end

      assert_equal 112, ingestor.events.count
      assert_equal 0, ingestor.stats[:events][:added]
      assert_equal 112, ingestor.stats[:events][:updated]
      assert_equal 0, ingestor.stats[:events][:rejected]

      # Get last updated event
      event = Event.where(title: new_title, url: new_url).last
      assert event
      assert_equal new_title, event.title
      assert_equal new_url, event.url
      assert_equal year, event.last_scraped.year

      # check other fields
      assert_equal 'RUG', event.source
      assert_equal 'Amsterdam', event.timezone
      assert_equal Time.zone.parse('Thu, 17 Dec 2026 18:30:00.000000000 UTC +00:00'), event.start
      assert_equal Time.zone.parse('Thu, 17 Dec 2026 20:30:00.000000000 UTC +00:00'), event.end
      assert_equal 'Belly and the Beer (G/F, 21 Elgin Street, Soho, Central, Hong Kong)', event.venue
      assert event.description.start_with?('For all alumni in Hong Kong:')

      # Date-only online event with an end date
      webclass = Event.where(url: 'https://www.rug.nl/ucg/events/events-2026/webclass-autumn-2026').last
      assert webclass
      assert_equal 'Webclass', webclass.title
      assert webclass.online?
      assert_equal Time.zone.parse('Mon, 09 Nov 2026 09:00:00.000000000 UTC +00:00'), webclass.start
      assert_equal Time.zone.parse('Sun, 06 Dec 2026 17:00:00.000000000 UTC +00:00'), webclass.end
    end
  end
end
