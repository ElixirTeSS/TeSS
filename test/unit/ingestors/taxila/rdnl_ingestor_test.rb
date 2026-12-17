require 'test_helper'

class RDNLIngestorTest < ActiveSupport::TestCase
  setup do
    @user = users(:regular_user)
    @content_provider = content_providers(:another_portal_provider)
    mock_ingestions
    mock_timezone # System time zone should not affect test result
  end

  teardown do
    reset_timezone
  end

  test 'can ingest events from rdnl' do
    source = @content_provider.sources.build(
      url: 'https://researchdata.nl/agenda/',
      method: 'rdnl',
      enabled: true
    )

    ingestor = Ingestors::Taxila::RdnlIngestor.new

    ingestor.source = source

    # check event doesn't
    new_title = 'Essentials 4 Data Support, Jan/Mar 2027 (EN)'
    new_url = 'https://researchdata.nl/agenda/essentials-4-data-support-jan-mar-2027-en/'
    refute Event.where(title: new_title, url: new_url).any?

    # run task
    assert_difference 'Event.count', 1 do
      freeze_time(2026) do
        VCR.use_cassette('ingestors/rdnl') do
          ingestor.read(source.url)
          ingestor.write(@user)
        end
      end
    end

    assert_equal 1, ingestor.events.count
    assert ingestor.materials.empty?
    assert_equal 1, ingestor.stats[:events][:added]
    assert_equal 0, ingestor.stats[:events][:updated]
    assert_equal 0, ingestor.stats[:events][:rejected]

    # check event does exist
    event = Event.where(title: new_title, url: new_url).first
    assert event
    assert_equal new_title, event.title
    assert_equal new_url, event.url

    # check other fields
    assert_equal 'RDNL', event.source
    assert_equal 'Amsterdam', event.timezone
    assert_equal 'TU Delft Library', event.venue
    assert_equal Time.zone.parse('Thu, 28 Jan 2027 09:00:00.000000000 UTC +00:00'), event.start
    assert_equal Time.zone.parse('Tue, 9 Mar 2027 17:00:00.000000000 UTC +00:00'), event.end
    assert_equal 'charge', event&.cost_basis
  end

  test 'parses year-less listing dates' do
    ingestor = Ingestors::Taxila::RdnlIngestor.new
    parse = lambda do |str|
      event = OpenStruct.new
      ingestor.send(:parse_listing_dates, event, str)
      [event.start, event.end]
    end

    freeze_time(2026) do # 3 Jan 2026
      assert_equal [Time.zone.parse('2026-04-16'), Time.zone.parse('2026-06-04')], parse.call('16 Apr - 4 Jun')
      assert_equal [Time.zone.parse('2026-04-16'), Time.zone.parse('2026-04-16')], parse.call('16 Apr')
      assert_equal [Time.zone.parse('2026-04-16 10:00'), Time.zone.parse('2026-04-16 12:00')], parse.call('16 Apr 10:00-12:00')
      # range across new year: start moves to the previous year
      assert_equal [Time.zone.parse('2025-12-01'), Time.zone.parse('2026-01-15')], parse.call('1 Dec - 15 Jan')
    end

    freeze_time(Time.new(2026, 8, 1).utc) do
      # ended more than two weeks ago: assumed to be next year's edition
      assert_equal [Time.zone.parse('2027-04-16'), Time.zone.parse('2027-06-04')], parse.call('16 Apr - 4 Jun')
    end
  end
end
