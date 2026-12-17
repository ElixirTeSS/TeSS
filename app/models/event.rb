require 'icalendar'
require 'rails/html/sanitizer'
require 'redis'
require 'json/ld'
require 'rdf'
require 'rdf/rdfxml'

class Event < ApplicationRecord
  include PublicActivity::Common
  include LogParameterChanges
  include HasAssociatedNodes
  include HasExternalResources
  include HasContentProvider
  include LockableFields
  include Scrapable
  include Searchable
  include CurationQueue
  include HasSuggestions
  include IdentifiersDotOrg
  include HasFriendlyId
  include FuzzyDictionaryMatch
  include WithTimezone
  include HasTermsAndSynonyms
  include HasLanguage
  include InSpace
  include HasPeople

  before_validation :fix_keywords, on: :create, if: :scraper_record
  before_validation :presence_default
  before_save :check_country_name
  before_save :set_default_times
  before_save :geocoding_cache_lookup, if: :address_will_change?
  after_save :enqueue_geocoding_worker, if: :address_changed?

  APPROVAL_STATUS = {
    0 => :not_approved,
    1 => :requested,
    2 => :approved
  }.freeze

  APPROVAL_STATUS_CODES = APPROVAL_STATUS.invert.freeze

  attr_accessor :preserve_approved_status

  if TeSS::Config.solr_enabled
    # :nocov:
    searchable do
      # full text search fields
      text :title
      text :keywords
      text :url
      text :organizer
      text :venue
      text :city
      text :country
      boolean :visible
      text :host_institutions
      text :timezone
      text :content_provider do
        content_provider.title unless content_provider.nil?
      end
      text :scientific_topics do
        scientific_topics_and_synonyms
      end
      text :operations do
        operations_and_synonyms
      end
      text :contributors do
        contributors.map(&:display_name)
      end
      text :instructors do
        instructors.map(&:display_name)
      end

      # sort title
      string :sort_title do
        title.downcase.gsub(/^(an?|the) /, '')
      end
      # other fields
      string :title
      string :organizer
      string :sponsors, multiple: true
      string :venue
      string :city
      string :country
      string :event_types, multiple: true do
        EventTypeDictionary.instance.values_for_search(event_types)
      end
      string :eligibility, multiple: true do
        EligibilityDictionary.instance.values_for_search(eligibility)
      end
      string :keywords, multiple: true
      string :fields, multiple: true
      time :start, trie: true
      time :end
      time :created_at, trie: true
      time :updated_at
      string :content_provider do
        content_provider.title unless content_provider.nil?
      end
      string :node, multiple: true do
        associated_nodes.pluck(:name)
      end
      string :scientific_topics, multiple: true do
        scientific_topics_and_synonyms
      end
      string :operations, multiple: true do
        operations_and_synonyms
      end
      string :target_audience, multiple: true
      boolean :online do
        online? || hybrid?
      end
      time :last_scraped
      string :user do
        user.username if user
      end
      integer :user_id # Used for shadowbans
      boolean :failing do
        failing?
      end
      string :cost_basis
      # TODO: SOLR has a LatLonType to do geospatial searching. Have a look at that
      #       location :latitutde
      #       location :longitude
      string :collections, multiple: true do
        collections.where(public: true).pluck(:title)
      end
      string :contributors, multiple: true do
        contributors.map(&:display_name)
      end
      string :instructors, multiple: true do
        instructors.map(&:display_name)
      end
      string :approval_status do
        I18n.t("events.approval_status.#{approval_status}")
      end
    end
    # :nocov:
  end

  enum :presence, { onsite: 0, online: 1, hybrid: 2 }

  belongs_to :user
  has_one :llm_interaction, inverse_of: :event, dependent: :destroy
  accepts_nested_attributes_for :llm_interaction, allow_destroy: true
  has_one :edit_suggestion, as: :suggestible, dependent: :destroy
  has_one :link_monitor, as: :lcheck, dependent: :destroy, inverse_of: :link_checkable
  has_many :collection_items, as: :resource
  has_many :collections, through: :collection_items
  has_many :event_materials, dependent: :destroy
  has_many :materials, through: :event_materials
  has_many :widget_logs, as: :resource
  has_many :stars, as: :resource, dependent: :destroy

  has_ontology_terms(:scientific_topics, branch: EDAM.topics)
  has_ontology_terms(:operations, branch: EDAM.operations)

  has_person_role :contributors
  has_person_role :instructors

  auto_strip_attributes :title, :description, :url, squish: false

  validates :title, :url, presence: true
  validates :url, url: true
  validates :capacity, numericality: { greater_than_or_equal_to: 1 }, allow_blank: true
  validates :cost_value, numericality: { greater_than: 0 }, allow_blank: true
  validates :event_types, controlled_vocabulary: { dictionary: 'EventTypeDictionary' }
  validates :eligibility, controlled_vocabulary: { dictionary: 'EligibilityDictionary' }
  validates :latitude, numericality: { greater_than_or_equal_to: -90, less_than_or_equal_to: 90, allow_nil: true }
  validates :longitude, numericality: { greater_than_or_equal_to: -180, less_than_or_equal_to: 180, allow_nil: true }
  # validates :duration, format: { with: /\A[0-9][0-9]:[0-5][0-9]\z/, message: "must be in format HH:MM" }, allow_blank: true
  validates :presence, inclusion: { in: presences.keys, allow_blank: true }
  validates :keywords, length: { maximum: 20 }
  validate :allowed_url
  validates :origin_uri, url: { allow_blank: true }

  validates :approval_status, inclusion: { in: APPROVAL_STATUS.values }
  before_create :set_approval_status
  before_update :log_approval_status_change
  before_update :reset_approval_status, if: :approval_required_and_content_changed?

  clean_array_fields(:keywords, :fields, :event_types, :target_audience,
                     :eligibility, :host_institutions, :sponsors)
  update_suggestions(:keywords, :target_audience, :host_institutions)
  fuzzy_dictionary_match(event_types: 'EventTypeDictionary',
                         eligibility: 'EligibilityDictionary')

  # These fields should not been shown to users unless they have sufficient privileges
  SENSITIVE_FIELDS = %i[funding attendee_count applicant_count trainer_count feedback notes]

  ADDRESS_FIELDS = %i[venue city county country postcode]

  COUNTRY_SYNONYMS = JSON.parse(File.read(File.join(Rails.root, 'config', 'data', 'country_synonyms.json')))

  NOMINATIM_DELAY = 1.minute
  NOMINATIM_MAX_ATTEMPTS = 3

  def description=(desc)
    super(Rails::Html::FullSanitizer.new.sanitize(desc))
  end

  def start_utc
    convert_local_to_utc start
  end

  def end_utc
    convert_local_to_utc self.end
  end

  def start_local
    set_to_local(start)
  end

  def end_local
    set_to_local(self.end)
  end

  def started?
    if start and self.end
      (Time.now > start and Time.now < self.end)
    else
      false
    end
  end

  def expired?
    if self.end
      Time.now > self.end
    else
      false
    end
  end

  def self.facet_fields
    field_list = %w[ content_provider keywords scientific_topics operations tools fields online event_types
                     start venue city country organizer sponsors target_audience eligibility language
                     user node collections contributors instructors approval_status]

    field_list.delete('operations') if TeSS::Config.feature['disabled'].include? 'operations'
    field_list.delete('scientific_topics') if TeSS::Config.feature['disabled'].include? 'topics'
    field_list.delete('sponsors') if TeSS::Config.feature['disabled'].include? 'sponsors'
    field_list.delete('tools') if TeSS::Config.feature['disabled'].include? 'biotools'
    field_list.delete('fields') if TeSS::Config.feature['disabled'].include? 'ardc_fields_of_research'
    field_list.delete('node') unless Space.current_space.feature_enabled?('nodes')
    field_list.delete('collections') unless Space.current_space.feature_enabled?('collections')
    field_list.delete('organizer') unless TeSS::Config.feature['organizer']
    field_list.delete('contact') unless TeSS::Config.feature['contact']

    field_list
  end

  def to_csv_event
    organizer = if self.organizer.instance_of?(String)
                  self.organizer.tr(',', ' ')
                elsif self.organizer.instance_of?(Array)
                  self.organizer.join(' | ').gsub(',', ' and ')
                end
    cp = content_provider.title unless content_provider.nil?

    [title.tr(',', ' '),
     organizer,
     start.strftime('%d %b %Y'),
     self.end.strftime('%d %b %Y'),
     cp]
  end

  def to_ical
    cal = Icalendar::Calendar.new
    cal.add_event(to_ical_event)
    cal.to_ical
  end

  def to_ical_event
    Icalendar::Event.new.tap do |ical_event|
      if start && self.end
        if all_day?
          ical_event.dtstart = Icalendar::Values::Date.new(start, tzid: 'UTC') unless start.blank?
          ical_event.dtend = Icalendar::Values::Date.new(self.end.tomorrow, tzid: 'UTC') unless self.end.blank?
        else
          ical_event.dtstart = Icalendar::Values::DateTime.new(start_utc, tzid: 'UTC') unless start.blank?
          ical_event.dtend = Icalendar::Values::DateTime.new(end_utc, tzid: 'UTC') unless self.end.blank?
        end

      end
      ical_event.summary = title
      ical_event.description = description
      ical_event.location = venue unless venue.blank?
      ical_event.url = url
    end
  end

  def show_map?
    TeSS::Config.map_enabled && ((latitude.present? && longitude.present?) || (suggested_latitude.present? && suggested_longitude.present?))
  end

  def all_day?
    start && self.end &&
      (start == start.midnight) &&
      (self.end.hour == 23) && (self.end.min == 59)
  end

  # Ticket #375.
  # Default end at start +1 hour for online events.
  # Default end at 17:00 same day otherwise.
  # Default start time 9am.
  def set_default_times
    return unless start

    self.start = start + 9.hours if start.hour == 0 # hour set to 0 if not otherwise defined...

    if self.end
      self.end = self.end + 17.hours if self.end.hour == 0 # hour set to 0 if not otherwise defined...
    elsif online?
      self.end = start + 1.hour
    else
      diff = 17 - start.hour
      self.end = start + diff.hours
    end

    # TODO: Set timezone for online events. Where to get it from, though?
    # TODO: Check events form to add timezone autocomplete.
    # Get timezones from: https://timezonedb.com/download
  end

  def self.not_disabled
    where('events.visible is true')
  end

  def self.disabled
    where('events.visible is false')
  end

  def self.not_finished
    where('events.end >= ? OR events.end IS NULL', Time.now)
  end

  def self.finished
    where('events.end < ?', Time.now).where.not(end: nil)
  end

  def self.needs_processing(llm_prompt)
    joins('LEFT OUTER JOIN llm_interactions ON llm_interactions.event_id = events.id')
      .where('llm_interactions.needs_processing = ? OR llm_interactions.prompt != ?', true, llm_prompt)
  end

  # Ticket #423
  def check_country_name
    if country and country.respond_to?(:parameterize)
      text = country.parameterize.underscore.humanize.downcase
      self.country = COUNTRY_SYNONYMS[text] if COUNTRY_SYNONYMS[text]
    end
    true
  end

  def reported?
    SENSITIVE_FIELDS.any? { |f| send(f).present? }
  end

  def self.check_exists(event_params)
    given_event = event_params.is_a?(Event) ? event_params : new(event_params)
    event = nil

    provider_id = (given_event.content_provider_id || given_event.content_provider&.id)&.to_s

    scope = provider_id.present? ? where(content_provider_id: provider_id) : all

    event = scope.where(url: given_event.url).last if given_event.url.present?

    event ||= where(content_provider_id: provider_id, title: given_event.title, start: given_event.start).last if given_event.title.present? && given_event.start.present?

    event
  end

  def suggested_latitude
    edit_suggestion.data_fields['geographic_coordinates'][0] if edit_suggestion && edit_suggestion.data_fields['geographic_coordinates']
  end

  def suggested_longitude
    edit_suggestion.data_fields['geographic_coordinates'][1] if edit_suggestion && edit_suggestion.data_fields['geographic_coordinates']
  end

  def geographic_coordinates
    [latitude, longitude]
  end

  def geographic_coordinates=(coords)
    self.latitude = coords[0]
    self.longitude = coords[1]

    geographic_coordinates
  end

  def address
    ADDRESS_FIELDS.map { |field| send(field) }.reject(&:blank?).join(', ')
  end

  def address_will_change?
    ADDRESS_FIELDS.any? { |field| changes.keys.include?(field.to_s) }
  end

  def address_changed?
    ADDRESS_FIELDS.any? { |field| previous_changes.keys.include?(field.to_s) }
  end

  # Check the Redis cache for coordinates
  def geocoding_cache_lookup
    location = address

    begin
      redis = Redis.new(url: TeSS::Config.redis_url)
      if redis.exists?(location)
        self.latitude, self.longitude = JSON.parse(redis.get(location))
        Rails.logger.info("Reusing: #{location}")
      end
    rescue Redis::BaseError => e
      raise e unless Rails.env.production?

      puts "Redis error: #{e.message}"
    end

    # return true to enable error messages
    true
  end

  # Check the external Geocoder API (currently Nominatim) for coordinates
  def geocoding_api_lookup
    location = address

    # result = Geocoder.search(location).first
    args = { postalcode: postcode, city:, county:, country:, format: 'json' }
    result = nominatim_lookup(args)
    if result
      self.latitude = result[:lat]
      self.longitude = result[:lon]
      begin
        redis = Redis.new(url: TeSS::Config.redis_url)
        redis.set(location, [latitude, longitude].to_json)
      rescue Redis::BaseError => e
        raise e unless Rails.env.production?

        puts "Redis error: #{e.message}"
      end
    else
      update_column(:nominatim_count, nominatim_count + 1)
    end
  end

  # If no latitude or longitude, create a GeocodingWorker to find them.
  # This should run a minute after the last one is set to run (last run time stored by Redis).
  def enqueue_geocoding_worker
    return unless TeSS::Config.feature['geocoding']
    return if (latitude.present? && longitude.present?) ||
              (address.blank? && postcode.blank?) ||
              nominatim_count >= NOMINATIM_MAX_ATTEMPTS

    location = address

    begin
      redis = Redis.new(url: TeSS::Config.redis_url)
      last_geocode = redis.get('last_geocode') || Time.now

      run_at = [last_geocode.to_i, Time.now.to_i].max + NOMINATIM_DELAY

      # submit event_id, and locations to worker.
      redis.set('last_geocode', run_at)
      GeocodingWorker.perform_at(run_at, [id, location])
    rescue Redis::BaseError => e
      raise e unless Rails.env.production?

      puts "Redis error: #{e.message}"
    end
  end

  def nominatim_lookup(args)
    url = 'https://nominatim.openstreetmap.org/search.php'
    response = HTTParty.get(url,
                            query: args,
                            headers: { 'User-Agent' => "ELIXIR TeSS <#{TeSS::Config.contact_email}>" })
    (JSON.parse response.body, symbolize_names: true)[0]
  end

  def to_bioschemas
    if event_types.include?('workshops_and_courses')
      [Bioschemas::CourseGenerator.new(self)]
    else
      [Bioschemas::EventGenerator.new(self)]
    end
  end

  def duplicate
    c = dup
    c.url = nil
    external_resources.each do |er|
      c.external_resources.build(url: er.url, title: er.title)
    end
    %i[materials scientific_topics operations nodes].each do |field|
      c.send("#{field}=", send(field))
    end

    c
  end

  def online=(value)
    value = :online if value.is_a?(TrueClass) || value == '1' || value == 1 || value == 'true'
    value = :onsite if value.is_a?(FalseClass) || value == '0' || value == 0 || value == 'false'
    self.presence = value
  end

  # Method to ensure a good spread of events by picking one from each content provider until the limit hit,
  # or no more events in set.
  def self.from_varied_providers(events, count)
    provider_events = events.group_by(&:content_provider_id)

    events = []
    events_left = true
    while events_left && (events.length < count)
      events_left = false
      provider_events.each_value do |p_events|
        next unless p_events.any?

        events << p_events.shift
        break if events.length == count

        events_left ||= p_events.any?
      end
    end

    events
  end

  def to_rdf
    jsonld_str = to_bioschemas[0].to_json

    graph = RDF::Graph.new
    JSON::LD::Reader.new(jsonld_str) do |reader|
      reader.each_statement { |stmt| graph << stmt }
    end

    rdfxml_str = graph.dump(:rdfxml, prefixes: { sdo: 'http://schema.org/', dc: 'http://purl.org/dc/terms/' })
    rdfxml_str.sub(/\A<\?xml.*?\?>\s*/, '') # remove XML declaration because this is used inside OAI-PMH response
  end

  def to_oai_dc
    xml = ::Builder::XmlMarkup.new
    xml.tag!('oai_dc:dc',
             'xmlns:oai_dc' => 'http://www.openarchives.org/OAI/2.0/oai_dc/',
             'xmlns:dc' => 'http://purl.org/dc/elements/1.1/',
             'xmlns:xsi' => 'http://www.w3.org/2001/XMLSchema-instance',
             'xsi:schemaLocation' => 'http://www.openarchives.org/OAI/2.0/oai_dc/ http://www.openarchives.org/OAI/2.0/oai_dc.xsd') do
      xml.tag!('dc:title', title)
      xml.tag!('dc:description', description)
      xml.tag!('dc:creator', organizer) if organizer.present?
      instructors.each { |c| xml.tag!('dc:creator', c.display_name) }
      contributors.each { |c| xml.tag!('dc:contributor', c.display_name) }
      xml.tag!('dc:publisher', contact) if contact.present?

      xml.tag!('dc:format', 'text/html')
      xml.tag!('dc:language', language) if language.present?

      [start, self.end].compact.each do |d|
        xml.tag!('dc:date', d.iso8601)
      end

      xml.tag!('dc:identifier', url)

      (keywords + scientific_topics.map(&:uri) + operations.map(&:uri)).each do |s|
        xml.tag!('dc:subject', s)
      end

      xml.tag!('dc:type', 'http://purl.org/dc/dcmitype/Event')
      xml.tag!('dc:type', 'https://schema.org/Event')
      xml.tag!('dc:type', presence.to_s + ' event')

      xml.tag!('dc:relation', "#{TeSS::Config.base_url}#{Rails.application.routes.url_helpers.event_path(self)}")
      xml.tag!('dc:relation', content_provider.url) if content_provider&.url
      materials.each do |m|
        if m.doi.present?
          doi_iri = m.doi.start_with?('http://', 'https://') ? m.doi : "https://doi.org/#{m.doi}"
          xml.tag!('dc:relation', doi_iri)
        else
          xml.tag!('dc:relation', m.url)
        end
      end
    end
    xml.target!
  end

  def self.approved
    where(approval_status: APPROVAL_STATUS_CODES[:approved])
  end

  def self.approval_requested
    where(approval_status: APPROVAL_STATUS_CODES[:requested])
  end

  def approval_status
    APPROVAL_STATUS[super.to_i] || APPROVAL_STATUS[0]
  end

  def approval_status=(key)
    super(APPROVAL_STATUS_CODES[key.to_sym])
  end

  def not_approved?
    approval_status == :not_approved
  end

  def approved?
    approval_status == :approved
  end

  def approval_requested?
    approval_status == :requested
  end

  def request_approval
    self.approval_status = :requested
    save!
    # CurationMailer.materials_require_approval(self, User.current_user).deliver_later
  end

  def self.approval_required?
    TeSS::Config.feature['event_under_admin_approval'] && !User.current_user&.is_admin?
  end

  private

  def allowed_url
    disallowed = (TeSS::Config.blocked_domains || []).any? do |regex|
      url =~ regex
    end

    errors.add(:url, 'not valid') if disallowed
  end

  def convert_local_to_utc(datetime)
    set_to_local(datetime).in_time_zone('UTC')
  rescue StandardError
    datetime
  end

  def set_to_local(datetime)
    # Fallback to UTC when no timezone
    return datetime&.in_time_zone unless timezone

    time = datetime&.in_time_zone(timezone)
    return time if time

    datetime
  end

  def fix_online
    dic = OnlineKeywordsDictionary.instance
    dic.keys.each do |key|
      downcased_var = self[key]&.downcase
      dic.lookup(key).each do |v|
        if downcased_var&.include?(v)
          self.presence = :online
          return
        end
      end
    end
  end

  def fix_keywords
    fix_online unless online? || hybrid?

    [
      [TargetAudienceDictionary, :target_audience],
      [EventTypeDictionary, :event_types],
      [EligibilityDictionary, :eligibility]
    ].each do |dict, var|
      self[var] = [] if self[var].blank?
      dic = dict.instance
      self&.keywords&.dup&.each do |kw|
        res = dic.best_match(kw)
        if res
          self[var].append(kw)
          keywords.delete(kw)
        end
      end
    end
  end

  def presence_default
    self.presence = :onsite if presence.blank?
  end

  def set_approval_status
    # sets to `:approved` when the feature is off
    unless TeSS::Config.feature['event_under_admin_approval']
      self.approval_status = :approved
    end
    # sets to `:requested` by default when the feature is on
    if self.class.approval_required?
      self.approval_status = :requested
    end
  end

  def approval_required_and_content_changed?
    return false if preserve_approved_status && approved?   # Keep already-approved resources approved
    return false unless self.class.approval_required?
    return false if approval_status_changed?                # Avoid triggering on status changes itself

    # Ignore standard system/audit columns
    ignored_columns = %w[updated_at created_at approval_status user_id]
    (changed - ignored_columns).any?
  end

  def reset_approval_status
    self.approval_status = :requested
  end

  def log_approval_status_change
    if approval_status_changed?
      old = (APPROVAL_STATUS[approval_status_before_last_save.to_i] || APPROVAL_STATUS[0]).to_s
      new = approval_status.to_s
      create_activity(:approval_status_changed, owner: User.current_user, parameters: { old: old, new: new })
    end
  end

  def loggable_changes
    super - %w[approval_status]
  end
end
