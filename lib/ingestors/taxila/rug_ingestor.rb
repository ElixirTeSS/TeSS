require 'json'
require 'nokogiri'

module Ingestors
  module Taxila
    class RugIngestor < Ingestor
      def self.config
        {
          key: 'rug_event',
          title: 'RUG Events API',
          category: :events
        }
      end

      def read(url)
        begin
          process_rug(url)
        rescue Exception => e
          @messages << "#{self.class.name} failed with: #{e.message}"
        end

        # finished
        nil
      end

      private

      # The calendar page no longer renders schema.org/Event markup server-side.
      # Instead, all events are embedded as JSON in <template id="filter-page-data">,
      # which client-side JS renders.
      def process_rug(url)
        page = Nokogiri::HTML5.parse(open_url(url.to_s, raise: true))
        template = page.at_css('template#filter-page-data')
        raise 'Could not find filter-page-data on the calendar page' if template.nil?

        JSON.parse(template.inner_html)['filterPageData'].each do |event_data|
          event = OpenStruct.new
          facets = event_data['facets'] || {}

          event.url = URI.join(url.to_s, event_data['link'].to_s.strip).to_s
          event.title = html_to_text(event_data['title']).squish
          event.venue = html_to_text(event_data['location']).squish
          event.online = true if event.venue.match?(/\bonline\b/i)
          event.description = html_to_text(event_data['text']).strip

          event.start = parse_rug_date(facets.dig('eventDate', 'value'))
          event.end = parse_rug_date(facets.dig('eventEnd', 'value'))
          # Date-only events without an end: use the start date (default times are applied on save).
          # Timed events without an end: the detail page's schema.org endDate, else one hour.
          event.end ||= event.start if event.start.hour.zero?
          event.end ||= detail_end_time(event) || event.start + 1.hour

          event.source = 'RUG'
          event.timezone = 'Amsterdam'
          event.set_default_times

          add_event(event)
        rescue Exception => e
          @messages << "Extract event fields failed with: #{e.message}"
        end
      end

      # JSON string values may still contain HTML entities (e.g. '&amp;', '&nbsp;')
      def html_to_text(value)
        Nokogiri::HTML5.fragment(value.to_s).text.gsub("\u00A0", ' ')
      end

      # A detail page can list several events; take the endDate of the one starting at event.start.
      def detail_end_time(event)
        sleep(1) unless Rails.env.test? and File.exist?('test/vcr_cassettes/ingestors/rug.yml')
        html = open_url(event.url)
        return nil if html.nil?

        Nokogiri::HTML5.parse(html).css("[itemtype='https://schema.org/Event']").each do |el|
          start = el.at_css("meta[itemprop='startDate']")&.get_attribute('content')
          finish = el.at_css("meta[itemprop='endDate']")&.get_attribute('content')
          next if start.blank? || finish.blank?
          # strip the offset: times are stored as Amsterdam wall-clock time, like the listing dates
          next unless Time.zone.parse(start.split('+').first) == event.start

          # a date-only endDate ('2026-12-02') parses to midnight, before the start: ignore it
          finish_time = Time.zone.parse(finish.split('+').first)
          return finish_time if finish_time > event.start
        end
        nil
      rescue StandardError => e
        # best effort: e.g. intranet events redirect to a login page; never drop the event over it
        @messages << "Could not read end time from #{event.url}: #{e.message}"
        nil
      end

      # Dates are formatted as 'dd-mm-yyyy' or 'dd-mm-yyyy HH:MM' (local Amsterdam time)
      def parse_rug_date(value)
        return nil if value.blank?

        Time.zone.parse(value)
      end
    end
  end
end
