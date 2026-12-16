require 'csv'

module Ingestors
  module Taxila
    class UtwenteIngestor < Ingestor
      def self.config
        {
          key: 'utwente_event',
          title: 'UTwente Events API',
          category: :events
        }
      end

      # The events page is a client-rendered app that fetches its data from this WebHare JSON-RPC
      # endpoint. The page embeds its config (incl. a signed `neotoken` identifying the events
      # section) in a <script id="wh-config"> JSON blob; GetNEOItems takes that token, so we read
      # it from the configured page on every run instead of hardcoding it.
      RPC_URL = 'https://www.utwente.nl/wh_services/utwente_base/rpc/GetNEOItems'
      PAGE_SIZE = 10
      MAX_PAGES = 50 # safety cap in case the API never reports moreitems: false

      def read(url)
        begin
          process_utwente(url)
        rescue Exception => e
          @messages << "#{self.class.name} failed with: #{e.message}"
        end

        # finished
        nil
      end

      private

      def process_utwente(url)
        neotoken = fetch_neotoken(url)
        skip = 0
        MAX_PAGES.times do
          response = get_json_response(RPC_URL, method: :post, referrer: url,
            headers: {
              content_type: :json,
              accept: :json
            },
            payload: {
              id: 1,
              method: 'GetNEOItems',
              params: [neotoken, nil, { skip: skip, archive: false, tag: 0 }]
            }.to_json)

          raise "RPC error: #{response['error']}" if response['error']

          result = response['result']
          result['items'].each do |item|
            event = OpenStruct.new

            event.title = item['title']
            event.url = item['link']
            event.start, event.end = parse_dates(item['dateformatted'])
            event.set_default_times
            event.venue = item['location']

            event.keywords = item['tags'].map{ |t| t['tag'] }
            event.description = convert_description item['description']
            event.timezone = 'Amsterdam'
            event.organizer = 'University of Twente'
            event.source = 'University of Twente'
            add_event(event)
          rescue Exception => e
            @messages << "Extract event fields failed with: #{e.message}"
          end

          break unless result['moreitems']
          skip += PAGE_SIZE
        end
      end

      def fetch_neotoken(url)
        page = Nokogiri::HTML(open_url(url, raise: true).read)
        config = JSON.parse(page.at_css('script#wh-config')&.text || '{}')
        token = config.dig('utwente_base:neopage', 'neotoken')
        raise 'Could not find utwente_base:neopage neotoken in page wh-config' if token.blank?

        token
      end
    end
  end
end
