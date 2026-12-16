module Ingestors
  module Taxila
    class UvaIngestor < Ingestor
      def self.config
        {
          key: 'uva_event',
          title: 'UvA Events API',
          category: :events
        }
      end

      # The UvA sites (e.g. https://uba.uva.nl/en/events, https://dsc.uva.nl/events) are Nuxt apps
      # backed by Sanity. The old Hippo `_restapi/list-json` endpoint is gone; the event list is
      # now server-side rendered into the page's `__NUXT_DATA__` payload (devalue-encoded JSON),
      # so we read the listing from there.
      # shortcut: only the first page (30 items) is server-rendered; later pages come from a
      # GraphQL API that requires an auth token. If a source exceeds one page, a message is logged.
      WRAPPER_TYPES = %w[Reactive ShallowReactive Ref ShallowRef EmptyRef EmptyShallowRef].freeze

      def read(url)
        begin
          process_uva(url)
        rescue Exception => e
          @messages << "#{self.class.name} failed with: #{e.message}"
        end

        # finished
        nil
      end

      private

      def process_uva(url)
        page = Nokogiri::HTML(open_url(url, raise: true).read)
        payload = page.at_css('script#__NUXT_DATA__')&.text
        raise 'Could not find __NUXT_DATA__ in page' if payload.blank?

        data = unflatten(JSON.parse(payload))&.dig('data') || {}
        list_page = data.find { |key, _| key.start_with?('page:') }&.last
        document = list_page&.dig('page', 'document')
        raise 'Could not find list page in __NUXT_DATA__' if document.nil?

        organizer = document['breadcrumb']&.first&.fetch('label', nil)
        items = document.dig('paginatedListItems', 'listItems') || []
        total_pages = document.dig('paginatedListItems', 'totalPages').to_i
        if total_pages > 1
          @messages << "Only page 1 of #{total_pages} read from #{url} " \
                       "(#{items.size} of #{document.dig('paginatedListItems', 'totalItems')} items)"
        end

        items.each do |item|
          next unless item['_type'] == 'event'

          event = OpenStruct.new
          event.title = item['documentTitle']&.strip
          event.url = URI.join(url, item['urlSlug'].strip).to_s
          event.organizer = organizer
          event.description = convert_description(item['introduction'] || item['metaSummary'] || '')
          event.start = parse_time(item['startDateTime'], item['hideStartTime'])
          event.end = parse_time(item['endDateTime'], item['hideEndTime'])
          event.set_default_times
          location = item.dig('locationCard', 'properties') || {}
          event.venue = (location['name'] || location['title'])&.strip
          event.city = 'Amsterdam'
          event.country = 'The Netherlands'
          event.source = 'UvA'
          event.online = item['campusLocation'] == 'campusLocation.online' || event.venue.to_s.match?(/\bonline\b/i)
          event.timezone = 'Amsterdam'

          # array fields ('show.*' entries are visibility flags, not topics)
          event.keywords = (item['personalisation'] || []).reject { |p| p['value'].to_s.start_with?('show.') }
                                                          .map { |p| p['label'] }.compact.uniq
          event.event_types = [item['eventType']].compact.map { |t| convert_event_types(t.delete_prefix('eventType.')) }.compact

          # add event to events array
          add_event(event)
        rescue Exception => e
          @messages << "Extract event fields failed with: #{e.message}"
        end
      end

      # Times are given in UTC; store them as Amsterdam wall-clock time (with timezone 'Amsterdam').
      def parse_time(value, date_only)
        return nil if value.blank?

        local = Time.parse(value).in_time_zone('Europe/Amsterdam')
        Time.zone.parse(local.strftime(date_only ? '%Y-%m-%d' : '%Y-%m-%d %H:%M:%S'))
      end

      # Decode a Nuxt (devalue) payload: a flat array where objects/arrays refer to other entries by index.
      def unflatten(values)
        cache = {}
        resolve = lambda do |index|
          return nil if !index.is_a?(Integer) || index.negative?
          return cache[index] if cache.key?(index)

          value = values[index]
          case value
          when Hash
            result = cache[index] = {}
            value.each { |k, v| result[k] = resolve.call(v) }
            result
          when Array
            if value.first.is_a?(String)
              cache[index] = if WRAPPER_TYPES.include?(value.first)
                               resolve.call(value[1])
                             elsif value.first == 'Date'
                               value[1]
                             elsif value.first == 'Set'
                               value[1..].map { |v| resolve.call(v) }
                             end
            else
              result = cache[index] = []
              value.each { |v| result << resolve.call(v) }
              result
            end
          else
            cache[index] = value
          end
        end
        resolve.call(0)
      end
    end
  end
end
