require 'test_helper'

class UvaIngestorTest < ActiveSupport::TestCase
  setup do
    @user = users(:regular_user)
    @content_provider = content_providers(:another_portal_provider)
    mock_ingestions
    mock_timezone # System time zone should not affect test result
  end

  teardown do
    reset_timezone
  end

  test 'can ingest events from uva' do
    source = @content_provider.sources.build(
      url: 'https://uba.uva.nl/en/events',
      method: 'uva',
      enabled: true
    )

    ingestor = Ingestors::Taxila::UvaIngestor.new

    ingestor.source = source

    # check event doesn't
    new_title = 'Advancing Diamond Open Access at the UvA'
    new_url = 'https://uba.uva.nl/en/event/2026/12/advancing-doa-uva-ub'
    refute Event.where(title: new_title, url: new_url).any?

    # run task
    assert_difference 'Event.count', 13 do
      freeze_time(2016) do
        VCR.use_cassette("ingestors/uva") do
          ingestor.read(source.url)
          ingestor.write(@user)
        end
      end
    end

    assert_equal 13, ingestor.events.count
    assert ingestor.materials.empty?
    assert_equal 13, ingestor.stats[:events][:added]
    assert_equal 0, ingestor.stats[:events][:updated]
    assert_equal 0, ingestor.stats[:events][:rejected]

    # check event does exist
    event = Event.where(title: new_title, url: new_url).first
    assert event
    assert_equal new_title, event.title
    assert_equal new_url, event.url

    # check other fields
    assert_equal 'UvA', event.source
    assert_equal 'Amsterdam', event.timezone
    assert_equal 'University Library', event.organizer
    assert_equal 'Allard Pierson Museum, Nina van Leerzaal', event.venue
    # listed as 12:45-16:00 UTC, stored as Amsterdam wall-clock time
    assert_equal Time.zone.parse('Tue, 01 Dec 2026 13:45:00.000000000 UTC +00:00'), event.start
    assert_equal Time.zone.parse('Tue, 01 Dec 2026 17:00:00.000000000 UTC +00:00'), event.end
    assert_includes event.keywords, 'Bibliotheek'
  end
end
