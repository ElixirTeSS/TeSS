require 'tzinfo'

# The controller for actions related to the Events model
class EventsController < ApplicationController
  before_action :ensure_feature_enabled
  before_action :set_event, only: %i[show edit clone update destroy update_collections request_approval add_term reject_term
                                     redirect report update_report add_data reject_data]
  before_action :set_breadcrumbs
  before_action :disable_pagination, only: :index, if: ->(controller) { controller.request.format.ics? or controller.request.format.csv? or controller.request.format.rss? }

  include SearchableIndex
  include ActionView::Helpers::TextHelper
  include FieldLockEnforcement
  include TopicCuration

  MAX_EVENT_TIMEZONE_IDS = 200

  # GET /events
  # GET /events.json
  def index
    @bioschemas = @events.select { |e| policy(e).show? }.flat_map(&:to_bioschemas) # `policy(m).show?` allows to display JSON-LD metadata of events that are visible in the UI to the user, whether unauth, basic, curator or admin
    @past_events_count = 0
    if TeSS::Config.solr_enabled && @events.none? && @facet_params[:include_expired] != 'true' && request.format.html?
      @past_events_count = Event.search_and_filter(current_user,
                                                   @search_params,
                                                   @facet_params.merge(include_expired: 'true'), sort_by: @sort_by).total
    end
    respond_to do |format|
      format.html
      format.json
      format.json_api { render({ json: @events }.merge(api_collection_properties)) }
      format.csv
      format.ics
      format.rss
    end
  end

  # GET /events/calendar
  # GET /events/calendar.js
  def calendar
    # set a higher limit so we ensure to have enough results to fill a month
    params[:per_page] ||= 200
    @start_date = Date.parse(params.fetch(:start_date, Date.today.to_s)).beginning_of_month

    set_params

    # override @facet_params to get only events relevant for the current month view
    @facet_params[:running_during] = "#{Date.today.beginning_of_day}/#{@start_date + 1.month}"
    fetch_resources
    events_set = @events

    @facet_params[:running_during] = "#{@start_date}/#{@start_date + 1.month}"
    fetch_resources
    events_set += @events

    @events = events_set.to_set.to_a

    # now customize the list by moving all events longer than 3 days into a separate array
    @long_events, _short_events = @events.partition { |e| e.end.nil? || e.start.nil? || e.start + TeSS::Config.site.fetch(:calendar_event_maxlength, 5).to_i.days < e.end }

    respond_to do |format|
      format.js
      format.html
    end
  end

  # GET /events/1
  # GET /events/1.json
  # GET /events/1.ics
  def show
    authorize @event
    @bioschemas = @event.to_bioschemas
    respond_to do |format|
      format.html
      format.json
      format.json_api { render json: @event }
      format.ics { send_data @event.to_ical, type: 'text/calendar', disposition: 'attachment', filename: "#{@event.slug}.ics" }
      format.jsonld { render plain: @bioschemas.first.to_json }
    end
  end

  def preview
    @event = User.get_default_user.events.new(event_params)

    respond_to do |format|
      if @event.valid?
        @bioschemas = @event.to_bioschemas
        format.html { render :show }
      else
        flash[:error] = 'This resource is invalid.'
        format.html { render 'bioschemas/test', status: :unprocessable_entity }
      end
    end
  end

  # GET /events/new
  def new
    authorize Event
    @event = Event.new(start: DateTime.now.change(hour: 9),
                       end: DateTime.now.change(hour: 17))
  end

  # GET /events/1/clone
  def clone
    authorize @event
    @event = @event.duplicate
    render :new
  end

  # GET /events/1/edit
  def edit
    authorize @event
    shift_times_to_timezone_for_editing
  end

  # GET /events/1/report
  def report
    authorize @event, :edit_report?
  end

  # PATCH /events/1/report
  def update_report
    authorize @event, :edit_report?

    respond_to do |format|
      if @event.update(event_report_params)
        @event.create_activity(:report, owner: current_user) if @event.log_update_activity?

        format.html { redirect_to event_path(@event, anchor: 'report'), notice: 'Event report successfully updated.' }
        format.json { render :show, status: :ok, location: @event }
      else
        format.html { render :report }
        format.json { render json: @event.errors, status: :unprocessable_entity }
      end
    end
  end

  # POST /events/check_exists
  # POST /events/check_exists.json
  def check_exists
    @event = Event.check_exists(event_params)

    if @event
      respond_to do |format|
        format.html { redirect_to @event }
        format.json { render :show, location: @event }
      end
    else
      respond_to do |format|
        format.html { render nothing: true, status: 200, content_type: 'text/html' }
        format.json { render json: {}, status: 200, content_type: 'application/json' }
      end
    end
  end

  # POST /events
  # POST /events.json
  def create
    authorize Event
    @event = Event.new(event_params)
    # TODO: should time only shift for timezone if format is HTML?
    shift_times_to_utc_for_saving
    @event.user = current_user
    @event.space = current_space

    # apply approval_status from params only if the built record's policy allows it
    if params[:event].present? && params[:event].key?(:approval_status) && policy(@event).approve?
      @event.approval_status = params[:event][:approval_status]
    end

    respond_to do |format|
      if @event.save
        @event.create_activity :create, owner: current_user
        format.html { redirect_to @event, notice: 'Event was successfully created.' }
        format.json { render :show, status: :created, location: @event }
      else
        format.html { render :new }
        format.json { render json: @event.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /events/1
  # PATCH/PUT /events/1.json
  def update
    authorize @event
    @event.assign_attributes(event_params)
    # TODO: should time only shift for timezone if format is HTML?
    shift_times_to_utc_for_saving
    respond_to do |format|
      if @event.update(event_params(@event)) || @event.save
        @event.create_activity(:update, owner: current_user) if @event.log_update_activity?
        redirect_path = params[:redirect_to].presence || @event
        format.html { redirect_to redirect_path, notice: 'Event was successfully updated.' }
        format.json { render :show, status: :ok, location: @event }
      else
        format.html { render :edit }
        format.json { render json: @event.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /events/1
  # DELETE /events/1.json
  def destroy
    authorize @event
    @event.create_activity :destroy, owner: current_user
    @event.destroy
    respond_to do |format|
      format.html { redirect_to events_path, notice: 'Event was successfully destroyed.' }
      format.json { head :no_content }
    end
  end

  # POST /events/1/update_collections
  # POST /events/1/update_collections.json
  def update_collections
    # Go through each selected collection
    # and update its resources to include this one.
    # Go through each other collection
    collections = params[:event][:collection_ids].select { |p| !p.blank? }
    collections = collections.collect { |collection| Collection.find_by_id(collection) }
    collections_to_remove = @event.collections - collections
    collections.each do |collection|
      collection.update_resources_by_id(nil, (collection.events + [@event.id]).uniq)
    end
    collections_to_remove.each do |collection|
      collection.update_resources_by_id(nil, (collection.events.collect { |x| x.id } - [@event.id]).uniq)
    end
    flash[:notice] = "Event has been included in #{pluralize(collections.count, 'collection')}"
    redirect_to @event
  end

  # POST /events/1/request_approval
  def request_approval
    authorize @event

    if @event.approval_requested?
      flash[:error] = 'Approval request has already been submitted.'
    elsif @event.approved?
      flash[:error] = 'Already approved.'
    elsif @event.not_approved?
      @event.request_approval
      flash[:notice] = 'Approval request was sent successfully.'
    end

    respond_to do |format|
      format.html { redirect_to @event }
    end
  end

  def redirect
    @event.widget_logs.create(widget_name: params[:widget],
                              action: "#{controller_name}##{action_name}",
                              referrer: request.referrer,
                              data: @event.url, params:)

    redirect_to @event.url, allow_other_host: true
  end

  def event_time_data
    # Serve JSON of some DOM ids that need updating, with rendered HTML content
    respond_to do |format|
      event_ids = params[:event_ids]
      timezone = session[:tz]
      browser_timezone = params[:browser_timezone]

      # Render times for the following event ids
      events = Event.where(id: Array(event_ids).uniq.first(MAX_EVENT_TIMEZONE_IDS))
      out = events.map do |event|
        next unless policy(event).show?

        html = render_to_string partial: 'events/event_time_div',
                                formats: [:html],
                                locals: { event: event, timezone: timezone }

        { id: "#event-time-#{event.id}", html: html}
      end.compact
      if browser_timezone
        # Render timezone controls
        control_html = render_to_string partial: 'events/event_timezone_control',
                                        formats: [:html],
                                        locals: { browser_timezone: browser_timezone,
                                                  timezone: browser_timezone }
        out << { id: '#timezone-controls', html: control_html }
      end
      format.json { render json: out}
    end
  end

  private

  # Use callbacks to share common setup or constraints between actions.
  def set_event
    @event = Event.friendly.find(params[:id])
  end

  def shift_times_to_timezone_for_editing
    tz = @event&.timezone.to_s
    return if tz.blank? || ActiveSupport::TimeZone[tz].blank?

    @event.start = @event.start&.in_time_zone(tz)
    @event.end = @event.end&.in_time_zone(tz)
  end

  def shift_times_to_utc_for_saving
    return unless request.format.html?

    tz = @event&.timezone.to_s
    return if tz.blank? || ActiveSupport::TimeZone[tz].blank?

    @event.start = @event.start&.change(zone: tz)
    @event.end = @event.end&.change(zone: tz)
  end

  # Never trust parameters from the scary internet, only allow the white list through.
  # When a record is provided, gate approval-specific fields using the record-level policy (policy(record).approve?)
  # For create flows where the record is not yet built, approval fields are applied explicitly after building the record.
  def event_params(record = nil)
    permitted = [:external_id, :title, :subtitle, :url, :organizer, :last_scraped, :scraper_record,
                  :description, { scientific_topic_names: [] }, { scientific_topic_uris: [] },
                  { operation_names: [] }, { operation_uris: [] }, { event_types: [] },
                  { keywords: [] }, { fields: [] }, :start, :end, :duration, { sponsors: [] },
                  :online, :venue, :city, :county, :country, :postcode, :latitude, :longitude,
                  :timezone, :content_provider_id, { collection_ids: [] }, { node_ids: [] },
                  { node_names: [] }, { target_audience: [] }, { eligibility: [] }, :visible,
                  { host_institutions: [] }, :capacity, :contact, :recognition, :learning_objectives,
                  :prerequisites, :tech_requirements, :cost_basis, :cost_value, :cost_currency, :language,
                  :presence, :origin_uri,
                  external_resources_attributes: %i[id url title _destroy],
                  external_resources: %i[url title], material_ids: [],
                  llm_interaction_attributes: %i[id scrape_or_process model prompt input output needs_processing _destroy],
                  locked_fields: [], instructors: [:name, :orcid], contributors: [:name, :orcid]]

    # Only permit approval_status when a record is present and the record-level policy allows approval
    if record && policy(record).approve?
      permitted << :approval_status
    end

    params.require(:event).permit(permitted)
  end

  def event_report_params
    params.require(:event).permit(:funding, :attendee_count, :applicant_count, :trainer_count, :feedback, :notes)
  end

  def disable_pagination
    params[:per_page] = 2**10
  end
end
