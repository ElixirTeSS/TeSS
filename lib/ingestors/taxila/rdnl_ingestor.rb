require 'csv'
require 'nokogiri'

module Ingestors
  module Taxila
    class RdnlIngestor < Ingestor
      def self.config
        {
          key: 'rdnl_event',
          title: 'RDNL Events API',
          category: :events
        }
      end

      def read(url)
        begin
          process_rdnl(url)
        rescue Exception => e
          @messages << "#{self.class.name} failed with: #{e.message}"
        end

        # finished
        nil
      end

      private

      MONTHS = %w[january february march april may june july august september october november december].freeze
      DUTCH_MONTHS = %w[januari februari maart april mei juni juli augustus september oktober november december].freeze
      MONTH_NAMES = (MONTHS + DUTCH_MONTHS).uniq.join('|')
      # Explicit full dates in body text, e.g. "January 28, 2027" or "28 januari 2027"
      FULL_DATE_REGEXP = /\b(?:(?:#{MONTH_NAMES})\s+\d{1,2},?\s+\d{4}|\d{1,2}\s+(?:#{MONTH_NAMES})\s+\d{4})\b/i

      def process_rdnl(_url)
        url = 'https://researchdata.nl/agenda/'
        event_page = Nokogiri::HTML5.parse(open_url(url.to_s, raise: true)).css('main > article > .archive__grid > .column > .archive__content > .column')
        event_page.each do |event_data|
          event = OpenStruct.new

          event.url = event_data.css('h2.card__title > a')[0].get_attribute('href')
          event.title = event_data.css('h2.card__title > a')[0].text.strip
          event.description = event_data.css('.card__excerpt > p')[0]&.text&.strip
          event.venue = meta_value(event_data, 'Locatie')

          sleep(1) unless Rails.env.test? and File.exist?('test/vcr_cassettes/ingestors/rdnl.yml')
          detail_page = Nokogiri::HTML5.parse(open_url(event.url.to_s, raise: true))
          event_page2 = detail_page.css('.entry__inner')
          event.cost_basis = 'charge' if event_page2.text.include?('€')

          date_str = meta_value(event_data, 'Datum')
          if date_str.present?
            parse_listing_dates(event, date_str)
          else
            parse_detail_dates(event, detail_page, event_page2)
          end
          raise "no date found for #{event.url}" unless event.start && event.end

          event.source = 'RDNL'
          event.host_institutions = ['RDNL']
          event.timezone = 'Amsterdam'
          event.set_default_times

          add_event(event)
        rescue Exception => e
          @messages << "Extract event fields failed with: #{e.message}"
        end
      end

      # Value of a card meta field, looked up by its <dt> label (e.g. 'Datum', 'Locatie')
      def meta_value(event_data, label)
        event_data.css('dl.meta-list > div').each do |div|
          return div.css('dd').text.strip if div.css('dt').text.strip.casecmp?(label)
        end
        nil
      end

      # Listing card date without year, e.g. "16 Apr - 4 Jun" or "16 Apr 10:00-12:00"
      def parse_listing_dates(event, date_str)
        start_str = date_str.split('-').map(&:strip)
        if start_str[1].nil?
          event.start = Time.zone.parse(start_str[0])
          event.end = event.start
        elsif start_str[1].include?(':')
          event.start = Time.zone.parse(start_str[0])
          event.end = Time.zone.parse(start_str[0]).beginning_of_day + Time.zone.parse(start_str[1]).seconds_since_midnight.seconds
        else
          event.start = Time.zone.parse(start_str[0])
          event.end = Time.zone.parse(start_str[1])
        end
        event.start = event.start.change(year: event.end.year) if event.start < event.end - 1.year
        event.start = event.start.change(year: event.end.year - 1) if event.start > event.end
        return unless event.end < Time.zone.now - 2.weeks

        event.start = event.start.change(year: Time.now.year + 1)
        event.end = event.end.change(year: Time.now.year + 1)
      end

      # The card has no date: use the detail page's schema.org Event (if filled in),
      # otherwise the explicit dates mentioned in the page body.
      def parse_detail_dates(event, detail_page, content)
        detail_page.css('script[type="application/ld+json"]').each do |script|
          data = JSON.parse(script.text) rescue next
          next unless data.is_a?(Hash) && data['@type'] == 'Event'

          start_date = Time.zone.parse(data['startDate'].to_s)
          next if start_date.nil? || start_date.year < 2000

          event.start = start_date
          end_date = Time.zone.parse(data['endDate'].to_s)
          event.end = end_date && end_date.year >= 2000 ? end_date : start_date
          return
        end

        dates = content.text.scan(FULL_DATE_REGEXP).filter_map { |d| Time.zone.parse(convert_months(d)) }
        return if dates.empty?

        event.start = dates.min
        event.end = dates.max
      end

      def convert_months(str)
        DUTCH_MONTHS.each_with_index.reduce(str.downcase) do |s, (nl, i)|
          s.gsub(/\b#{nl}\b/, MONTHS[i])
        end
      end
    end
  end
end
