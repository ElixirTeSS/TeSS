require 'test_helper'

class OaiClientTest < ActiveSupport::TestCase
  setup do
    @client = OAI::Client.new('https://example.org/oai-pmh')
  end

  test 'encodes OAI query options without mutating string literals' do

    assert_silent do
      uri = @client.send(:build_uri, 'ListRecords', metadata_prefix: 'oai_dc', set: 'a b&c')
      assert_equal 'https://example.org/oai-pmh?verb=ListRecords&metadataPrefix=oai_dc&set=a+b%26c', uri.to_s

      uri = @client.send(:build_uri, 'ListRecords', resumption_token: 'next&page')
      assert_equal 'verb=ListRecords&resumptionToken=next%26page', uri.query
    end
  end

  test 'sanitizes frozen XML without changing its content or original encoding' do
    xml = "<title>caf\u00e9 & tea\x00</title>".freeze

    assert_silent do
      sanitized = @client.sanitize_xml(xml)
      assert_equal "<title>caf\u00e9 &amp; tea?</title>", sanitized
      assert_equal Encoding::UTF_8, sanitized.encoding
      assert_equal "<title>caf\u00e9 & tea\x00</title>", xml
      assert_equal Encoding::UTF_8, xml.encoding
      assert_nil @client.sanitize_xml(nil)
    end
  end
end
