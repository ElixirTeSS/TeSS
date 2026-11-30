# OAI 1.3.0 mutates string literals and response bodies, which Ruby 3.4 warns about.
module OaiClientMutableStrings
  private

  def build_uri(verb, opts)
    opts = validate_options(verb, opts)
    uri = @base
    uri.query = "verb=#{verb}"
    opts.each_pair { |key, value| uri.query << '&' << externalize(key) << '=' << encode(value) }
    uri
  end

  def strip_invalid_utf_8_chars(xml)
    super(xml&.dup)
  end
end

OAI::Client.prepend(OaiClientMutableStrings)
