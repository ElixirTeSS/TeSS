require 'rest-client'
require 'json'

module Ingestors
  class ZenodoIngestor < Ingestor
    def self.config
      {
        key: 'zenodo',
        title: 'Zenodo API',
        category: :materials
      }
    end

    def read(url)
      begin
        uri = URI.parse(CGI.unescape_html(url))
        single_record = uri.host == 'zenodo.org' && uri.path.match?(%r{\A/(?:api/)?records/\d+/?\z})

        if uri.host == 'zenodo.org' && (community = uri.path.match(%r{\A/communities/([^/]+)/records/?\z}))
          community_uri = uri.dup
          community_uri.path = "/api/communities/#{community[1]}"
          community_uri.query = nil
          content = open_url(community_uri.to_s)
          return nil unless content

          records_url = JSON.parse(content.read).dig('links', 'records')
          if records_url.blank?
            @messages << 'Zenodo community response does not contain a records link'
            return nil
          end

          records_uri = URI.parse(records_url)
          records_uri.query = [records_uri.query, uri.query].compact.join('&') if uri.query
          next_page = records_uri.to_s
        else
          uri.path = "/api#{uri.path.chomp('/')}" if single_record && !uri.path.start_with?('/api/')
          next_page = uri.to_s
        end

        until next_page.nil?
          content = open_url(CGI.unescape_html(next_page))
          break unless content

          results = JSON.parse(content.read)
          if single_record
            process_material results
            break
          end

          results['hits']['hits'].each { |item| process_material item }
          old_page = next_page
          next_page = results.dig('links', 'next')
          next_page = nil if next_page == old_page
        end
      rescue Exception => e
        @messages << "#{self.class.name} failed with: #{e.message}"
      end

      # finished
      nil
    end

    private

    def process_material(input)
      # map top-level tags
      metadata = input['metadata']
      links = input['links']

      # copy values
      begin
        material = OpenStruct.new
        material.status = 'active'
        material.doi = input['doi'] unless metadata['doi'].nil?
        material.authors = []
        material.contributors = []
        unless metadata.nil?
          material.title = metadata['title'] unless metadata['title'].nil?
          material.description = process_description metadata['description']
          material.keywords = metadata['keywords'] unless metadata['keywords'].nil?
          material.licence = metadata['license']['id'] unless metadata.dig('license', 'id').nil?
          unless metadata['creators'].nil?
            metadata['creators'].each do |c|
              # Store the full name directly without trying to parse it
              material.authors << {
                name: c['name'].to_s.strip,
                orcid: c['orcid']
              }
            end
          end
          unless metadata['contributors'].nil?
            metadata['contributors'].each do |c|
              # Store the full name directly without trying to parse it
              material.contributors << {
                name: c['name'].to_s.strip,
                orcid: c['orcid']
              }
            end
          end

        end
        material.url = links['self_html'] if !links.nil? && !links['self_html'].nil?

        # add material to array
        add_material material
      rescue Exception => e
        @messages << "#{self.class.name} extract material fields failed with: #{e.message}"
      end

      # finished
      nil
    end

    def process_description(input)
      return nil if input.nil?

      input = CGI.unescape(input)
      convert_description(input)
    end
  end
end
